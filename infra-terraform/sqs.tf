locals {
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
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "events" {
  for_each = local.event_subscribers

  name                       = each.value
  visibility_timeout_seconds = var.events_visibility_timeout
  message_retention_seconds  = 345600
  receive_wait_time_seconds  = 20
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
