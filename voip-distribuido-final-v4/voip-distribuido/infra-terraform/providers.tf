# use_ministack = true  -> todas as chamadas vão para o MiniStack (http://localhost:4566)
# use_ministack = false -> o mesmo código sobe na AWS de verdade, com as suas credenciais
provider "aws" {
  region = var.aws_region

  access_key = var.use_ministack ? "test" : null
  secret_key = var.use_ministack ? "test" : null

  skip_credentials_validation = var.use_ministack
  skip_metadata_api_check     = var.use_ministack
  skip_requesting_account_id  = var.use_ministack

  dynamic "endpoints" {
    for_each = var.use_ministack ? [var.ministack_endpoint] : []

    content {
      cloudwatch       = endpoints.value
      dynamodb         = endpoints.value
      ec2              = endpoints.value
      ecr              = endpoints.value
      ecs              = endpoints.value
      elbv2            = endpoints.value
      iam              = endpoints.value
      logs             = endpoints.value
      rds              = endpoints.value
      secretsmanager   = endpoints.value
      servicediscovery = endpoints.value
      sns              = endpoints.value
      sqs              = endpoints.value
      ssm              = endpoints.value
      sts              = endpoints.value
    }
  }

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
