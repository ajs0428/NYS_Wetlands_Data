### huc_stack.R
###
### Single source of truth for assembling the per-HUC predictor stack used by
### the deep-learning pipeline. Sourced by:
###   - Raster_ChipsPatches_DL.R          (crop training chips, per patch)
###   - Point_Extraction_DL.R             (extract predictor values at points)
###   - DL_Extract_Normalize_Stats_FullRasters.R  (global min/max per band)
###
### Nothing is ever written to disk here. Stacks are assembled lazily in memory
### so source rasters (CHM, DEM, terrain, hydro, NAIP, lidar) are read directly
### from their canonical locations and never duplicated into a saved *_stack.tif.
###
### The band recipe (which layers, in what order, with which transforms) lives
### ONLY in this file. That is the contract handed to the downstream PyTorch
### training/inference code: train chips, stats bands, and point extractions are
### all guaranteed identical because they come from the same builder.

suppressPackageStartupMessages({
  library(terra)
  library(stringr)
  library(tidyterra)
})

## --- Canonical source directories (relative to project root) -----------------
huc_source_dirs <- function() {
  list(
    dem   = "Data/TerrainProcessed/HUC_DEMs/",
    terr  = "Data/TerrainProcessed/HUC_TerrainMetrics/",
    hydro = "Data/TerrainProcessed/HUC_Hydro/",
    hand  = "Data/TerrainProcessed/HUC_HAND/",
    chm   = "Data/CHMs/HUC_CHMs/",
    naip  = "Data/NAIP/HUC_NAIP_Processed/",
    ortho = "Data/Ortho/HUC_Ortho/",
    lidar = "Data/Lidar/HUC_Lidar_Metrics/"
  )
}

## --- Stack profiles ----------------------------------------------------------
## A profile picks which source datasets go into the stack (in stack order) and
## which NAIP bands are dropped. Every consumer gets the same profile machinery,
## so a profile's band recipe still lives only in this file.
##   factorial : NYS_Wetlands_DL factorial v4 (redefined 2026-12-16; the v3
##               7-source recipe -- no HAND, ndvi/ndwi dropped, no leaf-off
##               indices -- is retired, see git history / tag factorial-v3 in
##               NYS_Wetlands_DL). v4 = the prod profile PLUS lidar, so the
##               patch band order is Prod's 22 bands followed by
##               pct_below_1m pct_1m_to_5m pct_above_5m (25 predictors).
##               Lidar is REQUIRED, so a HUC without lidar metrics does not
##               stack. Default profile for every patch dir except
##               R_Patches_Vector_Prod (see stack_profile()).
##   prod      : NYS_Wetlands_Prod. No lidar, so HUCs without it still stack;
##               NAIP keeps ndvi/ndwi (the prod14 bandset uses both). DEM stays
##               in as the reference grid even though the model does not use it
##               as a channel. As of 2026-11 also carries HAND (band "hand",
##               after hydro) and the leaf-off ortho with derived indices:
##               r_lo g_lo b_lo nir_lo ndvi_lo ndwi_lo (ortho_indices = TRUE).
##               22 predictor bands; prod14 is a by-name subset of them.
##   ortho_indices : derive ndvi_lo / ndwi_lo from the leaf-off ortho. The
##               HUC_Ortho rasters only hold r g b nir, so the indices are
##               computed in the stack (see ortho_lo_indices()), never on disk.
stack_profiles <- function() {
  list(
    factorial = list(sources   = c("dem", "terr", "hydro", "hand", "chm", "naip", "ortho", "lidar"),
                     naip_drop = character(),
                     ortho_indices = TRUE),
    prod      = list(sources   = c("dem", "terr", "hydro", "hand", "chm", "naip", "ortho"),
                     naip_drop = character(),
                     ortho_indices = TRUE)
  )
}

## --- Derived leaf-off indices ------------------------------------------------
## Appends ndvi_lo / ndwi_lo to a leaf-off ortho raster whose bands are already
## suffixed (r_lo g_lo b_lo nir_lo). Same formulas as vi2() in
## NAIP_Processing_CMD.R, which bakes the leaf-on ndvi/ndwi into HUC_NAIP_Processed:
##   ndvi = (nir - r) / (nir + r)      ndwi = (g - nir) / (g + nir)
## terra arithmetic is eager, so the patch builder calls this AFTER cropping to
## the patch window -- never on a whole HUC. The inference twin
## (NYS_Wetlands_Prod prod/dl_huc_stack.py) must compute the same thing.
ortho_lo_indices <- function(o) {
  idx <- c((o[["nir_lo"]] - o[["r_lo"]]) / (o[["nir_lo"]] + o[["r_lo"]]),
           (o[["g_lo"]] - o[["nir_lo"]]) / (o[["g_lo"]] + o[["nir_lo"]]))
  names(idx) <- c("ndvi_lo", "ndwi_lo")
  c(o, idx)
}

