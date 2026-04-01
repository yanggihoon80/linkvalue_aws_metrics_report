#!/usr/bin/env bash
set -euo pipefail

# 사용 예시:
# ./scripts/get_ecs_logs.sh \
#   --region ap-northeast-2 \
#   --cluster my-ecs-cluster \
#   --service my-api-service \
#   --start "2026-03-10 00:00:00" \
#   --end   "2026-03-10 23:59:59" \
#   --filter "ERROR|Exception|Traceback" \
#   --limit 1000 \
#   --output ./output/ecs_logs_20260310.json

REGION=""
CLUSTER=""
SERVICE=""
START_TIME=""
END_TIME=""
FILTER_PATTERN=""
LIMIT="1000"
OUTPUT_FILE="ecs_logs.json"

usage() {
  cat <<EOF
Usage:
  $0 --region REGION --cluster CLUSTER --service SERVICE --start "YYYY-MM-DD HH:MM:SS" --end "YYYY-MM-DD HH:MM:SS" [--filter "ERROR|Exception"] [--limit 1000] [--output file.json]

Required:
  --region    AWS region
  --cluster   ECS cluster name
  --service   ECS service name
  --start     Start time, local format: "YYYY-MM-DD HH:MM:SS"
  --end       End time, local format: "YYYY-MM-DD HH:MM:SS"

Optional:
  --filter    Logs Insights regex-like filter text
  --limit     Max rows (default: 1000)
  --output    Output file path (default: ecs_logs.json)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region) REGION="$2"; shift 2 ;;
    --cluster) CLUSTER="$2"; shift 2 ;;
    --service) SERVICE="$2"; shift 2 ;;
    --start) START_TIME="$2"; shift 2 ;;
    --end) END_TIME="$2"; shift 2 ;;
    --filter) FILTER_PATTERN="$2"; shift 2 ;;
    --limit) LIMIT="$2"; shift 2 ;;
    --output) OUTPUT_FILE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ERR] Unknown arg: $1"; usage; exit 1 ;;
  esac
done

if [[ -z "$REGION" || -z "$CLUSTER" || -z "$SERVICE" || -z "$START_TIME" || -z "$END_TIME" ]]; then
  echo "[ERR] Missing required arguments"
  usage
  exit 1
fi

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "[ERR] Required command not found: $1"
    exit 1
  }
}

require_cmd aws
require_cmd jq
require_cmd python3

to_epoch() {
  python3 - <<PY
from datetime import datetime
s = """$1"""
dt = datetime.strptime(s, "%Y-%m-%d %H:%M:%S")
print(int(dt.timestamp()))
PY
}

START_EPOCH=$(to_epoch "$START_TIME")
END_EPOCH=$(to_epoch "$END_TIME")

echo "[INFO] REGION=$REGION"
echo "[INFO] CLUSTER=$CLUSTER"
echo "[INFO] SERVICE=$SERVICE"
echo "[INFO] START=$START_TIME ($START_EPOCH)"
echo "[INFO] END=$END_TIME ($END_EPOCH)"

SERVICE_JSON=$(aws ecs describe-services \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --services "$SERVICE" \
  --output json)

TASK_DEF_ARN=$(echo "$SERVICE_JSON" | jq -r '.services[0].taskDefinition')

if [[ "$TASK_DEF_ARN" == "null" || -z "$TASK_DEF_ARN" ]]; then
  echo "[ERR] Could not resolve task definition from ECS service"
  exit 1
fi

echo "[INFO] TASK_DEF_ARN=$TASK_DEF_ARN"

TASK_DEF_JSON=$(aws ecs describe-task-definition \
  --region "$REGION" \
  --task-definition "$TASK_DEF_ARN" \
  --output json)

