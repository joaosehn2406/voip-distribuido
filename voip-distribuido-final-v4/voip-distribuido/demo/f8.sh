#!/usr/bin/env bash
# F8 — Escala horizontal: 3 réplicas do consumidor da Auditoria dividindo a fila.
#   ./demo/f8.sh [chamadas]   (padrão 30)
source "$(dirname "$0")/lib.sh"
preparar
N=${1:-30}

titulo "F8 — Escala horizontal: 3 réplicas do consumer da Auditoria"
esperado "$N chamadas -> $N itens em chamadas, cada um com 1 messageId; a carga dividida entre as réplicas, sem efeito duplicado"

passo "Provocando: 3 réplicas do auditoria-consumer"
tf_demo '{consumer_replicas=3}' auditoria-consumer
containers auditoria-consumer | sed 's/^/   /'

T=$(agora)
passo "$N chamadas completas em paralelo (1001.. -> 2001..)"
R=$(tool load "$N"); info "$(echo "$R" | json 'd["resultado"]')"
IDS=$(echo "$R" | json '" ".join(d["callIds"])')

_todas() { local id; for id in $IDS; do na_auditoria "$id" || return 1; done; }
espera "as $N chamadas gravadas na Auditoria" 120 _todas

passo "Divisão entre as réplicas (linhas 'processed' de cada uma)"
TOTAL=0 USADAS=0
for c in $(containers auditoria-consumer); do
  n=$(docker logs --since "$T" "$c" 2>&1 | grep -E "SQS message processed: .* result=processed" | grep -cE "$(echo $IDS | tr ' ' '|')")
  info "${c#ministack-ecs-}: $n"; TOTAL=$((TOTAL + n)); [ "$n" -gt 0 ] && USADAS=$((USADAS + 1))
done
confere "$TOTAL" "$N" "processadas no total"
[ "$USADAS" -ge 2 ] && ok "carga dividida ($USADAS réplicas trabalharam)" || falha "só $USADAS réplica trabalhou"

passo "Estado: sem efeito duplicado no DynamoDB"
DUP=0; for id in $IDS; do [ "$(mensagens_da_chamada "$id")" = 1 ] || DUP=$((DUP + 1)); done
confere "$DUP" 0 "itens com mais de um efeito"
mostra_filas

passo "Restaurando (2 réplicas, o padrão)"
tf_demo '{}' auditoria-consumer
fim
