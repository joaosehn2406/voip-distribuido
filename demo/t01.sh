#!/usr/bin/env bash
# T01 — Central morre logo depois de encerrar a chamada, com o ramal fora: a liberação da sessão não se perde.
# (teste surpresa T01 da análise; prova a correção P05 e a liberação pelo evento call.completed)
source "$(dirname "$0")/lib.sh"
preparar
A=1011 B=1012

titulo "T01 — Central cai depois do commit do encerramento, com o ramal fora do ar"
esperado "o encerramento grava, no MESMO commit, a intenção de liberar a sessão no ramal (pending_releases). A tentativa imediata falha (ramal congelado) e a Central morre. Quando o ramal volta, a sessão é liberada sem ninguém mexer no banco: pelo sweep de outra réplica (central-sip) ou pelo próprio ramal ao consumir o call.completed"

passo "Chamada $A -> $B em conversa"
ID=$(tool call $A $B | json 'd["callId"]'); tool answer "$ID" >/dev/null; info "chamada $ID em conversa"
info "ramal: $(tool ramal-session "$ID" | json 'd["status"]')"

RAMAL=$(container ramal)
volta() { docker unpause "$RAMAL" >/dev/null 2>&1; }
trap volta EXIT
T=$(agora)
passo "Provocando: docker pause no ramal (a liberação HTTP vai falhar) e desligando a chamada"
docker pause "$RAMAL" >/dev/null && info "ramal congelado: $RAMAL"
tool hangup "$ID" | sed 's/^/   /'
sql_central "SELECT call_id, status, outcome FROM calls WHERE call_id = '$ID';"
sql_central "SELECT call_id, kind, attempts, left(coalesce(last_error,'-'), 60) AS ultimo_erro FROM pending_releases WHERE call_id = '$ID';"
confere "$(sql_value "SELECT count(*) FROM pending_releases WHERE call_id = '$ID' AND kind = 'ramal'")" 1 "intenção de liberar gravada junto com o encerramento"

CENTRAL=$(container central)
passo "Provocando: docker kill na central (processo que encerrou a chamada morre com a liberação pendente)"
docker kill "$CENTRAL" >/dev/null && info "morta: $CENTRAL"
sleep 3

passo "Ramal de volta (docker unpause)"
volta && trap - EXIT && info "ramal de volta às $(date +%H:%M:%S)"
_liberada() { [ "$(tool ramal-session "$ID" | json 'd["status"]')" = released ]; }
espera "sessão liberada no ramal" 120 _liberada
_sem_pendencia() { [ "$(sql_value "SELECT count(*) FROM pending_releases WHERE call_id = '$ID'")" = 0 ]; }
espera "nenhuma liberação pendente sobrando" 120 _sem_pendencia

passo "Logs: quem liberou (sweep da Central e/ou consumidor de eventos do ramal)"
logs_since central-sip "$T" | grep -F "$ID" | grep -E "Liberação pendente|Falha ao liberar" | sed 's/^/   /'
logs_since central "$T" | grep -F "$ID" | grep -E "Liberação pendente|Falha ao liberar" | sed 's/^/   /'
logs_since ramal "$T" | grep -F "$ID" | sed 's/^/   /'

passo "Estado final"
confere "$(tool ramal-session "$ID" | json 'd["status"]')" released "sessão do ramal"
espera "Auditoria gravou a chamada" 60 na_auditoria "$ID"
espera "Ramal consumiu o evento da chamada" 60 no_ramal "$ID"
_central_ok() { [ -n "$(container central)" ] && tool health "http://$(ip_of central):8080/health"; }
espera "central de volta (o ECS recriou a task)" 180 _central_ok
R=$(tool talk $A $B --seconds 1); info "$R"
confere "$(echo "$R" | json 'd["outcome"]')" answered "chamada seguinte entre os mesmos ramais completa"
fim
