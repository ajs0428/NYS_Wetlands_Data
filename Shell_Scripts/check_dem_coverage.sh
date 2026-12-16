#!/bin/bash -l
#SBATCH --partition=R256C128
#SBATCH --nodes=1   # NOT --nodelist=09,10: that allocates both nodes
#SBATCH --cpus-per-task=24
#SBATCH --mem=96G
#SBATCH --job-name=dem_cov
#SBATCH --output=Shell_Scripts/SLURM/slurm-dem_cov-%j.out

# =============================================================================
# DEM / hydro coverage scan over every HUC (R_Code_Analysis/check_dem_coverage.R).
# Flags DEMs with holes (missing source tiles) and wbt/TWI/HAND that don't
# match their DEM (stale hydro). Read-only: writes one CSV, changes no rasters.
#
#   sbatch Shell_Scripts/check_dem_coverage.sh             # -> dated CSV
#   sbatch Shell_Scripts/check_dem_coverage.sh out.csv
#   sbatch Shell_Scripts/check_dem_coverage.sh out.csv 12,82,103   # clusters only
# =============================================================================

cd /ibstorage/anthony/NYS_Wetlands_Data/
export TMPDIR=/ibstorage/anthony/NYS_Wetlands_Data/Data/tmp/
module load R/4.4.3

OUT=${1:-Data/ErrorTracking/DEM_Coverage/dem_coverage_$(date +%Y%m%d).csv}

export TASK_MEM_MB=$(( ${SLURM_MEM_PER_NODE:-98304} ))
unset SLURM_MEM_PER_CPU SLURM_MEM_PER_NODE SLURM_MEM_PER_GPU

Rscript R_Code_Analysis/check_dem_coverage.R "$OUT" "${SLURM_CPUS_PER_TASK:-24}" "${2:-all}"
