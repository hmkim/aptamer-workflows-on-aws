[English](README.md) | [한국어](README.ko.md)

# AWS HealthOmics에서 RaptGen 실행

[`../containers`](../containers/README.ko.md)의 RaptGen 이미지를 AWS HealthOmics에서 실행하는 Nextflow private workflow입니다. 단계별 가이드: [AWS HealthOmics에서 RaptGen 실행](../../docs/raptgen/healthomics.ko.md).

| 파일 | 용도 |
|---|---|
| `main.nf` | process `TRIM`(D1 파이프라인 이미지, cutadapt), `TRAIN`(`raptgen-job train`: upstream `real.py` 다음 `encode.py`), `BENCH`(`raptgen-bench`) |
| `nextflow.config` | 파라미터와 기본값, task 크기, GPU `accelerator` 설정, profile `healthomics`와 `local` |
| `parameter-template.json` | `create-workflow`에 쓰는 HealthOmics parameter template |
| `run.sh` | `package`, `register`, `params`, `run`, `status` (RESTRICTED 네트워킹, dynamic run 스토리지) |

## 모드

| 모드 | 파라미터 | Task | `<run id>/pubdir/` 아래 출력 |
|---|---|---|---|
| 학습 | `input` = `builtin:A_4R`(기본), `builtin:sample`, 또는 S3의 `.fastq`/`.fasta`/`.fa` | `TRAIN` | `raptgen/<device>/`: `cnn_phmm_vae.mdl`, `cnn_phmm_vae.csv`, `embed_seq.csv`, `train.log`, `run.json`, `task-env.txt` (GPU는 `nvidia-smi.txt` 추가) |
| trim 후 학습 | `samplesheet`, `raptgen_round`, `front_primer`, `back_primer`, `pipeline_container` | 그 라운드의 `TRIM` 후 빈 adapter로 `TRAIN` | `trimmed/R<n>.fastq.gz`, `trimmed/R<n>.cutadapt.log`, `raptgen/<device>/` |
| 벤치마크 | `mode=bench`, `bench_devices`, `bench_epochs`, `bench_min_counts` | device마다 `BENCH` 하나 | `bench/bench-<device>.jsonl` (+ `bench-cuda-nvidia-smi.txt`) |

`device=cuda`(또는 `bench_devices`의 `cuda`)이면 그 task에 `accelerator = [request: 1, type: gpu_type]`이 붙습니다. 기본 `gpu_type`은 `nvidia-tesla-a10g`(HealthOmics `omics.g5` 계열)입니다. 기본 task 크기(`cpus=4`, `memory=14 GB`)에서 HealthOmics는 CPU task를 `omics.m.xlarge`, GPU task를 `omics.g5.xlarge`에 배치합니다. [`../batch`](../batch/README.ko.md)의 Batch job definition과 같은 크기입니다.

trim 단계는 [`nextflow/main.nf`](../../nextflow/README.ko.md)와 같은 cutadapt 설정(linked adapter `front...back`, `--discard-untrimmed`, 길이 10~80)을 씁니다. trim된 read에는 primer가 남아 있지 않으므로 `TRAIN`은 `raptgen-job`에 `--fwd '' --rev ''`를 넘깁니다. 그렇지 않으면 upstream RaptGen이 random region에서 adapter를 추정합니다.

## 이미지

RaptGen 이미지를 HealthOmics 스택의 private ECR 리포지토리(`RepositoryUri` 출력)에 D1 파이프라인 이미지와 함께 `raptgen-cpu-<tag>`, `raptgen-gpu-<tag>` 태그로 push합니다. 이 리포지토리에는 HealthOmics가 pull할 수 있는 정책이 이미 있고, run role도 읽을 수 있습니다. Batch 스택 리포지토리(`<prefix>-batch-raptgen-*`)에는 HealthOmics 리포지토리 정책이 없으므로, run이 그쪽을 가리키게 하지 말고 같은 로컬 이미지를 다시 push하세요.

이미지는 HealthOmics용으로 바꿀 것이 없습니다. `ENTRYPOINT`가 없고, non-root 사용자이며, 쓰기가 필요한 곳은 모두 HealthOmics가 task마다 마운트하는 `/tmp` 아래입니다. `raptgen-job`은 로컬 입력 파일(Nextflow가 stage한 파일)을 그 자리에서 읽으므로, run 안의 컨테이너가 S3에 접근할 필요가 없습니다.

## 로컬 테스트

Nextflow 24.10 또는 25.10, Java 17 이상, Docker, CPU 이미지가 필요합니다:

```bash
nextflow run raptgen/healthomics/main.nf -profile local \
  --input builtin:sample --epochs 1 --min_count 1 --cpus 2 --memory '4 GB' \
  --raptgen_container aptamer-raptgen-cpu:<tag>
```

결과는 `outputs/local/raptgen/cpu/`(Git이 무시함)에 생깁니다. 계약 테스트: `python3 -m unittest tests.test_raptgen_healthomics`.
