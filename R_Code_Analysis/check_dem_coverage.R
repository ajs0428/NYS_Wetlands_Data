#!/usr/bin/env Rscript

###################
# DEM / hydro coverage scan: for every per-HUC DEM, compare the area that has
# data against the HUC12 polygon area, and check that the hydro-conditioned DEM
# (wbt), TWI and HAND cover the same area as the DEM they came from.
#
# Catches two failure modes found 2026-11:
#   1. Missing DEM source tiles at extract time -> a hole in the DEM that every
#      terrain/hydro layer inherits (c82 huc 042701010302: 8.4 km2; c103 huc
#      041402020301: 2.0 km2).
#   2. Stale hydro: DEM rebuilt after hydro ran, skip-if-exists kept the old
#      wbt/TWI/HAND (c136, c56, ... 79 HUCs).
#
# Area = non-NA cell count x cell area. DEMs are 1 m cells in EPSG:6347 and are
# already masked to the HUC polygon by DEM_Extract, so no cellSize()/crop() is
# needed. (cellSize() also defaults to mask = FALSE, i.e. it counts NA cells
# too -- that version reports ~1.0 even for a DEM with a hole.)
#
# Cell alignment to the polygon edge adds only ~0.05% noise, so the flag
# threshold is tight: dem_ratio < 0.99 OR > 0.1 km2 missing. Legitimately low
# HUCs exist (open water or coast with no lidar) -- inspect before rebuilding.
#
# Args: <out_csv> [n_workers] [clusters: "all" (default) or comma list]
# Output CSV is sorted worst-first; `flag` is TRUE for rows needing a look.
###################

args <- c(
    "Data/ErrorTracking/DEM_Coverage/dem_coverage_test.csv",
    4
)

args <- commandArgs(trailingOnly = TRUE)

out_csv <- args[1]
n_workers <- if (length(args) >= 2) {
    as.integer(args[2])
} else {
    as.integer(Sys.getenv("SLURM_CPUS_PER_TASK", "4"))
}

suppressPackageStartupMessages({
    library(terra)
    library(parallel)
})

T <- "Data/TerrainProcessed/"
GPKG <- "Data/NY_HUCS/NY_Cluster_Zones_250_CROP_NAomit_6347.gpkg"
RATIO_FLAG <- 0.99 # dem_ratio below this is flagged
MISSING_FLAG_KM2 <- 0.1 # or more than this much of the polygon has no DEM
HYDRO_TOL_KM2 <- 0.01 # wbt/HAND vs DEM valid-area difference tolerance
TWI_TOL_KM2 <- 0.5 # TWI is NA on flats (slope 0 -> Inf), so allow more slack

# Per-worker terra cap from the task budget (step script exports TASK_MEM_MB).
.task_mem_gb <- as.numeric(Sys.getenv("TASK_MEM_MB", "0")) / 1024
memmax_gb <- if (.task_mem_gb > 0) {
    max(1, floor(.task_mem_gb * 0.8 / n_workers))
} else {
    2
}

dem_files <- list.files(
    paste0(T, "HUC_DEMs"),
    "^cluster_\\d+_huc_\\d+\\.tif$",
    full.names = TRUE
)
cluster_spec <- if (length(args) >= 3) args[3] else "all"
if (!identical(tolower(cluster_spec), "all")) {
    wanted <- trimws(strsplit(cluster_spec, ",")[[1]])
    dem_files <- dem_files[sub("^cluster_(\\d+)_.*", "\\1", basename(dem_files)) %in% wanted]
}
message(length(dem_files), " DEMs, ", n_workers, " workers, memmax ", memmax_gb, " GB each")

polys <- vect(GPKG)
poly_km2 <- tapply(expanse(polys, unit = "m") / 1e6, polys$huc12, sum)

valid_km2 <- function(fn, band = 1) {
    if (!file.exists(fn)) {
        return(NA_real_)
    }
    r <- rast(fn, lyrs = band)
    global(!is.na(r), "sum")[, 1] * prod(res(r)) / 1e6
}

