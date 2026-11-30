data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

########################################
# Execution role (usada pelo agente do ECS: pull de imagem, logs, secrets)
########################################

resource "aws_iam_role" "execution" {
  name               = "${local.name}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "execution" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "EcrPull"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchGetImage",
    ]
    resources = [for repo in aws_ecr_repository.service : repo.arn]
  }

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:aws:logs:*:*:log-group:/ecs/${local.name}/*"]
  }

  statement {
    sid     = "AppSecrets"
    actions = ["secretsmanager:GetSecretValue"]
    resources = concat(
      [for secret in aws_secretsmanager_secret.db : secret.arn],
      [aws_secretsmanager_secret.db_master.arn, aws_secretsmanager_secret.app.arn],
    )
  }
}

resource "aws_iam_role_policy" "execution" {
  name   = "ecs-execution"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution.json
}

########################################
# Permissões de cada task (o que o código do serviço pode fazer)
########################################

locals {
  sqs_actions = {
    producer = [
      "sqs:SendMessage",
      "sqs:GetQueueUrl",
      "sqs:GetQueueAttributes",
    ]
    consumer = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:ChangeMessageVisibility",
      "sqs:GetQueueUrl",
      "sqs:GetQueueAttributes",
    ]
  }
}

locals {
  # Serviços que precisam de policy na task role: usam a fila, o DynamoDB e/ou alocam áudio nos nós de mídia
  task_policy_services = {
    for name, svc in var.services : name => svc
    if svc.sqs_role != "none" || svc.dynamodb_role != "none" || contains(local.media_allocators, name) || contains(local.ramal_scalers, name)
  }
}

data "aws_iam_policy_document" "task" {
  for_each = local.task_policy_services

  dynamic "statement" {
    for_each = each.value.sqs_role != "none" ? [1] : []

    content {
      sid       = "EventsQueue"
      actions   = local.sqs_actions[each.value.sqs_role]
      resources = [aws_sqs_queue.events[each.value.events_queue].arn]
    }
  }

  # Produtor: publica o call.completed uma vez no tópico (o SNS entrega uma cópia para cada fila assinante)
  dynamic "statement" {
    for_each = each.value.sqs_role == "producer" ? [1] : []

    content {
      sid       = "EventsTopic"
      actions   = ["sns:Publish"]
      resources = [aws_sns_topic.events.arn]
    }
  }

  # Tabelas citadas em dynamodb_env (ex.: a Auditoria grava/lê a tabela chamadas)
  dynamic "statement" {
    for_each = each.value.dynamodb_role != "none" ? [1] : []

    content {
      sid     = "DynamoTables"
      actions = local.dynamodb_actions[each.value.dynamodb_role]
      resources = distinct([
        for field in values(each.value.dynamodb_env) : local.dynamodb_tables[field].arn if field != "endpoint"
      ])
    }
  }

  # Central: escala o serviço de Ramal pela demanda (só esse serviço, só ler e mudar o desiredCount)
  dynamic "statement" {
    for_each = contains(local.ramal_scalers, each.key) ? [1] : []

    content {
      sid       = "ScaleRamal"
      actions   = ["ecs:DescribeServices", "ecs:UpdateService"]
      resources = ["arn:aws:ecs:${var.aws_region}:*:service/${aws_ecs_cluster.this.name}/${var.ramal_scaling.service}"]
    }
  }

  # Central: Scan nos heartbeats para escolher o nó de mídia com mais portas livres
  dynamic "statement" {
    for_each = contains(local.media_allocators, each.key) ? [1] : []

    content {
      sid       = "MediaNodesScan"
      actions   = ["dynamodb:Scan", "dynamodb:DescribeTable"]
      resources = [aws_dynamodb_table.media_nodes.arn]
    }
  }
}
