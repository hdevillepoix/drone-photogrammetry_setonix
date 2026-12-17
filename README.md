# Open Drone Map on Setonix

Note: this pipeline uses the [ODM command-line](https://github.com/opendronemap/ODM).

Everything here runs through **Nextflow** (`main.nf` + `nextflow.config`) —
one pipeline, download through final data products, on Setonix's Slurm scheduler.


## 1. Get the ODM container

This is a one-time manual step from a **login node** — the pipeline doesn't
pull the image itself (compute nodes generally can't reach the internet the
way login nodes can):

```bash
module load singularity/4.3.5-nompi
mkdir -p $MYSOFTWARE $MYSCRATCH/odm_projects
cd $MYSOFTWARE
singularity pull docker://opendronemap/odm:latest
```

## 2. Configure the survey parameters

All per-survey settings live in one file, **`config.sh`**, which every
Nextflow process `source`s — it's the only file you need to edit between
surveys, and it's commented inline, so it isn't reproduced here. Set
`PROJECT_NAME` to your survey's folder name; `PROJECT_DIR`
(`$MYSCRATCH/odm_projects/<name>/`) is resolved from it and used
throughout. ODM expects the images directly in `PROJECT_DIR/images/` —
that's what §3's download step populates. Optional inputs go alongside
`images/` in the same project folder if you have them:
- `gcp_list.txt` — ground control points, if you want the reconstruction
  tied to survey control rather than GPS-only.
- `geo.txt` — external geolocation file, if EXIF GPS isn't good enough.

`config.sh` doesn't cover everything, though: `nextflow.config` separately
duplicates the account and `SINGULARITY_MODULE` values as
`params.account`/`params.singularity_module` (see its comments for why) —
keep them in sync if either changes.


## 3. Where the images come from

This is designed to pull images directly from one of more s3 buckets (Acacia object storage typically).
See [Acacia docs](https://pawsey.atlassian.net/wiki/spaces/US/pages/51925954) if it isn't already configured.

List every source folder for this survey in `config.sh`'s `S3_SOURCES`
array — a bash array, one `"remote:bucket/path"` string per element, **not
comma-separated**.


## 4. Running the pipeline

```bash
git clone git@github.com:hdevillepoix/drone-photogrammetry_setonix.git
cd drone-photogrammetry_setonix
module load nextflow/25.10.4
nextflow run main.nf                               # download + fast orthophoto + dense point cloud + final products
```

Every run (including `-resume`) starts with a pre-flight check on the node
you launched from, and stops before submitting any job if something is wrong. It checks that:
- `config.sh` has every setting it needs
- the Singularity module loads, and the ODM image exists and runs
- `PROJECT_DIR` is writable
- `rclone` is available and each `S3_SOURCES` entry can be listed (or, if
  nothing is to be downloaded, that `images/` isn't empty)
- your account can submit to each Slurm partition the run will use

All problems are listed at once. The checks are in `bin/preflight.sh`.

Extra options:

`-resume`: Useful if a stage fails and you don't want to restart from scratch (e.g. a walltime kill, more RAM required etc.).

`--fast_orthophoto_only` (default `false`) skips the dense-point-cloud/final products stages entirely,
so you can check the fast orthophoto before committing to the expensive part of the pipeline.
To continue on to the full data products afterwards, rerun without the flag — `-resume` (below)
picks up from the already-completed stages rather than redoing them.

`--download_local` (default `false`) runs
the download stage directly on whatever node you invoked `nextflow run`
from, instead of as a Slurm job on the `copy` partition.

`--skip_download` (default `false`) skips the download stage entirely and
assumes `PROJECT_DIR/images/` is already populated.





## 5. Where outputs land

Everything is written back into `PROJECT_DIR`, alongside `images/`:

- `opensfm/` — sparse reconstruction (from the fast-orthophoto stage,
  reused by the dense point cloud stage)
- `odm_orthophoto/` — orthophoto. **Gets overwritten in place**: the fast
  orthophoto stage writes the coarse preview here first, then the final
  products stage reruns the orthophoto stage later and replaces the same
  file with the final version - see below.
- `odm_texturing/` — dense point cloud + textured mesh
- `odm_dem/` — DSM/DTM (final products)
- `odm_report/` — PDF summary report (final products)
- `preview_orthophoto_<res>cm.tif` (`PREVIEW_ORTHOPHOTO_SAVE` in
  `config.sh`, directly under `PROJECT_DIR` - not inside `odm_orthophoto/`)
  — a copy of the fast orthophoto's coarse preview GeoTIFF, made right
  after it's generated and before the final-products stage can overwrite
  `odm_orthophoto/`'s copy. This is the one to look at if you want to
  compare the quick-look against the final product later, or if you just
  want the preview to survive at all.

  
  
## 6. Troubleshooting

### Tweaking resources requests
This pipeline has been load tested with a dataset of ~5,000 46MPixel images.

We have tried to optimise each step to require the minimum resources (queue type, CPU, RAM, walltime),
to avoid long wait times in the queue.
This may need tweaking.

See queues available: `sinfo -o "%P %l %m"`: (`work`, `long`, `highmem`, `copy`);
and their [max walltime, CPU, RAM](https://pawsey.atlassian.net/wiki/spaces/US/pages/51925964/Job+Scheduling#Slurm-partitions).

Parameters direcctly in `nextflow.config`.



### Logs

- `.nextflow.log` — orchestration (scheduling, errors, cache hits on
  `-resume`), in whatever directory you ran `nextflow run` from.
- `work/<hash>/<hash>/.command.log` — one per stage, combined
  stdout+stderr. The one to check when a stage fails.
- `work/<hash>/<hash>/.command.sh` — the exact script that ran for that
  stage, useful for seeing what `config.sh` values it actually resolved to.
- `nextflow log` lists past runs and their work-dir hashes.
