# Um RDS PostgreSQL compartilhado, com uma database e um usuário por microsserviço.
#
# Quem cria as databases: o container "db-init" de cada task do ECS (scripts/db-init.sh),
# que roda dentro da VPC com o usuário master antes do app subir. O app só recebe o
# usuário dele, que não consegue nem conectar nas databases dos outros (REVOKE CONNECT).
#
# No MiniStack com o docker.sock montado, a instância vira um container Postgres de verdade.

resource "random_password" "db_master" {
  length  = 32
  special = false
}

resource "random_password" "db" {
  for_each = var.databases

  length  = 32
  special = false # evita caracteres que quebrariam a URL de conexão
}

resource "aws_db_subnet_group" "this" {
  name       = "${local.name}-db"
  subnet_ids = aws_subnet.private[*].id

  tags = { Name = "${local.name}-db" }
}

resource "aws_db_instance" "main" {
  identifier     = "${local.name}-postgres"
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = 20
  max_allocated_storage = 100
  storage_type          = "gp3"
  storage_encrypted     = true

  username = var.db_master_username
  password = random_password.db_master.result
  port     = 5432

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = var.db_multi_az # réplica síncrona na outra AZ (subnet group nas 2 AZs)

  backup_retention_period   = var.use_ministack ? 0 : 7
  deletion_protection       = !var.use_ministack
  skip_final_snapshot       = var.use_ministack
  final_snapshot_identifier = var.use_ministack ? null : "${local.name}-postgres-final"
  apply_immediately         = true
}

########################################
# Segredos
########################################

# Master: só os containers db-init recebem
resource "aws_secretsmanager_secret" "db_master" {
  name                    = "${local.name}/db/master"
  description             = "Usuario master do RDS (usado so pelos containers db-init)"
  recovery_window_in_days = var.use_ministack ? 0 : 7
}

resource "aws_secretsmanager_secret_version" "db_master" {
  secret_id = aws_secretsmanager_secret.db_master.id
  secret_string = jsonencode({
    username = var.db_master_username
    password = random_password.db_master.result
  })
}

# Um por database: o que o app recebe
resource "aws_secretsmanager_secret" "db" {
  for_each = var.databases

  name                    = "${local.name}/db/${each.key}"
  description             = "Credenciais da database ${each.key}"
  recovery_window_in_days = var.use_ministack ? 0 : 7
}

locals {
  db_connection = {
    for name, db in var.databases : name => {
      host     = aws_db_instance.main.address
      port     = tostring(aws_db_instance.main.port)
      dbname   = db.db_name
      username = db.username
      password = random_password.db[name].result
    }
  }
}

resource "aws_secretsmanager_secret_version" "db" {
  for_each = var.databases

  secret_id = aws_secretsmanager_secret.db[each.key].id

  # Campos avulsos + os dois formatos de conexão usados pelos serviços:
  #   npgsql -> Central (C#)   : DATABASE_CONNECTION_STRING
  #   url    -> genérico        : postgres://usuario:senha@host:5432/banco
  # Pool de até 20 por processo (o padrão do Npgsql é 100): 3 Centrais x 20 + 3 ramais x 10 cabem nas 97
  # conexões do RDS, e uma rajada de pedidos (F5) espera na fila do pool em vez de estourar o banco.
  secret_string = jsonencode(merge(local.db_connection[each.key], {
    npgsql = format(
      "Host=%s;Port=%s;Database=%s;Username=%s;Password=%s;Maximum Pool Size=20",
      local.db_connection[each.key].host,
      local.db_connection[each.key].port,
      local.db_connection[each.key].dbname,
      local.db_connection[each.key].username,
      local.db_connection[each.key].password,
    )
    url = format(
      "postgres://%s:%s@%s:%s/%s",
      local.db_connection[each.key].username,
      local.db_connection[each.key].password,
      local.db_connection[each.key].host,
      local.db_connection[each.key].port,
      local.db_connection[each.key].dbname,
    )
  }))
}

########################################
# Segredos gerados para as aplicações (ex.: SECRET_KEY_BASE do Rails)
########################################

locals {
  generated_secret_names = toset(flatten([for svc in values(var.services) : svc.generated_secrets]))
}

resource "random_password" "app" {
  for_each = local.generated_secret_names

  length  = 96
  special = false
}

resource "aws_secretsmanager_secret" "app" {
  name                    = "${local.name}/app"
  description             = "Segredos gerados para as aplicacoes"
  recovery_window_in_days = var.use_ministack ? 0 : 7
}

resource "aws_secretsmanager_secret_version" "app" {
  secret_id     = aws_secretsmanager_secret.app.id
  secret_string = jsonencode({ for name, secret in random_password.app : name => secret.result })
}
