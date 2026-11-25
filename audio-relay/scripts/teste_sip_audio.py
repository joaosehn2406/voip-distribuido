"""Teste de ponta a ponta do áudio pelos nós de mídia, sem softphone: quatro "ramais" (1001, 1002, 1003, 1004)
falam SIP de verdade com a central-sip e trocam pacotes RTP pelos nós de mídia (media-1, media-2).

Roda num container na rede do MiniStack (as tasks awsvpc não publicam portas no host):

    docker run --rm --network sip-local -v "$PWD/audio-relay/scripts:/s:ro" python:3.12-alpine \
        python /s/teste_sip_audio.py <IP-da-central-sip>

Confere, seguindo o desenho:
  - heartbeat dos nós na tabela media-nodes (DynamoDB do MiniStack)
  - chamada 1 (1001 -> 1002) vai para o nó com MAIS portas livres; SDP reescrito para ele
  - RTP nos dois sentidos passando pelo nó
  - chamada 2 (1003 -> 1004), com a 1 ainda no ar, vai para o OUTRO nó (agora com mais portas livres)
  - BYE libera as sessões nos nós e as portas voltam no heartbeat
Sai com código 0 se tudo passou. MINISTACK (padrão http://ministack:4566) aponta para o MiniStack.
"""
import json
import os
import re
import socket
import sys
import time
import urllib.request
import uuid

CENTRAL = (sys.argv[1] if len(sys.argv) > 1 else "central-sip", int(sys.argv[2]) if len(sys.argv) > 2 else 5060)
MINISTACK = os.environ.get("MINISTACK", "http://ministack:4566")
NODES_TABLE = os.environ.get("MEDIA_NODES_TABLE", "media-nodes")
PACKETS = 50
failures = []


def check(ok, msg):
    print(("  ok   " if ok else "  FALHOU ") + msg)
    if not ok:
        failures.append(msg)


def my_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.connect(CENTRAL)
    ip = s.getsockname()[0]
    s.close()
    return ip


IP = my_ip()


# ---------- DynamoDB (MiniStack aceita a chamada JSON direta, sem SDK) ----------

def media_nodes():
    """Scan em media-nodes: {node_id: {...}} com host, control_url, free_ports, last_heartbeat."""
    req = urllib.request.Request(
        MINISTACK + "/", data=json.dumps({"TableName": NODES_TABLE, "ConsistentRead": True}).encode(), method="POST",
        headers={"Content-Type": "application/x-amz-json-1.0", "X-Amz-Target": "DynamoDB_20120810.Scan",
                 "Authorization": "AWS4-HMAC-SHA256 Credential=test/20260101/us-east-1/dynamodb/aws4_request, "
                                  "SignedHeaders=host, Signature=0"})
    with urllib.request.urlopen(req, timeout=5) as r:
        items = json.loads(r.read())["Items"]
    nodes = {}
    for it in items:
        flat = {k: (v.get("S") if "S" in v else int(v["N"])) for k, v in it.items()}
        nodes[flat["node_id"]] = flat
    return nodes


def best_node(nodes):
    """A mesma regra da Central: heartbeat recente, mais portas livres, empate pelo nome."""
    now = time.time()
    alive = [n for n in nodes.values() if now - n["last_heartbeat"] <= 15 and n["free_ports"] >= 4]
    return sorted(alive, key=lambda n: (-n["free_ports"], n["node_id"]))[0]["node_id"] if alive else None


def node_of(nodes, host, port):
    return next((n for n in nodes.values()
                 if n["host"] == host and n["port_min"] <= port <= n["port_max"]), None)


def show_nodes(nodes):
    now = time.time()
    for n in sorted(nodes.values(), key=lambda n: n["node_id"]):
        print(f"     {n['node_id']}: {n['free_ports']}/{n['total_ports']} portas livres, "
              f"{n['active_sessions']} sessão(ões), heartbeat há {now - n['last_heartbeat']:.0f}s, controle {n['control_url']}")


# ---------- SIP ----------

class Phone:
    def __init__(self, user):
        self.user = user
        self.sip = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sip.bind((IP, 0))
        self.rtp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.rtp.bind((IP, 0))
        self.sip_port = self.sip.getsockname()[1]
        self.rtp_port = self.rtp.getsockname()[1]
        self.tag = uuid.uuid4().hex[:8]

    def send(self, text):
        self.sip.sendto(text.encode(), CENTRAL)

    def recv(self, want, timeout=25.0):
        """Espera uma mensagem SIP cuja primeira linha casa com a regex `want` (ignora as outras)."""
        end = time.time() + timeout
        while time.time() < end:
            self.sip.settimeout(max(0.1, end - time.time()))
            try:
                data, _ = self.sip.recvfrom(65535)
            except socket.timeout:
                break
            msg = parse(data.decode(errors="replace"))
            if re.match(want, msg["first"]):
                return msg
        raise TimeoutError(f"{self.user}: não chegou '{want}' em {timeout}s")

    def sdp(self):
        return (f"v=0\r\no=- 1 1 IN IP4 {IP}\r\ns=teste\r\nc=IN IP4 {IP}\r\nt=0 0\r\n"
                f"m=audio {self.rtp_port} RTP/AVP 0 8 101\r\na=rtcp:{self.rtp_port + 1}\r\n"
                f"a=rtpmap:0 PCMU/8000\r\na=sendrecv\r\n")


