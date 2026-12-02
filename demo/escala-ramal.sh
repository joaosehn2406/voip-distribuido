#!/usr/bin/env bash
# Escala do Ramal pela demanda: uma réplica por conversa em andamento (de 1 a 3). A Central decide e muda o
# desiredCount do serviço ECS do Ramal; quando as conversas acabam, depois de 60 s, volta para 1.
source "$(dirname "$0")/lib.sh"
preparar
PARES=("1013 1014" "1015 1016" "1017 1018")

replicas() { containers ramal | wc -l | tr -d ' '; }
desejado() { awsl ecs describe-services --cluster "$PREFIX-cluster" --services ramal --query 'services[0].desiredCount' --output text; }

titulo "Ramal sob demanda: 1 réplica por conversa, de 1 a 3"
esperado "sem conversa, 1 réplica; cada conversa nova sobe mais uma (até 3); quando todas acabam, depois de 60 s volta para 1. As chamadas continuam funcionando enquanto o Ramal escala"

passo "Antes: réplicas do Ramal"
info "desiredCount = $(desejado), containers no ar = $(replicas)"

T=$(agora)
IDS=()
for p in "${PARES[@]}"; do
  set -- $p
  passo "Conversa $1 -> $2"
  ID=$(tool call "$1" "$2" | json 'd["callId"]'); tool answer "$ID" >/dev/null; IDS+=("$ID")
  info "$ID em conversa; $(sql_value "SELECT count(*) FROM calls WHERE status IN ('connecting','ringing','in_call')") conversa(s) em andamento"
  _sobe() { [ "$(replicas)" -ge "${#IDS[@]}" ]; }
  espera "Ramal com ${#IDS[@]} réplica(s)" 120 _sobe
done

passo "Logs do escalador (Central)"
logs_since central "$T" | grep -E "Ramal escalado" | sed 's/^/   /'
logs_since central-sip "$T" | grep -E "Ramal escalado" | sed 's/^/   /'
confere "$(desejado)" 3 "desiredCount do Ramal com 3 conversas"

passo "Desligando as 3 conversas"
tool hangup "${IDS[@]}" | sed 's/^/   /'
_desce() { [ "$(replicas)" = 1 ]; }
espera "Ramal de volta a 1 réplica (60 s sem demanda + parada da task)" 180 _desce
confere "$(desejado)" 1 "desiredCount do Ramal sem conversa"

passo "As sessões foram liberadas e uma chamada nova funciona"
confere "$(tool ramal-sessions | json 'sum(1 for s in d if s["callId"] in "'"${IDS[*]}"'")')" 0 "nenhuma sessão destas conversas aberta no Ramal"
R=$(tool talk 1013 1014 --seconds 1); info "$R"
confere "$(echo "$R" | json 'd["outcome"]')" answered "chamada nova completa"
fim
