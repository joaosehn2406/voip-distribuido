########################################
# Geral
########################################

variable "project" {
  description = "Prefixo usado no nome de todos os recursos."
  type        = string
  default     = "voip"
}

variable "environment" {
  description = "Nome do ambiente (local, dev, prod...)."
  type        = string
  default     = "local"
}

variable "aws_region" {
  description = "Região AWS (no MiniStack o estado é isolado por região)."
  type        = string
  default     = "us-east-1"
}

variable "use_ministack" {
  description = "true = aponta o provider para o MiniStack em localhost; false = AWS real."
  type        = bool
  default     = true
}

variable "ministack_endpoint" {
  description = "URL do MiniStack vista pelo Terraform (da sua máquina)."
  type        = string
  default     = "http://localhost:4566"
}

variable "ministack_internal_endpoint" {
  description = "URL do MiniStack vista de dentro dos containers ECS (nome do container na rede do compose)."
  type        = string
  default     = "http://ministack:4566"
}

########################################
# Softphones de verdade (MicroSIP, Linphone)
########################################

variable "lan_ip" {
  description = <<-EOT
    IP desta máquina na rede dos softphones (ex.: 192.168.0.10). Definido, a entrada SIP (sip_entry_service) e os
    nós de mídia vão para network_mode = "host" e anunciam este IP no SIP e no SDP, e os MicroSIP/Linphone da rede
    conseguem ligar. null = tudo em awsvpc (IPs da rede do Docker; bom para os testes automáticos).
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.lan_ip == null || can(cidrhost("${var.lan_ip}/32", 0))
    error_message = "lan_ip precisa ser um endereço IPv4 (ex.: 192.168.0.10)."
  }
}

########################################
# Cenários de falha da apresentação (scripts em ../demo/)
########################################

variable "demo" {
  description = <<-EOT
    Botões dos cenários de falha. O padrão ({}) é o sistema normal.
      ramal_failure_rate          : F1, taxa de falha do serviço de ramal (0 a 1; 1 = 100%)
      ramal_latency_ms            : F7, atraso do ramal; acima do MEDIA_TIMEOUT_MS da Central (3000) ela compensa
      consumer_replicas           : F2/F8, réplicas do auditoria-consumer (null = o do tfvars)
      consumer_visibility_seconds : F2/F4, visibilidade das mensagens no consumer (null = o do tfvars, 120)
      consumer_delay_seconds      : F2, segundos entre gravar o efeito e confirmar a mensagem (dá tempo do docker kill)
  EOT
  type = object({
    ramal_failure_rate          = optional(number, 0)
    ramal_latency_ms            = optional(number, 0)
    consumer_replicas           = optional(number)
    consumer_visibility_seconds = optional(number)
    consumer_delay_seconds      = optional(number, 0)
  })
  default = {}

  validation {
    condition     = var.demo.ramal_failure_rate >= 0 && var.demo.ramal_failure_rate <= 1
    error_message = "demo.ramal_failure_rate vai de 0 a 1."
  }

  validation {
    condition     = var.demo.consumer_replicas == null || try(var.demo.consumer_replicas >= 0 && var.demo.consumer_replicas <= 10, false)
    error_message = "demo.consumer_replicas vai de 0 a 10."
  }

  validation {
    condition = (
      var.demo.consumer_delay_seconds == 0 ||
      coalesce(var.demo.consumer_visibility_seconds, 120) > var.demo.consumer_delay_seconds
    )
    error_message = "Com consumer_delay_seconds, a visibilidade precisa ser maior que o atraso (senão a mensagem volta durante o processamento)."
  }
}

########################################
# Rede
########################################

variable "vpc_cidr" {
  description = "CIDR da VPC."
  type        = string
  default     = "10.20.0.0/16"
}

variable "az_count" {
  description = "Quantidade de AZs (uma subnet pública + uma privada por AZ)."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 1 && var.az_count <= 3
    error_message = "az_count deve ser entre 1 e 3."
  }
}

