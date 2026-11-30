# Só no MiniStack: um ALB interno por serviço chamado via HTTP (hoje, o ramal).
#
# Por quê: na AWS a Central acha o ramal pelo DNS do Cloud Map (ramal.voip.internal), de graça.
# No MiniStack esse DNS não existe dentro dos containers, mas o ALB emulado encaminha de verdade
# para as tasks do ECS (o MiniStack registra o IP de cada task no target group).
# A Central chama http://ministack:4566/_alb/<nome-do-alb>/... e cai no container do ramal.

resource "aws_lb" "internal" {
  for_each = var.use_ministack ? local.http_targets : toset([])

  name               = substr("${local.name}-${each.key}", 0, 32)
  load_balancer_type = "application"
  internal           = true
  subnets            = aws_subnet.private[*].id
}

resource "aws_lb_target_group" "internal" {
  for_each = var.use_ministack ? local.http_targets : toset([])

  name        = substr("${local.name}-${each.key}-http", 0, 32)
  port        = local.http_target_port[each.key]
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = aws_vpc.this.id

  health_check {
    path                = "/health"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 15
  }
}

resource "aws_lb_listener" "internal" {
  for_each = var.use_ministack ? local.http_targets : toset([])

  load_balancer_arn = aws_lb.internal[each.key].arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.internal[each.key].arn
  }
}