## Resolve the active profile name. Precedence: the HUC_STACK_PROFILE env var,
## then the patch vector folder (R_Patches_Vector_Prod/ -> "prod"), then
## "factorial". Errors on an unknown name rather than silently falling back.
stack_profile <- function(patch_path = NULL) {
  p <- Sys.getenv("HUC_STACK_PROFILE", "")
  if (!nzchar(p)) {
    p <- if (!is.null(patch_path) && grepl("R_Patches_Vector_(Prod|Inference)/?$", patch_path)) "prod" else "factorial"
  }
  if (!p %in% names(stack_profiles())) {
    stop("Unknown stack profile '", p, "'; expected one of: ",
         paste(names(stack_profiles()), collapse = ", "))
  }
  p
}

## --- Terrain band contract ---------------------------------------------------
## Band names, in order, of the combined per-HUC terrain raster written by
## R_Code_Analysis/terrain_metrics_filter_singleVect_CMD.R
## (cluster_<n>_huc_<hucid>_terrain_slp_local.tif). All five go into the stack.
##
## Mirrors TERRAIN_BANDS in terrain_metrics_filter_singleVect_CMD.R (the
## producer) and TERR_BANDS in Shell_Scripts/check_stack_ready.sh (the shell
## readiness check). Keep the three in sync.
##
## The "_local" suffix is vestigial — multiscale smoothing was removed 2026-07 —
## but is load-bearing for the filename filter in huc_source_paths() and for the
## "Geomorph_local" one-hot skip in DL_Extract_Normalize_Stats_FullRasters.R.
terr_expected_bands <- function() {
  c("slope_local", "TPI_local", "Geomorph_local", "meanc_local", "dmv_local")
}

## TRUE when a terrain file on disk matches the contract above. Used by
## Pipeline_Check_CMD.R to flag stale (pre-meanc/dmv) terrain rasters, which
## exist on disk and so pass a plain presence check.
terr_bands_ok <- function(path) {
  got <- tryCatch(names(terra::rast(path)), error = function(e) character(0))
  identical(got, terr_expected_bands())
}

## --- Locate the source file for one HUC in each dataset ----------------------
## Mirrors the file filtering in the original Raster_Stack.R clust_extract_fun:
##   DEM      -> exclude whitebox ("wbt") intermediates
##   terrain  -> the local slope file, excluding 10m / 1000m scales
## Returns a named list of character vectors (length 0 = missing for this HUC),
## one element per source in the profile, in stack order. The profile name rides
## along as attr(, "profile") so huc_layers() builds the matching recipe without
## every caller having to pass it twice.
huc_source_paths <- function(huc_number, cluster_num, dirs = huc_source_dirs(),
                             profile = stack_profile()) {
  cid <- paste0("cluster_", cluster_num)
  match_one <- function(dir, extra = NULL) {
    f <- list.files(dir, pattern = "\\.tif$", full.names = TRUE)
    f <- f[grepl(huc_number, f) & grepl(cid, f)]
    if (!is.null(extra)) f <- f[extra(f)]
    f
  }
  filters <- list(
    dem  = \(f) !str_detect(f, "wbt"),
    terr = \(f) str_detect(f, "slp") &
                str_detect(f, "local") &
                !str_detect(f, "10m|1000m")
  )
  srcs <- stack_profiles()[[profile]]$sources
  out <- setNames(lapply(srcs, \(k) match_one(dirs[[k]], filters[[k]])), srcs)
  attr(out, "profile") <- profile
  out
}

## --- Presence check ----------------------------------------------------------
## Returns TRUE only if every dataset in the profile has at least one file for
## this HUC (paths only holds the profile's sources).
huc_sources_ready <- function(paths, huc_number) {
  missing <- names(paths)[lengths(paths) == 0]
  if (length(missing)) {
    message("HUC ", huc_number, " missing source(s): ", paste(missing, collapse = ", "))
    return(FALSE)
  }
  TRUE
}

