#!/usr/bin/env bash
# F3 — Mensagem duplicada: a mesma mensagem (mesmo messageId) publicada 5 vezes.
source "$(dirname "$0")/lib.sh"
preparar

titulo "F3 — Mensagem duplicada: o mesmo messageId publicado 5 vezes"
esperado "um único efeito: 1 item em chamadas com 1 messageId; o consumer registra 1 processed e 4 duplicate"

EV=$(tool event --call-id "f3-$(date +%H%M%S)")
ID=$(echo "$EV" | json 'd["payload"]["callId"]')
MID=$(echo "$EV" | json 'd["messageId"]')
T=$(agora)
passo "Provocando: publicando 5 vezes na fila $QUEUE (callId $ID, messageId $MID)"
for i in 1 2 3 4 5; do info "publicação $i: SQS id $(publica "$EV")"; done

_todas() { [ "$(logs_since auditoria-consumer "$T" | grep -c "call_id=$ID result=")" -ge 5 ]; }
espera "as 5 entregas processadas" 60 _todas

passo "Logs do consumer"
logs_since auditoria-consumer "$T" | grep -F "$ID" | sed 's/^/   /'
confere "$(logs_since auditoria-consumer "$T" | grep -c "call_id=$ID result=processed")" 1 "processada uma vez"
confere "$(logs_since auditoria-consumer "$T" | grep -c "call_id=$ID result=duplicate")" 4 "reconhecida como duplicada"

passo "Estado: DynamoDB chamadas"
info "$(chamada_auditoria "$ID")"
confere "$(mensagens_da_chamada "$ID")" 1 "um único efeito (1 messageId no item)"
mostra_filas
fim
