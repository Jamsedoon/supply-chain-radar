#!/usr/bin/env zsh
# Runs the one-off psql checker task (radar-restore-verify) against one database
# and prints what it found. The database stays private: the task runs inside the
# VPC with the app security group, the only thing the DB accepts connections from.
#
# Usage:  zsh scripts/restore-drill/run-verify.sh <db-host>
# Needs these exported first: SUBNETS, APP_SG, RESTORE_TIME (see docs/runbook.md).
set -euo pipefail
export AWS_PAGER=""

HOST="${1:?give the database host as the first argument}"
: "${SUBNETS:?SUBNETS is not set}" "${APP_SG:?APP_SG is not set}" "${RESTORE_TIME:?RESTORE_TIME is not set}"

OVERRIDES=$(printf '{"containerOverrides":[{"name":"psql","environment":[{"name":"PGHOST","value":"%s"},{"name":"RESTORE_TIME","value":"%s"}]}]}' "$HOST" "$RESTORE_TIME")

ARN=$(aws ecs run-task --cluster radar --launch-type FARGATE \
  --task-definition radar-restore-verify \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$APP_SG],assignPublicIp=ENABLED}" \
  --overrides "$OVERRIDES" \
  --query 'tasks[0].taskArn' --output text)
echo "started task: ${ARN##*/}  (waiting for it to finish...)"

aws ecs wait tasks-stopped --cluster radar --tasks "$ARN"
echo "exit code and stop reason:"
aws ecs describe-tasks --cluster radar --tasks "$ARN" \
  --query 'tasks[0].[containers[0].exitCode,stoppedReason]' --output text

echo "----- checker output -----"
aws logs get-log-events --log-group-name /ecs/radar/api \
  --log-stream-name "restore-verify/psql/${ARN##*/}" \
  --query 'events[*].[message]' --output text