def parse(raw):
    head, _, body = raw.partition("\r\n\r\n")
    lines = head.split("\r\n")
    headers = []
    for line in lines[1:]:
        name, _, value = line.partition(":")
        headers.append((name.strip(), value.strip()))
    return {"first": lines[0], "headers": headers, "body": body}


def header(msg, name):
    return next((v for k, v in msg["headers"] if k.lower() == name.lower()), None)


def media_of(sdp):
    host = re.search(r"^c=IN IP4 (\S+)", sdp, re.M).group(1)
    port = int(re.search(r"^m=audio (\d+)", sdp, re.M).group(1))
    return host, port


def request(method, uri, phone, call_id, cseq, to, extra="", body=""):
    via = f"SIP/2.0/UDP {IP}:{phone.sip_port};branch=z9hG4bK{uuid.uuid4().hex[:12]};rport"
    ctype = "Content-Type: application/sdp\r\n" if body else ""
    return (f"{method} {uri} SIP/2.0\r\nVia: {via}\r\nMax-Forwards: 70\r\n"
            f"From: <sip:{phone.user}@voip>;tag={phone.tag}\r\nTo: {to}\r\nCall-ID: {call_id}\r\n"
            f"CSeq: {cseq} {method}\r\nContact: <sip:{phone.user}@{IP}:{phone.sip_port}>\r\n{extra}{ctype}"
            f"Content-Length: {len(body.encode())}\r\n\r\n{body}")


def response(req, code, reason, phone, body=""):
    vias = "".join(f"Via: {v}\r\n" for k, v in req["headers"] if k.lower() == "via")
    to = header(req, "To")
    if ";tag=" not in to:
        to += f";tag={phone.tag}"
    ctype = "Content-Type: application/sdp\r\n" if body else ""
    return (f"SIP/2.0 {code} {reason}\r\n{vias}From: {header(req, 'From')}\r\nTo: {to}\r\n"
            f"Call-ID: {header(req, 'Call-ID')}\r\nCSeq: {header(req, 'CSeq')}\r\n"
            f"Contact: <sip:{phone.user}@{IP}:{phone.sip_port}>\r\n{ctype}Content-Length: {len(body.encode())}\r\n\r\n{body}")


def http_json(url, timeout=2.0):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.loads(r.read())


# ---------- uma chamada ----------

def place_call(caller, callee, label):
    """INVITE -> 180 -> 200 -> ACK. Devolve o contexto da chamada (nó, portas, To do 200)."""
    before = media_nodes()
    expected = best_node(before)
    print(f"{label}. INVITE {caller.user} -> {callee.user} (nó esperado: {expected}, o de mais portas livres)")
    call_id = f"teste-{uuid.uuid4().hex[:10]}"
    t0 = time.time()
    caller.send(request("INVITE", f"sip:{callee.user}@voip", caller, call_id, 1, f"<sip:{callee.user}@voip>", body=caller.sdp()))
    invite = callee.recv(r"INVITE ")
    host, port_b = media_of(invite["body"])
    node = node_of(before, host, port_b)
    print(f"     INVITE chegou no {callee.user} em {time.time() - t0:.1f}s; SDP aponta para {host}:{port_b}")
    check(node is not None, f"SDP aponta para um nó de mídia ({node['node_id'] if node else '?'}), não para o {caller.user} ({IP})")
    check(node is not None and node["node_id"] == expected, f"a Central escolheu o nó com mais portas livres ({expected})")
    check("a=rtcp:" not in invite["body"], "a=rtcp removido do SDP")

    callee.send(response(invite, 180, "Ringing", callee))
    caller.recv(r"SIP/2.0 180")
    callee.send(response(invite, 200, "OK", callee, body=callee.sdp()))
    ok = caller.recv(r"SIP/2.0 200")
    host_a, port_a = media_of(ok["body"])
    check(host_a == host and port_a == port_b - 2, f"SDP do 200 OK aponta o {caller.user} para a perna A ({host_a}:{port_a})")
    caller.send(request("ACK", f"sip:{callee.user}@{IP}:{callee.sip_port}", caller, call_id, 1, header(ok, "To")))
    callee.recv(r"ACK ")
    return {"caller": caller, "callee": callee, "call_id": call_id, "to": header(ok, "To"),
            "host": host, "port_a": port_a, "port_b": port_b, "node": node}


