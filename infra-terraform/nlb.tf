# Entrada SIP pela internet (AWS real): NLB público -> central-sip nas subnets privadas.
# Só as portas de var.sip_nlb_ports são expostas; a API HTTP continua interna.
# Porta com UDP e TCP vira um listener TCP_UDP (o NLB não aceita dois listeners na mesma porta).
#
# O áudio (RTP) passa pelos nós de mídia (media.tf), não pela Central nem por aqui.

locals {
  sip_entry_ports = [
    for pm in try(var.services[var.sip_entry_service].port_mappings, []) : pm
    if contains(var.sip_nlb_ports, pm.container_port)
  ]

  # { "5060" = ["UDP"] }
  sip_ports_protocols = {
    for pm in local.sip_entry_ports : tostring(pm.container_port) => upper(pm.protocol)...
  }

  # { "5060" = "UDP" }
  sip_listeners = var.enable_sip_nlb ? {
    for port, protos in local.sip_ports_protocols :
    port => length(distinct(protos)) > 1 ? "TCP_UDP" : protos[0]
  } : {}
}

resource "aws_lb" "sip" {
  count = var.enable_sip_nlb ? 1 : 0

  name                             = substr("${local.name}-sip", 0, 32)
  load_balancer_type               = "network"
  internal                         = false
  subnets                          = aws_subnet.public[*].id
  enable_cross_zone_load_balancing = true

  lifecycle {
    precondition {
      condition     = length(local.sip_listeners) > 0
      error_message = "enable_sip_nlb = true exige que sip_entry_service exista em var.services e escute alguma porta de sip_nlb_ports."
    }
  }
}

resource "aws_lb_target_group" "sip" {
  for_each = local.sip_listeners

  name        = substr("${local.name}-sip-${each.key}", 0, 32)
  port        = tonumber(each.key)
  protocol    = each.value
  target_type = "ip"
  vpc_id      = aws_vpc.this.id

  # Target group UDP exige health check TCP ou HTTP: usamos o /health HTTP da Central.
  health_check {
    protocol            = var.sip_nlb_health_check.protocol
    port                = tostring(var.sip_nlb_health_check.port)
    path                = var.sip_nlb_health_check.protocol == "HTTP" ? var.sip_nlb_health_check.path : null
    healthy_threshold   = 3
    unhealthy_threshold = 3
    interval            = 10
  }
}

resource "aws_lb_listener" "sip" {
  for_each = local.sip_listeners

  load_balancer_arn = aws_lb.sip[0].arn
  port              = tonumber(each.key)
  protocol          = each.value

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.sip[each.key].arn
  }
}
