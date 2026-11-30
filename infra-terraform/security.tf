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

# --- Saída mínima: cada serviço só sai para o que usa ---
#   443/tcp  -> APIs da AWS (SQS, SNS, DynamoDB, ECS, Secrets Manager, ECR, logs), pelo NAT da zona
#   5432/tcp -> só o security group do banco (quem tem database)
#   porta do serviço chamado -> só o security group dele (ex.: central -> ramal 8080)
#   porta de controle dos nós de mídia -> só o security group dos nós (quem aloca áudio)
#   UDP -> só a rede dos ramais, e só na entrada SIP (INVITE/BYE encaminhados aos softphones)
#   4566/tcp -> o MiniStack, só no ambiente local
# O DNS da VPC (AmazonProvidedDNS) não passa pelos security groups.

locals {
  sg_egress = merge(
    {
      for name in keys(var.services) : "${name}:https" => {
        service = name, protocol = "tcp", from = 443, to = 443, cidr = "0.0.0.0/0", sg = null
        desc    = "HTTPS para as APIs da AWS (pelo NAT)"
      }
    },
    {
      for name, svc in var.services : "${name}:postgres" => {
        service = name, protocol = "tcp", from = 5432, to = 5432, cidr = null, sg = aws_security_group.db.id
        desc    = "PostgreSQL (so o RDS)"
      } if svc.database != null
    },
    merge([
      for name, svc in var.services : {
        for target in distinct(values(svc.service_url_env)) : "${name}:to-${target}" => {
          service = name, protocol = "tcp", from = local.http_target_port[target], to = local.http_target_port[target]
          cidr    = null, sg = aws_security_group.service[target].id, desc = "${name} -> ${target}"
        }
      }
    ]...),
    {
      for pair in setproduct(tolist(local.media_allocators), keys(local.media_nodes)) : "${pair[0]}:to-${pair[1]}" => {
        service = pair[0], protocol = "tcp", from = local.media_nodes[pair[1]].port_min, to = local.media_nodes[pair[1]].port_min
        cidr    = null, sg = aws_security_group.media[0].id, desc = "${pair[0]} -> controle do ${pair[1]}"
      }
    },
    {
      for cidr in local.media_client_cidrs : "${var.sip_entry_service}:sip-${cidr}" => {
        service = var.sip_entry_service, protocol = "udp", from = 1024, to = 65535, cidr = cidr, sg = null
        desc    = "SIP para os ramais em ${cidr}"
      } if contains(keys(var.services), var.sip_entry_service)
    },
    var.use_ministack ? {
      for name in keys(var.services) : "${name}:ministack" => {
        service = name, protocol = "tcp", from = 4566, to = 4566, cidr = "0.0.0.0/0", sg = null
        desc    = "MiniStack (so no ambiente local)"
      }
    } : {},
  )
}

resource "aws_vpc_security_group_egress_rule" "service" {
  for_each = local.sg_egress

  security_group_id            = aws_security_group.service[each.value.service].id
  description                  = each.value.desc
  ip_protocol                  = each.value.protocol
  from_port                    = each.value.from
  to_port                      = each.value.to
  cidr_ipv4                    = each.value.cidr
  referenced_security_group_id = each.value.sg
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