def talk(c, packets):
    caller, callee = c["caller"], c["callee"]
    got = {caller.user: set(), callee.user: set()}
    for p in (caller, callee):
        p.rtp.settimeout(0.02)
    for i in range(packets):
        caller.rtp.sendto(f"{caller.user}-{i}".encode(), (c["host"], c["port_a"]))
        callee.rtp.sendto(f"{callee.user}-{i}".encode(), (c["host"], c["port_b"]))
        for p in (caller, callee):
            try:
                while True:
                    data, src = p.rtp.recvfrom(2048)
                    got[p.user].add((data.decode(), src))
            except socket.timeout:
                pass
    heard_callee = {d for d, s in got[caller.user] if d.startswith(callee.user + "-")}
    heard_caller = {d for d, s in got[callee.user] if d.startswith(caller.user + "-")}
    src_a = {s for d, s in got[caller.user]}
    src_b = {s for d, s in got[callee.user]}
    check(len(heard_callee) >= packets - 2, f"{caller.user} ouviu o {callee.user}: {len(heard_callee)}/{packets} pacotes")
    check(len(heard_caller) >= packets - 2, f"{callee.user} ouviu o {caller.user}: {len(heard_caller)}/{packets} pacotes")
    # A porta de origem prova que passou pelo nó. O IP pode ser outro atrás de NAT (ex.: modo host).
    check(all(s[1] == c["port_a"] for s in src_a) and all(s[1] == c["port_b"] for s in src_b),
          f"todo o áudio saiu das portas do nó ({caller.user} <- {sorted(src_a)}, {callee.user} <- {sorted(src_b)})")


def node_sessions(node):
    stats = http_json(node["control_url"] + "/stats")["stats"]
    return {s["relay"]["portA"]: s for s in stats["sessions"]}, stats["freePorts"]


def hang_up(c):
    caller, callee = c["caller"], c["callee"]
    caller.send(request("BYE", f"sip:{callee.user}@{IP}:{callee.sip_port}", caller, c["call_id"], 2, c["to"]))
    bye = callee.recv(r"BYE ")
    callee.send(response(bye, 200, "OK", callee))
    caller.recv(r"SIP/2.0 200")


def main():
    phones = [Phone(u) for u in ("1001", "1002", "1003", "1004")]
    print(f"Central SIP em {CENTRAL[0]}:{CENTRAL[1]}; ramais em {IP}; tabela {NODES_TABLE} em {MINISTACK}")

    print("1. Heartbeat dos nós de mídia")
    nodes = media_nodes()
    show_nodes(nodes)
    alive = [n for n in nodes.values() if time.time() - n["last_heartbeat"] <= 15]
    check(len(alive) >= 1, f"{len(alive)} nó(s) com heartbeat recente")

    print("2. REGISTER")
    for p in phones:
        p.send(request("REGISTER", "sip:voip", p, f"reg-{p.user}-{p.tag}", 1, f"<sip:{p.user}@voip>", "Expires: 300\r\n"))
        check(p.recv(r"SIP/2.0 200")["first"].startswith("SIP/2.0 200"), f"{p.user} registrado")

    c1 = place_call(phones[0], phones[1], "3")
    print(f"4. RTP pelo {c1['node']['node_id']} ({PACKETS} pacotes cada lado)")
    talk(c1, PACKETS)
    sessions, free = node_sessions(c1["node"])
    s = sessions.get(c1["port_a"])
    check(s is not None, f"/stats do {c1['node']['node_id']}: sessão nas portas {c1['port_a']}/{c1['port_b']}, {free} portas livres")
    if s:
        print(f"     A {s['relay']['rtp']['a']['peer']} ({s['relay']['rtp']['a']['packetsIn']} in), "
              f"B {s['relay']['rtp']['b']['peer']} ({s['relay']['rtp']['b']['packetsIn']} in)")

    c2 = place_call(phones[2], phones[3], "5")
    if len(alive) >= 2:
        check(c2["node"] and c2["node"]["node_id"] != c1["node"]["node_id"],
              f"com a chamada 1 no ar, a 2 foi para o outro nó ({c2['node']['node_id'] if c2['node'] else '?'})")
    print(f"6. RTP pelo {c2['node']['node_id'] if c2['node'] else '?'} (20 pacotes cada lado)")
    talk(c2, 20)
    print("     heartbeat com as duas chamadas no ar:")
    show_nodes(media_nodes())

    print("7. BYE nas duas (a Central libera as sessões nos nós)")
    hang_up(c1)
    hang_up(c2)
    released = False
    for _ in range(20):
        time.sleep(0.5)
        if all(c["port_a"] not in node_sessions(c["node"])[0] for c in (c1, c2) if c["node"]):
            released = True
            break
    check(released, "sessões encerradas nos nós depois do BYE")
    back = False
    for _ in range(14):
        nodes = media_nodes()
        if all(n["free_ports"] == n["total_ports"] for n in nodes.values()):
            back = True
            break
        time.sleep(0.5)
    show_nodes(nodes)
    check(back, "heartbeat voltou a mostrar todas as portas livres")

    print("\nRESULTADO: " + ("tudo certo" if not failures else f"{len(failures)} falha(s)"))
    return 0 if not failures else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except TimeoutError as e:
        print(f"  FALHOU {e}")
        sys.exit(1)
