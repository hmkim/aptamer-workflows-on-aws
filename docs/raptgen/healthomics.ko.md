[English](healthomics.md) | [한국어](healthomics.ko.md)

# AWS HealthOmics에서 RaptGen 실행

이 가이드는 RaptGen 학습과 encode를 **AWS HealthOmics private workflow**로 CPU 또는 GPU에서 실행합니다. 원하면 같은 run 안에서 D1 read를 먼저 trim합니다. 컨테이너 이미지는 [AWS Batch에서 RaptGen 실행](batch.ko.md)의 것을, HealthOmics 스택은 [AWS HealthOmics만 사용](../getting-started/30-healthomics.ko.md)의 것을 그대로 씁니다.

**Private workflow**는 계정에 등록하는 워크플로 정의(여기서는 Nextflow)입니다. **Run**마다 HealthOmics가 컴퓨팅과 임시 스토리지를 따로 만들고, run이 끝나면 지웁니다. 비용은 task 실행 시간과 run 스토리지에만 나오고, 놀고 있는 인스턴스 비용은 없습니다.

여기서 쓰는 파일의 기술 참고 문서: [`raptgen/healthomics/README.ko.md`](../../raptgen/healthomics/README.ko.md).

## 워크플로가 하는 일

| 모드 | 실행되는 것 | `<run id>/pubdir/` 아래 출력 |
|---|---|---|
| 학습 (기본) | `TRAIN`: upstream `real.py` 다음 `encode.py`, 내장 데이터셋 A(`builtin:A_4R`) 또는 S3의 FASTQ | `raptgen/<cpu 또는 cuda>/`: 모델 `cnn_phmm_vae.mdl`, loss `cnn_phmm_vae.csv`, `embed_seq.csv`, `train.log`, `run.json` |
| Trim 후 학습 | 한 라운드를 `TRIM`(D1 파이프라인 이미지, cutadapt)한 뒤 trim된 read로 `TRAIN` | `trimmed/R<n>.fastq.gz`와 cutadapt 로그, 그리고 `raptgen/<device>/` |
| 벤치마크 | `BENCH`: 데이터셋 A로 고정 epoch 시간 측정, device마다 task 하나 | `bench/bench-<device>.jsonl` |

`DEVICE=cuda`이면 Nextflow `accelerator` 지시어로 GPU 1개를 요청합니다. 기본 타입은 `nvidia-tesla-a10g`(NVIDIA A10G, `omics.g5` 인스턴스)로, Batch GPU 큐와 같은 GPU입니다.

## 시작하기 전에

