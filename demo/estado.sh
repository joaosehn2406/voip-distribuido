#!/usr/bin/env bash
# Mostra o estado do sistema: serviços, bancos da Central, ramal, nós de mídia, filas e Auditoria.
source "$(dirname "$0")/lib.sh"
preparar
titulo "Serviços ECS (containers)"
docker ps --format '{{.Names}}\t{{.Status}}' | grep -E 'ministack-ecs|ministack-rds|^ministack\b' | sed 's/^/   /'
info "botões de falha ligados: $(cd "$TF_DIR" && terraform output -json demo 2>/dev/null)"
info "lan_ip: $(cd "$TF_DIR" && terraform output -json lan_ip 2>/dev/null)"
titulo "Central (Postgres)"
estado_central
sql_central "SELECT call_id, caller, callee, status, coalesce(outcome, failure_reason) AS fim, audio_node FROM calls ORDER BY started_at DESC LIMIT 5;"
titulo "Ramal: sessões abertas"
tool ramal-sessions | json '"\n".join(f"   {s[\"callId\"]}: {s[\"caller\"]} -> {s[\"callee\"]}" for s in d) or "   nenhuma"'
titulo "Nós de mídia (DynamoDB media-nodes)"
tool nodes | sed 's/^/   /'
titulo "Filas"
mostra_filas
titulo "Auditoria (DynamoDB chamadas)"
info "itens: $(awsl dynamodb scan --table-name chamadas --select COUNT --query Count --output text)"
awsl dynamodb scan --table-name chamadas --query 'Items[].[started_at.S, call_id.S, caller.S, callee.S, status.S, duration_seconds.N]' --output text \
  | sort -r | head -5 | sed 's/^/   /'
