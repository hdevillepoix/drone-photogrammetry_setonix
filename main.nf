#!/usr/bin/env nextflow

/*
 * Orchestrates PREFLIGHT -> DOWNLOAD -> FEATURES -> RECONSTRUCT -> FINISH_PREVIEW ->
 * DENSE_POINTCLOUD -> FULL_PRODUCTS as one pipeline, on Setonix's Slurm
 * scheduler. Each stage's resource shape (cpus/memory/time/queue) is set
 * in nextflow.config, not here - see that file's comments and NOTES.md for
 * how each value was chosen (measured usage during development, where
 * available).
 *
 * Deliberately does NOT use Nextflow's own container/staging model: ODM
 * treats PROJECT_DIR as one big mutable project directory across every
 * stage, not a clean per-task input/output DAG, so fighting that with
 * Nextflow's usual "stage inputs into an isolated task dir" behaviour would
 * mean copying a ~100GB+ image set into per-task work dirs for no benefit.
 * Instead, every process reads PROJECT_DIR straight from config.sh (bound
 * into the container the same way throughout) and Nextflow is used purely
 * as the Slurm job orchestrator + DAG/dependency/resume manager. config.sh
 * itself is threaded through the channel between processes (not just
 * referenced by path) so that editing it invalidates Nextflow's cache
 * correctly on `-resume` - the file's *contents* don't change stage to
 * stage, only its role as "proof this stage is allowed to run and should
 * rerun if config changed" does.
 *
 * Run from this directory:
 *   module load nextflow/25.10.4
 *   nextflow run main.nf
 *   nextflow run main.nf -resume   # after a failure/edit, skips completed stages
 */

process PREFLIGHT {
    // Fails fast, locally, before any Slurm job is submitted, on mistakes
    // that would otherwise only surface after a real queue wait: broken
    // module, missing/broken ODM image, unreachable S3 source, bad
    // account/partition... The checks themselves are in bin/preflight.sh.
    //
    // `module` is deliberately the same directive the real stages use, so
    // a module that no longer exists fails here first.
    executor 'local'
    module params.singularity_module
    cache false     // run the checks on every run, including -resume
    debug true      // show the report in the terminal

    input:
    path config_file

    // Not config_file, unlike the other processes: cache false means a new
    // work dir (so a new path) each run, which would invalidate every
    // downstream stage on -resume.
    output:
    val true, emit: ok

    script:
    """
    preflight.sh ${config_file} '${params.singularity_module}' '${params.account}' \\
      ${params.skip_download} ${params.download_local} ${params.fast_orthophoto_only}
    """
}

process LIST_SOURCES {
    // Cheap bash array printing, not worth a Slurm job.
    executor 'local'

    input:
    path config_file

    output:
    stdout

    script:
    """
    source ${config_file}
    printf '%s\\n' "\${S3_SOURCES[@]}"
    """
}

process DOWNLOAD {
    tag "${source}"

    input:
    tuple val(source), path(config_file)

    output:
    path config_file, emit: done

    script:
    """
    source ${config_file}

    mkdir -p "\${PROJECT_DIR}/images"
    rclone copy "${source}" "\${PROJECT_DIR}/images/" \\
      --transfers \$RCLONE_TRANSFERS --checkers \$RCLONE_CHECKERS \\
      --local-no-set-modtime \\
      --checksum --retries 3 --low-level-retries 10
    """
}

process FEATURES {
    tag "01a"
    module params.singularity_module

    input:
    path config_file

    output:
    path config_file, emit: done

    script:
    """
    source ${config_file}

    singularity run \\
      --bind \${PROJECT_DIR}:/datasets/code \\
      --writable-tmpfs \\
      \$ODM_SIF \\
      --project-path /datasets \\
      --max-concurrency ${task.cpus} \\
      --fast-orthophoto \\
      --matcher-neighbors \$MATCHER_NEIGHBORS \\
      --orthophoto-resolution \$PREVIEW_ORTHOPHOTO_RES \\
      --skip-3dmodel \\
      --no-gpu \\
      --build-overviews \\
      --orthophoto-png &
    ODM_PID=\$!

    TRACKS="\${PROJECT_DIR}/opensfm/tracks.csv"
    RECON="\${PROJECT_DIR}/opensfm/reconstruction.json"

    while kill -0 \$ODM_PID 2>/dev/null; do
      if [ -f "\$TRACKS" ] && [ ! -f "\$RECON" ]; then
        echo "tracks.csv present, reconstruction.json not yet started - stopping here"
        kill \$ODM_PID
        wait \$ODM_PID 2>/dev/null || true
        exit 0
      fi
      sleep 30
    done

    wait \$ODM_PID
    """
}

