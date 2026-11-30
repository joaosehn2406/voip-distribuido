#!/usr/bin/env bash
# F3 — Mensagem duplicada: o mesmo evento (mesmo messageId) publicado 5 vezes NO TÓPICO.
# O SNS entrega cada cópia às duas filas assinantes: os dois consumidores (Auditoria e Ramal) veem 5 entregas.
source "$(dirname "$0")/lib.sh"
preparar

titulo "F3 — Mensagem duplicada: o mesmo messageId publicado 5 vezes no tópico chamadas-encerradas"
esperado "um único efeito em CADA consumidor: Auditoria com 1 item e 1 messageId (inbox) e Ramal com 1 evento processado; cada um registra 1 processed e 4 duplicate"

EV=$(tool event --call-id "f3-$(date +%H%M%S)")
ID=$(echo "$EV" | json 'd["payload"]["callId"]')
MID=$(echo "$EV" | json 'd["messageId"]')
T=$(agora)
passo "Provocando: publicando 5 vezes no tópico (callId $ID, messageId $MID)"
for i in 1 2 3 4 5; do info "publicação $i: SNS id $(publica_topico "$EV")"; done

_todas() { [ "$(logs_since auditoria-consumer "$T" | grep -c "call_id=$ID result=")" -ge 5 ]; }
_todas_ramal() { [ "$(logs_since ramal "$T" | grep -c "call_id=$ID result=")" -ge 5 ]; }
espera "Auditoria: as 5 entregas processadas" 60 _todas
espera "Ramal: as 5 entregas processadas" 60 _todas_ramal

passo "Logs da Auditoria (consumer)"
AUD_LOGS=$(logs_since auditoria-consumer "$T")
printf '%s\n' "$AUD_LOGS" | grep -F "$ID" | sed 's/^/   /'
confere "$(printf '%s\n' "$AUD_LOGS" | grep -c "call_id=$ID result=processed")" 1 "Auditoria: processada uma vez"
confere "$(printf '%s\n' "$AUD_LOGS" | grep -c "call_id=$ID result=duplicate")" 4 "Auditoria: reconhecida como duplicada"

passo "Logs do Ramal (consumer do mesmo evento, outra fila)"
RAMAL_LOGS=$(logs_since ramal "$T")
printf '%s\n' "$RAMAL_LOGS" | grep -F "$ID" | sed 's/^/   /'
confere "$(printf '%s\n' "$RAMAL_LOGS" | grep -c "call_id=$ID result=processed")" 1 "Ramal: processada uma vez"
confere "$(printf '%s\n' "$RAMAL_LOGS" | grep -c "call_id=$ID result=duplicate")" 4 "Ramal: reconhecida como duplicada"

passo "Estado: DynamoDB chamadas + inbox (Auditoria) e inbox do Ramal"
info "$(chamada_auditoria "$ID")"
confere "$(mensagens_da_chamada "$ID")" 1 "Auditoria: um único efeito (1 messageId no item)"
na_inbox "$MID" "$ID" && ok "Auditoria: messageId $MID no inbox (mesma transação do item)" || falha "messageId fora do inbox da Auditoria"
no_ramal "$ID" 1 && ok "Ramal: 1 evento processado para $ID (inbox do Ramal)" || falha "Ramal não registrou o evento uma única vez"
mostra_filas
fim