variable "enable_nat_gateway" {
  description = "Cria NAT Gateway para as subnets privadas saírem para a internet (pull de imagens, APIs AWS)."
  type        = bool
  default     = true
}

variable "nat_gateway_per_az" {
  description = "Um NAT Gateway por AZ, cada subnet privada saindo pelo da sua AZ (uma AZ fora não derruba a saída das outras). false = um NAT só."
  type        = bool
  default     = true
}

variable "db_multi_az" {
  description = "RDS Multi-AZ: réplica síncrona em outra AZ, com failover automático."
  type        = bool
  default     = true
}

########################################
# Escala do serviço de Ramal pela demanda
########################################

variable "ramal_scaling" {
  description = <<-EOT
    A Central ajusta o número de réplicas do serviço de Ramal pela demanda de chamadas (ECS UpdateService):
    uma réplica a cada calls_per_task chamadas em andamento, entre min e max. Sobe na hora; desce depois de
    scale_in_seconds com a demanda baixa. scalers = serviços da Central que rodam o escalador (um decide por vez).
  EOT
  type = object({
    enabled          = optional(bool, true)
    service          = optional(string, "ramal")
    min              = optional(number, 1)
    max              = optional(number, 3)
    calls_per_task   = optional(number, 1)
    scale_in_seconds = optional(number, 60)
    scalers          = optional(list(string), ["central", "central-sip"])
  })
  default = {}

  validation {
    condition     = var.ramal_scaling.min >= 1 && var.ramal_scaling.max >= var.ramal_scaling.min
    error_message = "ramal_scaling: min >= 1 (o Ramal autoriza antes de a chamada tocar) e max >= min."
  }
}

variable "service_discovery_namespace" {
  description = "Domínio privado do Cloud Map. Ex.: central.voip.internal"
  type        = string
  default     = "voip.internal"
}

########################################
# Fila de eventos (Central -> Auditoria)
########################################

variable "events_queue_name" {
  description = "Nome da fila das chamadas encerradas (evento call.completed). A DLQ recebe o sufixo -dlq."
  type        = string
  default     = "chamadas-encerradas"
}

variable "events_topic_name" {
  description = "Tópico SNS do call.completed (fanout: uma fila por serviço interessado)."
  type        = string
  default     = "chamadas-encerradas"
}

variable "events_visibility_timeout" {
  description = "Visibilidade das mensagens em segundos (os dois serviços usam 120)."
  type        = number
  default     = 120
}

variable "events_max_receive_count" {
  description = "Tentativas antes de mandar a mensagem para a DLQ."
  type        = number
  default     = 5
}

########################################
# Entrada SIP pela internet (opcional, AWS real)
########################################

variable "enable_sip_nlb" {
  description = "Cria um NLB público na frente do serviço SIP. Libere os IPs dos ramais em services.<sip>.ingress_cidrs."
  type        = bool
  default     = false
}

variable "sip_entry_service" {
  description = "Chave em var.services do serviço que recebe o SIP dos ramais."
  type        = string
  default     = "central-sip"
}

variable "sip_nlb_ports" {
  description = "Portas do serviço SIP que o NLB expõe (só SIP; a API HTTP fica interna)."
  type        = list(number)
  default     = [5060]
}

variable "sip_nlb_health_check" {
  description = "Health check do NLB. Target group UDP exige TCP ou HTTP: a Central responde HTTP em /health."
  type = object({
    protocol = string
    port     = number
    path     = optional(string)
  })
  default = {
    protocol = "HTTP"
    port     = 8080
    path     = "/health"
  }
}

########################################
# Banco: um RDS, uma database + usuário por microsserviço
########################################

