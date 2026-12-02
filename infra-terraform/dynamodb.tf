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

  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }
}

locals {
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