## --- Read + transform each source into a lazy SpatRaster ---------------------
## Band order of the final stack (the contract) is the profile's source order:
##   factorial: DEM, terrain(slope, TPI, Geomorph, meanc, dmv -- all bands kept),
##              hydro(log flowacc), hand, CHM, NAIP(ndvi/ndwi kept),
##              ortho(r_lo g_lo b_lo nir_lo [+ ndvi_lo ndwi_lo]), lidar
##   prod     : DEM, terrain, hydro(log flowacc), hand, CHM,
##              NAIP(ndvi/ndwi kept), ortho(r_lo g_lo b_lo nir_lo)
## Both profiles' ndvi_lo/ndwi_lo are NOT in these layers: they are derived
## per window by build_huc_stack_patch() / build_huc_stack_full(), so opening a
## HUC never triggers a whole-HUC index computation (and huc_minmax() never
## needs them -- they are shift_scale bands with analytic [-1, 1] bounds).
## rast() returns lazy file pointers; no pixels are read until a downstream
## crop / resample / minmax / extract forces it.
huc_layers <- function(paths) {
  profile <- attr(paths, "profile")
  if (is.null(profile)) profile <- stack_profile()
  prof <- stack_profiles()[[profile]]

  pick1 <- function(x, label) {
    if (length(x) > 1) message("Multiple ", label, " files; using first: ", basename(x[1]))
    x[1]
  }

  out <- list()
  dem <- rast(pick1(paths$dem, "DEM"))
  set.names(dem, "DEM")
  out$dem <- dem

  terr_path <- pick1(paths$terr, "terrain")
  terr <- rast(terr_path)
  # A stale terrain raster (e.g. pre-2026-07, without meanc/dmv) would silently
  # narrow the stack, so say so loudly here; assert_band_names() then fails the
  # run on the first build. Rebuild with:
  #   bash Shell_Scripts/step_combined_master.sh <clusters> slp
  if (!identical(names(terr), terr_expected_bands())) {
    message("WARNING: terrain band contract mismatch in ", basename(terr_path),
            "\n    on disk : ", paste(names(terr), collapse = ", "),
            "\n    expected: ", paste(terr_expected_bands(), collapse = ", "),
            "\n    rerun the terrain step for this cluster.")
  }
  # All terrain bands are kept. TPI_local used to be dropped here because it
  # duplicated the old 3x3 dmv; DMV now runs at 21x21, so TPI (fine-scale
  # pit/peak roughness) and dmv (~20 m context) are independent predictors.

  out$terr <- terr

  hydro <- rast(pick1(paths$hydro, "hydro"))
  hydro$flowacc <- log(hydro$flowacc)
  out$hydro <- hydro

  if ("hand" %in% prof$sources) {
    hand <- rast(pick1(paths$hand, "HAND"))
    set.names(hand, "hand")
    out$hand <- hand
  }

  out$chm <- rast(pick1(paths$chm, "CHM"))

  naip <- rast(pick1(paths$naip, "NAIP"))
  if (length(prof$naip_drop)) naip <- terra::subset(naip, prof$naip_drop, negate = TRUE)
  out$naip <- naip

  if ("ortho" %in% prof$sources) {
    ortho <- rast(pick1(paths$ortho, "Ortho"))
    names(ortho) <- paste0(names(ortho), "_lo")
    out$ortho <- ortho
  }

  if ("lidar" %in% prof$sources) {
    out$lidar <- rast(pick1(paths$lidar, "lidar"))
  }

  # Named list, in stack order (DEM first = the reference grid). The profile
  # rides along so the stack builders know whether to derive the ortho indices.
  out <- out[prof$sources]
  attr(out, "profile") <- profile
  out
}

## TRUE when this layer list's profile derives ndvi_lo/ndwi_lo from the ortho.
lyrs_ortho_indices <- function(lyrs) {
  profile <- attr(lyrs, "profile")
  !is.null(profile) && "ortho" %in% names(lyrs) &&
    isTRUE(stack_profiles()[[profile]]$ortho_indices)
}

## --- Align one raster to a reference grid (resample only if needed) ----------
align_to <- function(r, ref, method = "bilinear") {
  if (compareGeom(r, ref, stopOnError = FALSE)) r
  else resample(r, ref, method = method)
}