variable "databases" {
  description = "Databases no RDS compartilhado. Cada uma tem usuário próprio, que não conecta nas outras."
  type = map(object({
    db_name  = string
    username = string
  }))

  validation {
    condition     = alltrue([for db in values(var.databases) : !contains(["postgres", "rdsadmin", "template0", "template1"], db.db_name)])
    error_message = "db_name não pode ser uma database reservada do Postgres/RDS."
  }
}

variable "db_engine_version" {
  description = "Versão major do PostgreSQL (o db-init usa recursos do 16)."
  type        = string
  default     = "16"
}

variable "db_instance_class" {
  description = "Classe da instância RDS compartilhada."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_master_username" {
  description = "Usuário master do RDS (só os containers db-init usam)."
  type        = string
  default     = "voip_admin"
}

variable "db_init_image" {
  description = "Imagem com psql usada pelo container db-init (ECR público evita o limite do Docker Hub)."
  type        = string
  default     = "public.ecr.aws/docker/library/postgres:16-alpine"
}

########################################
# DynamoDB
########################################

variable "calls_table_name" {
  description = "Tabela DynamoDB das chamadas encerradas (a Auditoria faz upsert aqui)."
  type        = string
  default     = "chamadas"
}

variable "inbox_table_name" {
  description = "Tabela DynamoDB do inbox da Auditoria (messageIds processados)."
  type        = string
  default     = "auditoria-mensagens"
}

variable "media_nodes_table_name" {
  description = "Tabela DynamoDB dos heartbeats dos nós de mídia (a Central faz Scan aqui)."
  type        = string
  default     = "media-nodes"
}

########################################
# Nós de mídia (relay RTP persistente)
########################################

variable "media" {
  description = <<-EOT
    Nós de mídia: relays RTP persistentes (código do audio-relay/), um serviço ECS por nó. Cada nó publica
    um heartbeat na tabela media-nodes; a Central faz Scan, escolhe o nó com mais portas livres e abre a
    sessão da chamada nele (PUT /sessions/{callId} na porta de controle = port_min, em TCP).
      enabled              : false = o áudio vai direto entre os ramais (sem nós de mídia)
      image                : imagem (null = repositório ECR "audio-relay" criado aqui, tag latest)
      network_mode         : "awsvpc" (endereço = IP da task) ou "host" (MiniStack/Linux com softphones na LAN)
      public_host          : endereço que os ramais alcançam (obrigatório no modo host; ex.: IP da máquina)
      nodes                : nome => faixa UDP. Cada chamada usa 4 portas (RTP + RTCP de cada perna)
      heartbeat_seconds    : intervalo do heartbeat de cada nó
      stale_seconds        : heartbeat mais velho que isso = nó morto (a Central ignora)
      idle_timeout_seconds : sessão sem áudio por este tempo é liberada pelo próprio nó (Central caiu, DELETE perdido)
      allocate_timeout_ms  : prazo para a Central alocar a sessão; passou disso, a chamada falha (audio_timeout)
      client_cidrs         : além da VPC, quem pode mandar RTP para os nós (IPs dos ramais)
      allocators           : serviços (chaves de var.services) que alocam sessões: recebem env, Scan e acesso à porta de controle
  EOT

  type = object({
    enabled              = optional(bool, true)
    image                = optional(string)
    cpu                  = optional(number, 256)
    memory               = optional(number, 512)
    network_mode         = optional(string, "awsvpc")
    public_host          = optional(string)
    heartbeat_seconds    = optional(number, 5)
    stale_seconds        = optional(number, 15)
    idle_timeout_seconds = optional(number, 90)
    allocate_timeout_ms  = optional(number, 3000)
    client_cidrs         = optional(list(string), [])
    allocators           = optional(list(string), ["central", "central-sip"])
    nodes = optional(map(object({
      port_min = number
      port_max = number
      })), {
      media-1 = { port_min = 10000, port_max = 10039 }
      media-2 = { port_min = 10100, port_max = 10139 }
    })
  })
  default = {}

  validation {
    condition     = contains(["awsvpc", "host"], var.media.network_mode)
    error_message = "media.network_mode deve ser \"awsvpc\" ou \"host\"."
  }

  validation {
    condition     = var.media.network_mode != "host" || var.media.public_host != null
    error_message = "No modo host, defina media.public_host (o IP que os ramais alcançam)."
  }

  validation {
    condition = alltrue([
      for n in values(var.media.nodes) : n.port_min >= 1024 && n.port_max <= 65535 && n.port_max - n.port_min + 1 >= 4
    ])
    error_message = "Cada nó precisa de pelo menos 4 portas entre 1024 e 65535 (port_min <= port_max)."
  }

  validation {
    condition = alltrue(flatten([
      for a, x in var.media.nodes : [
        for b, y in var.media.nodes : a == b || x.port_max < y.port_min || y.port_max < x.port_min
      ]
    ]))
    error_message = "As faixas de portas dos nós não podem se sobrepor (no modo host eles dividem o mesmo IP)."
  }

  validation {
    condition     = var.media.stale_seconds > var.media.heartbeat_seconds
    error_message = "media.stale_seconds precisa ser maior que media.heartbeat_seconds."
  }
}

