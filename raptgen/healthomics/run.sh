#!/usr/bin/env bash
# Package, register, run, or inspect the RaptGen HealthOmics private workflow.
# Makes nothing public, deletes nothing. Runs use RESTRICTED networking.
set -Eeuo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
state_dir="$script_dir/.state"
dist_dir="$script_dir/dist"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
require_command() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }
require_env() { [[ -n "${!1:-}" ]] || die "set $1"; }
aws_cli() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
init_state() { mkdir -p "$state_dir" "$dist_dir"; chmod 700 "$state_dir"; }
state_set() { init_state; printf '%s\n' "$2" > "$state_dir/$1"; chmod 600 "$state_dir/$1"; }
state_get() { [[ -f "$state_dir/$1" ]] && cat "$state_dir/$1" || true; }

usage() {
  cat >&2 <<'EOF'
Usage: raptgen/healthomics/run.sh package|register|params|run|status [run-id]

Common:
  AWS_REGION=<region>
  WORKFLOW_NAME=<name>             default: raptgen-workflow

run (and params, which only prints the parameter JSON):
  WORKFLOW_ID=<id>                 optional after register
  BUCKET_NAME=<bucket>             HealthOmics stack output BucketName
  RUN_ROLE_ARN=<arn>               HealthOmics stack output RunRoleArn
  RAPTGEN_IMAGE=<ecr-uri>          RaptGen CPU image for DEVICE=cpu, GPU image for cuda
  MODE=train|bench                 default: train
  DEVICE=cpu|cuda                  default: cpu (train)
  GPU_TYPE=<accelerator>           default: nvidia-tesla-a10g
  INPUT=builtin:A_4R|builtin:sample|s3://<bucket>/<inputs>/<file>.fastq
                                   default: builtin:A_4R (train without SAMPLESHEET_URI)
  EPOCHS / THRESHOLD / MIN_COUNT   defaults: 3 / 50 / 2
  SAMPLESHEET_URI=s3://...tsv      trim -> RaptGen mode (round and file columns, full S3 URIs)
  RAPTGEN_ROUND=<n>                round to trim and train (with SAMPLESHEET_URI)
  PIPELINE_IMAGE=<ecr-uri>         D1 pipeline image for the trim step (with SAMPLESHEET_URI)
  FRONT_PRIMER / BACK_PRIMER       primers (with SAMPLESHEET_URI)
  BENCH_DEVICES=cpu|cuda|cpu,cuda  default: cpu (bench)
  BENCH_EPOCHS=<n>                 default: 2
  BENCH_MIN_COUNTS="2 1"           default: "2 1"
  OUTPUT_PREFIX=<prefix>           default: outputs
  RUN_NAME=<name>                  default: raptgen-<mode>-<UTC time>
  STORAGE_TYPE=DYNAMIC|STATIC      default: DYNAMIC (STORAGE_CAPACITY for STATIC)
  RETENTION_MODE=RETAIN|REMOVE     default: RETAIN
  LOG_LEVEL=ALL|ERROR|FATAL|OFF     default: ALL
EOF
}

ecr_re() { printf '^[0-9]{12}\\.dkr\\.ecr\\.%s\\.amazonaws\\.com(\\.cn)?/.+(:[A-Za-z0-9._-]+|@sha256:[a-fA-F0-9]{64})$' "$AWS_REGION"; }

package_workflow() {
  require_command zip
  require_command sha256sum
  local output=${1:-"$dist_dir/raptgen-workflow.zip"}
  mkdir -p "$(dirname -- "$output")"
  rm -f "$output"
  (cd "$script_dir" && zip -q -X -D "$output" main.nf nextflow.config)
  (cd "$(dirname -- "$output")" && sha256sum "$(basename -- "$output")" > "$(basename -- "$output").sha256")
  printf '%s\n' "$output"
}

