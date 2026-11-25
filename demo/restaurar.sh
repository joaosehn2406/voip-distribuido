#!/usr/bin/env bash
# Volta tudo ao normal depois de um ensaio: MiniStack e nós no ar, botões de falha desligados (mantém o lan_ip),
# chamadas penduradas encerradas.   ./demo/restaurar.sh [--limpar-dlq]
source "$(dirname "$0")/lib.sh"
docker start ministack >/dev/null 2>&1
# F6 interrompido: o MiniStack pode ter ficado fora da rede sip-local
if ! docker inspect -f '{{json .NetworkSettings.Networks}}' ministack | tem sip-local; then
  IP=$(cat /tmp/voip-demo-ministack-ip 2>/dev/null)
  docker network connect ${IP:+--ip "$IP"} sip-local ministack && info "MiniStack de volta na rede sip-local ${IP:-}"
fi
espera "MiniStack respondendo" 60 curl -sf "$MINISTACK_URL/_ministack/health"
for c in $(docker ps --filter status=paused --format '{{.Names}}' | grep ministack-ecs); do docker unpause "$c" >/dev/null && info "despausado: $c"; done
preparar
titulo "Desligando os botões de falha"
tf_demo '{}' ramal auditoria-consumer && espera_ramal
titulo "Encerrando chamadas penduradas"
IDS=$(sql_value "SELECT call_id FROM calls WHERE status IN ('ringing','in_call')")
[ -n "$IDS" ] && tool hangup $IDS | sed 's/^/   /' || info "nenhuma"
if [ "${1:-}" = --limpar-dlq ]; then
  awsl sqs purge-queue --queue-url "$(queue_url "$QUEUE-dlq")" && info "DLQ $QUEUE-dlq esvaziada"
fi
espera "dois nós de mídia com heartbeat" 30 nos_vivos 2
fim
