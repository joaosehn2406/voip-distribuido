#!/bin/sh
# Cria a fila de eventos e a DLQ (nunca à mão). Idempotente.
# Alinhar nomes e maxReceiveCount com o consumidor da Auditoria.
set -e
Q="${SQS_QUEUE_NAME:-call-completed}"

until aws sqs list-queues >/dev/null 2>&1; do echo "aguardando MiniStack..."; sleep 2; done

aws sqs create-queue --queue-name "${Q}-dlq" >/dev/null
DLQ_URL=$(aws sqs get-queue-url --queue-name "${Q}-dlq" --query QueueUrl --output text)
DLQ_ARN=$(aws sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names QueueArn --query Attributes.QueueArn --output text)

aws sqs create-queue --queue-name "$Q" --attributes "{\"VisibilityTimeout\":\"120\",\"RedrivePolicy\":\"{\\\"deadLetterTargetArn\\\":\\\"$DLQ_ARN\\\",\\\"maxReceiveCount\\\":\\\"5\\\"}\"}" >/dev/null
echo "filas prontas: $Q / ${Q}-dlq"
