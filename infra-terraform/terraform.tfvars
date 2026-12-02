project       = "voip"
environment   = "local"
aws_region    = "us-east-1"
use_ministack = true

vpc_cidr           = "10.20.0.0/16"
az_count           = 2
enable_nat_gateway = true

events_topic_name         = "chamadas-encerradas"
events_queue_name         = "chamadas-encerradas"
events_visibility_timeout = 120
events_max_receive_count  = 5

nat_gateway_per_az = true
db_multi_az        = true

ramal_scaling = {
  min              = 1
  max              = 3
  calls_per_task   = 1
  scale_in_seconds = 60
}

enable_sip_nlb    = false
sip_entry_service = "central-sip"

db_instance_class  = "db.t4g.micro"
db_master_username = "voip_admin"

databases = {
  central = { db_name = "central", username = "central" }
  ramal   = { db_name = "ramal", username = "ramal" }
}

calls_table_name       = "chamadas"
inbox_table_name       = "auditoria-mensagens"
media_nodes_table_name = "media-nodes"

media = {
  enabled = true
  image   = "audio-relay:latest"

  nodes = {
    media-1 = { port_min = 10000, port_max = 10039 }
    media-2 = { port_min = 10100, port_max = 10139 }
  }

  network_mode = "awsvpc"

  heartbeat_seconds    = 5
  stale_seconds        = 15
  idle_timeout_seconds = 90
  allocate_timeout_ms  = 3000
}

services = {

  central = {
    image         = "central:latest"
    cpu           = 512
    memory        = 1024
    desired_count = 2

    port_mappings = [{ container_port = 8080, protocol = "tcp" }]
    ingress_cidrs = ["10.20.0.0/16"]

    sqs_role = "producer"
    sqs_env  = { SQS_QUEUE_NAME = "name", SNS_TOPIC_ARN = "topic_arn" }

    database     = "central"
    database_env = { DATABASE_CONNECTION_STRING = "npgsql" }

    service_url_env = { RAMAL_SERVICE_URL = "ramal" }

    environment = {
      SIP_ENABLED          = "false"
      MEDIA_TIMEOUT_MS     = "3000"
      RING_TIMEOUT_SECONDS = "30"
    }

    health_check = {
      command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
      start_period = 60
    }
  }

  central-sip = {
    image      = "central:latest"
    repository = "central"
    cpu        = 512
    memory     = 1024

    single_instance = true

    port_mappings = [
      { container_port = 5060, protocol = "udp" },
      { container_port = 8080, protocol = "tcp" },
    ]
    ingress_cidrs = ["10.20.0.0/16"]

    sqs_role = "producer"
    sqs_env  = { SQS_QUEUE_NAME = "name", SNS_TOPIC_ARN = "topic_arn" }

    database     = "central"
    database_env = { DATABASE_CONNECTION_STRING = "npgsql" }

    service_url_env = { RAMAL_SERVICE_URL = "ramal" }

    environment = {
      SIP_ENABLED          = "true"
      SIP_PORT             = "5060"
      SIP_PUBLIC_HOST      = "127.0.0.1"
      SIP_SETUP_TIMEOUT_MS = "10000"
      MEDIA_TIMEOUT_MS     = "3000"
      RING_TIMEOUT_SECONDS = "30"
    }

    health_check = {
      command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
      start_period = 60
    }

  }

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
      DYNAMODB_ENDPOINT    = "endpoint"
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

  auditoria-consumer = {
    image         = "auditoria:latest"
    repository    = "auditoria"
    command       = ["bundle", "exec", "rails", "runner", "bin/consume_sqs.rb"]
    cpu           = 256
    memory        = 512
    desired_count = 2

    stop_timeout = 40

    sqs_role = "consumer"
    sqs_env = {
      SQS_QUEUE_URL = "url"
      SQS_ENDPOINT  = "endpoint"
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

  ramal = {
    image  = "ramal:latest"
    cpu    = 512
    memory = 1024

    port_mappings         = [{ container_port = 8080, protocol = "tcp" }]
    ingress_from_services = ["central", "central-sip"]

    sqs_role     = "consumer"
    events_queue = "ramal"
    sqs_env = {
      EVENTS_QUEUE_URL = "url"
      SQS_ENDPOINT     = "endpoint"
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
      CHAOS_LATENCY_MS   = "0"
      CHAOS_FAILURE_RATE = "0"
    }

    health_check = {
      command      = ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /health HTTP/1.0\\r\\n\\r\\n' >&3 && head -n1 <&3 | grep -q 200"]
      start_period = 60
    }
  }
}
