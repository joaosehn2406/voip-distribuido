project       = "voip"
environment   = "local"
aws_region    = "us-east-1"
use_ministack = true

vpc_cidr           = "10.20.0.0/16"
az_count           = 2
enable_nat_gateway = true

# Evento call.completed: a Central publica UMA vez no tópico SNS e cada interessado tem a sua fila:
#   chamadas-encerradas (Auditoria) e ramal-chamadas-encerradas (Ramal), cada uma com a sua DLQ
events_topic_name         = "chamadas-encerradas"
events_queue_name         = "chamadas-encerradas"
events_visibility_timeout = 120
events_max_receive_count  = 5

# Multi-AZ: subnets pública e privada em cada AZ, um NAT por AZ, RDS com réplica na outra AZ,
# um nó de mídia por AZ e 2 réplicas dos serviços HTTP sem estado (central, auditoria)
nat_gateway_per_az = true
db_multi_az        = true

# Ramal sobe pela demanda: 1 réplica por conversa em andamento, de 1 a 3 (a Central decide)
ramal_scaling = {
  min              = 1
  max              = 3
  calls_per_task   = 1
  scale_in_seconds = 60
}

# NLB público para os ramais (só na AWS real; deixe false no MiniStack)
enable_sip_nlb    = false
sip_entry_service = "central-sip"

# Um RDS PostgreSQL só, com uma database e um usuário por microsserviço que usa Postgres
# (a Auditoria grava no DynamoDB). O container db-init de cada task cria a database/usuário antes do app subir.
db_instance_class  = "db.t4g.micro"
db_master_username = "voip_admin"

databases = {
  central = { db_name = "central", username = "central" }
  ramal   = { db_name = "ramal", username = "ramal" }
}

# DynamoDB (MiniStack): chamadas (upsert da Auditoria), auditoria-mensagens (inbox da Auditoria)
# e media-nodes (heartbeat dos nós de mídia)
calls_table_name       = "chamadas"
inbox_table_name       = "auditoria-mensagens"
media_nodes_table_name = "media-nodes"

# Nós de mídia: relays RTP persistentes. Cada um publica heartbeat a cada 5 s em media-nodes;
# a Central faz Scan e aloca a chamada no nó com mais portas livres. false = áudio direto entre os ramais.
media = {
  enabled = true
  image   = "audio-relay:latest" # docker build -t audio-relay:latest audio-relay/

  nodes = {
    media-1 = { port_min = 10000, port_max = 10039 } # 40 portas = 10 chamadas
    media-2 = { port_min = 10100, port_max = 10139 }
  }

  # awsvpc: cada nó tem IP próprio na rede sip-local (alcançável desta máquina e dos outros containers).
  # Softphones em outro PC da rede: "host" + public_host com o IP desta máquina (igual ao SIP_PUBLIC_HOST).
  network_mode = "awsvpc"
  # public_host = "192.168.0.10"

  heartbeat_seconds    = 5    # cada nó publica portas livres em media-nodes a cada 5 s
  stale_seconds        = 15   # heartbeat mais velho que isso = nó morto (a Central não usa)
  idle_timeout_seconds = 90   # sessão sem áudio por 90 s é liberada pelo próprio nó (ex.: Central caiu)
  allocate_timeout_ms  = 3000 # nenhum nó alocou em 3 s -> chamada failed (audio_timeout), tudo compensado
}