1. **HealthOmics 스택.** [AWS HealthOmics만 사용](../getting-started/30-healthomics.ko.md)의 1~3단계를 따릅니다. `<prefix>-healthomics`(private 버킷, private ECR 리포지토리, KMS 키, run role)를 배포하고 D1 파이프라인 이미지를 push합니다. 파이프라인 이미지는 trim 후 학습 모드에서만 필요합니다.
2. **HealthOmics GPU가 있는 Region** (GPU 경로만). G6와 G6e는 미국 서부(오레곤), 미국 동부(버지니아 북부), 미국 동부(오하이오), 아시아 태평양(서울), 아시아 태평양(도쿄)에 있고, G4와 G5는 더 많은 Region에 있습니다([AWS 문서에서 확인한 사실](#aws-문서에서-확인한-사실) 참고). 계정 할당량 **Workflows - Maximum active GPUs**(Service Quotas, AWS HealthOmics)가 1 이상이어야 합니다.
3. **내 컴퓨터:** BuildKit이 있는 Docker, 대상 계정 자격 증명이 설정된 AWS CLI v2, `git`, `jq`, `zip`.
4. **변수.** HealthOmics 가이드에서 쓰던 셸에서:

   ```bash
   export AWS_REGION='<REGION>'
   export HO_STACK='aptamer-workflows-healthomics'
   ho_output() {
     aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$HO_STACK" \
       --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
   }
   export BUCKET_NAME=$(ho_output BucketName) REPOSITORY_URI=$(ho_output RepositoryUri) RUN_ROLE_ARN=$(ho_output RunRoleArn)
   ```

5. **비용.** task마다 인스턴스 시간(GPU 인스턴스는 더 비쌈), run 스토리지, S3, ECR, CloudWatch Logs 비용이 나옵니다. run마다 시작하는 데 몇 분이 걸립니다. 사용하는 Region의 HealthOmics 요금 페이지를 확인하세요.

## 1단계. RaptGen 이미지 push

[AWS Batch에서 RaptGen 실행, 1단계](batch.ko.md)처럼 이미지를 빌드하되 push하지 않고, `raptgen-` 태그 접두어를 붙여 HealthOmics 리포지토리에 push합니다:

```bash
raptgen/containers/build.sh cpu --no-push
raptgen/containers/build.sh gpu --no-push     # GPU 경로만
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

CPU 이미지만 빌드했다면 루프에서 `gpu`를 빼세요. `<ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/<repository>@sha256:<64자리 16진수>`가 보여야 합니다.

이 리포지토리를 쓰는 이유: HealthOmics가 이미지를 pull할 수 있는 정책이 이미 있고, run role도 읽을 수 있습니다. Batch 리포지토리(`<prefix>-batch-raptgen-*`)에는 HealthOmics 정책이 없으니, run이 그쪽을 가리키게 하지 말고 로컬 이미지를 다시 push하세요. 검증 run에서 압축 이미지 크기는 CPU 약 0.46 GB, GPU 약 3.9 GB로 HealthOmics 이미지 크기 한도보다 훨씬 작았습니다.

## 2단계. 워크플로 등록

```bash
WORKFLOW_NAME=raptgen-workflow raptgen/healthomics/run.sh register
```

스크립트는 `main.nf`와 `nextflow.config`를 zip으로 묶고, `parameter-template.json`과 함께 `create-workflow`를 호출하고, `ACTIVE`가 될 때까지 기다린 뒤 `id`, `arn`, `status`, `engine`, `storageType`을 출력합니다. 워크플로 ID는 Git이 무시하는 `raptgen/healthomics/.state/` 폴더에 저장되어 다음 명령이 사용합니다.

## 3단계. CPU에서 학습

```bash
RAPTGEN_IMAGE="$RAPTGEN_CPU_IMAGE" RUN_NAME=raptgen-cpu-1 raptgen/healthomics/run.sh run
```

기본값: 데이터셋 A(`INPUT=builtin:A_4R`), `EPOCHS=3`, `MIN_COUNT=2`, `THRESHOLD=50`, 4 vCPU와 14 GB(HealthOmics가 `omics.m.xlarge`를 고름), RESTRICTED 네트워킹, dynamic run 스토리지. 내 read로 학습하려면 gzip이 아닌 `.fastq`를 input 접두어 아래에 올리고 `INPUT=s3://$BUCKET_NAME/inputs/<file>.fastq`로 지정하세요. run을 시작하지 않고 파라미터만 보려면 같은 변수로 `run.sh params`를 실행합니다.

`id`, `status`(`PENDING`), `name`, `outputUri`가 있는 JSON이 보여야 합니다.

## 4단계. GPU에서 학습

```bash
RAPTGEN_IMAGE="$RAPTGEN_GPU_IMAGE" DEVICE=cuda RUN_NAME=raptgen-gpu-1 raptgen/healthomics/run.sh run
```

이제 `TRAIN` task가 `nvidia-tesla-a10g` 1개를 요청하고 `omics.g5.xlarge`에서 실행됩니다. Region이나 용량 때문에 필요하면 `GPU_TYPE=nvidia-l4`(`omics.g6`), `nvidia-l40s`(`omics.g6e`), `nvidia-tesla-t4`(`omics.g4dn`), 또는 쉼표로 구분한 목록(그중 아무거나)을 쓰세요. GPU 이미지는 NVIDIA 드라이버 560 이상이 필요하며, 검증 run에서는 드라이버 580이었습니다.

## 5단계. D1 trim과 학습을 한 run에서

D1 파이프라인 이미지로 D1 한 라운드를 trim하고([aptamer 워크플로](../../nextflow/README.ko.md)와 같은 cutadapt 설정), trim된 read로 RaptGen을 학습합니다. [AWS HealthOmics만 사용](../getting-started/30-healthomics.ko.md)의 4단계에서 올린 D1 데이터와 samplesheet, 3단계의 `PIPELINE_IMAGE`가 필요합니다.

```bash
source data/dra009383.env.example
RAPTGEN_IMAGE="$RAPTGEN_CPU_IMAGE" PIPELINE_IMAGE="$PIPELINE_IMAGE" \
  SAMPLESHEET_URI="s3://$BUCKET_NAME/inputs/samplesheet.tsv" RAPTGEN_ROUND=4 \
  RUN_NAME=raptgen-d1-r4 raptgen/healthomics/run.sh run
```

D1의 라운드 4(DRR201865)가 RaptGen의 데이터셋 A입니다. trim 로그의 read 수가 내장 `A_4R.fastq`와 같은 80,864개입니다. 차이는 RaptGen에 들어가는 입력입니다. trim하지 않은 read에서는 upstream RaptGen이 adapter를 추정합니다(여기서는 40 nt와 19 nt). trim된 read에서는 워크플로가 빈 adapter(`--fwd '' --rev ''`)를 넘기므로, RaptGen이 30 nt random region의 염기를 잘라내지 않습니다.

## 6단계. 벤치마크 (선택)

```bash
RAPTGEN_IMAGE="$RAPTGEN_CPU_IMAGE" MODE=bench BENCH_DEVICES=cpu BENCH_EPOCHS=2 RUN_NAME=bench-cpu raptgen/healthomics/run.sh run
RAPTGEN_IMAGE="$RAPTGEN_GPU_IMAGE" MODE=bench BENCH_DEVICES=cuda BENCH_EPOCHS=2 RUN_NAME=bench-gpu raptgen/healthomics/run.sh run
```

run마다 `bench/bench-<device>.jsonl`에 `--min-count` 값(`BENCH_MIN_COUNTS`, 기본 `2 1`)마다 `run` 줄 하나를 씁니다. 한 run에 `BENCH_DEVICES=cpu,cuda`도 되지만, 그러면 두 task가 같은 이미지를 씁니다.

## 7단계. run과 출력 확인

```bash
raptgen/healthomics/run.sh status                 # 마지막 run, 또는 run id를 넘김
aws s3 ls "s3://$BUCKET_NAME/outputs/<RUN_NAME>/" --recursive --region "$AWS_REGION"
```

상태는 `PENDING`, `STARTING`에서 `RUNNING`, `COMPLETED`로 바뀌고, task 표에 인스턴스 타입과 GPU 수가 나옵니다. 결과는 `<RUN_NAME>/<run id>/pubdir/` 아래에 있습니다. GPU task는 `nvidia-smi.txt`도 쓰고, 모든 학습 task는 `task-env.txt`(task가 쓸 수 있는 CPU 수)를 씁니다. `run.json`에는 입력 SHA-256, 파라미터, 시간, 라이브러리 버전(`gpu`, `cuda_available` 포함)이 들어 있습니다.

## AWS Batch와 비교

같은 이미지, 같은 입력(데이터셋 A), 같은 task 크기(4 vCPU, 14 GB, GPU는 A10G 1개)입니다. 학습에 seed가 고정되어 있지 않아서, 어느 서비스든 두 run의 loss 값은 조금씩 다릅니다.

| 항목 | AWS Batch | AWS HealthOmics |
|---|---|---|
| 학습 run의 출력 파일 | `cnn_phmm_vae.mdl`, `cnn_phmm_vae.csv`, `embed_seq.csv`, `train.log`, `run.json` | 같은 5개 + `task-env.txt` (GPU는 `nvidia-smi.txt`도) |
| `embed_seq.csv` 행 수, 3 epoch | 51,536 | CPU와 GPU 모두 51,536, 서열 열 동일 |
| 학습 / encode 초, 3 epoch, GPU (A10G) | 48 / 102 | 47.5 / 103.5 |
| 학습 / encode 초, 3 epoch, CPU | 58 / 74 (vCPU 8개 보임) | 131 / 115 (vCPU 4개 하드 제한) |
| epoch당 초, 2 epoch 벤치마크, `min-count` 2 / 1, CPU | 24.07 / 216.3 | 25.75 / 178.5 |
| epoch당 초, 2 epoch 벤치마크, `min-count` 2 / 1, A10G | 17.34 / 144.4 | 17.94 / 149.6 |
| 5 epoch 후 마지막 test loss, `min-count` 2, A10G | 44.53 (epoch당 14.13초) | 44.28 (epoch당 14.87초) |
| run 오버헤드 | 큐 대기 + 인스턴스 시작 | `start-run`부터 첫 task까지 3분(CPU)~6.5분(GPU), 마지막 task 뒤 export 3~4분 |

참고: Batch 수치는 [AWS Batch에서 RaptGen 실행](batch.ko.md)의 검증 run과 [`raptgen/results/benchmark/`](../../raptgen/results/README.ko.md)에서 가져왔습니다. run마다 CPU 모델이 다르므로(HealthOmics CPU task는 Intel Xeon 8259CL, 8175M, AMD EPYC 7R13) CPU 수치는 같은 조건 비교가 아닙니다. Batch 컨테이너는 인스턴스의 모든 vCPU를 보지만, HealthOmics task는 요청한 vCPU만큼 하드 제한을 받습니다. 짧은 학습 작업에서는 HealthOmics의 시작과 export 시간이 학습 시간보다 깁니다.

## AWS 문서에서 확인한 사실

2026-11-29 확인:

- **GPU 타입.** Nextflow에서 `accelerator 1, type: '<type>'`. 타입: `nvidia-tesla-t4`(G4), `nvidia-tesla-a10g`(G5), `nvidia-l4`(G6), `nvidia-l40s`(G6e), 그리고 `nvidia-l4-a10g` 같은 bundle. HealthOmics는 accelerator, vCPU, 메모리 요청을 만족하는 가장 작은 인스턴스를 고릅니다. [Task accelerators](https://docs.aws.amazon.com/omics/latest/dev/task-accelerators.html), [인스턴스 타입](https://docs.aws.amazon.com/omics/latest/dev/memory-and-compute-tasks.html).
- **GPU Region.** G6, G6e: 미국 서부(오레곤), 미국 동부(버지니아 북부), 미국 동부(오하이오), 아시아 태평양(서울), 아시아 태평양(도쿄). G4는 이스라엘(텔아비브), G5는 아시아 태평양(싱가포르)에서 제공되지 않습니다. [인스턴스 타입](https://docs.aws.amazon.com/omics/latest/dev/memory-and-compute-tasks.html#workflow-task-accelerated-computing-instances).
- **하드 제한.** 컨테이너는 요청한 vCPU와 메모리만 받고, HealthOmics가 에이전트용으로 메모리의 약 5%를 씁니다. [컴퓨팅과 메모리](https://docs.aws.amazon.com/omics/latest/dev/memory-and-compute-tasks.html).
- **이미지.** private ECR 이미지는 run과 같은 Region에 있어야 하고, 리포지토리마다 `omics.amazonaws.com`에 `ecr:BatchGetImage`, `ecr:GetDownloadUrlForLayer`, `ecr:BatchCheckLayerAvailability`를 허용하는 정책이 필요합니다. x86_64만 지원하고 `ENTRYPOINT`는 없어야 합니다. HealthOmics는 자체 `/tmp`를 마운트하고 워크플로 정의를 `/mnt/workflow`에 읽기 전용으로 마운트합니다. 이미지 최대 크기는 CPU 인스턴스 45 GiB, GPU 인스턴스 95 GiB입니다. [컨테이너 이미지](https://docs.aws.amazon.com/omics/latest/dev/workflows-ecr.html), [ECR 권한](https://docs.aws.amazon.com/omics/latest/dev/permissions-ecr.html), [고정 할당량](https://docs.aws.amazon.com/omics/latest/dev/fixed-quotas.html).
- **Run 스토리지.** DYNAMIC(기본, NFS, 자동 확장) 또는 STATIC(Lustre, 최소 1,200 GiB). GPU task는 `/tmp`에 항상 인스턴스 로컬 NVMe를 쓰고, `disk` 지시어는 적용되지 않습니다. [Run 스토리지](https://docs.aws.amazon.com/omics/latest/dev/workflows-run-types.html), [임시 스토리지](https://docs.aws.amazon.com/omics/latest/dev/workflows-ephemeral-storage.html).
- **Nextflow.** 지원 버전에 24.10.8과 25.10.0이 있고, task 출력은 `/mnt/workflow/pubdir`에서 export되며, profile은 `engineSettings`로 고릅니다. [Nextflow 세부 사항](https://docs.aws.amazon.com/omics/latest/dev/workflow-definition-nextflow.html), [버전](https://docs.aws.amazon.com/omics/latest/dev/workflows-lang-versions.html).

## 검증 환경

2026-11-29 us-west-2에서 새 HealthOmics 스택, RESTRICTED 네트워킹, dynamic run 스토리지, HealthOmics의 Nextflow 25.10.0으로 검증했습니다:

| 테스트 | 결과 | run 시간 (시작부터 `COMPLETED`까지) |
|---|---|---|
| 로컬 실행, `-profile local`, `builtin:sample`과 trim된 D1 일부 | 통과 | 각각 1분 미만 |
| CPU 학습, 3 epoch (`omics.m.xlarge`) | `COMPLETED`, 파일 6개 | 10분 (task 4.4분) |
| GPU 학습, 3 epoch (`omics.g5.xlarge`, A10G, 드라이버 580) | `COMPLETED`, 파일 6개 + `nvidia-smi.txt`, `cuda_available` true | 12분 (task 2.8분) |
| D1 라운드 4 trim 후 CPU 학습 | `COMPLETED`, trim 후 79,445 read, random region 30 nt | 13분 (trim 15초, 학습 5.3분) |
| 벤치마크, 2 epoch, CPU와 GPU | `COMPLETED`, 위 표 참고 | 각각 12.5분 |
| 벤치마크, 5 epoch, `min-count` 2, CPU와 GPU | `COMPLETED`, 위 표 참고 | 7.5분, 10.5분 |

검증에 쓴 GPU task 시간 합계: 약 10.5분(GPU task 3개).

## 문제 해결

| 증상 | 원인과 해결 |
|---|---|
| task가 생기기 전에 run이 `ECR_PERMISSION_ERROR`로 실패 | 이미지가 HealthOmics 정책이 없는 리포지토리(예: Batch 리포지토리)나 다른 Region에 있습니다. HealthOmics 리포지토리에 push하세요(1단계). |
| `device=cuda requested but no CUDA device is visible` | CPU 이미지로 `DEVICE=cuda`를 지정했거나 task가 GPU를 받지 못했습니다. GPU 이미지를 쓰고, task 표의 `gpus`가 1인지 확인하세요. |
| GPU task가 `STARTING`에 머물다가 `INSTANCE_RESERVATION_FAILED`로 실패 | 대기 시간(기본 20분) 안에 그 GPU 타입의 용량이 없었습니다. `GPU_TYPE=nvidia-tesla-a10g,nvidia-l4`처럼 타입을 더 허용하거나([expanded accelerator search](https://docs.aws.amazon.com/omics/latest/dev/expanded-accelerator-search.html)), 나중에 다시 시도하거나, 할당량 **Workflows - Maximum active GPUs**를 확인하세요. |
| `INPUT must be ... .fastq/.fasta/.fa` | upstream RaptGen은 압축하지 않은 FASTQ나 FASTA만 읽습니다. `.gz`는 먼저 풀거나, 압축을 대신 풀어 주는 trim 모드를 쓰세요. |

## 정리

[정리](../getting-started/90-cleanup.ko.md)를 따릅니다. 3단계에서 HealthOmics 스택을 지우고, 4단계에서 남겨 둔 버킷과 ECR 리포지토리(RaptGen 이미지가 여기 있음)를 지우고, 5단계에서 run, 워크플로, `WorkflowLog` 스트림을 지웁니다. 이 워크플로의 삭제할 ID는 `raptgen/healthomics/.state/workflow-id`에 있습니다. 그다음 `raptgen/healthomics/.state/`와 `raptgen/healthomics/dist/`를 지우세요(둘 다 Git이 무시함).

```bash
aws omics delete-workflow --region "$AWS_REGION" --id "$(cat raptgen/healthomics/.state/workflow-id)"
```

[목차](README.ko.md)로 돌아가기
