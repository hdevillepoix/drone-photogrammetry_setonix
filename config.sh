#!/bin/bash
# Single place to edit per survey. Sourced by every process in main.nf —
# don't run this directly.
#
# Not covered here: nextflow.config's params.account/params.singularity_module
# (Nextflow needs those before it can source this file) — see README.md §2.

PROJECT_NAME=survey_area_2026-08-28
PROJECT_DIR=$MYSCRATCH/odm_projects/${PROJECT_NAME}

# Acacia source folders to download into PROJECT_DIR/images/, one
# "remote:bucket/path" string per array element — NOT comma-separated.
S3_SOURCES=(
  "remote:bucket/survey1"
  "remote:bucket/survey2"
)
RCLONE_TRANSFERS=16
RCLONE_CHECKERS=16

ODM_SIF=$MYSOFTWARE/odm_latest.sif
SINGULARITY_MODULE=singularity/4.1.0-nompi

# Must match between FEATURES/FINISH_PREVIEW and DENSE_POINTCLOUD — the
# latter reuses FEATURES/RECONSTRUCT's opensfm cache.
MATCHER_NEIGHBORS=8

PREVIEW_ORTHOPHOTO_RES=6    # fast orthophoto, cm/pixel
# FINISH_PREVIEW copies the preview GeoTIFF here (outside odm_orthophoto/)
# before FULL_PRODUCTS overwrites odm_orthophoto/odm_orthophoto.tif.
PREVIEW_ORTHOPHOTO_SAVE=${PROJECT_DIR}/preview_orthophoto_${PREVIEW_ORTHOPHOTO_RES}cm.tif

PC_QUALITY=high             # DENSE_POINTCLOUD — lowest|low|medium|high|ultra

FINAL_ORTHOPHOTO_RES=2      # FULL_PRODUCTS, cm/pixel
FINAL_DEM_RES=2             # FULL_PRODUCTS, cm/pixel
MESH_SIZE=300000            # FULL_PRODUCTS, max mesh vertex count