## --- Full-HUC stack (for normalization statistics) ---------------------------
## All layers aligned to the DEM grid. resample() is deferred; the caller
## materializes it by streaming, e.g. minmax(compute = TRUE). No disk write.
build_huc_stack_full <- function(paths) {
  lyrs <- huc_layers(paths)
  ref  <- lyrs$dem
  # Whole-HUC index computation (eager) -- acceptable here, this is the
  # full-raster path; patches derive per window instead.
  if (lyrs_ortho_indices(lyrs)) lyrs$ortho <- ortho_lo_indices(lyrs$ortho)
  aligned <- lapply(lyrs, align_to, ref = ref)
  rast(unname(aligned))
}

## --- Per-band min/max (for normalization statistics) -------------------------
## Streams minmax() over each source raster *as read from disk* -- NO alignment
## and NO resampling. Min/max is invariant to the grid the pixels sit on, so
## there is no reason to resample every layer onto the DEM grid and hold those
## interpolated grids in memory (that is what OOMs build_huc_stack_full under
## parallel callr workers). Each source is streamed block-by-block, so memory
## stays bounded by terraOptions(memmax).
##   skip : band names to exclude (analytic/one-hot/label bands)
## Returns list(min = named-vec, max = named-vec) over all kept bands, in the
## same band order huc_layers() defines (the stack contract).
huc_minmax <- function(paths, skip = character()) {
  lyrs <- huc_layers(paths)
  mins <- list(); maxs <- list()
  for (r in lyrs) {
    keep <- setdiff(names(r), skip)
    if (length(keep) == 0) next
    mm <- minmax(r[[keep]], compute = TRUE) # streams this source block-by-block
    for (b in keep) {
      mins[[b]] <- mm["min", b]
      maxs[[b]] <- mm["max", b]
    }
  }
  list(min = unlist(mins), max = unlist(maxs))
}

## --- Patch stack (for chips and point extraction) ----------------------------
## Crop-then-resample: crop each source to the patch window (+ buffer for
## bilinear edges), then resample that small window to the DEM patch grid.
## Only patch-sized data is ever read or resampled.
##   geom      : a SpatVector defining the patch (or union of patches)
##   buffer_px : pixels of slack added around the window, sized off the coarsest
##               source (terrain) resolution, so bilinear interpolation at the
##               patch edge does not produce NA borders
##   mask      : TRUE masks all bands to the DEM crop (chip parity with the old
##               crop(stack, vect, mask = TRUE)); FALSE keeps the full window
build_huc_stack_patch <- function(paths, geom, buffer_px = 5, mask = TRUE, lyrs = NULL) {
  # Callers cropping many patches from one HUC should build the lazy layers once
  # (huc_layers()) and pass them in: huc_layers() re-opens all sources and forces
  # log(flowacc) over the whole HUC, so rebuilding it per patch wastes IO and,
  # under a memory-capped cgroup, accumulates full-HUC allocations -> OOM.
  if (is.null(lyrs)) lyrs <- huc_layers(paths)

  # DEM crop defines the target grid for this patch.
  dem_crop <- crop(lyrs$dem, geom, touches = TRUE, mask = mask)

  # Buffered window in map units, sized off the coarsest source resolution.
  e <- ext(geom)
  d <- buffer_px * res(lyrs$terr)[1]
  bwin <- ext(xmin(e) - d, xmax(e) + d, ymin(e) - d, ymax(e) + d)

  # Indices are derived on the native-grid crop, before any resample, so the
  # result equals "compute on the full raster, then crop + resample".
  derive <- lyrs_ortho_indices(lyrs)
  align_patch <- function(key) {
    rc <- crop(lyrs[[key]], bwin, snap = "out")
    if (derive && key == "ortho") rc <- ortho_lo_indices(rc)
    align_to(rc, dem_crop)
  }

  # Flat list of SpatRasters (DEM first) -> rast() concatenates the layers.
  patch_lyrs <- c(list(dem_crop), lapply(setdiff(names(lyrs), "dem"), align_patch))
  out <- rast(patch_lyrs)
  if (mask) out <- terra::mask(out, dem_crop)
  out
}

## --- Optional contract guard -------------------------------------------------
## Fail loudly if a stack's bands deviate from the expected names/order. Pass
## the names captured from the first successful build of a run.
assert_band_names <- function(stack, expected) {
  got <- names(stack)
  if (!identical(got, expected)) {
    stop("Band contract violated.\n  expected: ", paste(expected, collapse = ", "),
         "\n  got:      ", paste(got, collapse = ", "))
  }
  invisible(TRUE)
}
