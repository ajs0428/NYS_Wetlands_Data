###############################################################################
# lidar_collections.R -- shared lidar collection exclusion list.
#
# Sourced by LIDAR_ftp.R (tile download + metrics) and Lidar_HUC_Processing.R
# (HUC merge) so both drop the same collections. Edit the list here only.
#
# Excluded collections (checked 2026-12-16, lidar_ftp job 819803):
#   Cortland County 2005   -- zipped bare-earth x,y,z text, not point clouds;
#                             no vegetation metrics possible.
#   Tompkins County 2008   -- LAS 1.0, no CRS; NY State Plane feet with
#                             corrupt Z (-924 to 5260).
#   FEMA Sullivan 2007     -- LAS 1.0, no CRS (UTM 18N m).
#   NYS GPO Rensselaer Hoosick River 2010 -- LAS 1.2, no CRS (UTM 18N m).
# All four failed with "[project] input crs is not valid", and their full
# footprint in the affected clusters (83, 100, 216) is covered by 2012+
# collections. They are dropped rather than repaired because the HUC merge
# mean-mosaics every overlapping collection, so old vegetation would blend
# into the newer data.
#
# Added 2026-12-17 (after lidar_ftp job 819873), same rationale:
#   NYS DEC Ulster 2005         -- zipped bare-earth (ground-only) shapefiles,
#                                  not point clouds. 100% covered by 2012+.
#   FEMA Susquehanna Basin 2007 -- LAS 1.0, no CRS. 96.1% covered by 2012+.
#   FEMA Delaware 2005 2007     -- LAS 1.0, no CRS. 97.8% covered by 2012+.
#   FEMA Oneida 2008            -- LAS 1.1, no CRS. 100% covered by 2012+.
#   West of Hudson NYCDEP 2009  -- LAS 1.1, no CRS. 100% covered by 2012+.
# LIDAR_ftp.R can now label no-CRS UTM 18N tiles as EPSG:6347, so these were
# repairable; they are excluded to keep old vegetation out of the mean mosaic.
# That repair stays for the newer no-CRS collections (USGS 3 County 2014,
# FEMA Great Lakes 2014, USGS NYC 2014).
###############################################################################

LIDAR_EXCLUDED_COLLECTIONS <- c(
    "Cortland County 2005",
    "Tompkins County 2008",
    "FEMA Sullivan 2007",
    "NYS GPO Rensselaer Hoosick River 2010",
    "NYS DEC Ulster 2005",
    "FEMA Susquehanna Basin 2007",
    "FEMA Delaware 2005 2007",
    "FEMA Oneida 2008",
    "West of Hudson NYCDEP 2009"
)

# Collection name per row. The combined index carries COLLECTION for some
# collections and COLLECTION_NAME for others; per-collection indexes carry one
# or the other.
lidar_collection_of <- function(index_sf) {
    col  <- if ("COLLECTION" %in% names(index_sf)) index_sf$COLLECTION else NA_character_
    name <- if ("COLLECTION_NAME" %in% names(index_sf)) index_sf$COLLECTION_NAME else NA_character_
    ifelse(is.na(col), name, col)
}

# Drop tiles from excluded collections, with a message saying how many.
drop_excluded_lidar <- function(index_sf) {
    coll <- lidar_collection_of(index_sf)
    drop <- !is.na(coll) & coll %in% LIDAR_EXCLUDED_COLLECTIONS
    if (any(drop)) {
        message("Excluding ", sum(drop), " tiles from unusable collections: ",
                paste(sort(unique(coll[drop])), collapse = "; "),
                " (see R_Code_Analysis/lidar_collections.R)")
    }
    index_sf[!drop, ]
}
