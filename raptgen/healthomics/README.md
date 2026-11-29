[English](README.md) | [한국어](README.ko.md)

# RaptGen on AWS HealthOmics

A Nextflow private workflow that runs the RaptGen images from [`../containers`](../containers/README.md) on AWS HealthOmics. Step-by-step guide: [RaptGen on AWS HealthOmics](../../docs/raptgen/healthomics.md).

| File | Purpose |
|---|---|
| `main.nf` | processes `TRIM` (D1 pipeline image, cutadapt), `TRAIN` (`raptgen-job train`: upstream `real.py` then `encode.py`), `BENCH` (`raptgen-bench`) |
| `nextflow.config` | parameters and defaults, task sizes, the GPU `accelerator` setting, profiles `healthomics` and `local` |
| `parameter-template.json` | HealthOmics parameter template used at `create-workflow` |
| `run.sh` | `package`, `register`, `params`, `run`, `status` (RESTRICTED networking, dynamic run storage) |

## Modes

| Mode | Parameters | Tasks | Output under `<run id>/pubdir/` |
|---|---|---|---|
| train | `input` = `builtin:A_4R` (default), `builtin:sample`, or an S3 `.fastq`/`.fasta`/`.fa` | `TRAIN` | `raptgen/<device>/`: `cnn_phmm_vae.mdl`, `cnn_phmm_vae.csv`, `embed_seq.csv`, `train.log`, `run.json`, `task-env.txt` (+ `nvidia-smi.txt` on GPU) |
| trim then train | `samplesheet`, `raptgen_round`, `front_primer`, `back_primer`, `pipeline_container` | `TRIM` for that round, then `TRAIN` with empty adapters | `trimmed/R<n>.fastq.gz`, `trimmed/R<n>.cutadapt.log`, `raptgen/<device>/` |
| bench | `mode=bench`, `bench_devices`, `bench_epochs`, `bench_min_counts` | one `BENCH` per device | `bench/bench-<device>.jsonl` (+ `bench-cuda-nvidia-smi.txt`) |

`device=cuda` (or `cuda` in `bench_devices`) adds `accelerator = [request: 1, type: gpu_type]` to that task. The default `gpu_type` is `nvidia-tesla-a10g` (HealthOmics `omics.g5` family). With the default task size (`cpus=4`, `memory=14 GB`) HealthOmics places CPU tasks on `omics.m.xlarge` and GPU tasks on `omics.g5.xlarge`, the same size as the Batch job definitions in [`../batch`](../batch/README.md).

The trim step uses the same cutadapt settings as [`nextflow/main.nf`](../../nextflow/README.md) (linked adapter `front...back`, `--discard-untrimmed`, length 10 to 80). Trimmed reads have no primers left, so `TRAIN` passes `--fwd '' --rev ''` to `raptgen-job`; otherwise upstream RaptGen would estimate adapters from the random region.

## Images

Push the RaptGen images to the HealthOmics stack's private ECR repository (`RepositoryUri` output), next to the D1 pipeline image, with tags `raptgen-cpu-<tag>` and `raptgen-gpu-<tag>`. That repository already has the policy that lets HealthOmics pull, and the run role may read it. The Batch stack repositories (`<prefix>-batch-raptgen-*`) have no HealthOmics repository policy, so push the same local image again instead of pointing a run at them.

The images need no change for HealthOmics: no `ENTRYPOINT`, non-root user, everything writable lives under `/tmp`, which HealthOmics mounts for each task. `raptgen-job` reads a local input file in place (the file that Nextflow staged), so a run needs no S3 access from inside the container.

## Local test

Needs Nextflow 24.10 or 25.10, Java 17+, Docker and the CPU image:

```bash
nextflow run raptgen/healthomics/main.nf -profile local \
  --input builtin:sample --epochs 1 --min_count 1 --cpus 2 --memory '4 GB' \
  --raptgen_container aptamer-raptgen-cpu:<tag>
```

Results land in `outputs/local/raptgen/cpu/` (ignored by git). Contract tests: `python3 -m unittest tests.test_raptgen_healthomics`.
