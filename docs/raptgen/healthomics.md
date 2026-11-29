[English](healthomics.md) | [한국어](healthomics.ko.md)

# RaptGen on AWS HealthOmics

This guide runs RaptGen training and encoding as an **AWS HealthOmics private workflow**, on CPU or on a GPU, and optionally trims the D1 reads first in the same run. It reuses the container images from [RaptGen on AWS Batch](batch.md) and the HealthOmics stack from [AWS HealthOmics only](../getting-started/30-healthomics.md).

A **private workflow** is a workflow definition (here Nextflow) that you register in your account. Each **run** of it gets its own compute and temporary storage, which HealthOmics removes when the run ends. You pay for task compute time and run storage, not for idle instances.

Technical reference for the files used here: [`raptgen/healthomics/README.md`](../../raptgen/healthomics/README.md).

## What the workflow does

| Mode | What runs | Output below `<run id>/pubdir/` |
|---|---|---|
| Train (default) | `TRAIN`: upstream `real.py`, then `encode.py`, on the built-in dataset A (`builtin:A_4R`) or your S3 FASTQ | `raptgen/<cpu or cuda>/`: model `cnn_phmm_vae.mdl`, loss `cnn_phmm_vae.csv`, `embed_seq.csv`, `train.log`, `run.json` |
| Trim then train | `TRIM` (D1 pipeline image, cutadapt) for one round, then `TRAIN` on the trimmed reads | `trimmed/R<n>.fastq.gz` and its cutadapt log, plus `raptgen/<device>/` |
| Benchmark | `BENCH`: fixed-epoch timing on dataset A, one task per device | `bench/bench-<device>.jsonl` |

`DEVICE=cuda` asks HealthOmics for one GPU with the Nextflow `accelerator` directive. The default type is `nvidia-tesla-a10g` (NVIDIA A10G, `omics.g5` instances), the same GPU as the Batch GPU queue.

## Before you start

