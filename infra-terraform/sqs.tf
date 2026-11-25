# Central --(call.completed, via outbox)--> SQS chamadas-encerradas --> Auditoria (upsert no DynamoDB chamadas)
# Mesma configuração que os dois serviços combinaram: visibilidade 120 s, DLQ após 5 recebimentos.

resource "aws_sqs_queue" "events_dlq" {
  name                      = "${var.events_queue_name}-dlq"
  message_retention_seconds = 1209600 # 14 dias
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "events" {
  name                       = var.events_queue_name
  visibility_timeout_seconds = var.events_visibility_timeout
  message_retention_seconds  = 345600 # 4 dias
  receive_wait_time_seconds  = 20     # long polling (o consumidor já pede 20 s)
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.events_dlq.arn
    maxReceiveCount     = var.events_max_receive_count
  })
}

resource "aws_sqs_queue_redrive_allow_policy" "events_dlq" {
  queue_url = aws_sqs_queue.events_dlq.id

  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.events.arn]
  })
}
