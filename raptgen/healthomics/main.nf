#!/usr/bin/env nextflow
/*
 * RaptGen on AWS HealthOmics (also runs locally with Docker).
 *
 * mode = 'train' (default)
 *   input = s3://.../reads.fastq | builtin:A_4R | builtin:sample
 *       TRAIN: raptgen-job train (upstream real.py, then encode.py).
 *   samplesheet + raptgen_round + front_primer + back_primer
 *       TRIM (D1 pipeline image, same cutadapt settings as nextflow/main.nf)
 *       for that round, then TRAIN on the trimmed reads with empty adapters.
 * mode = 'bench'
 *   BENCH: raptgen-bench (fixed epochs on the built-in dataset A), one task
 *   per entry of bench_devices.
 *
 * device = 'cpu' | 'cuda'. A cuda task requests one GPU with the accelerator
 * directive (set in nextflow.config; gpu_type, default nvidia-tesla-a10g =
 * omics.g5 family).
 * Outputs go to params.outdir (HealthOmics: /mnt/workflow/pubdir).
 */

nextflow.enable.dsl = 2

def shellQuote(value) {
    return "'${value.toString().replace("'", "'\"'\"'")}'"
}

def activeProfiles() {
    return (workflow.profile ?: '').tokenize(',')
}

def trainInput() {
    return (params.input ?: 'builtin:A_4R').toString()
}

