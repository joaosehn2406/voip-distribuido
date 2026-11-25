#!/usr/bin/env bash
# F1 — Compensação. A dependência falha 100% das vezes e a Central desfaz os passos anteriores.
#   ./demo/f1.sh          serviço de ramal com 100% de falha (CHAOS_FAILURE_RATE=1)
#   ./demo/f1.sh midia    os dois nós de mídia fora: a sessão que o ramal já tinha aberto é desfeita
source "$(dirname "$0")/lib.sh"
preparar
MODO=${1:-ramal}
A=1001 B=1002

if [ "$MODO" = midia ]; then
  titulo "F1 — Compensação: nós de mídia fora do ar (o passo de áudio falha depois do ramal autorizar)"
  esperado "o ramal abre a sessão, a Central não acha nó de mídia e desfaz tudo: sessão no ramal liberada, ramais livres, chamada failed (audio_failure); o chamador recebe o erro (503 no softphone)"
  passo "Provocando: docker pause nos dois nós de mídia; espera o heartbeat envelhecer (15 s)"
  for n in media-1 media-2; do docker pause "$(container $n)" >/dev/null && info "pausado: $(container $n)"; done
  sleep 17
  tool nodes | sed 's/^/   /'
  MOTIVO=audio_failure
else
  titulo "F1 — Compensação: serviço de ramal com 100% de falha"
  esperado "a chamada termina failed (media_failure); os ramais voltam a available na Central; nenhuma sessão fica aberta no ramal; nenhum nó de mídia é alocado; o chamador recebe o erro (503 no softphone, status failed na API)"
  passo "Provocando: taxa de falha do ramal em 100%"
  tf_demo '{ramal_failure_rate=1}' ramal && espera_ramal
  MOTIVO=media_failure
fi

T=$(agora)
passo "Chamada $A -> $B com áudio (igual a uma chamada de softphone)"
R=$(tool call $A $B --audio); info "$R"
ID=$(echo "$R" | json 'd["callId"]')
confere "$(echo "$R" | json 'd["status"]')" failed "chamada recusada"
confere "$(echo "$R" | json 'd["failureReason"]')" "$MOTIVO" "motivo"

passo "Logs: Central (compensação) e ramal"
sleep 1
logs_since central "$T" | grep -F "$ID" | sed 's/^/   /'
logs_since central-sip "$T" | grep -F "$ID" | sed 's/^/   /'
logs_since ramal "$T" | grep -F "$ID" | sed 's/^/   /'

passo "Estado: banco da Central (chamada e ramais) e sessão no ramal"
sql_central "SELECT call_id, status, failure_reason, audio_node FROM calls WHERE call_id = '$ID';"
sql_central "SELECT number, status, current_call_id FROM extensions WHERE number IN ('$A','$B') ORDER BY 1;"
confere "$(sql_value "SELECT count(*) FROM extensions WHERE number IN ('$A','$B') AND status = 'available'")" 2 "ramais liberados na Central"
S=$(tool ramal-session "$ID"); info "ramal: $S"
confere "$(echo "$S" | json 'd.get("status")')" released "sessão no ramal liberada"
confere "$(tool ramal-sessions | json 'sum(1 for s in d if "'$A'" in (s["caller"], s["callee"]))')" 0 "nenhuma sessão aberta do $A no ramal"

passo "Restaurando"
if [ "$MODO" = midia ]; then
  for n in media-1 media-2; do docker unpause "$(container $n)" >/dev/null 2>&1; done
  espera "heartbeat dos dois nós de novo" 30 nos_vivos 2
else
  tf_demo '{}' ramal && espera_ramal
fi
R=$(tool talk $A $B --audio --seconds 1); info "$R"
confere "$(echo "$R" | json 'd["outcome"]')" answered "depois de restaurar, a chamada seguinte completa"
fim