scan_one <- function(dem_fn) {
    terraOptions(
        tempdir = "/ibstorage/anthony/NYS_Wetlands_Data/Data/tmp",
        memmax = memmax_gb,
        progress = 0
    )
    base <- sub("\\.tif$", "", basename(dem_fn))
    huc <- sub(".*_huc_", "", base)
    wbt_fn <- paste0(T, "HUC_DEM_Hydro/", base, "_wbt.tif")
    twi_fn <- paste0(T, "HUC_Hydro/", base, "_wbt_TWI_Facc.tif")
    hand_fn <- paste0(T, "HUC_HAND/", base, "_HAND.tif")
    tryCatch(
        {
            dem <- rast(dem_fn)
            grid_ok <- vapply(
                c(wbt_fn, twi_fn, hand_fn),
                function(f) !file.exists(f) || compareGeom(rast(f), dem, stopOnError = FALSE),
                logical(1)
            )
            mt <- file.mtime(c(dem_fn, wbt_fn, twi_fn, hand_fn))
            data.frame(
                cluster = as.integer(sub("^cluster_(\\d+)_.*", "\\1", base)),
                huc12 = huc,
                poly_km2 = unname(poly_km2[huc]),
                dem_km2 = valid_km2(dem_fn),
                wbt_km2 = valid_km2(wbt_fn),
                twi_km2 = valid_km2(twi_fn, band = 2), # band 1 flowacc is never NA
                hand_km2 = valid_km2(hand_fn),
                grids_match = all(grid_ok),
                # stale = derived file older than its input (see is_stale() in
                # hydro_metrics_singleVect_CMD.R / hydro_HAND.R)
                hydro_stale = isTRUE(mt[2] < mt[1]) || isTRUE(mt[3] < mt[2]) ||
                    isTRUE(mt[4] < mt[2]) || isTRUE(mt[4] < mt[3]),
                dem_date = format(mt[1], "%Y-%m-%d"),
                error = NA_character_
            )
        },
        error = function(e) {
            data.frame(
                cluster = NA_integer_, huc12 = huc, poly_km2 = NA_real_,
                dem_km2 = NA_real_, wbt_km2 = NA_real_, twi_km2 = NA_real_,
                hand_km2 = NA_real_, grids_match = NA, hydro_stale = NA,
                dem_date = NA_character_, error = conditionMessage(e)
            )
        }
    )
}

t0 <- Sys.time()
# Largest first so the long reads don't all land at the end.
dem_files <- dem_files[order(-file.size(dem_files))]
res_list <- mclapply(dem_files, scan_one, mc.cores = n_workers, mc.preschedule = FALSE)
bad <- !vapply(res_list, is.data.frame, logical(1))
if (any(bad)) {
    warning(sum(bad), " worker(s) crashed: ", paste(basename(dem_files[bad]), collapse = ", "))
}
out <- do.call(rbind, res_list[!bad])

out$dem_ratio <- out$dem_km2 / out$poly_km2
out$dem_missing_km2 <- out$poly_km2 - out$dem_km2
out$wbt_diff_km2 <- out$dem_km2 - out$wbt_km2
out$twi_diff_km2 <- out$dem_km2 - out$twi_km2
out$hand_diff_km2 <- out$dem_km2 - out$hand_km2

flag_dem <- out$dem_ratio < RATIO_FLAG | out$dem_missing_km2 > MISSING_FLAG_KM2
flag_hydro <- abs(out$wbt_diff_km2) > HYDRO_TOL_KM2 |
    abs(out$hand_diff_km2) > HYDRO_TOL_KM2 |
    out$twi_diff_km2 > TWI_TOL_KM2 |
    is.na(out$wbt_km2) | is.na(out$twi_km2) | is.na(out$hand_km2) |
    !out$grids_match | out$hydro_stale
out$flag_dem <- flag_dem %in% TRUE
out$flag_hydro <- flag_hydro %in% TRUE
out$flag <- out$flag_dem | out$flag_hydro | !is.na(out$error)

num <- vapply(out, is.numeric, logical(1)) & names(out) != "cluster"
out[num] <- lapply(out[num], round, 4)
out <- out[order(!out$flag, out$dem_ratio), c(
    "flag", "flag_dem", "flag_hydro", "cluster", "huc12", "poly_km2",
    "dem_km2", "dem_ratio", "dem_missing_km2", "wbt_km2", "twi_km2", "hand_km2",
    "wbt_diff_km2", "twi_diff_km2", "hand_diff_km2", "grids_match",
    "hydro_stale", "dem_date", "error"
)]

dir.create(dirname(out_csv), recursive = TRUE, showWarnings = FALSE)
write.csv(out, out_csv, row.names = FALSE)

message(
    "\nScanned ", nrow(out), " HUCs in ",
    round(as.numeric(difftime(Sys.time(), t0, units = "mins")), 1), " min",
    "\n  DEM coverage flagged:   ", sum(out$flag_dem),
    "\n  hydro mismatch flagged: ", sum(out$flag_hydro),
    "\n  errors:                 ", sum(!is.na(out$error)),
    "\n-> ", out_csv
)
