#!/usr/bin/env bash
# F5 — Corrida pelo recurso: 100 requisições simultâneas para 10 unidades.
#   ./demo/f5.sh        100 chamadas simultâneas (ramais 3001-3100) para 10 ramais de destino (2001-2010)
#   ./demo/f5.sh no     100 pedidos simultâneos de sessão no media-1, que tem 10 slots (40 portas / 4)
source "$(dirname "$0")/lib.sh"
preparar

if [ "${1:-}" = no ]; then
  titulo "F5 — Corrida pelo recurso: 100 pedidos de sessão simultâneos num nó de mídia com 10 slots"
  esperado "exatamente 10 sessões abertas (201) e 90 recusadas (503 sem portas livres)"
  passo "Provocando: 100 PUT /sessions simultâneos no media-1"
  R=$(tool node-race media-1 --count 100 --keep); info "$R"
  confere "$(echo "$R" | json 'd["respostas"].get("201", 0)')" 10 "sessões abertas"
  confere "$(echo "$R" | json 'd["respostas"].get("503", 0)')" 90 "recusadas"
  passo "Estado: heartbeat (o media-1 publica 0 portas livres na hora)"
  sleep 1; tool nodes | sed 's/^/   /'
  passo "Limpando: DELETE das 10 sessões"
  tool node-release media-1 $(echo "$R" | json '" ".join(d["alocadas"])')
  sleep 1; tool nodes | sed 's/^/   /'
  fim
fi

titulo "F5 — Corrida pelo recurso: 100 chamadas simultâneas para 10 ramais de destino"
esperado "exatamente 10 chamadas tocando (uma por destino) e 90 failed (callee_busy); no ramal, 10 sessões abertas; nos nós de mídia, 10 sessões (cada chamada no nó com mais portas livres)"

passo "Provocando: 100 POST /calls disparados juntos (chamadores 3001-3100, destinos 2001-2010, com áudio)"
R=$(tool race --audio); info "$(echo "$R" | json '{k: v for k, v in d.items() if k != "tocando"}')"
confere "$(echo "$R" | json 'd["resultado"].get("ringing", 0)')" 10 "tocando"
confere "$(echo "$R" | json 'd["resultado"].get("failed (callee_busy)", 0)')" 90 "recusadas (callee_busy)"
confere "$(echo "$R" | json 'max(d["tocando_por_destino"].values())')" 1 "no máximo uma por destino"

passo "Estado: banco da Central, ramal e nós de mídia"
sql_central "SELECT callee, count(*) FILTER (WHERE status = 'ringing') AS tocando, count(*) FILTER (WHERE failure_reason = 'callee_busy') AS recusadas FROM calls WHERE caller::int BETWEEN 3001 AND 3100 AND started_at > now() - interval '2 minutes' GROUP BY callee ORDER BY callee;"
confere "$(tool ramal-sessions | json 'sum(1 for s in d if 2001 <= int(s["callee"]) <= 2010)')" 10 "sessões abertas no ramal"
tool nodes | sed 's/^/   /'

passo "Limpando: desligando as 10 chamadas (ramais, sessões e portas voltam)"
tool hangup $(echo "$R" | json '" ".join(d["tocando"])') >/dev/null
sleep 2
tool nodes | sed 's/^/   /'
confere "$(tool ramal-sessions | json 'sum(1 for s in d if 2001 <= int(s["callee"]) <= 2010)')" 0 "nenhuma sessão aberta no ramal"
fim
