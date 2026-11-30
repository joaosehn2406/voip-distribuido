#!/usr/bin/env bash
# F6 — Broker fora do ar: o MiniStack (SQS, DynamoDB e o ALB do ramal) sai da rede por 30 s.
#   ./demo/f6.sh [segundos]   (padrão 30)
#
# Por que desconectar da rede e não "docker stop ministack": no MiniStack o broker mora junto com o resto da
# "AWS" emulada (ECS, RDS, DynamoDB). Parar o container derruba as tasks e o Postgres do RDS e perde dados.
# Tirar da rede deixa tudo rodando e, para os serviços, o broker simplesmente some (como uma queda de rede).
source "$(dirname "$0")/lib.sh"
preparar
PARADO=${1:-30}
PARES=("1005 1006" "1007 1008" "1009 1010")

titulo "F6 — Broker fora do ar: MiniStack fora da rede por ${PARADO} s"
esperado "com o broker fora, as chamadas em andamento terminam normalmente e os eventos ficam na outbox; Central e Auditoria logam a falha e tentam de novo com backoff; ao voltar, reconectam sozinhas, a outbox drena, a Auditoria grava tudo e nenhuma mensagem se perde"

passo "3 chamadas em andamento (atendidas)"
IDS=()
for p in "${PARES[@]}"; do
  set -- $p
  ID=$(tool call "$1" "$2" | json 'd["callId"]'); tool answer "$ID" >/dev/null; IDS+=("$ID"); info "$1 -> $2: $ID em conversa"
done
LISTA=$(printf "'%s'," "${IDS[@]}" | sed 's/,$//')
pendentes() { local n=0 id; for id in "${IDS[@]}"; do n=$((n + $(sql_value "SELECT count(*) FROM outbox WHERE published_at IS NULL AND body LIKE '%$id%'"))); done; echo "$n"; }

IP=$(ministack_ip)
[ -n "$IP" ] || { falha "MiniStack nao esta conectado a sip-local antes do F6"; fim; }
echo "$IP" > /tmp/voip-demo-ministack-ip
volta() { reconectar_ministack "$IP"; }
trap volta EXIT   # se o script for interrompido, o MiniStack volta para a rede

T=$(agora)
passo "Provocando: docker network disconnect sip-local ministack (IP $IP)"
if ! docker network disconnect sip-local ministack; then falha "MiniStack nao saiu da rede sip-local"; fim; fi
info "broker fora do ar às $(date +%H:%M:%S)"
PARADA=$SECONDS

passo "Desligando as 3 chamadas com o broker fora (a Central responde direto, sem o MiniStack)"
tool hangup "${IDS[@]}" | sed 's/^/   /'
sql_central "SELECT call_id, status, outcome FROM calls WHERE call_id IN ($LISTA);"
P=$(pendentes); [ "$P" = 3 ] && ok "os 3 eventos esperando na outbox ($P)" || falha "esperava 3 eventos pendentes na outbox (veio $P)"

RESTA=$((PARADO - (SECONDS - PARADA)))
[ "$RESTA" -gt 0 ] && { info "esperando completar ${PARADO} s fora do ar..."; sleep "$RESTA"; }

passo "Logs durante a queda"
logs_since central "$T" | grep -E "indisponível|nova tentativa" | tail -2 | sed 's/^/   /'
logs_since central-sip "$T" | grep -E "indisponível|nova tentativa" | tail -3 | sed 's/^/   /'
logs_since auditoria-consumer "$T" | grep -E "receive failed" | tail -2 | sed 's/^/   /'
logs_since media-1 "$T" | grep -E "heartbeat falhou" | tail -1 | sed 's/^/   /'
P=$(pendentes); [ "$P" = 3 ] && ok "eventos continuam na outbox, nada perdido ($P)" || falha "outbox: esperava 3 pendentes (veio $P)"

passo "Broker de volta: recuperando IP $IP na rede sip-local"
if ! volta; then falha "MiniStack nao voltou a rede sip-local"; fim; fi
trap - EXIT
info "broker de volta às $(date +%H:%M:%S)"
espera "MiniStack respondendo no Windows" 20 curl -sf "$MINISTACK_URL/_ministack/health" || fim

_drenou() { [ "$(pendentes)" = 0 ]; }
espera "outbox drenada (os 3 eventos publicados)" 120 _drenou || fim
for ID in "${IDS[@]}"; do espera "Auditoria gravou $ID" 120 na_auditoria "$ID" || fim; done
for ID in "${IDS[@]}"; do espera "Ramal consumiu o evento de $ID (mesma publicação, outra fila)" 120 no_ramal "$ID" || fim; done
_sem_pendencias() { [ "$(sql_value "SELECT count(*) FROM pending_releases WHERE call_id IN ($LISTA)")" = 0 ]; }
espera "sessões no ramal liberadas (as liberações que falharam na queda foram refeitas)" 120 _sem_pendencias || fim

passo "Logs da volta"
logs_since central "$T" | grep -E "restabelecida" | tail -1 | sed 's/^/   /'
logs_since central-sip "$T" | grep -E "restabelecida|Liberação pendente" | tail -4 | sed 's/^/   /'
logs_since auditoria-consumer "$T" | grep -E "processed" | tail -3 | sed 's/^/   /'

passo "Estado: outbox, ramal, Auditoria e filas"
estado_central
confere "$(tool ramal-sessions | json 'sum(1 for s in d if s["callId"] in "'"${IDS[*]}"'")')" 0 "nenhuma sessão destas chamadas aberta no ramal"
for ID in "${IDS[@]}"; do info "chamadas: $(chamada_auditoria "$ID")"; done
mostra_filas
fim