register_workflow() {
  require_env AWS_REGION
  require_command aws
  require_command jq
  local workflow_name=${WORKFLOW_NAME:-raptgen-workflow}
  [[ "$workflow_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || die 'invalid WORKFLOW_NAME'
  local archive response workflow_id status
  archive=$(package_workflow)
  response=$(aws_cli omics create-workflow \
    --name "$workflow_name" \
    --description 'RaptGen train, encode, D1 trim to RaptGen, and benchmark' \
    --engine NEXTFLOW \
    --main main.nf \
    --definition-zip "fileb://${archive}" \
    --parameter-template "file://${script_dir}/parameter-template.json" \
    --storage-type DYNAMIC \
    --output json)
  workflow_id=$(jq -r '.id' <<<"$response")
  [[ "$workflow_id" =~ ^[0-9]+$ ]] || die 'create-workflow returned no numeric workflow id'
  state_set workflow-id "$workflow_id"
  for _ in $(seq 1 60); do
    status=$(aws_cli omics get-workflow --id "$workflow_id" --query status --output text)
    case "$status" in
      ACTIVE) break ;;
      FAILED|DELETED) die "workflow entered $status" ;;
      *) sleep 10 ;;
    esac
  done
  [[ "$status" == ACTIVE ]] || die "workflow did not become ACTIVE; current status: $status"
  aws_cli omics get-workflow --id "$workflow_id" \
    --query '{id:id,arn:arn,status:status,engine:engine,storageType:storageType}' --output json
}

