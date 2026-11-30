"""Ferramentas dos cenários de falha. Roda dentro do container voip-demo-tools, na rede sip-local, então
alcança a Central, o ramal (pelo ALB emulado) e os nós de mídia em qualquer sistema (Linux ou Windows).
Só biblioteca padrão. Quem chama é o demo/lib.sh:  docker exec voip-demo-tools python /tools.py <comando> ...

Variáveis: CENTRAL (IP da task central), RAMAL_URL, MINISTACK.
"""
import argparse
import concurrent.futures as cf
import datetime as dt
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid

CENTRAL = f"http://{os.environ.get('CENTRAL', 'central')}:8080"
RAMAL = os.environ.get("RAMAL_URL", "http://ministack:4566/_alb/voip-local-ramal")
MINISTACK = os.environ.get("MINISTACK", "http://ministack:4566")


def http(method, url, body=None, timeout=10):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, (json.loads(raw) if raw else None)
        except ValueError:
            return e.code, raw.decode(errors="replace")
    except (urllib.error.URLError, OSError) as e:
        return 0, str(e)


def out(obj):
    print(json.dumps(obj, ensure_ascii=False))


# ---------- Central ----------

def register(*numbers):
    for n in numbers:
        http("POST", f"{CENTRAL}/extensions", {"number": str(n)})


def get_call(call_id):
    return http("GET", f"{CENTRAL}/calls/{call_id}")[1]


def wait_call(call_id, states, timeout):
    end = time.time() + timeout
    c = None
    while time.time() < end:
        c = get_call(call_id)
        if isinstance(c, dict) and c.get("status") in states:
            return c
        time.sleep(0.2)
    return c


def new_call(caller, callee, audio):
    register(caller, callee)
    code, r = http("POST", f"{CENTRAL}/calls", {"caller": str(caller), "callee": str(callee), "audio": audio})
    if code != 202:
        raise SystemExit(f"POST /calls devolveu {code}: {r}")
    return r["callId"]


def summarize(c):
    a = c.get("audio") or {}
    return {"callId": c["callId"], "caller": c["caller"], "callee": c["callee"], "status": c["status"],
            "outcome": c.get("outcome"), "failureReason": c.get("failureReason"),
            "node": a.get("node"), "audio": f"{a.get('host')}:{a.get('portA')}/{a.get('portB')}" if a else None}


def cmd_call(a):
    """Chamada até tocar (ou falhar). Mostra o estado final."""
    cid = new_call(a.caller, a.callee, a.audio)
    c = wait_call(cid, {"ringing", "failed", "completed"}, a.timeout)
    out(summarize(c) if isinstance(c, dict) else {"callId": cid, "erro": c})


def cmd_talk(a):
    """Chamada completa: toca, atende, conversa N s e desliga (gera o evento call.completed)."""
    cid = new_call(a.caller, a.callee, a.audio)
    c = wait_call(cid, {"ringing", "failed"}, a.timeout)
    if c.get("status") == "ringing":
        http("POST", f"{CENTRAL}/calls/{cid}/answer")
        time.sleep(a.seconds)
        http("POST", f"{CENTRAL}/calls/{cid}/hangup")
        c = wait_call(cid, {"completed"}, 5)
    out(summarize(c))


def cmd_answer(a):
    for cid in a.ids:
        print(cid, http("POST", f"{CENTRAL}/calls/{cid}/answer")[0])


def cmd_hangup(a):
    codes = fire_together(lambda cid: http("POST", f"{CENTRAL}/calls/{cid}/hangup", timeout=30)[0], a.ids)
    for cid, code in zip(a.ids, codes):
        print(cid, code)


def cmd_get(a):
    for cid in a.ids:
        c = get_call(cid)
        out(summarize(c) if isinstance(c, dict) else {"callId": cid, "erro": c})


def numbers(spec):
    lo, _, hi = spec.partition("-")
    return list(range(int(lo), int(hi or lo) + 1))


def ramal_ensure(nums):
    """Cria (ou mantém) os ramais no serviço de ramal: PUT é upsert e campo omitido mantém o valor."""
    with cf.ThreadPoolExecutor(16) as ex:
        list(ex.map(lambda n: http("PUT", f"{RAMAL}/extensions/{n}", {}), nums))


def fire_together(fn, items):
    """Dispara fn(item) para todos os itens ao mesmo tempo (uma thread por item, largada junta)."""
    barrier = threading.Barrier(len(items))

    def run(item):
        barrier.wait()
        return fn(item)

    with cf.ThreadPoolExecutor(len(items)) as ex:
        return list(ex.map(run, items))


def cmd_race(a):
    """F5: N chamadas simultâneas para poucos destinos (o recurso disputado é o ramal de destino)."""
    callers, callees = numbers(a.callers), numbers(a.callees)
    ramal_ensure(callers + callees)
    register(*(callers + callees))
    pairs = [(c, callees[i % len(callees)]) for i, c in enumerate(callers)]

    def post(pair):
        return http("POST", f"{CENTRAL}/calls", {"caller": str(pair[0]), "callee": str(pair[1]), "audio": a.audio})

    t0 = time.time()
    res = fire_together(post, pairs)
    accepted = [r["callId"] for code, r in res if code == 202]
    print(f"{len(pairs)} POST /calls disparados juntos em {time.time() - t0:.2f}s: {len(accepted)} aceitos (202)", file=sys.stderr)
    final = {}
    end = time.time() + a.timeout
    pending = set(accepted)
    while pending and time.time() < end:
        for cid in list(pending):
            c = get_call(cid)
            if isinstance(c, dict) and c["status"] in ("ringing", "failed", "completed"):
                final[cid] = c
                pending.discard(cid)
        time.sleep(0.3)
    groups = {}
    for c in final.values():
        k = c["status"] + (f" ({c['failureReason']})" if c.get("failureReason") else "")
        groups[k] = groups.get(k, 0) + 1
    if pending:
        groups["ainda sem resultado"] = len(pending)
    ringing = [c for c in final.values() if c["status"] == "ringing"]
    nodes = {}
    for c in ringing:
        n = (c.get("audio") or {}).get("node") or "-"
        nodes[n] = nodes.get(n, 0) + 1
    out({"total": len(pairs), "aceitas": len(accepted), "resultado": groups,
         "tocando_por_destino": {str(k): sum(1 for c in ringing if c["callee"] == str(k)) for k in callees},
         "tocando_por_no": nodes, "tocando": sorted(c["callId"] for c in ringing)})


def cmd_load(a):
    """F8: N chamadas completas em paralelo (1001.. -> 2001..), sem áudio. Devolve os callIds."""
    pairs = [(a.base_caller + i, a.base_callee + i) for i in range(a.count)]
    register(*[x for p in pairs for x in p])

    def talk(p):
        cid = new_call(p[0], p[1], False)
        c = wait_call(cid, {"ringing", "failed"}, 20)
        if c.get("status") == "ringing":
            http("POST", f"{CENTRAL}/calls/{cid}/answer")
            time.sleep(1)
            http("POST", f"{CENTRAL}/calls/{cid}/hangup")
        return get_call(cid)

    res = fire_together(talk, pairs)
    groups = {}
    for c in res:
        k = f"{c['status']}/{c.get('outcome') or c.get('failureReason')}"
        groups[k] = groups.get(k, 0) + 1
    out({"resultado": groups, "callIds": [c["callId"] for c in res]})


# ---------- ramal ----------

def cmd_ramal_sessions(a):
    code, r = http("GET", f"{RAMAL}/sessions?status={a.status}")
    out(r if code == 200 else {"http": code, "erro": r})


def cmd_ramal_session(a):
    for cid in a.ids:
        out(http("GET", f"{RAMAL}/sessions/{cid}")[1])


def cmd_ramal_ensure(a):
    ramal_ensure(numbers(a.numbers))


def cmd_ramal_stats(a):
    """Estatísticas por ramal (montadas só pelos eventos call.completed que o Ramal consumiu)."""
    path = f"/extensions/{a.number}/stats" if a.number else "/stats/extensions"
    code, r = http("GET", f"{RAMAL}{path}")
    out(r if code == 200 else {"http": code, "erro": r})


def cmd_ramal_events(a):
    """Últimos messageIds que o Ramal processou (inbox)."""
    code, r = http("GET", f"{RAMAL}/stats/events")
    out(r if code == 200 else {"http": code, "erro": r})


def cmd_health(a):
    code, _ = http("GET", a.url, timeout=3)
    sys.exit(0 if code == 200 else 1)


# ---------- nós de mídia ----------

def scan(table):
    req = urllib.request.Request(
        MINISTACK + "/", data=json.dumps({"TableName": table, "ConsistentRead": True}).encode(), method="POST",
        headers={"Content-Type": "application/x-amz-json-1.0", "X-Amz-Target": "DynamoDB_20120810.Scan",
                 "Authorization": "AWS4-HMAC-SHA256 Credential=test/20260101/us-east-1/dynamodb/aws4_request, "
                                  "SignedHeaders=host, Signature=0"})
    with urllib.request.urlopen(req, timeout=5) as r:
        items = json.loads(r.read())["Items"]
    return [{k: (v.get("S") if "S" in v else (int(v["N"]) if "N" in v else v)) for k, v in it.items()} for it in items]


def nodes():
    return {n["node_id"]: n for n in scan("media-nodes")}


def cmd_nodes(a):
    now = time.time()
    for n in sorted(nodes().values(), key=lambda n: n["node_id"]):
        print(f"{n['node_id']}: {n['free_ports']}/{n['total_ports']} portas livres, {n['active_sessions']} sessão(ões), "
              f"heartbeat há {now - n['last_heartbeat']:.0f}s, {n['control_url']}")


