#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${SCRIPT_DIR}/.env"
  set +a
fi

if [[ -f "${SCRIPT_DIR}/.aws/credentials" ]]; then
  export AWS_SHARED_CREDENTIALS_FILE="${SCRIPT_DIR}/.aws/credentials"
fi

if [[ -f "${SCRIPT_DIR}/.aws/config" ]]; then
  export AWS_CONFIG_FILE="${SCRIPT_DIR}/.aws/config"
fi

# Git Bash on Windows can rewrite arguments that start with "/" into Windows paths.
# Disable that behavior so AWS CLI parameters like log groups "/ecs/..." stay intact.
# For AWS credential/config files, pass native Windows paths to aws.exe.
case "${OSTYPE:-}" in
  msys*|cygwin*)
    export MSYS_NO_PATHCONV=1
    export MSYS2_ARG_CONV_EXCL='*'
    if [[ -f "${SCRIPT_DIR}/.aws/credentials" ]]; then
      export AWS_SHARED_CREDENTIALS_FILE="$(cygpath -w "${SCRIPT_DIR}/.aws/credentials")"
    fi
    if [[ -f "${SCRIPT_DIR}/.aws/config" ]]; then
      export AWS_CONFIG_FILE="$(cygpath -w "${SCRIPT_DIR}/.aws/config")"
    fi
    ;;
esac

bootstrap_path() {
  local candidates=(
    "${SCRIPT_DIR}/.tools/jq"
    "/c/Program Files/Amazon/AWSCLIV2"
    "/c/Users/lenovo/AppData/Local/Programs/Python/Python311"
    "/c/Users/lenovo/AppData/Local/Programs/Python/Python311/Scripts"
  )
  local dir
  for dir in "${candidates[@]}"; do
    [[ -d "$dir" ]] || continue
    case ":$PATH:" in
      *":$dir:"*) ;;
      *) PATH="${PATH}:$dir" ;;
    esac
  done
}

bootstrap_path

if ! command -v python3 >/dev/null 2>&1 && command -v python >/dev/null 2>&1; then
  python3() {
    python "$@"
  }
fi

REGION="${REGION:-ap-northeast-2}"
OUTPUT_DIR="${OUTPUT_DIR:-./output}"
PERIOD_SECONDS="${PERIOD_SECONDS:-3600}"

RUN_DATE="$(date +"%Y%m%d_%H%M%S")"
END_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
START_UTC="$(date -u -d '7 days ago' +"%Y-%m-%dT%H:%M:%SZ")"

BASE_DIR="${OUTPUT_DIR}/weekly_metrics_${RUN_DATE}"
RAW_DIR="${BASE_DIR}/raw"
ERR_DIR="${BASE_DIR}/errors"
ECS_LOG_DIR="${BASE_DIR}/ecs_logs"

mkdir -p "${RAW_DIR}" "${ERR_DIR}" "${ECS_LOG_DIR}"

REPORT_MD="${BASE_DIR}/weekly_report.md"
GRAFANA_CSV="${BASE_DIR}/grafana_metrics.csv"
STATUS_LOG="${BASE_DIR}/collection_status.log"
ECS_DIAG_MD="${BASE_DIR}/ecs_taskcount_diagnostics.md"
ECS_LOG_INDEX_MD="${BASE_DIR}/ecs_log_collection.md"

ECS_LOGS_ENABLED="${ECS_LOGS_ENABLED:-true}"
ECS_LOGS_LIMIT="${ECS_LOGS_LIMIT:-200}"
ECS_LOGS_FILTER="${ECS_LOGS_FILTER:-ERROR|Exception|Traceback|timeout|OOM|ConnectException|5XX}"
ECS_LOGS_POLL_MAX="${ECS_LOGS_POLL_MAX:-60}"

require_command() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "[FATAL] command not found: $1" >&2
    exit 1
  }
}

require_command aws
require_command jq

: > "${STATUS_LOG}"
echo "timestamp,service,resource_type,resource_id,metric,stat,value,unit" > "${GRAFANA_CSV}"

