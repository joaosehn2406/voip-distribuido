# Evento call.completed: publicado UMA vez e consumido por DOIS serviços (fanout).
#
#   Central --(outbox)--> SNS chamadas-encerradas --+--> SQS chamadas-encerradas        --> Auditoria (upsert no DynamoDB chamadas)
#                                                   +--> SQS ramal-chamadas-encerradas  --> Ramal (libera a sessão + estatísticas)
#
# Cada assinante tem a sua fila (cópia própria de cada evento, ritmo e falhas independentes) e a sua DLQ.
# Raw delivery: o corpo da mensagem SQS é o próprio envelope call.completed, sem o embrulho do SNS.
# Visibilidade 120 s e DLQ após 5 recebimentos, como os dois serviços combinaram.

locals {
  # assinante => nome da fila. A da Auditoria mantém o nome antigo (scripts e documentação usam).
  event_subscribers = {
    auditoria = var.events_queue_name
    ramal     = "ramal-${var.events_queue_name}"
  }
}

resource "aws_sns_topic" "events" {
  name = var.events_topic_name
}

resource "aws_sqs_queue" "events_dlq" {
  for_each = local.event_subscribers

  name                      = "${each.value}-dlq"
  message_retention_seconds = 1209600 # 14 dias
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "events" {
  for_each = local.event_subscribers

  name                       = each.value
  visibility_timeout_seconds = var.events_visibility_timeout
  message_retention_seconds  = 345600 # 4 dias
  receive_wait_time_seconds  = 20     # long polling (os consumidores já pedem 20 s)
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.events_dlq[each.key].arn
    maxReceiveCount     = var.events_max_receive_count
  })
}

resource "aws_sqs_queue_redrive_allow_policy" "events_dlq" {
  for_each = local.event_subscribers

  queue_url = aws_sqs_queue.events_dlq[each.key].id

  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.events[each.key].arn]
  })
}

# Só o tópico pode entregar na fila (na AWS real, sem isto o SNS não consegue publicar nela)
data "aws_iam_policy_document" "events_queue" {
  for_each = local.event_subscribers

  statement {
    sid       = "FromEventsTopic"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.events[each.key].arn]

    principals {
      type        = "Service"
      identifiers = ["sns.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_sns_topic.events.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "events" {
  for_each = local.event_subscribers

  queue_url = aws_sqs_queue.events[each.key].id
  policy    = data.aws_iam_policy_document.events_queue[each.key].json
}

resource "aws_sns_topic_subscription" "events" {
  for_each = local.event_subscribers

  topic_arn            = aws_sns_topic.events.arn
  protocol             = "sqs"
  endpoint             = aws_sqs_queue.events[each.key].arn
  raw_message_delivery = true

  depends_on = [aws_sqs_queue_policy.events]
}

# Ambientes criados antes do fanout tinham uma fila só (a da Auditoria): o Terraform a reaproveita.
moved {
  from = aws_sqs_queue.events
  to   = aws_sqs_queue.events["auditoria"]
}

moved {
  from = aws_sqs_queue.events_dlq
  to   = aws_sqs_queue.events_dlq["auditoria"]
}

moved {
  from = aws_sqs_queue_redrive_allow_policy.events_dlq
  to   = aws_sqs_queue_redrive_allow_policy.events_dlq["auditoria"]
}
