### Combine lidar tiles into HUC rasters

args <- c("Data/NY_HUCS/NY_Cluster_Zones_250_CROP_NAomit_6347.gpkg",
          225,
          "Data/Lidar/HUC_Lidar_Metrics/")

args <- commandArgs(trailingOnly = TRUE)

message("these are the arguments: \n", 
         "- Path to cluster of HUCs files: ", args[1], "\n",
         "- Cluster to select: ", args[2], "\n",
         "- Output path for Lidar HUC metrics files:", args[3], "\n"
)

gpkg_path   <- args[1]
cluster_num <- args[2]
out_dir     <- args[3]
########################################################################################
library(curl)
library(stringr)
library(sf)
library(dplyr)
library(lidR)
library(terra)

source("R_Code_Analysis/lidar_collections.R")   # LIDAR_EXCLUDED_COLLECTIONS

# terra cap derived from the SLURM per-task cgroup so it tracks the SBATCH
# directives, not node RAM (memfrac is dropped because it reads node RAM, not
# the cgroup). step_lidar.sh unsets SLURM_MEM_PER_CPU before srun, so it
# re-exports the budget as TASK_MEM_MB. This step is single-process (sequential
# lapply, no callr workers), so the whole task budget goes to terra, less ~15%
# headroom. Falls back to 32 GB off-SLURM (local runs).
.task_mem_gb <- as.numeric(Sys.getenv("TASK_MEM_MB", "0")) / 1024
memmax_gb    <- if (.task_mem_gb > 0) max(4L, as.integer(floor(.task_mem_gb * 0.85))) else 32L
terraOptions(tempdir = "/ibstorage/anthony/NYS_Wetlands_Data/Data/tmp",
             memmax = memmax_gb)

########################################################################################
message("=== Lidar Metrics Pipeline ===")
message("  GPKG:        ", gpkg_path)
message("  Cluster:     ", cluster_num)
message("  Output:      ", out_dir)
########################################################################################
# Filter to all HUC12s in this cluster
cluster_hucs <- st_read(gpkg_path, quiet = TRUE) |>
    filter(cluster == cluster_num)
message(" HUC12s in cluster: ", nrow(cluster_hucs))
# unique(): a huc12 can occupy several gpkg rows (split MULTIPOLYGONs) — iterate
# each HUC once (the per-HUC crop/mask still uses all of its rows).
huc_numbers <- unique(cluster_hucs$huc12)

current_lidar_metrics <- list.files("Data/Lidar/Metrics", full.names = TRUE)
current_lidar_metrics_fn <- sub("_metrics.tif", "", basename(current_lidar_metrics) )
message("Length of current lidar metrics: ",length(current_lidar_metrics))
# For each HUC 
    # Find the overlapping indexes
    # extract the ftp filename 
    # match to the lidar metrics filename (should be the same)
    # Create a vrt/sprc of all the matched filenames in the Metrics folder
            # Some of the HUCs might overlap with multiple indexes and we should 

### Previous code to create all indexes
# lidar_index_list <- list.files("Data/Lidar/Indexes", full.names = TRUE)
# lidar_index_all_sf <- lapply(lidar_index_list, \(x){st_read(x, quiet = TRUE) |>
#         st_transform("EPSG:6347") |>
#         dplyr::select(FILENAME, starts_with("COLLECT"), DIRECT_DL) |> 
#         st_make_valid()
#         }) |>
#     bind_rows()
# write_sf(lidar_index_all_sf, "Data/Lidar/NYS_Lidar_All_Indexes.gpkg", append = F)

lidar_index_all_sf_collect <- st_read("Data/Lidar/NYS_Lidar_All_Indexes.gpkg", quiet = T) |> 
    dplyr::mutate(COLLECTION = case_when(is.na(COLLECTION) ~ COLLECTION_NAME,
                                         .default = COLLECTION)) |> 
    dplyr::select(-COLLECTION_NAME) |> 
    st_buffer(0) |> 
    dplyr::filter(as.numeric(st_area(geom)) > 500000)
lidar_index_all_sf_noe <- lidar_index_all_sf_collect[!st_is_empty(lidar_index_all_sf_collect), ]
# Drop collections with no usable point clouds (lidar_collections.R), so any
# stray metrics tiles from them never enter the mean mosaic.
lidar_index_all_sf_noe <- drop_excluded_lidar(lidar_index_all_sf_noe)
########################################################################################

