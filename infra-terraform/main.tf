data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name = "${var.project}-${var.environment}"

  services = {
    for name, svc in local.services_with_demo : name => (
      var.lan_ip != null && name == var.sip_entry_service
      ? merge(svc, { network_mode = "host", environment = merge(svc.environment, { SIP_PUBLIC_HOST = var.lan_ip }) })
      : svc
    )
  }
  azs = slice(data.aws_availability_zones.available.names, 0, var.az_count)

  service_listen_ports = {
    for name, svc in var.services : name => [
      for pm in svc.port_mappings : {
        key      = "${pm.container_port}/${pm.protocol}"
        from     = pm.container_port
        to       = pm.container_port
        protocol = pm.protocol
      }
    ]
  }

  ministack_env = {
    AWS_ACCESS_KEY_ID     = "test"
    AWS_SECRET_ACCESS_KEY = "test"
  }

  ministack_endpoint_for = {
    for name, svc in local.services :
    name => trimsuffix(svc.network_mode == "host" ? var.ministack_endpoint : var.ministack_internal_endpoint, "/")
  }

  sqs_values = {
    for name, svc in var.services : name => {
      name      = aws_sqs_queue.events[svc.events_queue].name
      url       = var.use_ministack ? replace(aws_sqs_queue.events[svc.events_queue].url, "/^https?://[^/]+/", local.ministack_endpoint_for[name]) : aws_sqs_queue.events[svc.events_queue].url
      endpoint  = local.ministack_endpoint_for[name]
      topic_arn = aws_sns_topic.events.arn
    }
  }

  http_targets = toset(flatten([for svc in values(var.services) : values(svc.service_url_env)]))
  http_target_port = {
    for target in local.http_targets :
    target => [for pm in var.services[target].port_mappings : pm.container_port if pm.protocol == "tcp"][0]
  }

  service_urls = {
    for name, svc in var.services : name => {
      for target in local.http_targets : target => (
        var.use_ministack
        ? "${local.ministack_endpoint_for[name]}/_alb/${aws_lb.internal[target].name}"
        : "http://${target}.${var.service_discovery_namespace}:${local.http_target_port[target]}"
      )
    }
  }

  ramal_scalers = var.ramal_scaling.enabled ? toset(var.ramal_scaling.scalers) : toset([])
  ramal_scaler_env = {
    RAMAL_SCALER_ENABLED          = "true"
    RAMAL_SCALER_CLUSTER          = aws_ecs_cluster.this.name
    RAMAL_SCALER_SERVICE          = var.ramal_scaling.service
    RAMAL_SCALER_MIN              = tostring(var.ramal_scaling.min)
    RAMAL_SCALER_MAX              = tostring(var.ramal_scaling.max)
    RAMAL_SCALER_CALLS_PER_TASK   = tostring(var.ramal_scaling.calls_per_task)
    RAMAL_SCALER_SCALE_IN_SECONDS = tostring(var.ramal_scaling.scale_in_seconds)
  }

  db_secret_arns = { for name, version in aws_secretsmanager_secret_version.db : name => version.secret_arn }
  app_secret_arn = aws_secretsmanager_secret_version.app.secret_arn

  repositories = toset(concat(
    [for name, svc in var.services : coalesce(svc.repository, name)],
    var.media.enabled ? ["audio-relay"] : [],
  ))

  dynamodb_values = {
    for name, svc in var.services : name => merge(
      { for key, table in local.dynamodb_tables : key => table.name },
      { endpoint = local.ministack_endpoint_for[name] },
    )
  }
}

resource "terraform_data" "validate_services" {
  lifecycle {
    precondition {
      condition     = alltrue([for svc in values(var.services) : svc.database == null || contains(keys(var.databases), svc.database)])
      error_message = "services.<nome>.database precisa ser uma chave de var.databases."
    }
    precondition {
      condition     = alltrue([for svc in values(var.services) : contains(keys(local.event_subscribers), svc.events_queue)])
      error_message = "services.<nome>.events_queue precisa ser um assinante do tópico (auditoria ou ramal)."
    }
  }
}

