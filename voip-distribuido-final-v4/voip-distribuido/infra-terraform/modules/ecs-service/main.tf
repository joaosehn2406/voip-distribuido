locals {
  is_awsvpc   = var.network_mode == "awsvpc"
  launch_type = local.is_awsvpc ? "FARGATE" : "EC2"
  family      = "${var.name_prefix}-${var.name}"

  register_in_cloud_map = var.enable_service_discovery && local.is_awsvpc

  # Duas tasks juntas não podem existir quando a porta é única no host ou o estado fica em memória
  replace_in_place = var.single_instance || !local.is_awsvpc

  # hostPort só existe fora do awsvpc; campos null são removidos.
  # MiniStack no modo host: nenhum portMapping (ele viraria port_binding, que o Docker recusa com network_mode=host;
  # no modo host o container já escuta direto nas portas da máquina).
  port_mappings = !local.is_awsvpc && var.ministack_compat ? [] : [
    for pm in var.port_mappings : {
      for k, v in {
        name          = "${var.name}-${pm.container_port}-${pm.protocol}"
        containerPort = pm.container_port
        hostPort      = local.is_awsvpc ? null : pm.container_port
        protocol      = pm.protocol
      } : k => v if v != null
    }
  ]

  health_check = var.health_check == null ? null : {
    command     = var.health_check.command
    interval    = var.health_check.interval
    timeout     = var.health_check.timeout
    retries     = var.health_check.retries
    startPeriod = var.health_check.start_period
  }

  # Container de inicialização (0 ou 1): roda, termina e libera o app
  init_containers = [
    for init in(var.init_container == null ? [] : [var.init_container]) : {
      name        = init.name
      image       = init.image
      essential   = false
      command     = init.command
      environment = [for k, v in init.environment : { name = k, value = v }]
      secrets     = [for k, v in init.secrets : { name = k, valueFrom = v }]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = init.name
        }
      }
    }
  ]

  container = {
    name         = var.name
    image        = var.image
    essential    = true
    command      = var.command
    stopTimeout  = var.stop_timeout
    portMappings = local.port_mappings
    healthCheck  = local.health_check
    environment  = [for k, v in var.environment : { name = k, value = v }]
    secrets      = [for k, v in var.secrets : { name = k, valueFrom = v }]
    dependsOn    = var.init_container == null ? null : [{ containerName = var.init_container.name, condition = "SUCCESS" }]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.this.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = var.name
      }
    }
  }
}

########################################
# Logs
########################################

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name_prefix}/${var.name}"
  retention_in_days = var.log_retention_days
}

########################################
# Task role (permissões do código do serviço)
########################################

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "task" {
  name               = substr("${local.family}-task", 0, 64)
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy" "task" {
  count = var.attach_task_policy ? 1 : 0

  name   = "${var.name}-task"
  role   = aws_iam_role.task.id
  policy = var.task_role_policy_json
}

########################################
# Task definition
########################################

resource "aws_ecs_task_definition" "this" {
  family                   = local.family
  requires_compatibilities = [local.launch_type]
  network_mode             = var.network_mode
  cpu                      = tostring(var.cpu)
  memory                   = tostring(var.memory)
  execution_role_arn       = var.execution_role_arn
  task_role_arn            = aws_iam_role.task.arn

  # Campos null (command, stopTimeout, healthCheck, dependsOn) são removidos do JSON.
  # O app vem ANTES do db-init: na AWS a ordem não importa (vale o dependsOn), mas o MiniStack
  # sobe os containers na ordem da lista e usa o IP do primeiro como IP da task (é o que vai
  # para o target group do ALB emulado). Com o db-init primeiro, o ALB apontava para o IP dele,
  # que é liberado quando ele termina e acaba reaproveitado por outra task.
  container_definitions = jsonencode(concat(
    [{ for k, v in local.container : k => v if v != null }],
    local.init_containers,
  ))

  dynamic "runtime_platform" {
    for_each = var.cpu_architecture == null ? [] : [var.cpu_architecture]

    content {
      operating_system_family = "LINUX"
      cpu_architecture        = runtime_platform.value
    }
  }
}

########################################
# Service discovery (central.voip.internal, auditoria.voip.internal...)
########################################

resource "aws_service_discovery_service" "this" {
  count = local.register_in_cloud_map ? 1 : 0

  name          = var.name
  force_destroy = true

  # O MiniStack exige o NamespaceId no topo da requisição; na AWS o padrão é só dentro do dns_config.
  namespace_id = var.top_level_namespace_id ? var.service_discovery_namespace_id : null

  dns_config {
    namespace_id   = var.service_discovery_namespace_id
    routing_policy = "MULTIVALUE"

    dns_records {
      ttl  = 10
      type = "A"
    }
  }
}

########################################
# ECS service
########################################

resource "aws_ecs_service" "this" {
  name            = var.name
  cluster         = var.cluster_arn
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  launch_type     = local.launch_type

  propagate_tags          = "SERVICE"
  enable_ecs_managed_tags = true

  deployment_minimum_healthy_percent = local.replace_in_place ? 0 : 100
  deployment_maximum_percent         = local.replace_in_place ? 100 : 200

  health_check_grace_period_seconds = length(var.load_balancers) > 0 ? 60 : null

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # No MiniStack vai também no modo host: sem isso ele devolve networkConfiguration = {} e o provider AWS 6.x
  # quebra (nil pointer em flattenNetworkConfiguration). O MiniStack ignora o bloco no modo host.
  dynamic "network_configuration" {
    for_each = local.is_awsvpc || var.ministack_compat ? [1] : []

    content {
      subnets          = var.subnet_ids
      security_groups  = [var.security_group_id]
      assign_public_ip = false
    }
  }

  dynamic "service_registries" {
    for_each = local.register_in_cloud_map ? [1] : []

    content {
      registry_arn = aws_service_discovery_service.this[0].arn
    }
  }

  dynamic "load_balancer" {
    for_each = var.load_balancers

    content {
      target_group_arn = load_balancer.value.target_group_arn
      container_name   = var.name
      container_port   = load_balancer.value.container_port
    }
  }

  lifecycle {
    precondition {
      condition     = !var.single_instance || var.desired_count <= 1
      error_message = "${var.name}: single_instance = true exige desired_count <= 1."
    }
  }
}
