# DynamoDB (MiniStack em localhost:4566; na AWS, o serviço gerenciado).
#
#   chamadas     <- a Auditoria (consumer) faz upsert de cada chamada encerrada; a API da Auditoria lê daqui
#   auditoria-mensagens <- inbox da Auditoria (messageIds processados, na mesma transação do upsert)
#   media-nodes  <- cada nó de mídia publica um heartbeat a cada 5 s (portas livres, endereço, API de controle);
#                   a Central faz Scan e escolhe o nó com mais portas livres

resource "aws_dynamodb_table" "calls" {
  name         = var.calls_table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "call_id"

  attribute {
    name = "call_id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = !var.use_ministack
  }

  deletion_protection_enabled = !var.use_ministack
}

# Inbox da Auditoria: um item por messageId processado, gravado na MESMA transação (TransactWriteItems)
# que o item da chamada (R1). Global: o mesmo messageId em outra chamada também é detectado.
resource "aws_dynamodb_table" "inbox" {
  name         = var.inbox_table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "message_id"

  attribute {
    name = "message_id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = !var.use_ministack
  }

  deletion_protection_enabled = !var.use_ministack
}

resource "aws_dynamodb_table" "media_nodes" {
  name         = var.media_nodes_table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "node_id"

  attribute {
    name = "node_id"
    type = "S"
  }

  # Nó que morre sem se remover some sozinho. A Central não depende disso: ela já descarta
  # heartbeats mais velhos que media.stale_seconds (o TTL da AWS pode levar horas para apagar).
  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }
}

locals {
  # Chaves que services.<nome>.dynamodb_env pode citar
  dynamodb_tables = {
    chamadas              = aws_dynamodb_table.calls
    "auditoria-mensagens" = aws_dynamodb_table.inbox
    "media-nodes"         = aws_dynamodb_table.media_nodes
  }

  dynamodb_actions = {
    reader = [
      "dynamodb:GetItem",
      "dynamodb:BatchGetItem",
      "dynamodb:Query",
      "dynamodb:Scan",
      "dynamodb:DescribeTable",
    ]
    writer = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:ConditionCheckItem",
      "dynamodb:DescribeTable",
    ]
  }
}
