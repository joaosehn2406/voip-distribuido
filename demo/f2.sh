#!/usr/bin/env bash
# F2 — Serviço morre no meio: docker kill no consumidor da Auditoria durante o processamento.
# O consumer grava o efeito (upsert em chamadas) e segura a confirmação (DEMO_DELAY_SECONDS) para dar tempo do kill.
source "$(dirname "$0")/lib.sh"
preparar
A=1003 B=1004

titulo "F2 — Serviço morre no meio: docker kill no consumidor durante o processamento"
esperado "o consumer morre com o efeito já gravado e a mensagem ainda não confirmada; a mensagem volta para a outra réplica (ou para o consumer reiniciado pelo ECS) e o efeito fica aplicado uma única vez: 1 item em chamadas, com 1 messageId, e a fila vazia"

passo "Preparando: 2 réplicas do consumer, segurando a confirmação por 20 s (visibilidade da mensagem: 30 s)"
tf_demo '{consumer_replicas=2,consumer_delay_seconds=20,consumer_visibility_seconds=30}' auditoria-consumer

T=$(agora)
passo "Chamada completa $A -> $B (gera o evento call.completed na fila $QUEUE)"
R=$(tool talk $A $B --seconds 1); info "$R"
ID=$(echo "$R" | json 'd["callId"]')

_quem_processa() {
  local c
  for c in $(containers auditoria-consumer); do
    docker logs --since "$T" "$c" 2>&1 | tem "DEMO: efeito aplicado (call_id=$ID" && { echo "$c"; return 0; }
  done
  return 1
}
passo "Esperando uma réplica pegar a mensagem e gravar o efeito"
espera "uma réplica gravou o efeito e está segurando a confirmação" 60 _quem_processa
VITIMA=$(_quem_processa)
docker logs --since "$T" "$VITIMA" 2>&1 | grep -F "$ID" | sed "s/^/   [${VITIMA#ministack-ecs-}] /"
info "DynamoDB chamadas: $(chamada_auditoria "$ID")"
mostra_filas

passo "Provocando: docker kill $VITIMA (efeito gravado, mensagem ainda não confirmada)"
docker kill "$VITIMA" >/dev/null && info "morto: $VITIMA"

_reprocessada() { logs_since auditoria-consumer "$T" | tem "SQS message processed: .* call_id=$ID "; }
passo "Esperando a mensagem voltar (visibilidade 30 s) e ser processada por outra réplica"
espera "mensagem reentregue e confirmada" 150 _reprocessada

passo "Logs das réplicas do consumer para esta chamada"
logs_since auditoria-consumer "$T" | grep -F "$ID" | sed 's/^/   /'
info "réplicas agora: $(containers auditoria-consumer | tr '\n' ' ')"

passo "Estado: DynamoDB chamadas e filas"
info "DynamoDB chamadas: $(chamada_auditoria "$ID")"
confere "$(mensagens_da_chamada "$ID")" 1 "efeito aplicado uma única vez (1 messageId no item)"
confere "$(logs_since auditoria-consumer "$T" | grep -c "SQS message processed: .* call_id=$ID result=duplicate")" 1 "a reentrega foi reconhecida como duplicada"
espera "fila vazia" 30 fila_vazia
mostra_filas

passo "Restaurando (2 réplicas, o padrão; sem atraso)"
tf_demo '{}' auditoria-consumer
fim
