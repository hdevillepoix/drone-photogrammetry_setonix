#!/bin/bash
# Pre-flight checks, run by main.nf's PREFLIGHT process before anything else
# (Nextflow puts bin/ on PATH). Reports every problem found, not just the
# first, and exits 1 if any of them would break the run.
#
# Usage: preflight.sh <config.sh> <singularity_module> <account> \
#                     <skip_download> <download_local> <fast_orthophoto_only>
# The singularity module must already be loaded.

# No `set -e`: a failed check must not stop the remaining ones.
set -uo pipefail

CONFIG_FILE=$1
EXPECTED_SINGULARITY_MODULE=$2
ACCOUNT=$3
SKIP_DOWNLOAD=$4
DOWNLOAD_LOCAL=$5
FAST_ORTHOPHOTO_ONLY=$6

OPENSFM=/code/SuperBuild/install/bin/opensfm/bin/opensfm   # called directly by RECONSTRUCT

errors=0
ok()   { echo "[ OK ] $*"; }
warn() { echo "[WARN] $*"; }
fail() { echo "[FAIL] $*"; echo "[FAIL] $*" >&2; errors=$((errors + 1)); }

echo "=== Pre-flight checks ==="

# --- config.sh (nothing below makes sense without it, so stop here if bad) ---
for var in MYSOFTWARE MYSCRATCH; do
  [ -n "${!var:-}" ] || fail "\$$var is not set - are you on Setonix?"
done
[ "$errors" -eq 0 ] || exit 1

source "$CONFIG_FILE" || { fail "could not source config.sh"; exit 1; }

for var in PROJECT_NAME PROJECT_DIR RCLONE_TRANSFERS RCLONE_CHECKERS ODM_SIF \
           MATCHER_NEIGHBORS PREVIEW_ORTHOPHOTO_RES PREVIEW_ORTHOPHOTO_SAVE \
           PC_QUALITY FINAL_ORTHOPHOTO_RES FINAL_DEM_RES MESH_SIZE; do
  [ -n "${!var:-}" ] || fail "$var is not set in config.sh"
done
declare -p S3_SOURCES >/dev/null 2>&1 || fail "S3_SOURCES is not set in config.sh (use S3_SOURCES=() for none)"
[ "$errors" -eq 0 ] || exit 1
ok "config.sh: all settings present"

if [ "${SINGULARITY_MODULE:-}" != "$EXPECTED_SINGULARITY_MODULE" ]; then
  warn "SINGULARITY_MODULE in config.sh (${SINGULARITY_MODULE:-unset}) differs from nextflow.config ($EXPECTED_SINGULARITY_MODULE) - the latter is used"
fi

# --- Singularity module and ODM image ---
if version=$(singularity --version 2>&1); then
  ok "$EXPECTED_SINGULARITY_MODULE: $version"
  if [ ! -r "$ODM_SIF" ]; then
    fail "ODM image not found or not readable: $ODM_SIF - pull it first, see README.md section 1"
  elif ! out=$(singularity exec --writable-tmpfs "$ODM_SIF" true 2>&1); then
    fail "ODM image does not run: $ODM_SIF - $out"
  elif ! singularity exec --writable-tmpfs "$ODM_SIF" test -x "$OPENSFM" 2>/dev/null; then
    fail "ODM image runs, but $OPENSFM (needed by RECONSTRUCT) is missing from it"
  else
    ok "ODM image runs: $ODM_SIF"
  fi
else
  fail "singularity does not run after loading $EXPECTED_SINGULARITY_MODULE: $version"
fi

# --- Project directory ---
if mkdir -p "$PROJECT_DIR" && [ -w "$PROJECT_DIR" ]; then
  ok "project directory writable: $PROJECT_DIR"
else
  fail "cannot create or write to PROJECT_DIR: $PROJECT_DIR"
fi

# --- Images: already there, or downloadable ---
have_images=false
[ -n "$(find "$PROJECT_DIR/images/" -maxdepth 1 -type f -print -quit 2>/dev/null)" ] && have_images=true

if [ "$SKIP_DOWNLOAD" = true ] || [ "${#S3_SOURCES[@]}" -eq 0 ]; then
  if [ "$have_images" = true ]; then
    ok "no download requested, images already in $PROJECT_DIR/images/"
  else
    fail "no download requested, but $PROJECT_DIR/images/ has no files in it"
  fi
elif ! command -v rclone >/dev/null; then
  fail "rclone not found on PATH (needed by DOWNLOAD)"
else
  for src in "${S3_SOURCES[@]}"; do
    if ! listing=$(timeout 300 rclone lsf "$src" --max-depth 1 --retries 1 --contimeout 15s 2>&1); then
      problem="cannot list S3 source $src: $(tail -n 1 <<<"$listing")"
    elif [ -z "$listing" ]; then
      problem="S3 source is empty or does not exist: $src"
    else
      ok "S3 source reachable: $src"
      continue
    fi
    # With images already on disk this may be a -resume past DOWNLOAD, which
    # doesn't need the source any more - don't block that.
    if [ "$have_images" = true ]; then warn "$problem"; else fail "$problem"; fi
  done
fi

# --- Slurm: can this account submit to each partition we'll use? ---
# Partition names must match the `queue` values in nextflow.config.
# --test-only validates the request without submitting a job.
partitions=(work long)
[ "$SKIP_DOWNLOAD" = true ] || [ "$DOWNLOAD_LOCAL" = true ] || partitions+=(copy)
[ "$FAST_ORTHOPHOTO_ONLY" = true ] || partitions+=(highmem)
for partition in "${partitions[@]}"; do
  if out=$(sbatch --test-only --account="$ACCOUNT" --partition="$partition" \
             --ntasks=1 --time=00:01:00 --wrap=true 2>&1); then
    ok "Slurm: $ACCOUNT can submit to '$partition'"
  else
    fail "Slurm: $ACCOUNT cannot submit to '$partition': $out"
  fi
done

if [ "$errors" -gt 0 ]; then
  echo "=== Pre-flight FAILED: $errors problem(s), nothing was submitted ==="
  exit 1
fi
echo "=== Pre-flight passed ==="