lidar_huc <- function(huc_num){
    huc <- cluster_hucs[cluster_hucs$huc12 == huc_num, ]
    lidar_huc_fn <- file.path(out_dir, paste0("Lidar_cluster_", cluster_num, "_huc_", huc_num, ".tif"))
    
    if(!file.exists(lidar_huc_fn)){
        message("New file created for: ", lidar_huc_fn)
        index_intersect <- st_intersects(lidar_index_all_sf_noe, huc, sparse = F)
        index_in_huc <- lidar_index_all_sf_noe[rowSums(index_intersect) > 0, ]
        lidar_fn <- tools::file_path_sans_ext(index_in_huc$FILENAME)
        message("length of total lidar filenames in index: ", length(lidar_fn))
        lidar_metrics_in_huc <- current_lidar_metrics[current_lidar_metrics_fn %in% lidar_fn]
        message("length of lidar filenames in huc ",huc_num, ": ", length(lidar_metrics_in_huc))
        if (length(lidar_metrics_in_huc) == 0) {
            warning("No matching metrics tiles for HUC ", huc_num, " — skipping")
            return(NULL)
        }
        # Crop each tile to HUC extent first to reduce memory
        huc_vect <- vect(huc)
        huc_ext <- ext(huc_vect)
        huc_bbox <- as.polygons(huc_ext, crs = "EPSG:6347")
        cropped <- lapply(lidar_metrics_in_huc, \(f) {
            r <- rast(f)
            if (!is.related(vect(ext(r), crs = crs(r)), huc_bbox, "intersects")) return(NULL)
            cr <- crop(r, huc_ext)
            if (ncell(cr) == 0) return(NULL)
            cr
        }) |> purrr::compact()

        if (length(cropped) == 0) {
            warning("No overlapping rasters for HUC ", huc_num, " — skipping")
            return(NULL)
        }

        # Snap all tiles to a HUC-anchored 1m grid so mosaic() accepts them.
        # compute_lidar_metrics reprojects tiles independently, so their origins
        # drift by fractions of a cell and sprc()/mosaic() rejects the mix.
        snap_ext <- ext(floor(xmin(huc_ext)), ceiling(xmax(huc_ext)),
                        floor(ymin(huc_ext)), ceiling(ymax(huc_ext)))
        template <- rast(snap_ext, resolution = 1, crs = "EPSG:6347")
        aligned <- lapply(cropped, \(r) {
            tmpl_r <- crop(template, ext(r), snap = "out")
            resample(r, tmpl_r, method = "bilinear")
        })
        gc()
        
        if (length(aligned) == 1) {
            lidar_metrics_huc <- crop(aligned[[1]], huc_vect, mask = TRUE)
        } else {
            lidar_metrics_huc <- sprc(aligned) |>
                terra::mosaic(fun = "mean") |>
                crop(huc_vect, mask = TRUE)
        }
        lidar_metrics_huc[[1]] <- lidar_metrics_huc[[1]] |> classify(cbind(NA, 1)) |> terra::mask(huc_vect)
        lidar_metrics_huc[[c(2,3)]] <- lidar_metrics_huc[[c(2,3)]] |> classify(cbind(NA, 0)) |> terra::mask(huc_vect)
        writeRaster(lidar_metrics_huc, lidar_huc_fn)
        rm(cropped, aligned, lidar_metrics_huc, huc_vect)
        gc()
    } else {
        message("Already file: ", lidar_huc_fn)
    }
    
}

lapply(huc_numbers, lidar_huc)

# lidar_huc(huc_numbers[[3]])

gc()

### testing
# int <- st_intersects(lidar_index_all_sf_noe, cluster_hucs[1,], sparse = F) |> rowSums()
# l_int <- lidar_index_all_sf_noe[int > 0, ]
# unique(l_int$COLLECTION)
# l_int_col <- (l_int[l_int$COLLECTION == "NYSGPO - New York Central Finer Lakes 2020", ])
# l_int_col2 <- (l_int[l_int$COLLECTION == "FEMA 2019", ])
# l_int_fn <- tools::file_path_sans_ext(l_int_col$FILENAME)
# l_cm <- current_lidar_metrics[current_lidar_metrics_fn %in% l_int_fn]
# plet(c(vect(l_int_col), vect(l_int_col2)))
# plet(c(vect(l_int_col), vect(cluster_hucs[1,])))
# plot(rast(l_cm[1]))
# plot(vrt(l_cm))

# ## Troubleshooting
# find_rasters_above_1_detail <- function(dir) {
# 
#     target_layers <- c("pct_2m_to_p95")
#     
#     files <- list.files(dir, full.names = TRUE)
#     
#     results <- files |>
#         purrr::map(\(f) {
#             r <- rast(f)
#             names(r) == names(t)
#             # r_sub <- r[[names(r) %in% target_layers]]
#             # maxvals <- global(r_sub, "max", na.rm = TRUE)
#             # flagged <- rownames(maxvals[maxvals$max > 1, , drop = FALSE])
#             # flagged
#          }) #|>
#         # purrr::set_names(basename(files)) |>
#         # purrr::keep(\(x) length(x) > 0)
#     
#     (results)
# }
# 
# find_rasters_above_1_detail("Data/Lidar/Metrics")

### Troubleshooting #2
# huc_num <- huc_numbers[[3]]
# huc <- cluster_hucs[cluster_hucs$huc12 ==  huc_num, ]
# lidar_huc_fn <- file.path(out_dir, paste0("Lidar_cluster_", cluster_num, "_huc_", huc_num, ".tif"))
# message(lidar_huc_fn)
# index_intersect <- st_intersects(lidar_index_all_sf_noe, huc, sparse = F)
# index_in_huc <- lidar_index_all_sf_noe[rowSums(index_intersect) > 0, ]
# index_in_huc$COLLECTION |> unique()
# lidar_fn <- tools::file_path_sans_ext(index_in_huc$FILENAME)
# message("length of total lidar filenames in index: ", length(lidar_fn))
# lidar_metrics_in_huc <- current_lidar_metrics[current_lidar_metrics_fn %in% lidar_fn]
# message("length of lidar filenames in huc ",huc_num, ": ", length(lidar_metrics_in_huc))


# fns <- lidar_metrics_in_huc
# res_tbl <- t(sapply(fns, \(f) res(rast(f))))       
# org_tbl <- t(sapply(fns, \(f) { r <- rast(f); c(xmin(r) %% 1, ymin(r) %% 1) }))                                                                                 
# apply(res_tbl, 2, \(x) length(unique(x)))   # should both be 1                                                                                                  
# unique(round(res_tbl, 8))                                                                                                                                       
# unique(round(org_tbl, 4))                    # origins aligned modulo 1m?      
