#!/usr/bin/env bash
# F4 — Mensagem venenosa: payload inválido vai para a DLQ depois de N tentativas; as outras seguem.
source "$(dirname "$0")/lib.sh"
preparar

titulo "F4 — Mensagem venenosa: payload inválido no meio de mensagens boas"
esperado "a inválida é tentada 5 vezes (maxReceiveCount) e vai para a DLQ $QUEUE-dlq; as válidas publicadas junto são gravadas normalmente"

passo "Preparando: visibilidade de 5 s no consumer (as 5 tentativas cabem em ~30 s; o normal é 120 s)"
tf_demo '{consumer_visibility_seconds=5}' auditoria-consumer
DLQ0=$(queue_count "$QUEUE-dlq")

T=$(agora)
TAG=$(date +%H%M%S)
passo "Provocando: publicando boa, VENENOSA, boa, boa"
E1=$(tool event --call-id "f4-$TAG-a"); E2=$(tool event --call-id "f4-$TAG-b"); E3=$(tool event --call-id "f4-$TAG-c")
info "boa:      $(publica "$E1")"
info "venenosa: $(publica "{\"invalido\": true, \"demo\": \"f4-$TAG\"}")"
info "boa:      $(publica "$E2")"
info "boa:      $(publica "$E3")"

_na_dlq() { [ "$(queue_count "$QUEUE-dlq")" -gt "$DLQ0" ]; }
espera "mensagem venenosa na DLQ" 120 _na_dlq

passo "Logs do consumer (tentativas da venenosa e as boas)"
logs_since auditoria-consumer "$T" | grep -E "InvalidMessage|f4-$TAG" | sed 's/^/   /'
TENT=$(logs_since auditoria-consumer "$T" | grep -c "error=CallCompletedProcessor::InvalidMessage")
confere "$TENT" 5 "tentativas da venenosa antes da DLQ"

passo "Estado: filas e DynamoDB"
mostra_filas
info "corpo na DLQ: $(awsl sqs receive-message --queue-url "$(queue_url "$QUEUE-dlq")" --visibility-timeout 0 --query 'Messages[0].Body' --output text)"
for s in a b c; do
  espera "válida f4-$TAG-$s gravada" 30 na_auditoria "f4-$TAG-$s"
done

passo "Restaurando (visibilidade normal). A mensagem fica na DLQ como evidência: ./demo/restaurar.sh --limpar-dlq apaga"
tf_demo '{}' auditoria-consumer
fim