process RECONSTRUCT {
    tag "01b"
    module params.singularity_module

    input:
    path config_file

    output:
    path config_file, emit: done

    script:
    """
    source ${config_file}

    RECON="\${PROJECT_DIR}/opensfm/reconstruction.json"
    if [ -f "\$RECON" ]; then
      echo "opensfm/reconstruction.json already exists - nothing to do"
      exit 0
    fi

    sed -i "s/^processes: .*/processes: ${task.cpus}/" "\${PROJECT_DIR}/opensfm/config.yaml"

    singularity exec \\
      --bind \${PROJECT_DIR}:/datasets/code \\
      --writable-tmpfs \\
      \$ODM_SIF \\
      /code/SuperBuild/install/bin/opensfm/bin/opensfm reconstruct /datasets/code/opensfm
    """
}

process FINISH_PREVIEW {
    tag "01c"
    module params.singularity_module

    input:
    path config_file

    output:
    path config_file, emit: done

    script:
    """
    source ${config_file}

    singularity run \\
      --bind \${PROJECT_DIR}:/datasets/code \\
      --writable-tmpfs \\
      \$ODM_SIF \\
      --project-path /datasets \\
      --max-concurrency ${task.cpus} \\
      --fast-orthophoto \\
      --matcher-neighbors \$MATCHER_NEIGHBORS \\
      --orthophoto-resolution \$PREVIEW_ORTHOPHOTO_RES \\
      --skip-3dmodel \\
      --no-gpu \\
      --build-overviews \\
      --orthophoto-png

    cp "\${PROJECT_DIR}/odm_orthophoto/odm_orthophoto.tif" "\${PREVIEW_ORTHOPHOTO_SAVE}"
    echo "preview orthophoto saved to \${PREVIEW_ORTHOPHOTO_SAVE}"
    """
}

process DENSE_POINTCLOUD {
    tag "02"
    module params.singularity_module

    input:
    path config_file

    output:
    path config_file, emit: done

    script:
    """
    source ${config_file}

    singularity run \\
      --bind \${PROJECT_DIR}:/datasets/code \\
      --writable-tmpfs \\
      \$ODM_SIF \\
      --project-path /datasets \\
      --max-concurrency ${task.cpus} \\
      --matcher-neighbors \$MATCHER_NEIGHBORS \\
      --pc-quality \$PC_QUALITY \\
      --no-gpu \\
      --rerun-from openmvs \\
      --end-with openmvs
    """
}

process FULL_PRODUCTS {
    tag "03"
    module params.singularity_module

    input:
    path config_file

    script:
    """
    source ${config_file}

    singularity run \\
      --bind \${PROJECT_DIR}:/datasets/code \\
      --writable-tmpfs \\
      \$ODM_SIF \\
      --project-path /datasets \\
      --max-concurrency ${task.cpus} \\
      --no-gpu \\
      --dsm \\
      --dtm \\
      --dem-resolution \$FINAL_DEM_RES \\
      --orthophoto-resolution \$FINAL_ORTHOPHOTO_RES \\
      --mesh-size \$MESH_SIZE \\
      --rerun-from odm_filterpoints \\
      --build-overviews \\
      --orthophoto-png
    """
}

workflow {
    config_ch = Channel.fromPath(params.config_file)

    // Everything below hangs off checked_ch, so nothing starts until the
    // checks pass. It carries the original config.sh path - see PREFLIGHT.
    PREFLIGHT(config_ch)
    checked_ch = PREFLIGHT.out.ok
        .combine(config_ch)
        .map { _ok, config_file -> config_file }

    // --skip_download true bypasses LIST_SOURCES/DOWNLOAD altogether and
    // assumes PROJECT_DIR/images/ is already populated by some other
    // means. Distinct from an empty config.sh S3_SOURCES, which still runs
    // (and immediately clears) LIST_SOURCES/DOWNLOAD/the barrier below.
    if (params.skip_download) {
        downloads_done = checked_ch
    } else {
        sources_ch = LIST_SOURCES(checked_ch)
            .splitText()
            .map { it.trim() }
            .filter { it }

        DOWNLOAD(sources_ch.combine(checked_ch))

        // Barrier: wait for every DOWNLOAD task (however many S3_SOURCES
        // had), then reduce back to a single config_file value for
        // FEATURES. Uses toList() rather than collect() deliberately -
        // collect() emits nothing (not even an empty list) when its
        // source channel is empty, which would hang the whole pipeline
        // forever if S3_SOURCES is empty (e.g. images/ already populated
        // by hand). toList() emits [] in that case, so the ?: fallback
        // below can detect it and fall back to config_ch's original value
        // instead of stalling.
        downloads_done = DOWNLOAD.out.done
            .toList()
            .map { it ? it[0] : file(params.config_file) }
    }

    FEATURES(downloads_done)
    RECONSTRUCT(FEATURES.out.done)
    FINISH_PREVIEW(RECONSTRUCT.out.done)

    // --fast_orthophoto_only true (or params.fast_orthophoto_only = true
    // in nextflow.config) stops here: ODM's fast orthophoto only, no
    // dense point cloud / full data products. Default runs the whole
    // pipeline.
    if (!params.fast_orthophoto_only) {
        DENSE_POINTCLOUD(FINISH_PREVIEW.out.done)
        FULL_PRODUCTS(DENSE_POINTCLOUD.out.done)
    }
}