# Writes the run parameters JSON to stdout after validating the environment.
build_params() {
  require_env AWS_REGION
  require_env RAPTGEN_IMAGE
  require_command jq
  local mode=${MODE:-train} device=${DEVICE:-cpu} gpu_type=${GPU_TYPE:-nvidia-tesla-a10g}
  [[ "$mode" == train || "$mode" == bench ]] || die 'MODE must be train or bench'
  [[ "$device" == cpu || "$device" == cuda ]] || die 'DEVICE must be cpu or cuda'
  [[ "$gpu_type" =~ ^[a-z0-9,-]+$ ]] || die 'invalid GPU_TYPE'
  [[ "$RAPTGEN_IMAGE" =~ $(ecr_re) ]] || die 'RAPTGEN_IMAGE must be a tagged or digest-pinned private ECR image in AWS_REGION'
  local n
  for n in EPOCHS THRESHOLD MIN_COUNT BENCH_EPOCHS; do
    [[ -z "${!n:-}" || "${!n}" =~ ^[1-9][0-9]{0,3}$ ]] || die "$n must be a positive integer"
  done
  local args=(--arg mode "$mode" --arg device "$device" --arg gpu "$gpu_type" --arg image "$RAPTGEN_IMAGE"
              --argjson epochs "${EPOCHS:-3}" --argjson threshold "${THRESHOLD:-50}" --argjson mc "${MIN_COUNT:-2}")
  local filter='{mode:$mode,device:$device,gpu_type:$gpu,raptgen_container:$image,epochs:$epochs,threshold:$threshold,min_count:$mc,outdir:"/mnt/workflow/pubdir"}'
  if [[ "$mode" == bench ]]; then
    local devices=${BENCH_DEVICES:-cpu} mcs=${BENCH_MIN_COUNTS:-2 1}
    [[ "$devices" =~ ^(cpu|cuda)(,(cpu|cuda))*$ ]] || die 'BENCH_DEVICES must be cpu, cuda or cpu,cuda'
    [[ "$mcs" =~ ^[1-9][0-9]*( [1-9][0-9]*)*$ ]] || die 'BENCH_MIN_COUNTS must be positive integers separated by spaces'
    args+=(--arg bd "$devices" --argjson be "${BENCH_EPOCHS:-2}" --arg bm "$mcs")
    filter+=' + {bench_devices:$bd,bench_epochs:$be,bench_min_counts:$bm}'
  elif [[ -n "${SAMPLESHEET_URI:-}" ]]; then
    require_env RAPTGEN_ROUND
    require_env PIPELINE_IMAGE
    require_env FRONT_PRIMER
    require_env BACK_PRIMER
    [[ "$SAMPLESHEET_URI" == s3://* ]] || die 'SAMPLESHEET_URI must be an s3:// object URI'
    [[ "$RAPTGEN_ROUND" =~ ^(0|[1-9][0-9]*)$ ]] || die 'RAPTGEN_ROUND must be a round number'
    [[ "$PIPELINE_IMAGE" =~ $(ecr_re) ]] || die 'PIPELINE_IMAGE must be a tagged or digest-pinned private ECR image in AWS_REGION'
    [[ "$FRONT_PRIMER" =~ ^[ACGTNacgtn]+$ && "$BACK_PRIMER" =~ ^[ACGTNacgtn]+$ ]] || die 'primers must contain only DNA bases'
    args+=(--arg ss "$SAMPLESHEET_URI" --argjson round "$RAPTGEN_ROUND" --arg pipe "$PIPELINE_IMAGE"
           --arg front "$FRONT_PRIMER" --arg back "$BACK_PRIMER")
    filter+=' + {samplesheet:$ss,raptgen_round:$round,pipeline_container:$pipe,front_primer:$front,back_primer:$back}'
  else
    local input=${INPUT:-builtin:A_4R}
    [[ "$input" =~ ^(builtin:(A_4R|sample)|s3://.+\.(fastq|fasta|fa))$ ]] \
      || die 'INPUT must be builtin:A_4R, builtin:sample or an s3:// .fastq/.fasta/.fa object'
    args+=(--arg input "$input")
    filter+=' + {input:$input}'
  fi
  jq -n "${args[@]}" "$filter"
}

start_run() {
  require_env AWS_REGION
  require_env BUCKET_NAME
  require_env RUN_ROLE_ARN
  require_command aws
  require_command jq
  local workflow_id run_name output_uri params_file response run_id
  workflow_id=${WORKFLOW_ID:-$(state_get workflow-id)}
  [[ -n "$workflow_id" ]] || die 'set WORKFLOW_ID or run register first'
  [[ "$(aws_cli omics get-workflow --id "$workflow_id" --query status --output text)" == ACTIVE ]] \
    || die 'workflow is not ACTIVE'
  run_name=${RUN_NAME:-"raptgen-${MODE:-train}-$(date -u +%Y%m%dT%H%M%SZ)"}
  [[ "$run_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || die 'invalid RUN_NAME'
  output_uri="s3://${BUCKET_NAME}/${OUTPUT_PREFIX:-outputs}/${run_name}/"
  init_state
  params_file="$state_dir/run-parameters.${run_name}.json"
  build_params > "$params_file"
  chmod 600 "$params_file"
  local storage_args=(--storage-type "${STORAGE_TYPE:-DYNAMIC}")
  if [[ "${STORAGE_TYPE:-DYNAMIC}" == STATIC ]]; then
    require_env STORAGE_CAPACITY
    storage_args+=(--storage-capacity "$STORAGE_CAPACITY")
  fi
  response=$(aws_cli omics start-run \
    --workflow-id "$workflow_id" \
    --workflow-type PRIVATE \
    --name "$run_name" \
    --role-arn "$RUN_ROLE_ARN" \
    --output-uri "$output_uri" \
    --parameters "file://${params_file}" \
    --engine-settings '{"profile":"healthomics"}' \
    --networking-mode RESTRICTED \
    --retention-mode "${RETENTION_MODE:-RETAIN}" \
    --log-level "${LOG_LEVEL:-ALL}" \
    "${storage_args[@]}" \
    --output json)
  run_id=$(jq -r '.id' <<<"$response")
  [[ -n "$run_id" && "$run_id" != null ]] || die 'start-run returned no run id'
  state_set last-run-id "$run_id"
  jq --arg name "$run_name" --arg output "$output_uri" '{id,arn,status,name:$name,outputUri:$output}' <<<"$response"
}

show_status() {
  require_env AWS_REGION
  require_command aws
  local run_id=${1:-$(state_get last-run-id)}
  [[ -n "$run_id" ]] || die 'pass a run id or start a run first'
  aws_cli omics get-run --id "$run_id" \
    --query '{id:id,name:name,status:status,statusMessage:statusMessage,startTime:startTime,stopTime:stopTime,outputUri:outputUri,failureReason:failureReason}' \
    --output json
  aws_cli omics list-run-tasks --id "$run_id" --max-results 100 \
    --query 'items[].{name:name,status:status,cpus:cpus,memory:memory,gpus:gpus,instanceType:instanceType,startTime:startTime,stopTime:stopTime}' \
    --output table
}

[[ $# -ge 1 ]] || { usage; exit 2; }
command_name=$1
shift
case "$command_name" in
  package) package_workflow "${1:-}" ;;
  register) register_workflow ;;
  params) build_params ;;
  run) start_run ;;
  status) show_status "${1:-}" ;;
  -h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac
