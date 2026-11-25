#!/usr/bin/env bash
# F7 — Resposta tardia: a dependência responde depois do prazo e a Central compensa o resultado atrasado.
#   ./demo/f7.sh          ramal com 5 s de latência (prazo da Central: 3 s)
#   ./demo/f7.sh midia    nó de mídia congelado: o pedido de sessão chega depois do prazo e o nó o recusa
source "$(dirname "$0")/lib.sh"
preparar
A=1001 B=1002

if [ "${1:-}" = midia ]; then
  titulo "F7 — Resposta tardia: nó de mídia congelado recebe o pedido depois do prazo"
  esperado "a Central desiste do media-1 em 2 s e aloca no media-2; quando o media-1 volta, o pedido atrasado é recusado (410) e nenhuma sessão órfã fica aberta"
  passo "Provocando: docker pause no media-1 (o heartbeat ainda está fresco, então a Central vai tentar nele)"
  M1=$(container media-1); docker pause "$M1" >/dev/null
  T=$(agora)
  R=$(tool call $A $B --audio); info "$R"; ID=$(echo "$R" | json 'd["callId"]')
  confere "$(echo "$R" | json 'd["node"]')" media-2 "chamada foi para o outro nó"
  passo "docker unpause no media-1: o pedido que estava parado chega atrasado"
  docker unpause "$M1" >/dev/null; sleep 2
  logs_since central-sip "$T" | grep -F "$ID" | grep -E "indisponível|áudio no" | sed 's/^/   /'
  logs_since central "$T" | grep -F "$ID" | grep -E "indisponível|áudio no" | sed 's/^/   /'
  docker logs --since "$T" "$M1" 2>&1 | grep -F "$ID" | sed "s/^/   [media-1] /"
  confere "$(docker logs --since "$T" "$M1" 2>&1 | grep -c "pedido de sessão $ID recusado")" 1 "media-1 recusou o pedido atrasado"
  confere "$(tool node-stats media-1 | json 'sum(1 for s in d["sessions"] if s["callId"] == "'$ID'")')" 0 "nenhuma sessão órfã no media-1"
  tool hangup "$ID" >/dev/null
  fim
fi

titulo "F7 — Resposta tardia: ramal responde em 5 s, a Central espera só 3 s (MEDIA_TIMEOUT_MS)"
esperado "a chamada vira failed (media_timeout) em ~3 s, os ramais são liberados; a resposta que chega depois é compensada (a sessão no ramal termina released) e nenhuma sessão fica aberta"
passo "Provocando: latência do ramal em 5000 ms"
tf_demo '{ramal_latency_ms=5000}' ramal && espera_ramal

T=$(agora)
passo "Chamada $A -> $B"
R=$(tool call $A $B --audio); info "$R"; ID=$(echo "$R" | json 'd["callId"]')
confere "$(echo "$R" | json 'd["status"]')" failed "chamada recusada"
confere "$(echo "$R" | json 'd["failureReason"]')" media_timeout "motivo"
info "esperando a resposta atrasada do ramal (5 s)..."; sleep 5

passo "Logs: Central (timeout e compensação do atrasado) e ramal"
logs_since central "$T" | grep -F "$ID" | sed 's/^/   /'
logs_since central-sip "$T" | grep -F "$ID" | sed 's/^/   /'
logs_since ramal "$T" | grep -F "$ID" | sed 's/^/   /'

passo "Estado: Central e ramal"
sql_central "SELECT call_id, status, failure_reason FROM calls WHERE call_id = '$ID';"
confere "$(sql_value "SELECT count(*) FROM extensions WHERE number IN ('$A','$B') AND status = 'available'")" 2 "ramais liberados na Central"
S=$(tool ramal-session "$ID"); info "ramal: $S"
confere "$(echo "$S" | json 'd.get("status")')" released "resultado atrasado compensado no ramal"
confere "$(tool ramal-sessions | json 'sum(1 for s in d if "'$A'" in (s["caller"], s["callee"]))')" 0 "nenhuma sessão aberta do $A no ramal"

passo "Restaurando"
tf_demo '{}' ramal && espera_ramal
fim