def cmd_node_stats(a):
    n = nodes()[a.node]
    code, r = http("GET", n["control_url"] + "/stats", timeout=3)
    if code != 200:
        out({"node": a.node, "http": code, "erro": r})
        return
    s = r["stats"]
    out({"node": a.node, "freePorts": s["freePorts"], "sessions": [
        {"callId": x["relay"]["callId"], "portA": x["relay"]["portA"], "portB": x["relay"]["portB"],
         "idleSeconds": x["relay"]["idleSeconds"]} for x in s["sessions"]]})


def cmd_node_race(a):
    """F5 (variante): N pedidos simultâneos de sessão num nó com 10 slots."""
    url = nodes()[a.node]["control_url"]
    ids = [f"f5-{uuid.uuid4().hex[:8]}" for _ in range(a.count)]
    res = fire_together(lambda cid: http("PUT", f"{url}/sessions/{cid}", timeout=10)[0], ids)
    groups = {}
    for code in res:
        groups[str(code)] = groups.get(str(code), 0) + 1
    ok_ids = [cid for cid, code in zip(ids, res) if code in (200, 201)]
    out({"node": a.node, "pedidos": a.count, "respostas": groups, "alocadas": ok_ids})
    if not a.keep:
        for cid in ok_ids:
            http("DELETE", f"{url}/sessions/{cid}")


def cmd_node_release(a):
    url = nodes()[a.node]["control_url"]
    for cid in a.ids:
        http("DELETE", f"{url}/sessions/{cid}")


# ---------- eventos ----------

def ts(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def cmd_event(a):
    """Um call.completed v1 válido (contrato), com ids novos ou os informados."""
    end = dt.datetime.now(dt.timezone.utc)
    start = end - dt.timedelta(seconds=40)
    answered = start + dt.timedelta(seconds=5)
    out({"messageId": a.message_id or str(uuid.uuid4()), "correlationId": str(uuid.uuid4()),
         "type": "call.completed", "version": 1, "occurredAt": ts(end),
         "payload": {"callId": a.call_id or f"demo-{uuid.uuid4().hex[:8]}", "caller": "1001", "callee": "1002",
                     "startedAt": ts(start), "answeredAt": ts(answered), "endedAt": ts(end),
                     "durationSeconds": 35, "status": "answered"}})


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("call"); s.add_argument("caller"); s.add_argument("callee")
    s.add_argument("--audio", action="store_true"); s.add_argument("--timeout", type=float, default=20); s.set_defaults(f=cmd_call)
    s = sub.add_parser("talk"); s.add_argument("caller"); s.add_argument("callee"); s.add_argument("--audio", action="store_true")
    s.add_argument("--seconds", type=float, default=2); s.add_argument("--timeout", type=float, default=20); s.set_defaults(f=cmd_talk)
    for name, f in (("answer", cmd_answer), ("hangup", cmd_hangup), ("get", cmd_get)):
        s = sub.add_parser(name); s.add_argument("ids", nargs="+"); s.set_defaults(f=f)
    s = sub.add_parser("race"); s.add_argument("--callers", default="3001-3100"); s.add_argument("--callees", default="2001-2010")
    s.add_argument("--audio", action="store_true"); s.add_argument("--timeout", type=float, default=30); s.set_defaults(f=cmd_race)
    s = sub.add_parser("load"); s.add_argument("count", type=int); s.add_argument("--base-caller", type=int, default=1001)
    s.add_argument("--base-callee", type=int, default=2001); s.set_defaults(f=cmd_load)
    s = sub.add_parser("ramal-sessions"); s.add_argument("--status", default="open"); s.set_defaults(f=cmd_ramal_sessions)
    s = sub.add_parser("ramal-session"); s.add_argument("ids", nargs="+"); s.set_defaults(f=cmd_ramal_session)
    s = sub.add_parser("ramal-ensure"); s.add_argument("numbers"); s.set_defaults(f=cmd_ramal_ensure)
    s = sub.add_parser("ramal-stats"); s.add_argument("number", nargs="?"); s.set_defaults(f=cmd_ramal_stats)
    s = sub.add_parser("ramal-events"); s.set_defaults(f=cmd_ramal_events)
    s = sub.add_parser("health"); s.add_argument("url"); s.set_defaults(f=cmd_health)
    s = sub.add_parser("nodes"); s.set_defaults(f=cmd_nodes)
    s = sub.add_parser("node-stats"); s.add_argument("node"); s.set_defaults(f=cmd_node_stats)
    s = sub.add_parser("node-race"); s.add_argument("node"); s.add_argument("--count", type=int, default=100)
    s.add_argument("--keep", action="store_true"); s.set_defaults(f=cmd_node_race)
    s = sub.add_parser("node-release"); s.add_argument("node"); s.add_argument("ids", nargs="+"); s.set_defaults(f=cmd_node_release)
    s = sub.add_parser("event"); s.add_argument("--call-id"); s.add_argument("--message-id"); s.set_defaults(f=cmd_event)
    a = p.parse_args()
    a.f(a)


if __name__ == "__main__":
    main()
