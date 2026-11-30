output "vpc_id" {
  value = aws_vpc.this.id
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "public_subnet_ids" {
  value = aws_subnet.public[*].id
}

output "ecs_cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "ecs_services" {
  description = "Serviço ECS, task definition e log group de cada serviço."
  value = {
    for name, svc in module.service : name => {
      service         = svc.service_name
      task_definition = svc.task_definition_arn
      log_group       = svc.log_group_name
      dns             = length(var.services[name].port_mappings) > 0 ? "${name}.${var.service_discovery_namespace}" : null
    }
  }
}

output "events_topic_arn" {
  description = "Tópico SNS do call.completed (a Central publica aqui; cada assinante recebe na sua fila)."
  value       = aws_sns_topic.events.arn
}

output "events_queue_url" {
  description = "Fila de cada assinante do tópico (como o Terraform enxerga)."
  value       = { for name, queue in aws_sqs_queue.events : name => queue.url }
}

output "events_queue_url_for_containers" {
  description = "URL da fila que cada container recebe em SQS_QUEUE_URL (só serviços que pedem 'url' em sqs_env)."
  value = {
    for name, v in local.sqs_values : name => v.url
    if contains(values(var.services[name].sqs_env), "url")
  }
}

output "service_urls" {
  description = "URLs HTTP injetadas via service_url_env (ex.: RAMAL_SERVICE_URL da Central)."
  value = {
    for name, svc in var.services : name => {
      for k, target in svc.service_url_env : k => local.service_urls[name][target]
    } if length(svc.service_url_env) > 0
  }
}

output "events_dlq_url" {
  value = { for name, queue in aws_sqs_queue.events_dlq : name => queue.url }
}

output "db_endpoint" {
  description = "Endpoint do RDS compartilhado."
  value       = aws_db_instance.main.endpoint
}

output "databases" {
  description = "Database e usuário de cada microsserviço no RDS compartilhado."
  value       = { for name, db in var.databases : name => "${db.username}@${db.db_name}" }
}

output "db_secret_arns" {
  value = { for name, secret in aws_secretsmanager_secret.db : name => secret.arn }
}

output "ecr_repositories" {
  value = { for name, repo in aws_ecr_repository.service : name => repo.repository_url }
}

output "dynamodb_tables" {
  description = "Tabelas DynamoDB: chamadas (Auditoria) e media-nodes (heartbeats dos nós de mídia)."
  value       = { for key, table in local.dynamodb_tables : key => table.name }
}

output "media_nodes" {
  description = "Nós de mídia: serviço ECS, faixa UDP e porta de controle (TCP) de cada um (vazio = desligado)."
  value = {
    for name, node in local.media_nodes : name => {
      service      = module.media[name].service_name
      udp_ports    = "${node.port_min}-${node.port_max}"
      calls        = floor((node.port_max - node.port_min + 1) / 4)
      control_port = node.port_min
      network_mode = local.media_network_mode
    }
  }
}

output "lan_ip" {
  description = "IP anunciado aos softphones (null = modo padrão, tudo em awsvpc). Os scripts de demo/ reaplicam com ele."
  value       = var.lan_ip
}

output "demo" {
  description = "Botões de falha ligados agora (vazio = sistema normal)."
  value       = { for k, v in var.demo : k => v if v != null && v != 0 }
}

output "sip_nlb_dns_name" {
  description = "Endereço público para os ramais SIP (só com enable_sip_nlb = true)."
  value       = try(aws_lb.sip[0].dns_name, null)
}
