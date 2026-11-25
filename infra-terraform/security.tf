# Um security group por microsserviço + um para o banco.
# As regras de entrada são geradas a partir de var.services (ingress_from_services / ingress_cidrs).

locals {
  sg_rules_from_services = merge([
    for name, svc in var.services : merge([
      for src in svc.ingress_from_services : {
        for p in local.service_listen_ports[name] :
        "${name}:${p.key}<-${src}" => {
          service  = name
          source   = src
          from     = p.from
          to       = p.to
          protocol = p.protocol
        }
      }
    ]...)
  ]...)

  sg_rules_from_cidrs = merge([
    for name, svc in var.services : merge([
      for cidr in svc.ingress_cidrs : {
        for p in local.service_listen_ports[name] :
        "${name}:${p.key}<-${cidr}" => {
          service  = name
          cidr     = cidr
          from     = p.from
          to       = p.to
          protocol = p.protocol
        }
      }
    ]...)
  ]...)
}

resource "aws_security_group" "service" {
  for_each = var.services

  name        = "${local.name}-${each.key}"
  description = "ECS service ${each.key}"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${local.name}-${each.key}" }
}

resource "aws_vpc_security_group_egress_rule" "service_all" {
  for_each = var.services

  security_group_id = aws_security_group.service[each.key].id
  description       = "Saida liberada (NAT, APIs AWS, banco)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "from_services" {
  for_each = local.sg_rules_from_services

  security_group_id            = aws_security_group.service[each.value.service].id
  referenced_security_group_id = aws_security_group.service[each.value.source].id
  description                  = "${each.value.source} -> ${each.value.service}"
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.from
  to_port                      = each.value.to
}

resource "aws_vpc_security_group_ingress_rule" "from_cidrs" {
  for_each = local.sg_rules_from_cidrs

  security_group_id = aws_security_group.service[each.value.service].id
  cidr_ipv4         = each.value.cidr
  description       = "${each.value.cidr} -> ${each.value.service}"
  ip_protocol       = each.value.protocol
  from_port         = each.value.from
  to_port           = each.value.to
}

# --- Banco ---

# Rede: só serviços com database chegam na porta 5432.
# Isolamento entre serviços: no próprio Postgres (cada usuário só conecta na sua database).
resource "aws_security_group" "db" {
  name        = "${local.name}-db"
  description = "PostgreSQL compartilhado - so os servicos com database"
  vpc_id      = aws_vpc.this.id

  tags = { Name = "${local.name}-db" }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_services" {
  for_each = { for name, svc in var.services : name => svc if svc.database != null }

  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_security_group.service[each.key].id
  description                  = "${each.key} -> postgres ${each.value.database}"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