def validateParams() {
    if (!(params.mode in ['train', 'bench'])) {
        error "--mode must be train or bench"
    }
    if (!(params.device in ['cpu', 'cuda'])) {
        error "--device must be cpu or cuda"
    }
    if (!(params.gpu_type ==~ /[a-z0-9,-]+/)) {
        error "--gpu_type must be a HealthOmics accelerator type such as nvidia-tesla-a10g"
    }
    if (!params.raptgen_container) {
        error "Set --raptgen_container to the RaptGen image (CPU image for device cpu, GPU image for cuda)"
    }
    if (activeProfiles().contains('healthomics')) {
        def ecr = /[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com(\.cn)?\/.+(:[A-Za-z0-9._-]+|@sha256:[a-fA-F0-9]{64})/
        if (!(params.raptgen_container.toString() ==~ ecr)) {
            error "HealthOmics requires a tagged or digest-pinned private ECR image URI for --raptgen_container"
        }
        if (params.samplesheet && !(params.pipeline_container?.toString() ==~ ecr)) {
            error "HealthOmics requires a private ECR image URI for --pipeline_container"
        }
    }
    [params.epochs, params.threshold, params.min_count].each { value ->
        if (!(value.toString() ==~ /[1-9][0-9]{0,3}/)) {
            error "epochs, threshold and min_count must be integers from 1 to 9999"
        }
    }
    if (params.mode == 'train') {
        if (params.samplesheet) {
            if (params.input) {
                error "Give --input or --samplesheet, not both"
            }
            if (!(params.raptgen_round.toString() ==~ /[0-9]+/)) {
                error "--samplesheet needs --raptgen_round (the round whose trimmed reads train RaptGen)"
            }
            if (!(params.front_primer ==~ /[ACGTNacgtn]+/) || !(params.back_primer ==~ /[ACGTNacgtn]+/)) {
                error "--samplesheet needs --front_primer and --back_primer (A, C, G, T, N only)"
            }
        } else if (!(trainInput() ==~ /(s3:\/\/.+\.(fastq|fasta|fa)|builtin:(A_4R|sample)|[^:]+\.(fastq|fasta|fa))/)) {
            error "--input must be an S3 or local .fastq/.fasta/.fa file, builtin:A_4R or builtin:sample"
        }
    } else {
        if (!(params.bench_epochs.toString() ==~ /[1-9][0-9]{0,2}/)) {
            error "--bench_epochs must be 1..999"
        }
        if (!(params.bench_min_counts.toString() ==~ /[1-9][0-9]*( [1-9][0-9]*)*/)) {
            error "--bench_min_counts must be a space-separated list of positive integers"
        }
        def devices = params.bench_devices.toString().tokenize(',')
        if (!devices || devices.any { d -> !(d in ['cpu', 'cuda']) }) {
            error "--bench_devices must be a comma-separated list of cpu and cuda"
        }
    }
}

process TRIM {
    tag "round-${round}"
    label 'trim'
    container params.pipeline_container
    publishDir "${params.outdir}/trimmed", mode: params.publish_mode

    input:
    tuple val(round), path(reads)

    output:
    tuple val(round), path("R${round}.fastq.gz"), emit: trimmed
    path("R${round}.cutadapt.log"), emit: log

    script:
    """
    export PATH=${shellQuote(params.tool_path)}:\$PATH
    cutadapt \\
      --cores ${task.cpus} \\
      --error-rate ${params.cutadapt_error_rate} \\
      --overlap ${params.cutadapt_overlap} \\
      --discard-untrimmed \\
      --minimum-length ${params.min_length} \\
      --maximum-length ${params.max_length} \\
      --adapter '${params.front_primer.toUpperCase()}...${params.back_primer.toUpperCase()}' \\
      --output R${round}.fastq.gz \\
      ${reads} > R${round}.cutadapt.log 2>&1
    """
}

process TRAIN {
    tag "${device}"
    label 'raptgen'
    container params.raptgen_container
    publishDir "${params.outdir}/raptgen", mode: params.publish_mode

    input:
    tuple val(device), val(spec), path(reads), val(trimmed)

    output:
    path("${device}/*")

    script:
    def adapters = trimmed ? "--fwd '' --rev ''" : ''
    def gz = reads && reads.name.endsWith('.gz')
    def source = reads ? (gz ? 'reads.fastq' : reads.name) : spec
    // Upstream real.py reads only plain .fastq/.fasta, so a .gz input is decompressed first.
    def decompress = !gz ? 'true' : "python3 -c 'import gzip, shutil, sys; shutil.copyfileobj(gzip.open(sys.argv[1], \"rb\"), open(sys.argv[2], \"wb\"))' ${shellQuote(reads.name)} reads.fastq"
    """
    set -euo pipefail
    mkdir -p ${device}
    ${decompress}
    if [ ${device} = cuda ]; then
      nvidia-smi > ${device}/nvidia-smi.txt 2>&1 || echo 'nvidia-smi not available' > ${device}/nvidia-smi.txt
    fi
    printf 'resource_type=%s\\nnproc=%s\\n' "\${AWS_HEALTHOMICS_RESOURCE_TYPE:-unset}" "\$(nproc)" > ${device}/task-env.txt
    raptgen-job train \\
      --input ${shellQuote(source)} \\
      --local-out ${device} \\
      --run-id raptgen-${device} \\
      --epochs ${params.epochs} \\
      --threshold ${params.threshold} \\
      --min-count ${params.min_count} \\
      --device ${device} ${adapters}
    """
}

process BENCH {
    tag "${device}"
    label 'raptgen'
    container params.raptgen_container
    publishDir "${params.outdir}/bench", mode: params.publish_mode

    input:
    val(device)

    output:
    path("bench-${device}.jsonl")
    path("bench-${device}-nvidia-smi.txt"), optional: true

    script:
    """
    set -euo pipefail
    if [ ${device} = cuda ]; then
      nvidia-smi > bench-${device}-nvidia-smi.txt 2>&1 || echo 'nvidia-smi not available' > bench-${device}-nvidia-smi.txt
    fi
    BENCH_DEVICES=${device} \\
    BENCH_MINCOUNTS=${shellQuote(params.bench_min_counts)} \\
    BENCH_EPOCHS=${params.bench_epochs} \\
    BENCH_OUT="\$PWD/bench-work" \\
      raptgen-bench | grep '^{' > bench-${device}.jsonl
    rm -rf bench-work
    """
}

workflow {
    validateParams()

    def device = params.device.toString()
    if (params.mode == 'bench') {
        BENCH(channel.fromList(params.bench_devices.toString().tokenize(',').unique()))
    } else if (params.samplesheet) {
        def wanted = params.raptgen_round as Integer
        def rounds = channel.fromPath(params.samplesheet.toString(), checkIfExists: true)
            .splitCsv(header: true, sep: '\t', strip: true)
            .map { row ->
                def name = row.file ?: row.filename
                if (row.round == null || !name) {
                    error "Each samplesheet row requires round and file columns"
                }
                tuple(row.round as Integer, name.toString())
            }
            .filter { round, _ref -> round == wanted }
            .map { round, ref -> tuple(round, file(ref, checkIfExists: true)) }
        TRIM(rounds)
        TRAIN(TRIM.out.trimmed.map { round, fastq -> tuple(device, "trimmed:R${round}".toString(), fastq, true) })
    } else if (trainInput().startsWith('builtin:')) {
        TRAIN(channel.of(tuple(device, trainInput(), [], false)))
    } else {
        TRAIN(channel.of(tuple(device, trainInput(), file(trainInput(), checkIfExists: true), false)))
    }
}
