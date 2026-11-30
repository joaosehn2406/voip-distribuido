variable "name" {
  description = "Nome do serviço (central, auditoria...)."
  type        = string
}

variable "name_prefix" {
  description = "Prefixo dos recursos (projeto-ambiente)."
  type        = string
}

variable "aws_region" {
  type = string
}

variable "cluster_arn" {
  type = string
}

variable "subnet_ids" {
  description = "Subnets privadas onde as tasks rodam (awsvpc)."
  type        = list(string)
}

variable "security_group_id" {
  type = string
}

variable "execution_role_arn" {
  type = string
}

variable "image" {
  type = string
}

variable "cpu" {
  type    = number
  default = 256
}

variable "memory" {
  type    = number
  default = 512
}

variable "desired_count" {
  type    = number
  default = 1
}

variable "network_mode" {
  description = "awsvpc (Fargate) ou host (EC2 / MiniStack)."
  type        = string
  default     = "awsvpc"
}

variable "cpu_architecture" {
  description = "X86_64, ARM64 ou null (não define runtime_platform)."
  type        = string
  default     = null
}

variable "command" {
  type    = list(string)
  default = null
}

variable "stop_timeout" {
  description = "Segundos entre o SIGTERM e o SIGKILL (máx. 120 no Fargate)."
  type        = number
  default     = null
}

variable "ministack_compat" {
  description = <<-EOT
    Contornos do MiniStack no modo host (na AWS deixe false):
      - sem portMappings: o MiniStack os repassa ao Docker como port_bindings, que o Docker recusa com network_mode=host
      - com network_configuration: sem ele o MiniStack devolve networkConfiguration = {} e o provider AWS 6.x quebra
  EOT
  type        = bool
  default     = false
}

variable "single_instance" {
  description = "Troca a task em vez de subir a nova antes de derrubar a antiga."
  type        = bool
  default     = false
}

variable "port_mappings" {
  type = list(object({
    container_port = number
    protocol       = string
  }))
  default = []
}

variable "health_check" {
  type = object({
    command      = list(string)
    interval     = number
    timeout      = number
    retries      = number
    start_period = number
  })
  default = null
}

variable "environment" {
  type    = map(string)
  default = {}
}

variable "init_container" {
  description = "Container que roda e termina antes do app (dependsOn SUCCESS), ex.: db-init."
  type = object({
    name        = string
    image       = string
    command     = list(string)
    environment = map(string)
    secrets     = map(string)
  })
  default = null
}

variable "secrets" {
  description = "NOME_DA_VARIAVEL => ARN do Secrets Manager (com :chave-json:: opcional)."
  type        = map(string)
  default     = {}
}

variable "attach_task_policy" {
  description = "Se true, anexa task_role_policy_json à task role."
  type        = bool
  default     = false
}

variable "task_role_policy_json" {
  type    = string
  default = null
}

variable "enable_service_discovery" {
  type    = bool
  default = false
}

variable "service_discovery_namespace_id" {
  type    = string
  default = null
}

variable "top_level_namespace_id" {
  description = "Envia o namespace_id também no topo do CreateService do Cloud Map (necessário no MiniStack)."
  type        = bool
  default     = false
}

variable "load_balancers" {
  type = list(object({
    target_group_arn = string
    container_port   = number
  }))
  default = []
}

variable "log_retention_days" {
  type    = number
  default = 14
}