########################################
# ECS
########################################

variable "cpu_architecture" {
  description = "X86_64 ou ARM64. Deixe null no MiniStack para usar a arquitetura da sua máquina."
  type        = string
  default     = null
}

variable "services" {
  description = <<-EOT
    Serviços do ECS (a chave do mapa é o nome). Um microsserviço pode ter mais de um serviço ECS
    usando a mesma imagem (ex.: central + central-sip, auditoria + auditoria-consumer).
      image                 : imagem do container (null = repositório ECR criado aqui, tag latest)
      repository            : repositório ECR da imagem (padrão: o nome do serviço)
      command               : sobrescreve o CMD da imagem
      port_mappings         : portas que o container escuta (tcp/udp)
      ingress_from_services : outros serviços que podem chamar este nas portas acima
      ingress_cidrs         : CIDRs que podem chamar este nas portas acima
      single_instance       : nunca roda duas tasks ao mesmo tempo (porta SIP única, registros em memória)
      sqs_role              : "producer" (publica no tópico), "consumer" (lê a fila events_queue) ou "none"
      events_queue          : de qual assinante do tópico é a fila deste serviço: "auditoria" ou "ramal"
      sqs_env               : VARIAVEL => "url" | "name" (da fila events_queue) | "topic_arn" | "endpoint" (só MiniStack)
      dynamodb_role         : "reader", "writer" ou "none" (permissões IAM nas tabelas citadas em dynamodb_env)
      dynamodb_env          : VARIAVEL => "chamadas" | "auditoria-mensagens" | "media-nodes" (nome da tabela) | "endpoint" (só MiniStack)
      service_url_env       : VARIAVEL => nome de outro serviço; recebe a URL HTTP dele
                              (AWS: DNS do Cloud Map; MiniStack: ALB interno emulado)
      database              : chave em var.databases
      database_env          : VARIAVEL => host | port | dbname | username | password | npgsql | url
      generated_secrets     : variáveis que recebem um segredo aleatório gerado aqui (ex.: SECRET_KEY_BASE)
      health_check          : health check do container (usado pelo ECS na AWS real)
      network_mode          : "awsvpc" (padrão, Fargate) ou "host" (MiniStack no Linux, para SIP/UDP)
  EOT

  type = map(object({
    image         = optional(string)
    repository    = optional(string)
    cpu           = optional(number, 256)
    memory        = optional(number, 512)
    desired_count = optional(number, 1)
    network_mode  = optional(string, "awsvpc")
    command       = optional(list(string))
    stop_timeout  = optional(number)

    port_mappings = optional(list(object({
      container_port = number
      protocol       = optional(string, "tcp")
    })), [])

    ingress_from_services = optional(list(string), [])
    ingress_cidrs         = optional(list(string), [])
    single_instance       = optional(bool, false)

    sqs_role          = optional(string, "none")
    events_queue      = optional(string, "auditoria")
    sqs_env           = optional(map(string), {})
    dynamodb_role     = optional(string, "none")
    dynamodb_env      = optional(map(string), {})
    service_url_env   = optional(map(string), {})
    database          = optional(string)
    database_env      = optional(map(string), {})
    generated_secrets = optional(list(string), [])
    environment       = optional(map(string), {})

    health_check = optional(object({
      command      = list(string)
      interval     = optional(number, 15)
      timeout      = optional(number, 5)
      retries      = optional(number, 3)
      start_period = optional(number, 30)
    }))
  }))

  validation {
    condition     = alltrue([for s in values(var.services) : contains(["none", "producer", "consumer"], s.sqs_role)])
    error_message = "sqs_role deve ser \"none\", \"producer\" ou \"consumer\"."
  }

  validation {
    condition     = alltrue(flatten([for s in values(var.services) : [for v in values(s.sqs_env) : contains(["url", "name", "topic_arn", "endpoint"], v)]]))
    error_message = "Os valores de sqs_env devem ser \"url\", \"name\", \"topic_arn\" ou \"endpoint\"."
  }

  validation {
    condition     = alltrue([for s in values(var.services) : contains(["none", "reader", "writer"], s.dynamodb_role)])
    error_message = "dynamodb_role deve ser \"none\", \"reader\" ou \"writer\"."
  }

  validation {
    condition     = alltrue(flatten([for s in values(var.services) : [for v in values(s.dynamodb_env) : contains(["chamadas", "auditoria-mensagens", "media-nodes", "endpoint"], v)]]))
    error_message = "Os valores de dynamodb_env devem ser \"chamadas\", \"auditoria-mensagens\", \"media-nodes\" ou \"endpoint\"."
  }

  validation {
    condition     = alltrue([for s in values(var.services) : s.dynamodb_role == "none" || length([for v in values(s.dynamodb_env) : v if v != "endpoint"]) > 0])
    error_message = "Quem tem dynamodb_role precisa citar ao menos uma tabela em dynamodb_env."
  }

  validation {
    condition = alltrue(flatten([
      for s in values(var.services) : [
        for v in values(s.database_env) : contains(["host", "port", "dbname", "username", "password", "npgsql", "url"], v)
      ]
    ]))
    error_message = "Os valores de database_env devem ser host, port, dbname, username, password, npgsql ou url."
  }

  validation {
    condition     = alltrue([for s in values(var.services) : length(s.database_env) == 0 || s.database != null])
    error_message = "Quem usa database_env precisa definir database."
  }

  validation {
    condition = alltrue(flatten([
      for s in values(var.services) : [
        for target in values(s.service_url_env) :
        contains(keys(var.services), target) && length([for pm in try(var.services[target].port_mappings, []) : pm if pm.protocol == "tcp"]) > 0
      ]
    ]))
    error_message = "service_url_env só pode apontar para serviços existentes que escutem alguma porta TCP."
  }

  validation {
    condition     = alltrue([for s in values(var.services) : contains(["awsvpc", "host"], s.network_mode)])
    error_message = "network_mode deve ser \"awsvpc\" ou \"host\"."
  }

  validation {
    condition = alltrue(flatten([
      for s in values(var.services) : [for pm in s.port_mappings : contains(["tcp", "udp"], pm.protocol)]
    ]))
    error_message = "port_mappings[].protocol deve ser \"tcp\" ou \"udp\"."
  }

  validation {
    condition = alltrue(flatten([
      for s in values(var.services) : [for src in s.ingress_from_services : contains(keys(var.services), src)]
    ]))
    error_message = "ingress_from_services só pode citar serviços que existem em var.services."
  }
}