log() {
  echo "[INFO] $*" | tee -a "${STATUS_LOG}"
}

warn() {
  echo "[WARN] $*" | tee -a "${STATUS_LOG}" >&2
}

metric_avg() {
  jq -r '([.Datapoints[]?.Average] | if length>0 then (add/length) else "n/a" end)' "$1"
}

metric_max() {
  jq -r '([.Datapoints[]?.Maximum] | if length>0 then max else "n/a" end)' "$1"
}

metric_min() {
  jq -r '([.Datapoints[]?.Minimum] | if length>0 then min else "n/a" end)' "$1"
}

metric_sum() {
  jq -r '([.Datapoints[]?.Sum] | if length>0 then add else "n/a" end)' "$1"
}

cw_get() {
  local namespace="$1"
  local metric_name="$2"
  local dimensions="$3"
  local statistics="$4"
  local outfile="$5"
  local errfile="$6"

  if aws cloudwatch get-metric-statistics \
    --region "$REGION" \
    --namespace "$namespace" \
    --metric-name "$metric_name" \
    --dimensions ${dimensions} \
    --statistics ${statistics} \
    --start-time "$START_UTC" \
    --end-time "$END_UTC" \
    --period "$PERIOD_SECONDS" \
    --output json > "$outfile" 2> "$errfile"; then
    :
  else
    echo '{"Datapoints":[]}' > "$outfile"
  fi
}

