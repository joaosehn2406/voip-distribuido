locals {
  demo_env = {
    ramal = merge(
      var.demo.ramal_failure_rate > 0 ? { CHAOS_FAILURE_RATE = tostring(var.demo.ramal_failure_rate) } : {},
      var.demo.ramal_latency_ms > 0 ? { CHAOS_LATENCY_MS = tostring(var.demo.ramal_latency_ms) } : {},
    )
    auditoria-consumer = merge(
      var.demo.consumer_delay_seconds > 0 ? { DEMO_DELAY_SECONDS = tostring(var.demo.consumer_delay_seconds) } : {},
      var.demo.consumer_visibility_seconds != null ? { SQS_VISIBILITY_TIMEOUT = tostring(var.demo.consumer_visibility_seconds) } : {},
    )
  }

  services_with_demo = {
    for name, svc in var.services : name => merge(svc, {
      environment = merge(svc.environment, try(local.demo_env[name], {}))
      desired_count = (
        name == "auditoria-consumer" && var.demo.consumer_replicas != null
        ? var.demo.consumer_replicas
        : svc.desired_count
      )
    })
  }
}