services = {
  ############################################################
  # CENTRAL (C# / ASP.NET) - repositório CentralVoip
  # Mesma imagem em dois serviços, igual ao docker-compose dela.
  ############################################################

  # HTTP + workers (CallWorker, OutboxPublisher). Sem estado: 2 réplicas, uma por AZ.
  central = {
    image         = "central:latest"
    cpu           = 512
    memory        = 1024
    desired_count = 2

    port_mappings = [{ container_port = 8080, protocol = "tcp" }]
    ingress_cidrs = ["10.20.0.0/16"]

    # Publica o call.completed no tópico (fanout Auditoria + Ramal)
    sqs_role = "producer"
    sqs_env  = { SQS_QUEUE_NAME = "name", SNS_TOPIC_ARN = "topic_arn" }

    database     = "central"
    database_env = { DATABASE_CONNECTION_STRING = "npgsql" }

    # Com o patch de integração, a Central autoriza cada chamada no serviço de ramal
    service_url_env = { RAMAL_SERVICE_URL = "ramal" }

    environment = {
      SIP_ENABLED          = "false"
      MEDIA_TIMEOUT_MS     = "3000" # prazo para o ramal responder; passou disso, compensa (F7)
      RING_TIMEOUT_SECONDS = "30"
      # Só valem sem o patch (mídia simulada). Com o ramal, use CHAOS_* nele.
      MEDIA_LATENCY_MS   = "200"
      MEDIA_FAILURE_RATE = "0"
    }

    # bash explícito: o /bin/sh da imagem não abre /dev/tcp
    health_check = {
      command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
      start_period = 60
    }
  }

  # Porta SIP real (UDP 5060) dos MicroSIP. Uma única instância: os registros ficam em memória.
  central-sip = {
    image      = "central:latest"
    repository = "central"
    cpu        = 512
    memory     = 1024

    single_instance = true

    port_mappings = [
      { container_port = 5060, protocol = "udp" }, # SIP
      { container_port = 8080, protocol = "tcp" }, # API + /health (health check do NLB)
    ]
    # Com o NLB ligado, adicione aqui os IPs dos ramais
    ingress_cidrs = ["10.20.0.0/16"]

    sqs_role = "producer"
    sqs_env  = { SQS_QUEUE_NAME = "name", SNS_TOPIC_ARN = "topic_arn" }

    database     = "central"
    database_env = { DATABASE_CONNECTION_STRING = "npgsql" }

    service_url_env = { RAMAL_SERVICE_URL = "ramal" }

    environment = {
      SIP_ENABLED          = "true"
      SIP_PORT             = "5060"
      SIP_PUBLIC_HOST      = "127.0.0.1" # IP que os MicroSIP alcançam (ex.: 192.168.0.10)
      SIP_SETUP_TIMEOUT_MS = "10000"     # ramal (3 s) + nó de mídia (3 s) cabem antes do 503
      MEDIA_TIMEOUT_MS     = "3000"
      RING_TIMEOUT_SECONDS = "30"
      MEDIA_LATENCY_MS     = "200" # só sem o patch
      MEDIA_FAILURE_RATE   = "0"   # só sem o patch
    }

    health_check = {
      command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
      start_period = 60
    }

    # Para os MicroSIP da sua máquina falarem com ela no MiniStack, descomente (Linux ou
    # Docker Desktop com host networking ligado). Em awsvpc o MiniStack não publica a porta UDP.
    # network_mode = "host"
  }

  ############################################################
  # AUDITORIA (Ruby on Rails) - repositório auditoria-voip
  ############################################################

  # API de consulta (/api/v1/calls) + /health, lendo a tabela chamadas do DynamoDB. 2 réplicas, uma por AZ.
  auditoria = {
    image         = "auditoria:latest"
    cpu           = 512
    memory        = 1024
    desired_count = 2

    port_mappings = [{ container_port = 3000, protocol = "tcp" }]
    ingress_cidrs = ["10.20.0.0/16"]

    dynamodb_role = "reader"
    dynamodb_env = {
      DYNAMODB_CALLS_TABLE = "chamadas"
      DYNAMODB_ENDPOINT    = "endpoint" # só no MiniStack; na AWS o SDK usa o endpoint padrão
    }
    generated_secrets = ["SECRET_KEY_BASE"]

    environment = {
      RAILS_ENV         = "production"
      RAILS_MAX_THREADS = "5"
    }

    health_check = {
      command      = ["CMD", "ruby", "-rnet/http", "-e", "exit(Net::HTTP.get_response(URI('http://127.0.0.1:3000/health')).is_a?(Net::HTTPSuccess) ? 0 : 1)"]
      start_period = 90
    }
  }

  # Consumidor da fila chamadas-encerradas (mesma imagem, outro comando): upsert na tabela chamadas.
  # Duas réplicas por padrão (R4): dividem a mesma fila, e a idempotência (inbox) impede efeito duplicado.
  # Sem health check no ECS de propósito: o consumidor precisa sobreviver à queda do broker
  # sem reinício (R6), e o script de saúde dele falha justamente nessa situação.
  auditoria-consumer = {
    image         = "auditoria:latest"
    repository    = "auditoria"
    command       = ["bundle", "exec", "rails", "runner", "bin/consume_sqs.rb"]
    cpu           = 256
    memory        = 512
    desired_count = 2

    stop_timeout = 40 # termina a mensagem corrente após o SIGTERM

    sqs_role = "consumer"
    sqs_env = {
      SQS_QUEUE_URL = "url"
      SQS_ENDPOINT  = "endpoint" # só no MiniStack; na AWS o SDK usa o endpoint padrão
    }

    dynamodb_role = "writer"
    dynamodb_env = {
      DYNAMODB_CALLS_TABLE = "chamadas"
      DYNAMODB_INBOX_TABLE = "auditoria-mensagens"
      DYNAMODB_ENDPOINT    = "endpoint"
    }
    generated_secrets = ["SECRET_KEY_BASE"]

    environment = {
      RAILS_ENV              = "production"
      SQS_VISIBILITY_TIMEOUT = "120"
    }
  }

  ############################################################
  # RAMAL (Java / Spring Boot) - repositório ramal-service
  # Cadastro de ramais + autorização de cada chamada (passo da saga da Central).
  ############################################################
  ramal = {
    image  = "ramal:latest"
    cpu    = 512
    memory = 1024

    port_mappings         = [{ container_port = 8080, protocol = "tcp" }]
    ingress_from_services = ["central", "central-sip"] # só a Central chama o ramal

    # Também consome o call.completed (fila própria, assinante do tópico): libera a sessão da chamada
    # se a liberação HTTP da Central se perdeu e mantém estatísticas por ramal
    sqs_role     = "consumer"
    events_queue = "ramal"
    sqs_env = {
      EVENTS_QUEUE_URL = "url"
      SQS_ENDPOINT     = "endpoint" # só no MiniStack
    }

    database = "ramal"
    database_env = {
      DB_HOST     = "host"
      DB_PORT     = "port"
      DB_NAME     = "dbname"
      DB_USER     = "username"
      DB_PASSWORD = "password"
    }

    environment = {
      CHAOS_LATENCY_MS   = "0" # "5000" para o cenário F7
      CHAOS_FAILURE_RATE = "0" # "1" para o cenário F1
    }

    health_check = {
      command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
      start_period = 60
    }
  }
}
