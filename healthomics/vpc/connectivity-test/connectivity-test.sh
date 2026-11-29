#!/usr/bin/env bash
# Register and run the HealthOmics connectivity test workflow, and print its result.
# The workflow tries a few URLs from inside a run and writes connectivity.tsv.
# Run it once with RESTRICTED and once with VPC networking to compare.
# This script makes no resources public. It deletes nothing.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
require_env() { [[ -n "${!1:-}" ]] || die "set $1"; }
aws_cli() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; }

usage() {
  cat >&2 <<'EOF'
Usage: connectivity-test.sh register
       connectivity-test.sh run [--networking-mode RESTRICTED|VPC] [--configuration-name <name>]
       connectivity-test.sh result <run-id>

Environment:
  AWS_REGION=<region>                      required
  WORKFLOW_NAME=<name>                     register; default aptamer-connectivity-test
  WORKFLOW_ID=<id>                         run; printed by register
  BUCKET_NAME=<private-s3-bucket>          run (BucketName output of the HealthOmics stack)
  RUN_ROLE_ARN=<healthomics-run-role-arn>  run (RunRoleArn output)
  PIPELINE_IMAGE=<private-ecr-image>       run; any same-Region private image with python3
  OUTPUT_PREFIX=<prefix>                   default outputs (the run role writes only there)
  TARGETS=<url,url,...>                    optional; default in main.nf
  RUN_NAME=<name>                          default connectivity-<mode>-<UTC time>
EOF
}

register() {
  require_env AWS_REGION
  local name=${WORKFLOW_NAME:-aptamer-connectivity-test} staging id status
  valid_name "$name" || die 'invalid WORKFLOW_NAME'
  staging=$(mktemp -d)
  trap 'rm -rf "$staging"' RETURN
  cp "$script_dir/main.nf" "$staging/"
  (cd "$staging" && zip -q -X main.zip main.nf)
  [[ -s "$staging/main.zip" ]] || die 'could not package main.nf'
  id=$(aws_cli omics create-workflow --name "$name" --engine NEXTFLOW --main main.nf \
    --description 'Network connectivity test' \
    --definition-zip "fileb://$staging/main.zip" \
    --parameter-template "file://$script_dir/parameter-template.json" \
    --query id --output text)
  [[ "$id" =~ ^[0-9]+$ ]] || die 'create-workflow returned no numeric workflow id'
  for _ in $(seq 1 60); do
    status=$(aws_cli omics get-workflow --id "$id" --query status --output text)
    case "$status" in
      ACTIVE) break ;;
      FAILED|DELETED) die "workflow entered $status" ;;
      *) sleep 10 ;;
    esac
  done
  [[ "$status" == ACTIVE ]] || die "workflow did not become ACTIVE; current status: $status"
  printf 'WORKFLOW_ID=%s\n' "$id"
}

run() {
  local mode=RESTRICTED config=''
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --networking-mode) mode=${2:?}; shift 2 ;;
      --configuration-name) config=${2:?}; shift 2 ;;
      *) die "unknown run option: $1" ;;
    esac
  done
  local net=(--networking-mode "$mode")
  case "$mode" in
    RESTRICTED) [[ -z "$config" ]] || die '--configuration-name applies only to VPC mode' ;;
    VPC) valid_name "$config" || die 'VPC mode needs --configuration-name'; net+=(--configuration-name "$config") ;;
    *) die 'networking mode must be RESTRICTED or VPC' ;;
  esac
  local v; for v in AWS_REGION WORKFLOW_ID BUCKET_NAME RUN_ROLE_ARN PIPELINE_IMAGE; do require_env "$v"; done
  [[ "$WORKFLOW_ID" =~ ^[0-9]+$ ]] || die 'WORKFLOW_ID must be numeric'
  local run_name=${RUN_NAME:-"connectivity-$(tr '[:upper:]' '[:lower:]' <<<"$mode")-$(date -u +%Y%m%dT%H%M%SZ)"}
  valid_name "$run_name" || die 'invalid RUN_NAME'
  local params
  params=$(jq -n --arg c "$PIPELINE_IMAGE" --arg t "${TARGETS:-}" \
    '{container:$c} + (if $t == "" then {} else {targets:$t} end)')
  aws_cli omics start-run --workflow-id "$WORKFLOW_ID" --workflow-type PRIVATE \
    --name "$run_name" --role-arn "$RUN_ROLE_ARN" \
    --output-uri "s3://$BUCKET_NAME/${OUTPUT_PREFIX:-outputs}/$run_name/" \
    --parameters "$params" "${net[@]}" --storage-type DYNAMIC \
    --retention-mode REMOVE --log-level ALL \
    --query '{id:id,status:status}' --output json
}

result() {
  local id=${1:-}
  [[ "$id" =~ ^[0-9]+$ ]] || die 'pass the numeric run id'
  require_env AWS_REGION
  local out status
  read -r status out < <(aws_cli omics get-run --id "$id" --query '[status,outputUri]' --output text)
  log "run $id: $status"
  [[ "$status" == COMPLETED ]] || exit 1
  aws_cli s3 cp "${out%/}/$id/pubdir/connectivity.tsv" -
}

[[ $# -ge 1 ]] || { usage; exit 2; }
cmd=$1; shift
case "$cmd" in
  register) register ;;
  run) run "$@" ;;
  result) result "${1:-}" ;;
  -h|--help) usage ;;
  *) usage; exit 2 ;;
esac