1. **The HealthOmics stack.** Follow steps 1 to 3 of [AWS HealthOmics only](../getting-started/30-healthomics.md): it deploys `<prefix>-healthomics` (private bucket, private ECR repository, KMS key, run role) and pushes the D1 pipeline image. You need the pipeline image only for the trim-then-train mode.
2. **A Region with HealthOmics GPUs** (GPU path only). G6 and G6e are offered in US West (Oregon), US East (N. Virginia), US East (Ohio), Asia Pacific (Seoul) and Asia Pacific (Tokyo); G4 and G5 in more Regions (see [facts from the AWS documentation](#facts-from-the-aws-documentation)). The account quota **Workflows - Maximum active GPUs** (Service Quotas, AWS HealthOmics) must be at least 1.
3. **On your computer:** Docker with BuildKit, AWS CLI v2 with credentials for the account, `git`, `jq`, `zip`.
4. **Variables.** In the shell you used for the HealthOmics guide:

   ```bash
   export AWS_REGION='<REGION>'
   export HO_STACK='aptamer-workflows-healthomics'
   ho_output() {
     aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$HO_STACK" \
       --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
   }
   export BUCKET_NAME=$(ho_output BucketName) REPOSITORY_URI=$(ho_output RepositoryUri) RUN_ROLE_ARN=$(ho_output RunRoleArn)
   ```

5. **Cost note.** You pay for each task's instance time (GPU instances at a higher rate), run storage, S3, ECR and CloudWatch Logs. Each run also spends a few minutes starting up. Check the HealthOmics pricing page for your Region.

## Step 1. Push the RaptGen images

Build the images as in [RaptGen on AWS Batch, step 1](batch.md#step-1-build-and-push-the-images), but without pushing, then push them to the HealthOmics repository with a `raptgen-` tag prefix:

```bash
raptgen/containers/build.sh cpu --no-push
raptgen/containers/build.sh gpu --no-push     # GPU path only
TAG=$(git rev-parse --short=7 HEAD); TAG="c4986ca9fa43-$TAG"
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "${REPOSITORY_URI%%/*}"
for v in cpu gpu; do
  docker tag "aptamer-raptgen-$v:$TAG" "$REPOSITORY_URI:raptgen-$v-$TAG"
  docker push "$REPOSITORY_URI:raptgen-$v-$TAG"
done
digest_uri() {
  echo "$REPOSITORY_URI@$(aws ecr describe-images --region "$AWS_REGION" --repository-name "${REPOSITORY_URI#*/}" \
    --image-ids "imageTag=$1" --query 'imageDetails[0].imageDigest' --output text)"
}
export RAPTGEN_CPU_IMAGE=$(digest_uri "raptgen-cpu-$TAG") RAPTGEN_GPU_IMAGE=$(digest_uri "raptgen-gpu-$TAG")
echo "$RAPTGEN_CPU_IMAGE"
```

Skip `gpu` in the loop if you build only the CPU image. You should see `<ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/<repository>@sha256:<64 hex characters>`.

Why this repository: its policy already lets HealthOmics pull images, and the run role may read it. The Batch repositories (`<prefix>-batch-raptgen-*`) have no HealthOmics policy, so push the local image again rather than pointing a run at them. In the validation run the compressed images were about 0.46 GB (CPU) and 3.9 GB (GPU), far below the HealthOmics image size limits.

## Step 2. Register the workflow

```bash
WORKFLOW_NAME=raptgen-workflow raptgen/healthomics/run.sh register
```

The script zips `main.nf` and `nextflow.config`, calls `create-workflow` with `parameter-template.json`, waits for `ACTIVE`, and prints `id`, `arn`, `status`, `engine` and `storageType`. The workflow ID is kept in the ignored `raptgen/healthomics/.state/` folder for the next commands.

## Step 3. Train on CPU

```bash
RAPTGEN_IMAGE="$RAPTGEN_CPU_IMAGE" RUN_NAME=raptgen-cpu-1 raptgen/healthomics/run.sh run
```

Defaults: dataset A (`INPUT=builtin:A_4R`), `EPOCHS=3`, `MIN_COUNT=2`, `THRESHOLD=50`, 4 vCPU and 14 GB (HealthOmics picks `omics.m.xlarge`), RESTRICTED networking, dynamic run storage. To train on your own reads, upload a plain `.fastq` (not gzip) below the input prefix and set `INPUT=s3://$BUCKET_NAME/inputs/<file>.fastq`. To see the parameters without starting a run, use `run.sh params` with the same variables.

You should see JSON with `id`, `status` `PENDING`, `name` and `outputUri`.

## Step 4. Train on a GPU

```bash
RAPTGEN_IMAGE="$RAPTGEN_GPU_IMAGE" DEVICE=cuda RUN_NAME=raptgen-gpu-1 raptgen/healthomics/run.sh run
```

The `TRAIN` task now requests one `nvidia-tesla-a10g` and runs on `omics.g5.xlarge`. Use `GPU_TYPE=nvidia-l4` (`omics.g6`), `nvidia-l40s` (`omics.g6e`), `nvidia-tesla-t4` (`omics.g4dn`) or a comma-separated list (any of them) if your Region or capacity needs it. The GPU image needs an NVIDIA driver of version 560 or later; the validation run saw driver 580.

## Step 5. Trim D1 and train in one run

This trims one D1 round with the D1 pipeline image (the same cutadapt settings as [the aptamer workflow](../../nextflow/README.md)) and trains RaptGen on the trimmed reads. It needs the D1 upload and the samplesheet from steps 4 of [AWS HealthOmics only](../getting-started/30-healthomics.md), and `PIPELINE_IMAGE` from its step 3.

```bash
source data/dra009383.env.example
RAPTGEN_IMAGE="$RAPTGEN_CPU_IMAGE" PIPELINE_IMAGE="$PIPELINE_IMAGE" \
  SAMPLESHEET_URI="s3://$BUCKET_NAME/inputs/samplesheet.tsv" RAPTGEN_ROUND=4 \
  RUN_NAME=raptgen-d1-r4 raptgen/healthomics/run.sh run
```

Round 4 of D1 (DRR201865) is RaptGen's dataset A: the trim log reports the same 80,864 reads as the built-in `A_4R.fastq`. The difference is the input to RaptGen. On untrimmed reads, upstream RaptGen estimates the adapters (40 nt and 19 nt here). On trimmed reads the workflow passes empty adapters (`--fwd '' --rev ''`), so RaptGen does not cut bases off the 30 nt random region.

## Step 6. Benchmark (optional)

```bash
RAPTGEN_IMAGE="$RAPTGEN_CPU_IMAGE" MODE=bench BENCH_DEVICES=cpu BENCH_EPOCHS=2 RUN_NAME=bench-cpu raptgen/healthomics/run.sh run
RAPTGEN_IMAGE="$RAPTGEN_GPU_IMAGE" MODE=bench BENCH_DEVICES=cuda BENCH_EPOCHS=2 RUN_NAME=bench-gpu raptgen/healthomics/run.sh run
```

Each run writes `bench/bench-<device>.jsonl` with one `run` line per `--min-count` value (`BENCH_MIN_COUNTS`, default `2 1`). `BENCH_DEVICES=cpu,cuda` in one run is allowed, but both tasks then use the same image.

## Step 7. Check the run and the outputs

```bash
raptgen/healthomics/run.sh status                 # last run; or pass a run id
aws s3 ls "s3://$BUCKET_NAME/outputs/<RUN_NAME>/" --recursive --region "$AWS_REGION"
```

The status moves from `PENDING` and `STARTING` to `RUNNING` and `COMPLETED`; the task table shows the instance type and the number of GPUs. Results are below `<RUN_NAME>/<run id>/pubdir/`. A GPU task also writes `nvidia-smi.txt`, and every train task writes `task-env.txt` (CPU count the task can use). `run.json` holds the input SHA-256, the parameters, the timings and the library versions, including `gpu` and `cuda_available`.

## Compared with AWS Batch

Same images, same input (dataset A), same task size (4 vCPU, 14 GB; one A10G for GPU). Training is not seeded, so loss values differ a little between any two runs, on either service.

| Check | AWS Batch | AWS HealthOmics |
|---|---|---|
| Output files of a train run | `cnn_phmm_vae.mdl`, `cnn_phmm_vae.csv`, `embed_seq.csv`, `train.log`, `run.json` | the same five, plus `task-env.txt` (and `nvidia-smi.txt` on GPU) |
| `embed_seq.csv` rows, 3 epochs | 51,536 | 51,536 on CPU and on GPU, identical sequence column |
| Train / encode seconds, 3 epochs, GPU (A10G) | 48 / 102 | 47.5 / 103.5 |
| Train / encode seconds, 3 epochs, CPU | 58 / 74 (8 vCPU visible) | 131 / 115 (4 vCPU hard limit) |
| Seconds per epoch, 2-epoch benchmark, `min-count` 2 / 1, CPU | 24.07 / 216.3 | 25.75 / 178.5 |
| Seconds per epoch, 2-epoch benchmark, `min-count` 2 / 1, A10G | 17.34 / 144.4 | 17.94 / 149.6 |
| Last test loss after 5 epochs, `min-count` 2, A10G | 44.53 (14.13 s/epoch) | 44.28 (14.87 s/epoch) |
| Run overhead | queue wait plus instance start | 3 min (CPU) to 6.5 min (GPU) from `start-run` to the first task, then 3 to 4 min of export after the last task |

Notes: Batch numbers are from the validation run of [RaptGen on AWS Batch](batch.md) and from [`raptgen/results/benchmark/`](../../raptgen/results/README.md). CPU models differ between runs (HealthOmics gave Intel Xeon 8259CL, 8175M and AMD EPYC 7R13 for the CPU tasks), so CPU numbers are not a like-for-like comparison. A Batch container sees every vCPU of the instance; a HealthOmics task gets a hard limit of the vCPUs it asked for. For a short training job, the HealthOmics start-up and export time is longer than the training itself.

## Facts from the AWS documentation

Checked on 2026-11-29:

- **GPU types.** `accelerator 1, type: '<type>'` in Nextflow. Types: `nvidia-tesla-t4` (G4), `nvidia-tesla-a10g` (G5), `nvidia-l4` (G6), `nvidia-l40s` (G6e), and bundles such as `nvidia-l4-a10g`. HealthOmics picks the smallest instance that fits the accelerator, vCPU and memory request. [Task accelerators](https://docs.aws.amazon.com/omics/latest/dev/task-accelerators.html), [instance types](https://docs.aws.amazon.com/omics/latest/dev/memory-and-compute-tasks.html).
- **GPU Regions.** G6 and G6e: US West (Oregon), US East (N. Virginia), US East (Ohio), Asia Pacific (Seoul), Asia Pacific (Tokyo). G4 is not offered in Israel (Tel Aviv), G5 not in Asia Pacific (Singapore). [Instance types](https://docs.aws.amazon.com/omics/latest/dev/memory-and-compute-tasks.html#workflow-task-accelerated-computing-instances).
- **Hard limits.** The container gets exactly the vCPUs and memory requested, and HealthOmics keeps about 5% of memory for its agents. [Compute and memory](https://docs.aws.amazon.com/omics/latest/dev/memory-and-compute-tasks.html).
- **Images.** Private ECR images must be in the same Region as the run, and each repository needs a policy that allows `omics.amazonaws.com` to call `ecr:BatchGetImage`, `ecr:GetDownloadUrlForLayer` and `ecr:BatchCheckLayerAvailability`. x86_64 only, no `ENTRYPOINT`. HealthOmics mounts its own `/tmp` and the workflow definition read-only at `/mnt/workflow`. Maximum image size 45 GiB on CPU and 95 GiB on GPU instances. [Container images](https://docs.aws.amazon.com/omics/latest/dev/workflows-ecr.html), [ECR permissions](https://docs.aws.amazon.com/omics/latest/dev/permissions-ecr.html), [fixed quotas](https://docs.aws.amazon.com/omics/latest/dev/fixed-quotas.html).
- **Run storage.** DYNAMIC (default, NFS, scales by itself) or STATIC (Lustre, 1,200 GiB minimum). GPU tasks always use the instance's local NVMe for `/tmp`; the `disk` directive does not apply to them. [Run storage](https://docs.aws.amazon.com/omics/latest/dev/workflows-run-types.html), [ephemeral storage](https://docs.aws.amazon.com/omics/latest/dev/workflows-ephemeral-storage.html).
- **Nextflow.** Supported versions include 24.10.8 and 25.10.0; task outputs are exported from `/mnt/workflow/pubdir`; profiles are chosen with `engineSettings`. [Nextflow specifics](https://docs.aws.amazon.com/omics/latest/dev/workflow-definition-nextflow.html), [versions](https://docs.aws.amazon.com/omics/latest/dev/workflows-lang-versions.html).

## Validated on

Validated on 2026-11-29 in us-west-2 with a fresh HealthOmics stack, RESTRICTED networking, dynamic run storage, Nextflow 25.10.0 on HealthOmics:

| Test | Result | Run time (start to `COMPLETED`) |
|---|---|---|
| Local run, `-profile local`, `builtin:sample` and a trimmed D1 subset | pass | under 1 minute each |
| Train on CPU, 3 epochs (`omics.m.xlarge`) | `COMPLETED`, 6 files | 10 min (task 4.4 min) |
| Train on GPU, 3 epochs (`omics.g5.xlarge`, A10G, driver 580) | `COMPLETED`, 6 files + `nvidia-smi.txt`, `cuda_available` true | 12 min (task 2.8 min) |
| Trim D1 round 4, then train on CPU | `COMPLETED`, 79,445 reads after trim, 30 nt random region | 13 min (trim 15 s, train 5.3 min) |
| Benchmark, 2 epochs, CPU and GPU | `COMPLETED`, see the table above | 12.5 min each |
| Benchmark, 5 epochs, `min-count` 2, CPU and GPU | `COMPLETED`, see the table above | 7.5 and 10.5 min |

Total GPU task time for the validation: about 10.5 minutes (three GPU tasks).

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Run fails with `ECR_PERMISSION_ERROR` before any task | The image is in a repository without the HealthOmics policy (for example the Batch repository), or in another Region. Push it to the HealthOmics repository (step 1). |
| `device=cuda requested but no CUDA device is visible` | `DEVICE=cuda` with the CPU image, or the task got no GPU. Use the GPU image and check that the task table shows `gpus` 1. |
| GPU task stays `STARTING`, then fails with `INSTANCE_RESERVATION_FAILED` | No capacity for that GPU type within the wait time (20 minutes by default). Allow more types, for example `GPU_TYPE=nvidia-tesla-a10g,nvidia-l4` ([expanded accelerator search](https://docs.aws.amazon.com/omics/latest/dev/expanded-accelerator-search.html)), retry later, or check the quota **Workflows - Maximum active GPUs**. |
| `INPUT must be ... .fastq/.fasta/.fa` | Upstream RaptGen reads only plain FASTQ or FASTA. Decompress `.gz` first, or use the trim mode, which decompresses for you. |

## Clean up

Follow [clean up](../getting-started/90-cleanup.md): step 3 deletes the HealthOmics stack, step 4 deletes the retained bucket and ECR repository (the RaptGen images are in that repository), and step 5 deletes runs, workflows and their `WorkflowLog` streams. For this workflow, the ID to delete is in `raptgen/healthomics/.state/workflow-id`; afterwards remove `raptgen/healthomics/.state/` and `raptgen/healthomics/dist/` (both ignored by Git).

```bash
aws omics delete-workflow --region "$AWS_REGION" --id "$(cat raptgen/healthomics/.state/workflow-id)"
```

Back to [Index](README.md)