append_csv_points() {
  local file="$1"
  local service="$2"
  local resource_type="$3"
  local resource_id="$4"
  local metric="$5"
  local default_unit="$6"

  jq -r \
    --arg service "$service" \
    --arg resource_type "$resource_type" \
    --arg resource_id "$resource_id" \
    --arg metric "$metric" \
    --arg default_unit "$default_unit" '
      .Datapoints[]? as $p
      | [
          {stat:"Average", value:($p.Average // empty)},
          {stat:"Maximum", value:($p.Maximum // empty)},
          {stat:"Minimum", value:($p.Minimum // empty)},
          {stat:"Sum", value:($p.Sum // empty)}
        ]
      | .[]
      | select(.value != "")
      | [$p.Timestamp, $service, $resource_type, $resource_id, $metric, .stat, (.value|tostring), ($p.Unit // $default_unit)]
      | @csv
    ' "$file" >> "${GRAFANA_CSV}"
}

json_empty_logs_result() {
  cat <<'JSON'
{"results":[],"statistics":{"recordsMatched":0,"recordsScanned":0,"bytesScanned":0},"status":"Skipped"}
JSON
}

iso_to_epoch_utc() {
  local iso_ts="$1"

  if date -u -d "$iso_ts" +%s >/dev/null 2>&1; then
    date -u -d "$iso_ts" +%s
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$iso_ts" <<'PY'
import sys
from datetime import datetime, timezone
s = sys.argv[1]
dt = datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
print(int(dt.timestamp()))
PY
    return 0
  fi

  if command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "$ts = [DateTimeOffset]::ParseExact($args[0], 'yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal); $ts.ToUnixTimeSeconds()" --% "$iso_ts" | tr -d '\r'
    return 0
  fi

  echo '[FATAL] failed to convert ISO timestamp to epoch seconds' >&2
  return 1
}

sanitize_name() {
  echo "$1" | tr '/: ' '___' | tr -cd '[:alnum:]_.-'
}


cw_logs_insights_query() {
  local log_group="$1"
  local query_string="$2"
  local outfile="$3"
  local errfile="$4"
  local start_epoch="$5"
  local end_epoch="$6"
  local query_id=""
  local status=""

  if ! query_id=$(aws logs start-query \
    --region "$REGION" \
    --log-group-name "$log_group" \
    --start-time "$start_epoch" \
    --end-time "$end_epoch" \
    --query-string "$query_string" \
    --output json 2> "$errfile" | jq -r '.queryId // empty'); then
    json_empty_logs_result > "$outfile"
    return 1
  fi

  if [ -z "$query_id" ]; then
    json_empty_logs_result > "$outfile"
    return 1
  fi

  for ((i=1; i<=ECS_LOGS_POLL_MAX; i++)); do
    sleep 2
    if ! aws logs get-query-results \
      --region "$REGION" \
      --query-id "$query_id" \
      --output json > "$outfile" 2>> "$errfile"; then
      json_empty_logs_result > "$outfile"
      return 1
    fi

    status=$(jq -r '.status // empty' "$outfile")
    case "$status" in
      Complete)
        return 0
        ;;
      Failed|Cancelled|Timeout|Unknown)
        return 1
        ;;
    esac
  done

  return 1
}

collect_ecs_service_logs() {
  local cluster_name="$1"
  local service_name="$2"
  local desc_file="$3"
  local service_safe taskdef_arn taskdef_file containers_json start_epoch end_epoch

  service_safe="$(sanitize_name "${cluster_name}_${service_name}")"
  start_epoch="$(iso_to_epoch_utc "$START_UTC")"
  end_epoch="$(iso_to_epoch_utc "$END_UTC")"

  taskdef_arn=$(jq -r '.services[0].taskDefinition // empty' "$desc_file")
  if [ -z "$taskdef_arn" ]; then
    warn "ECS logs skip: task definition not found for ${cluster_name}/${service_name}"
    return 0
  fi

  taskdef_file="${RAW_DIR}/${service_safe}_taskdef.json"
  if ! aws ecs describe-task-definition \
    --task-definition "$taskdef_arn" \
    --region "$REGION" \
    --output json > "$taskdef_file" 2> "${ERR_DIR}/${service_safe}_taskdef.err"; then
    warn "ECS logs skip: failed to describe task definition for ${cluster_name}/${service_name}"
    return 0
  fi

  containers_json=$(jq -c '
    .taskDefinition.containerDefinitions[]?
    | select(.logConfiguration.logDriver == "awslogs")
    | {
        name: (.name // "container"),
        log_group: (.logConfiguration.options["awslogs-group"] // ""),
        stream_prefix: (.logConfiguration.options["awslogs-stream-prefix"] // "")
      }
  ' "$taskdef_file")

  if [ -z "$containers_json" ]; then
    warn "ECS logs skip: no awslogs container found for ${cluster_name}/${service_name}"
    return 0
  fi

  while IFS= read -r container; do
    [ -z "$container" ] && continue

    local container_name log_group stream_prefix container_safe outfile errfile query matched scanned bytes_scanned status
    container_name=$(jq -r '.name // "container"' <<< "$container")
    log_group=$(jq -r '.log_group // empty' <<< "$container")
    stream_prefix=$(jq -r '.stream_prefix // empty' <<< "$container")
    container_safe="$(sanitize_name "$container_name")"
    outfile="${ECS_LOG_DIR}/${service_safe}_${container_safe}_logs.json"
    errfile="${ERR_DIR}/${service_safe}_${container_safe}_logs.err"

    if [ -z "$log_group" ]; then
      json_empty_logs_result > "$outfile"
      continue
    fi

    query=$'fields @timestamp, @logStream, @message\n'
    if [ -n "$stream_prefix" ]; then
      query+="| filter strcontains(@logStream, \"${stream_prefix}/${container_name}/\")"
      query+=$'\n'
    fi
    if [ -n "$ECS_LOGS_FILTER" ]; then
      query+="| filter @message like /${ECS_LOGS_FILTER}/"
      query+=$'\n'
    fi
    query+=$'| sort @timestamp desc\n'
    query+="| limit ${ECS_LOGS_LIMIT}"

    if cw_logs_insights_query "$log_group" "$query" "$outfile" "$errfile" "$start_epoch" "$end_epoch"; then
      matched=$(jq -r '.statistics.recordsMatched // 0' "$outfile")
      scanned=$(jq -r '.statistics.recordsScanned // 0' "$outfile")
      bytes_scanned=$(jq -r '.statistics.bytesScanned // 0' "$outfile")
      status=$(jq -r '.status // "Complete"' "$outfile")
      echo "| ${cluster_name} | ${service_name} | ${container_name} | ${log_group} | ${status} | ${matched} | ${scanned} | ${bytes_scanned} | $(basename "$outfile") |" >> "$ECS_LOG_INDEX_MD"
      log "ECS logs collected: ${cluster_name}/${service_name}/${container_name} matched=${matched}"
    else
      json_empty_logs_result > "$outfile"
      echo "| ${cluster_name} | ${service_name} | ${container_name} | ${log_group} | Failed | 0 | 0 | 0 | $(basename "$outfile") |" >> "$ECS_LOG_INDEX_MD"
      warn "ECS logs failed: ${cluster_name}/${service_name}/${container_name}"
    fi
  done <<< "$containers_json" || true

  return 0
}

log "REGION=${REGION}"
log "START_UTC=${START_UTC}"
log "END_UTC=${END_UTC}"
log "BASE_DIR=${BASE_DIR}"

log "Discover EC2"
aws ec2 describe-instances \
  --region "$REGION" \
  --filters Name=instance-state-name,Values=running \
  --output json > "${RAW_DIR}/ec2_inventory.json"

mapfile -t EC2_IDS < <(
  jq -r '.Reservations[]?.Instances[]?.InstanceId' "${RAW_DIR}/ec2_inventory.json" | tr -d '\r'
)

log "Discover ECS"
aws ecs list-clusters --region "$REGION" --output json > "${RAW_DIR}/ecs_clusters.json"

mapfile -t ECS_CLUSTERS < <(
  jq -r '.clusterArns[]?' "${RAW_DIR}/ecs_clusters.json" | tr -d '\r'
)

log "Discover RDS"
aws rds describe-db-instances --region "$REGION" --output json > "${RAW_DIR}/rds_inventory.json"

mapfile -t RDS_IDS < <(
  jq -r '.DBInstances[]?.DBInstanceIdentifier' "${RAW_DIR}/rds_inventory.json" | tr -d '\r'
)

log "Discover ALB"
if aws elbv2 describe-load-balancers --region "$REGION" --output json > "${RAW_DIR}/elbv2_load_balancers.json" 2> "${ERR_DIR}/elbv2_load_balancers.err"; then
  :
else
  echo '{"LoadBalancers":[]}' > "${RAW_DIR}/elbv2_load_balancers.json"
fi

mapfile -t ALB_DIMS < <(
  jq -r '.LoadBalancers[]? | select(.Type=="application") | .LoadBalancerArn | split("loadbalancer/")[1]' "${RAW_DIR}/elbv2_load_balancers.json" | tr -d '\r'
)

{
  echo "# AWS Weekly Monitoring Report"
  echo
  echo "- Region: ${REGION}"
  echo "- Period: ${START_UTC} ~ ${END_UTC}"
  echo "- Generated At: $(date +"%Y-%m-%d %H:%M:%S %Z")"
  echo
  echo "## Discovery Summary"
  echo
  echo "- EC2 instances discovered: ${#EC2_IDS[@]}"
  echo "- ECS clusters discovered: ${#ECS_CLUSTERS[@]}"
  echo "- RDS instances discovered: ${#RDS_IDS[@]}"
  echo "- ALBs discovered: ${#ALB_DIMS[@]}"
  echo
} > "$REPORT_MD"

{
  echo "# ECS Log Collection"
  echo
  echo "- Region: ${REGION}"
  echo "- Period: ${START_UTC} ~ ${END_UTC}"
  echo "- Filter: ${ECS_LOGS_FILTER}"
  echo "- Limit per container: ${ECS_LOGS_LIMIT}"
  echo
  echo "| Cluster | Service | Container | LogGroup | Status | RecordsMatched | RecordsScanned | BytesScanned | Output File |"
  echo "|---|---|---|---|---|---:|---:|---:|---|"
} > "$ECS_LOG_INDEX_MD"

{
  echo "## EC2"
  echo "| Instance | CPU Avg | CPU Max | NetworkIn | NetworkOut |"
  echo "|---|---:|---:|---:|---:|"
} >> "$REPORT_MD"

if [ ${#EC2_IDS[@]} -eq 0 ]; then
  echo "| - | - | - | - | - |" >> "$REPORT_MD"
else
  for ID in "${EC2_IDS[@]}"; do
    CPU_FILE="${RAW_DIR}/${ID}_cpu.json"
    NETIN_FILE="${RAW_DIR}/${ID}_netin.json"
    NETOUT_FILE="${RAW_DIR}/${ID}_netout.json"

    cw_get "AWS/EC2" "CPUUtilization" "Name=InstanceId,Value=${ID}" "Average Maximum" "$CPU_FILE" "${ERR_DIR}/${ID}_cpu.err"
    cw_get "AWS/EC2" "NetworkIn" "Name=InstanceId,Value=${ID}" "Sum" "$NETIN_FILE" "${ERR_DIR}/${ID}_netin.err"
    cw_get "AWS/EC2" "NetworkOut" "Name=InstanceId,Value=${ID}" "Sum" "$NETOUT_FILE" "${ERR_DIR}/${ID}_netout.err"

    CPU_AVG=$(metric_avg "$CPU_FILE")
    CPU_MAX=$(metric_max "$CPU_FILE")
    NETIN=$(metric_sum "$NETIN_FILE")
    NETOUT=$(metric_sum "$NETOUT_FILE")

    echo "| $ID | $CPU_AVG | $CPU_MAX | $NETIN | $NETOUT |" >> "$REPORT_MD"

    append_csv_points "$CPU_FILE" "EC2" "ec2" "$ID" "CPUUtilization" "Percent"
    append_csv_points "$NETIN_FILE" "EC2" "ec2" "$ID" "NetworkIn" "Bytes"
    append_csv_points "$NETOUT_FILE" "EC2" "ec2" "$ID" "NetworkOut" "Bytes"
  done
fi

{
  echo
  echo "## ECS Services"
  echo "| Cluster | Service | CPU Avg | Memory Avg |"
  echo "|---|---|---:|---:|"
} >> "$REPORT_MD"

if [ ${#ECS_CLUSTERS[@]} -eq 0 ]; then
  echo "| - | - | - | - |" >> "$REPORT_MD"
else
  for CLUSTER_ARN in "${ECS_CLUSTERS[@]}"; do
    CLUSTER_NAME="${CLUSTER_ARN##*/}"

    aws ecs list-services \
      --cluster "$CLUSTER_NAME" \
      --region "$REGION" \
      --output json > "${RAW_DIR}/${CLUSTER_NAME}_services.json"

    mapfile -t SERVICES < <(
      jq -r '.serviceArns[]?' "${RAW_DIR}/${CLUSTER_NAME}_services.json" | tr -d '\r'
    )

    if [ ${#SERVICES[@]} -eq 0 ]; then
      warn "No services found in cluster ${CLUSTER_NAME}"
      continue
    fi

    for SVC_ARN in "${SERVICES[@]}"; do
      SERVICE_NAME="${SVC_ARN##*/}"
      SERVICE_SAFE="$(sanitize_name "${CLUSTER_NAME}_${SERVICE_NAME}")"
      DESC_FILE="${RAW_DIR}/${SERVICE_SAFE}_desc.json"

      if aws ecs describe-services \
        --cluster "$CLUSTER_NAME" \
        --services "$SERVICE_NAME" \
        --region "$REGION" \
        --output json > "$DESC_FILE" 2> "${ERR_DIR}/${SERVICE_SAFE}_desc.err"; then
        :
      else
        echo '{"services":[]}' > "$DESC_FILE"
      fi

      CPU_FILE="${RAW_DIR}/${CLUSTER_NAME}_${SERVICE_NAME}_cpu.json"
      MEM_FILE="${RAW_DIR}/${CLUSTER_NAME}_${SERVICE_NAME}_mem.json"

      cw_get "AWS/ECS" "CPUUtilization" \
        "Name=ClusterName,Value=${CLUSTER_NAME} Name=ServiceName,Value=${SERVICE_NAME}" \
        "Average Maximum" "$CPU_FILE" "${ERR_DIR}/${CLUSTER_NAME}_${SERVICE_NAME}_cpu.err"

      cw_get "AWS/ECS" "MemoryUtilization" \
        "Name=ClusterName,Value=${CLUSTER_NAME} Name=ServiceName,Value=${SERVICE_NAME}" \
        "Average Maximum" "$MEM_FILE" "${ERR_DIR}/${CLUSTER_NAME}_${SERVICE_NAME}_mem.err"

      CPU_AVG=$(metric_avg "$CPU_FILE")
      MEM_AVG=$(metric_avg "$MEM_FILE")

      echo "| $CLUSTER_NAME | $SERVICE_NAME | $CPU_AVG | $MEM_AVG |" >> "$REPORT_MD"

      append_csv_points "$CPU_FILE" "ECS" "ecs" "${CLUSTER_NAME}/${SERVICE_NAME}" "CPUUtilization" "Percent"
      append_csv_points "$MEM_FILE" "ECS" "ecs" "${CLUSTER_NAME}/${SERVICE_NAME}" "MemoryUtilization" "Percent"

      if [ "$ECS_LOGS_ENABLED" = "true" ]; then
        collect_ecs_service_logs "$CLUSTER_NAME" "$SERVICE_NAME" "$DESC_FILE"
      fi
    done
  done
fi

{
  echo
  echo "## RDS"
  echo "| DB Instance | CPU Avg | CPU Max | Connections Avg | FreeableMemory Min | FreeStorage Min | Rx Avg | Tx Avg |"
  echo "|---|---:|---:|---:|---:|---:|---:|---:|"
} >> "$REPORT_MD"

if [ ${#RDS_IDS[@]} -eq 0 ]; then
  echo "| - | - | - | - | - | - | - | - |" >> "$REPORT_MD"
else
  for DB_ID in "${RDS_IDS[@]}"; do
    CPU_FILE="${RAW_DIR}/${DB_ID}_rds_cpu.json"
    CONN_FILE="${RAW_DIR}/${DB_ID}_rds_connections.json"
    MEM_FILE="${RAW_DIR}/${DB_ID}_rds_freeable_memory.json"
    STG_FILE="${RAW_DIR}/${DB_ID}_rds_free_storage.json"
    RX_FILE="${RAW_DIR}/${DB_ID}_rds_network_rx.json"
    TX_FILE="${RAW_DIR}/${DB_ID}_rds_network_tx.json"

    cw_get "AWS/RDS" "CPUUtilization" "Name=DBInstanceIdentifier,Value=${DB_ID}" "Average Maximum" "$CPU_FILE" "${ERR_DIR}/${DB_ID}_rds_cpu.err"
    cw_get "AWS/RDS" "DatabaseConnections" "Name=DBInstanceIdentifier,Value=${DB_ID}" "Average Maximum" "$CONN_FILE" "${ERR_DIR}/${DB_ID}_rds_connections.err"
    cw_get "AWS/RDS" "FreeableMemory" "Name=DBInstanceIdentifier,Value=${DB_ID}" "Minimum" "$MEM_FILE" "${ERR_DIR}/${DB_ID}_rds_freeable_memory.err"
    cw_get "AWS/RDS" "FreeStorageSpace" "Name=DBInstanceIdentifier,Value=${DB_ID}" "Minimum" "$STG_FILE" "${ERR_DIR}/${DB_ID}_rds_free_storage.err"
    cw_get "AWS/RDS" "NetworkReceiveThroughput" "Name=DBInstanceIdentifier,Value=${DB_ID}" "Average Maximum" "$RX_FILE" "${ERR_DIR}/${DB_ID}_rds_network_rx.err"
    cw_get "AWS/RDS" "NetworkTransmitThroughput" "Name=DBInstanceIdentifier,Value=${DB_ID}" "Average Maximum" "$TX_FILE" "${ERR_DIR}/${DB_ID}_rds_network_tx.err"

    CPU_AVG=$(metric_avg "$CPU_FILE")
    CPU_MAX=$(metric_max "$CPU_FILE")
    CONN_AVG=$(metric_avg "$CONN_FILE")
    MEM_MIN=$(metric_min "$MEM_FILE")
    STG_MIN=$(metric_min "$STG_FILE")
    RX_AVG=$(metric_avg "$RX_FILE")
    TX_AVG=$(metric_avg "$TX_FILE")

    echo "| $DB_ID | $CPU_AVG | $CPU_MAX | $CONN_AVG | $MEM_MIN | $STG_MIN | $RX_AVG | $TX_AVG |" >> "$REPORT_MD"

    append_csv_points "$CPU_FILE" "RDS" "rds" "$DB_ID" "CPUUtilization" "Percent"
    append_csv_points "$CONN_FILE" "RDS" "rds" "$DB_ID" "DatabaseConnections" "Count"
    append_csv_points "$MEM_FILE" "RDS" "rds" "$DB_ID" "FreeableMemory" "Bytes"
    append_csv_points "$STG_FILE" "RDS" "rds" "$DB_ID" "FreeStorageSpace" "Bytes"
    append_csv_points "$RX_FILE" "RDS" "rds" "$DB_ID" "NetworkReceiveThroughput" "Bytes/Second"
    append_csv_points "$TX_FILE" "RDS" "rds" "$DB_ID" "NetworkTransmitThroughput" "Bytes/Second"
  done
fi

{
  echo
  echo "## ALB / Service SLA"
  echo "| LoadBalancer | RequestCount Sum | Response Avg | Response Max | ELB 5XX Sum | Target 5XX Sum |"
  echo "|---|---:|---:|---:|---:|---:|"
} >> "$REPORT_MD"

if [ ${#ALB_DIMS[@]} -eq 0 ]; then
  echo "| - | - | - | - | - | - |" >> "$REPORT_MD"
else
  for ALB_DIM in "${ALB_DIMS[@]}"; do
    SAFE_ALB="$(echo "$ALB_DIM" | tr '/' '_')"

    REQ_FILE="${RAW_DIR}/${SAFE_ALB}_alb_request_count.json"
    RESP_FILE="${RAW_DIR}/${SAFE_ALB}_alb_target_response_time.json"
    ELB5_FILE="${RAW_DIR}/${SAFE_ALB}_alb_elb_5xx.json"
    TGT5_FILE="${RAW_DIR}/${SAFE_ALB}_alb_target_5xx.json"

    cw_get "AWS/ApplicationELB" "RequestCount" "Name=LoadBalancer,Value=${ALB_DIM}" "Sum" "$REQ_FILE" "${ERR_DIR}/${SAFE_ALB}_alb_request_count.err"
    cw_get "AWS/ApplicationELB" "TargetResponseTime" "Name=LoadBalancer,Value=${ALB_DIM}" "Average Maximum" "$RESP_FILE" "${ERR_DIR}/${SAFE_ALB}_alb_target_response_time.err"
    cw_get "AWS/ApplicationELB" "HTTPCode_ELB_5XX_Count" "Name=LoadBalancer,Value=${ALB_DIM}" "Sum" "$ELB5_FILE" "${ERR_DIR}/${SAFE_ALB}_alb_elb_5xx.err"
    cw_get "AWS/ApplicationELB" "HTTPCode_Target_5XX_Count" "Name=LoadBalancer,Value=${ALB_DIM}" "Sum" "$TGT5_FILE" "${ERR_DIR}/${SAFE_ALB}_alb_target_5xx.err"

    REQ_SUM=$(metric_sum "$REQ_FILE")
    RESP_AVG=$(metric_avg "$RESP_FILE")
    RESP_MAX=$(metric_max "$RESP_FILE")
    ELB5_SUM=$(metric_sum "$ELB5_FILE")
    TGT5_SUM=$(metric_sum "$TGT5_FILE")

    echo "| $ALB_DIM | $REQ_SUM | $RESP_AVG | $RESP_MAX | $ELB5_SUM | $TGT5_SUM |" >> "$REPORT_MD"

    append_csv_points "$REQ_FILE" "ALB" "alb" "$ALB_DIM" "RequestCount" "Count"
    append_csv_points "$RESP_FILE" "ALB" "alb" "$ALB_DIM" "TargetResponseTime" "Seconds"
    append_csv_points "$ELB5_FILE" "ALB" "alb" "$ALB_DIM" "HTTPCode_ELB_5XX_Count" "Count"
    append_csv_points "$TGT5_FILE" "ALB" "alb" "$ALB_DIM" "HTTPCode_Target_5XX_Count" "Count"
  done
fi

log "ECS Task diagnostics"

{
  echo "# ECS Task Diagnostics"
  echo
  echo "- Region: ${REGION}"
  echo "- Period: ${START_UTC} ~ ${END_UTC}"
  echo "- Generated At: $(date +"%Y-%m-%d %H:%M:%S %Z")"
  echo
  echo "| Cluster | Service | Desired | Running | Pending | LaunchType | Scheduling |"
  echo "|---|---|---:|---:|---:|---|---|"
} > "$ECS_DIAG_MD"

if [ ${#ECS_CLUSTERS[@]} -eq 0 ]; then
  echo "| - | - | - | - | - | - | - |" >> "$ECS_DIAG_MD"
else
  for CLUSTER_ARN in "${ECS_CLUSTERS[@]}"; do
    CLUSTER_NAME="${CLUSTER_ARN##*/}"

    mapfile -t SERVICES < <(
      jq -r '.serviceArns[]?' "${RAW_DIR}/${CLUSTER_NAME}_services.json" | tr -d '\r'
    )

    for SVC_ARN in "${SERVICES[@]}"; do
      SERVICE_NAME="${SVC_ARN##*/}"
      SERVICE_SAFE="$(sanitize_name "${CLUSTER_NAME}_${SERVICE_NAME}")"
      DESC="${RAW_DIR}/${SERVICE_SAFE}_desc.json"

      if [ -s "$DESC" ]; then
        :
      elif aws ecs describe-services \
        --cluster "$CLUSTER_NAME" \
        --services "$SERVICE_NAME" \
        --region "$REGION" \
        --output json > "$DESC" 2> "${ERR_DIR}/${SERVICE_SAFE}_desc.err"; then
        :
      else
        echo '{"services":[]}' > "$DESC"
      fi

      DES=$(jq -r '.services[0].desiredCount // "n/a"' "$DESC")
      RUN=$(jq -r '.services[0].runningCount // "n/a"' "$DESC")
      PEN=$(jq -r '.services[0].pendingCount // "n/a"' "$DESC")
      LTYPE=$(jq -r '.services[0].launchType // .services[0].capacityProviderStrategy[0].capacityProvider // "n/a"' "$DESC")
      SCHED=$(jq -r '.services[0].schedulingStrategy // "n/a"' "$DESC")

      echo "| $CLUSTER_NAME | $SERVICE_NAME | $DES | $RUN | $PEN | $LTYPE | $SCHED |" >> "$ECS_DIAG_MD"
    done
  done
fi

{
  echo
  echo "## Output Files"
  echo
  echo "- Markdown report: \`weekly_report.md\`"
  echo "- ECS diagnostics: \`ecs_taskcount_diagnostics.md\`"
  echo "- ECS log collection: \`ecs_log_collection.md\`"
  echo "- ECS raw logs: \`ecs_logs/\`"
  echo "- Grafana CSV: \`grafana_metrics.csv\`"
  echo "- Status log: \`collection_status.log\`"
  echo "- Raw JSON: \`raw/\`"
  echo "- Error files: \`errors/\`"
} >> "$REPORT_MD"

log "DONE"
log "Report: $REPORT_MD"
log "ECS diagnostics: $ECS_DIAG_MD"
log "ECS log collection: $ECS_LOG_INDEX_MD"
log "ECS log dir: $ECS_LOG_DIR"
log "Grafana CSV: $GRAFANA_CSV"