resource "aws_ecs_cluster" "this" {
  name = "${local.name}-cluster"
}

resource "aws_service_discovery_private_dns_namespace" "this" {
  name        = var.service_discovery_namespace
  description = "DNS interno dos servicos (ex.: auditoria.${var.service_discovery_namespace})"
  vpc         = aws_vpc.this.id
}

module "service" {
  source   = "./modules/ecs-service"
  for_each = local.services

  name        = each.key
  name_prefix = local.name
  aws_region  = var.aws_region

  cluster_arn        = aws_ecs_cluster.this.arn
  subnet_ids         = aws_subnet.private[*].id
  security_group_id  = aws_security_group.service[each.key].id
  execution_role_arn = aws_iam_role.execution.arn

  image            = coalesce(each.value.image, "${aws_ecr_repository.service[coalesce(each.value.repository, each.key)].repository_url}:latest")
  cpu              = each.value.cpu
  memory           = each.value.memory
  desired_count    = each.value.desired_count
  network_mode     = each.value.network_mode
  cpu_architecture = var.cpu_architecture
  command          = each.value.command
  stop_timeout     = each.value.stop_timeout
  port_mappings    = each.value.port_mappings
  health_check     = each.value.health_check
  ministack_compat = var.use_ministack
  single_instance  = each.value.single_instance

  environment = merge(
    { AWS_REGION = var.aws_region },
    { for k, v in local.ministack_env : k => v if var.use_ministack },
    { for k, field in each.value.sqs_env : k => local.sqs_values[each.key][field] if field != "endpoint" || var.use_ministack },
    { for k, field in each.value.dynamodb_env : k => local.dynamodb_values[each.key][field] if field != "endpoint" || var.use_ministack },
    { for k, target in each.value.service_url_env : k => local.service_urls[each.key][target] },
    contains(local.media_allocators, each.key) ? local.media_env : {},
    contains(local.ramal_scalers, each.key) ? local.ramal_scaler_env : {},
    each.value.environment,
  )

  secrets = merge(
    { for k, field in each.value.database_env : k => "${local.db_secret_arns[each.value.database]}:${field}::" },
    { for k in each.value.generated_secrets : k => "${local.app_secret_arn}:${k}::" },
  )

  init_container = each.value.database == null ? null : {
    name    = "db-init"
    image   = var.db_init_image
    command = ["sh", "-c", file("${path.module}/scripts/db-init.sh")]
    environment = {
      DB_HOST  = aws_db_instance.main.address
      DB_PORT  = tostring(aws_db_instance.main.port)
      APP_DB   = try(var.databases[each.value.database].db_name, "")
      APP_USER = try(var.databases[each.value.database].username, "")
    }
    secrets = {
      MASTER_USER     = "${aws_secretsmanager_secret_version.db_master.secret_arn}:username::"
      MASTER_PASSWORD = "${aws_secretsmanager_secret_version.db_master.secret_arn}:password::"
      APP_PASSWORD    = "${try(local.db_secret_arns[each.value.database], "")}:password::"
    }
  }

  attach_task_policy    = contains(keys(local.task_policy_services), each.key)
  task_role_policy_json = try(data.aws_iam_policy_document.task[each.key].json, null)

  enable_service_discovery       = length(each.value.port_mappings) > 0
  service_discovery_namespace_id = aws_service_discovery_private_dns_namespace.this.id
  top_level_namespace_id         = var.use_ministack

  load_balancers = concat(
    var.enable_sip_nlb && each.key == var.sip_entry_service ? [
      for port, tg in aws_lb_target_group.sip : {
        target_group_arn = tg.arn
        container_port   = tonumber(port)
      }
    ] : [],
    [
      for target, tg in aws_lb_target_group.internal : {
        target_group_arn = tg.arn
        container_port   = local.http_target_port[target]
      } if target == each.key
    ],
  )

  depends_on = [aws_lb_listener.sip, aws_lb_listener.internal, terraform_data.validate_services]
}
