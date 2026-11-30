#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
project="auditoria-demo-$(date +%s)-$$"
compose=(docker compose -p "$project" -f compose.yaml -f compose.demo.yaml)
cleanup() { "${compose[@]}" down -v --remove-orphans; }
trap cleanup EXIT

"${compose[@]}" up -d ministack aws-setup consumer
"${compose[@]}" stop ministack
sleep 25
"${compose[@]}" logs consumer | grep -q 'SQS receive failed'
"${compose[@]}" up -d --wait ministack
# O MiniStack deste compose não guarda estado: fila e tabela são recriadas depois da volta
"${compose[@]}" run --rm --no-deps aws-setup
"${compose[@]}" run --rm --no-deps aws-setup bundle exec ruby scripts/local_sqs.rb publish
for attempt in $(seq 1 45); do
  if "${compose[@]}" exec -T consumer bundle exec ruby scripts/local_dynamodb.rb show call-20261120-001 >/dev/null 2>&1; then
    "${compose[@]}" logs consumer | grep 'SQS message processed'
    echo 'F6: broker stopped and restarted; consumer recovered automatically and persisted one call: OK'
    exit 0
  fi
  sleep 2
done
echo 'F6: timed out waiting for recovery' >&2
exit 1
