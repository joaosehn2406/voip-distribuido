#!/usr/bin/env bash
# Funções comuns dos cenários de falha (F1-F8). Não rode direto: os scripts demo/f*.sh carregam este arquivo.
#
# Precisa de: docker, terraform, aws (CLI v2) e o ambiente do infra-terraform no ar.
# Linux e WSL: funciona direto. Windows sem WSL: Git Bash (o MSYS_NO_PATHCONV abaixo evita a conversão de caminhos).
#
# DEMO_PAUSA=1  -> para em cada passo e espera Enter (bom para apresentar ao vivo)

set -uo pipefail
export MSYS_NO_PATHCONV=1

DEMO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$DEMO_DIR")
TF_DIR="$ROOT/infra-terraform"
MINISTACK_URL=${MINISTACK_URL:-http://localhost:4566}
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
PREFIX=voip-local                 # projeto-ambiente do tfvars
QUEUE=chamadas-encerradas
TOOLS=voip-demo-tools
FALHAS=0

# grep que lê a entrada inteira: "grep -q" sai no primeiro acerto, quem escreve no pipe leva SIGPIPE e,
# com pipefail, o pipeline inteiro conta como falha mesmo tendo achado.
tem() { grep "$@" >/dev/null; }

# ---------- saída ----------

titulo()   { printf '\n\033[1;36m══ %s ══\033[0m\n' "$*"; }
esperado() { printf '\033[1mEsperado:\033[0m %s\n' "$*"; }
info()     { printf '   %s\n' "$*"; }
passo() {
  printf '\n\033[1;33m▶ %s\033[0m\n' "$*"
  if [ "${DEMO_PAUSA:-0}" = 1 ]; then read -rp '   [Enter para continuar] ' _; fi
}
ok()       { printf '\033[1;32m   ✔ %s\033[0m\n' "$*"; }
falha()    { printf '\033[1;31m   ✘ %s\033[0m\n' "$*"; FALHAS=$((FALHAS + 1)); }
confere()  { if [ "$1" = "$2" ]; then ok "$3 ($1)"; else falha "$3 (esperado $2, veio $1)"; fi; }
fim() {
  if [ "$FALHAS" = 0 ]; then printf '\n\033[1;32mRESULTADO: comportamento esperado\033[0m\n'; exit 0; fi
  printf '\n\033[1;31mRESULTADO: %s verificação(ões) falharam\033[0m\n' "$FALHAS"; exit 1
}

# ---------- containers ----------

awsl()        { aws --endpoint-url "$MINISTACK_URL" "$@"; }
containers()  { docker ps --format '{{.Names}}' | grep -E "^ministack-ecs-[0-9a-f]+-$1\$" || true; }
container()   { containers "$1" | head -1; }
ip_of()       { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$(container "$1")"; }
rds()         { docker ps --format '{{.Names}}' | grep -E '^ministack-rds-.*postgres$' | head -1; }
sql_central() { docker exec "$(rds)" psql -U voip_admin -d central -P pager=off -c "$1"; }
sql_value()   { docker exec "$(rds)" psql -U voip_admin -d central -Atc "$1"; }

# Logs de todas as réplicas de um serviço desde um instante (RFC 3339), com o nome curto do container
logs_since() {
  local svc=$1 since=$2 c
  for c in $(containers "$svc"); do
    docker logs --since "$since" "$c" 2>&1 \
      | grep -vE 'Start processing HTTP|Sending HTTP request|Received HTTP response|End processing HTTP' \
      | sed "s/^/[${c#ministack-ecs-}] /"
  done
}
agora() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Espera uma condição (comando) com prazo: espera "descrição" segundos comando...
espera() {
  local desc=$1 prazo=$2; shift 2
  local t0=$SECONDS
  until "$@" >/dev/null 2>&1; do
    if [ $((SECONDS - t0)) -ge "$prazo" ]; then falha "$desc (passou de ${prazo}s)"; return 1; fi
    sleep 2
  done
  info "$desc ($((SECONDS - t0))s)"
}

# ---------- ferramentas dentro da rede sip-local ----------

tools_up() {
  if ! docker ps --format '{{.Names}}' | tem -x "$TOOLS"; then
    docker rm -f "$TOOLS" >/dev/null 2>&1
    docker run -d --name "$TOOLS" --network sip-local python:3.12-alpine sleep infinity >/dev/null
  fi
  docker exec -i "$TOOLS" sh -c 'cat > /tools.py' < "$DEMO_DIR/tools.py"
}
tool() {
  docker exec -e CENTRAL="$(ip_of central)" -e RAMAL_URL="http://ministack:4566/_alb/$PREFIX-ramal" \
    -e MINISTACK=http://ministack:4566 "$TOOLS" python /tools.py "$@"
}
json() { docker exec -i "$TOOLS" python -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

# ---------- filas e tabelas ----------

queue_url()   { echo "$MINISTACK_URL/000000000000/$1"; }
queue_count() {  # visíveis + em processamento
  awsl sqs get-queue-attributes --queue-url "$(queue_url "$1")" \
    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    --query 'sum([to_number(Attributes.ApproximateNumberOfMessages), to_number(Attributes.ApproximateNumberOfMessagesNotVisible)])' \
    --output text | awk '{printf "%d\n", $1}'
}
fila_vazia() { [ "$(queue_count "${1:-$QUEUE}")" = 0 ]; }
mostra_filas() {
  for q in "$QUEUE" "$QUEUE-dlq"; do
    info "$q: $(awsl sqs get-queue-attributes --queue-url "$(queue_url "$q")" \
      --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
      --query 'join(``, [`visíveis=`, Attributes.ApproximateNumberOfMessages, `, em processamento=`, Attributes.ApproximateNumberOfMessagesNotVisible])' --output text)"
  done
}
publica() { awsl sqs send-message --queue-url "$(queue_url "$QUEUE")" --message-body "$1" --query MessageId --output text; }
chamada_auditoria() {  # item da tabela chamadas (call_id, status, nº de messageIds)
  awsl dynamodb get-item --table-name chamadas --key "{\"call_id\":{\"S\":\"$1\"}}" \
    --query 'Item.[call_id.S, caller.S, callee.S, status.S, duration_seconds.N, length(keys(messages.M))]' --output text
}
mensagens_da_chamada() {
  awsl dynamodb get-item --table-name chamadas --key "{\"call_id\":{\"S\":\"$1\"}}" \
    --query 'length(keys(Item.messages.M))' --output text 2>/dev/null
}
na_auditoria() { [ "$(mensagens_da_chamada "$1")" = "${2:-1}" ]; }

# ---------- Terraform: liga/desliga os botões de falha (variável demo) ----------

# tf_demo '{ramal_failure_rate=1}' [serviço que precisa terminar de trocar] ...
# Mantém o lan_ip atual (modo softphone), se houver.
tf_demo() {
  local demo=$1; shift
  local lan extra=()
  lan=$(cd "$TF_DIR" && terraform output -json lan_ip 2>/dev/null | tr -d '"')
  if [ -n "$lan" ] && [ "$lan" != null ]; then extra=(-var "lan_ip=$lan"); fi
  info "terraform apply -var 'demo=$demo' ${extra[*]:-}"
  if ! (cd "$TF_DIR" && terraform apply -auto-approve -input=false -no-color -var "demo=$demo" "${extra[@]}" >/tmp/voip-demo-apply.log 2>&1); then
    falha "terraform apply falhou (veja /tmp/voip-demo-apply.log)"; tail -5 /tmp/voip-demo-apply.log; return 1
  fi
  local svc
  for svc in "$@"; do espera_troca "$svc"; done
  case " $* " in
    *" auditoria-consumer "*)
      # O long polling (20 s) que a réplica antiga deixou aberto no SQS ainda pode "pegar" uma mensagem e prendê-la
      # pela visibilidade antiga (120 s). Nada se perde, mas atrasa: espera essas conexões expirarem.
      info "esperando 21 s o long polling das réplicas antigas expirar"; sleep 21 ;;
  esac
}

# Espera o serviço ficar com a quantidade desejada de réplicas, todas na revisão atual da task definition
# (vale para troca de configuração, que cria revisão nova, e para mudança só de réplicas)
espera_troca() {
  local svc=$1 desired rev
  read -r desired rev < <(awsl ecs describe-services --cluster "$PREFIX-cluster" --services "$svc" \
    --query 'services[0].[desiredCount, taskDefinition]' --output text)
  rev=${rev##*:}
  espera "$svc: $desired réplica(s) na revisão $rev" 180 _no_ar "$svc" "$desired" "$rev"
}
_no_ar() {
  local svc=$1 desired=$2 rev=$3 c n=0
  for c in $(containers "$svc"); do
    [ "$(docker inspect -f '{{index .Config.Labels "com.amazonaws.ecs.task-definition-version"}}' "$c")" = "$rev" ] || return 1
    n=$((n + 1))
  done
  [ "$n" = "$desired" ]
}

espera_ramal() { espera "ramal respondendo no ALB" 120 tool health "http://ministack:4566/_alb/$PREFIX-ramal/health"; }

# ---------- estado ----------

estado_central() {
  sql_central "SELECT status, coalesce(outcome,'-') AS resultado, coalesce(failure_reason,'-') AS motivo, count(*) FROM calls GROUP BY 1,2,3 ORDER BY 1,2,3;"
  sql_central "SELECT status AS ramais_na_central, count(*) FROM extensions GROUP BY 1;"
  sql_central "SELECT count(*) FILTER (WHERE published_at IS NULL) AS outbox_pendentes, count(*) FILTER (WHERE published_at IS NOT NULL) AS outbox_publicados FROM outbox;"
  sql_central "SELECT count(*) AS liberacoes_pendentes FROM pending_releases;"
}

preparar() {
  command -v docker >/dev/null && command -v terraform >/dev/null && command -v aws >/dev/null \
    || { echo "Precisa de docker, terraform e aws no PATH." >&2; exit 2; }
  curl -sf "$MINISTACK_URL/_ministack/health" >/dev/null 2>&1 || docker inspect ministack >/dev/null 2>&1 \
    || { echo "MiniStack fora do ar: cd infra-terraform && docker compose up -d && terraform apply" >&2; exit 2; }
  [ -n "$(container central)" ] || { echo "Serviço central não está rodando (terraform apply?)" >&2; exit 2; }
  tools_up
}

# Quantos nós de mídia têm heartbeat nos últimos 6 s (sucesso se >= $1, padrão 2)
nos_vivos() {
  local n
  n=$(awsl dynamodb scan --table-name media-nodes \
        --query "length(Items[?to_number(last_heartbeat.N) > \`$(( $(date +%s) - 6 ))\`])" --output text 2>/dev/null)
  [ "${n:-0}" -ge "${1:-2}" ]
}
