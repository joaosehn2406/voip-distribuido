locals {
  media_enabled    = var.media.enabled
  media_nodes      = local.media_enabled ? var.media.nodes : {}
  media_allocators = local.media_enabled ? toset(var.media.allocators) : toset([])

  media_env = local.media_enabled ? {
    AUDIO_RELAY_ENABLED      = "true"
    AUDIO_NODES_TABLE        = aws_dynamodb_table.media_nodes.name
    AUDIO_NODE_STALE_SECONDS = tostring(var.media.stale_seconds)
    AUDIO_START_TIMEOUT_MS   = tostring(var.media.allocate_timeout_ms)
  } : {}

  media_client_cidrs = distinct(concat([var.vpc_cidr], var.media.client_cidrs))

  media_network_mode = var.lan_ip != null ? "host" : var.media.network_mode
  media_public_host  = var.lan_ip != null ? var.lan_ip : var.media.public_host
}

resource "terraform_data" "validate_media" {
  lifecycle {
    precondition {
      condition     = alltrue([for name in var.media.allocators : contains(keys(var.services), name)])
      error_message = "media.allocators só pode citar serviços que existem em var.services."
    }
    precondition {
      condition     = length(setintersection(keys(var.media.nodes), keys(var.services))) == 0
      error_message = "Os nomes em media.nodes não podem repetir nomes de var.services."
    }
  }
}

resource "aws_security_group" "media" {
  count = local.media_enabled ? 1 : 0

  name        = "${local.name}-media"
  description = "Nos de midia (RTP/RTCP dos ramais + API de controle)"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${local.name}-media" }
}

resource "aws_vpc_security_group_egress_rule" "media_https" {
  count = local.media_enabled ? 1 : 0

  security_group_id = aws_security_group.media[0].id
  description       = "HTTPS para as APIs da AWS (heartbeat, logs)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "media_rtp" {
  for_each = local.media_enabled ? toset(local.media_client_cidrs) : toset([])

  security_group_id = aws_security_group.media[0].id
  description       = "RTP/RTCP para os ramais em ${each.value}"
  ip_protocol       = "udp"
  from_port         = 1024
  to_port           = 65535
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_egress_rule" "media_ministack" {
  count = local.media_enabled && var.use_ministack ? 1 : 0

  security_group_id = aws_security_group.media[0].id
  description       = "MiniStack (so no ambiente local)"
  ip_protocol       = "tcp"
  from_port         = 4566
  to_port           = 4566
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "media_rtp" {
  for_each = {
    for pair in setproduct(keys(local.media_nodes), local.media_client_cidrs) :
    "${pair[0]}<-${pair[1]}" => { node = pair[0], cidr = pair[1] }
  }

  security_group_id = aws_security_group.media[0].id
  cidr_ipv4         = each.value.cidr
  description       = "RTP/RTCP de ${each.value.cidr} -> ${each.value.node}"
  ip_protocol       = "udp"
  from_port         = local.media_nodes[each.value.node].port_min
  to_port           = local.media_nodes[each.value.node].port_max
}

resource "aws_vpc_security_group_ingress_rule" "media_control" {
  for_each = {
    for pair in setproduct(keys(local.media_nodes), tolist(local.media_allocators)) :
    "${pair[0]}<-${pair[1]}" => { node = pair[0], source = pair[1] }
  }

  security_group_id            = aws_security_group.media[0].id
  referenced_security_group_id = aws_security_group.service[each.value.source].id
  description                  = "${each.value.source} -> controle do ${each.value.node}"
  ip_protocol                  = "tcp"
  from_port                    = local.media_nodes[each.value.node].port_min
  to_port                      = local.media_nodes[each.value.node].port_min
}

data "aws_iam_policy_document" "media_node" {
  for_each = local.media_nodes

  statement {
    sid       = "OwnHeartbeat"
    actions   = ["dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"]
    resources = [aws_dynamodb_table.media_nodes.arn]

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "dynamodb:LeadingKeys"
      values   = [each.key]
    }
  }
}

module "media" {
  source   = "./modules/ecs-service"
  for_each = local.media_nodes

  name        = each.key
  name_prefix = local.name
  aws_region  = var.aws_region

  cluster_arn = aws_ecs_cluster.this.arn
  subnet_ids         = [aws_subnet.private[index(keys(local.media_nodes), each.key) % length(aws_subnet.private)].id]
  security_group_id  = aws_security_group.media[0].id
  execution_role_arn = aws_iam_role.execution.arn

  image            = coalesce(var.media.image, "${aws_ecr_repository.service["audio-relay"].repository_url}:latest")
  cpu              = var.media.cpu
  memory           = var.media.memory
  desired_count    = 1
  network_mode     = local.media_network_mode
  cpu_architecture = var.cpu_architecture
  stop_timeout     = 10

  ministack_compat = var.use_ministack
  single_instance  = true

  port_mappings = [{ container_port = each.value.port_min, protocol = "tcp" }]

  environment = merge(
    { AWS_REGION = var.aws_region },
    { for k, v in local.ministack_env : k => v if var.use_ministack },
    {
      NODE_ID              = each.key
      PORT_MIN             = tostring(each.value.port_min)
      PORT_MAX             = tostring(each.value.port_max)
      CONTROL_PORT         = tostring(each.value.port_min)
      MEDIA_NODES_TABLE    = aws_dynamodb_table.media_nodes.name
      HEARTBEAT_SECONDS    = tostring(var.media.heartbeat_seconds)
      IDLE_TIMEOUT_SECONDS = tostring(var.media.idle_timeout_seconds)
    },
    local.media_public_host == null ? {} : { ADVERTISE_HOST = local.media_public_host },
  )

  health_check = {
    command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${each.value.port_min} && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
    interval     = 15
    timeout      = 5
    retries      = 3
    start_period = 10
  }

  attach_task_policy    = true
  task_role_policy_json = data.aws_iam_policy_document.media_node[each.key].json

  enable_service_discovery       = true
  service_discovery_namespace_id = aws_service_discovery_private_dns_namespace.this.id
  top_level_namespace_id         = var.use_ministack

  depends_on = [terraform_data.validate_media]
}