LOG_GROUP=$(echo "$TASK_DEF_JSON" | jq -r '
  .taskDefinition.containerDefinitions[0].logConfiguration.options["awslogs-group"] // empty
')

LOG_PREFIX=$(echo "$TASK_DEF_JSON" | jq -r '
  .taskDefinition.containerDefinitions[0].logConfiguration.options["awslogs-stream-prefix"] // empty
')

CONTAINER_NAME=$(echo "$TASK_DEF_JSON" | jq -r '
  .taskDefinition.containerDefinitions[0].name // empty
')

if [[ -z "$LOG_GROUP" ]]; then
  echo "[ERR] awslogs-group not found in task definition"
  exit 1
fi

echo "[INFO] LOG_GROUP=$LOG_GROUP"
echo "[INFO] LOG_PREFIX=$LOG_PREFIX"
echo "[INFO] CONTAINER_NAME=$CONTAINER_NAME"

TASK_ARNS=$(aws ecs list-tasks \
  --region "$REGION" \
  --cluster "$CLUSTER" \
  --service-name "$SERVICE" \
  --desired-status RUNNING \
  --output json | jq -r '.taskArns[]?')

TASK_IDS=()
while IFS= read -r arn; do
  [[ -z "$arn" ]] && continue
  TASK_IDS+=("${arn##*/}")
done <<< "$TASK_ARNS"

echo "[INFO] RUNNING_TASK_COUNT=${#TASK_IDS[@]}"

# Logs Insights 쿼리 작성
# 필터가 있으면 @message 대상으로 like /.../ 적용
QUERY='fields @timestamp, @logStream, @message
| sort @timestamp desc'

if [[ -n "$FILTER_PATTERN" ]]; then
  QUERY="$QUERY
| filter @message like /$FILTER_PATTERN/"
fi

# task id가 있으면 해당 service task stream만 대상으로 좁힌다.
# awslogs-stream-prefix 사용 시 stream 형식: prefix/container-name/task-id
if [[ ${#TASK_IDS[@]} -gt 0 && -n "$LOG_PREFIX" && -n "$CONTAINER_NAME" ]]; then
  STREAM_FILTER=""
  for tid in "${TASK_IDS[@]}"; do
    if [[ -n "$STREAM_FILTER" ]]; then
      STREAM_FILTER="$STREAM_FILTER or "
    fi
    STREAM_FILTER="${STREAM_FILTER}@logStream = \"$LOG_PREFIX/$CONTAINER_NAME/$tid\""
  done

  QUERY='fields @timestamp, @logStream, @message
| filter '"$STREAM_FILTER"'
| sort @timestamp desc'

  if [[ -n "$FILTER_PATTERN" ]]; then
    QUERY="$QUERY
| filter @message like /$FILTER_PATTERN/"
  fi
fi

QUERY="$QUERY
| limit $LIMIT"

echo "[INFO] Logs Insights query:"
echo "--------------------------------------------------"
echo "$QUERY"
echo "--------------------------------------------------"

QUERY_ID=$(aws logs start-query \
  --region "$REGION" \
  --log-group-name "$LOG_GROUP" \
  --start-time "$START_EPOCH" \
  --end-time "$END_EPOCH" \
  --query-string "$QUERY" \
  --output json | jq -r '.queryId')

if [[ -z "$QUERY_ID" || "$QUERY_ID" == "null" ]]; then
  echo "[ERR] Failed to start Logs Insights query"
  exit 1
fi

echo "[INFO] QUERY_ID=$QUERY_ID"

STATUS="Scheduled"
for _ in {1..60}; do
  sleep 2
  STATUS=$(aws logs get-query-results \
    --region "$REGION" \
    --query-id "$QUERY_ID" \
    --output json | jq -r '.status')

  echo "[INFO] QUERY_STATUS=$STATUS"

  if [[ "$STATUS" == "Complete" ]]; then
    break
  fi

  if [[ "$STATUS" == "Failed" || "$STATUS" == "Cancelled" || "$STATUS" == "Timeout" || "$STATUS" == "Unknown" ]]; then
    echo "[ERR] Query ended with status=$STATUS"
    exit 1
  fi
done

if [[ "$STATUS" != "Complete" ]]; then
  echo "[ERR] Query did not complete in time"
  exit 1
fi

aws logs get-query-results \
  --region "$REGION" \
  --query-id "$QUERY_ID" \
  --output json > "$OUTPUT_FILE"

echo "[OK] Saved: $OUTPUT_FILE"
