#!/usr/bin/env python3
"""Forward SIP UDP between Docker published port 5060 and the Docker host gateway.

One upstream socket per client keeps the Central SIP registration endpoint stable,
so server-initiated INVITEs can travel back to the correct softphone.
"""
import socket
import threading
import re
import os

LISTEN = ("0.0.0.0", 5060)
UPSTREAM = (os.environ["VOIP_GATEWAY"], 5060)
PUBLIC_SIP = f'{os.environ["VOIP_PUBLIC_IP"]}:5060'.encode()
BRIDGE_SIP = f'{os.environ["VOIP_PUBLIC_IP"]}:5070'.encode()
peers = {}
lock = threading.Lock()

server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
server.bind(LISTEN)


def from_central(client, upstream):
    while True:
        try:
            packet, _ = upstream.recvfrom(65535)
            # Keep Record-Route and Via on the published port for ACK/BYE too.
            packet = packet.replace(PUBLIC_SIP, BRIDGE_SIP)
            # The media nodes use 10000-10039 and 10100-10139 inside the VM.
            # Windows reaches them through published UDP ports shifted by 1000.
            if b"\r\n\r\nv=0" in packet:
                packet = re.sub(rb"(?m)^(m=audio |a=rtcp:)(10(?:0[0-3][0-9]|1[0-3][0-9]))(?=\s|$)",
                                lambda m: m.group(1) + str(int(m.group(2)) + 1000).encode(), packet)
            server.sendto(packet, client)
        except OSError:
            return


print(f"SIP bridge {LISTEN} -> {UPSTREAM}", flush=True)
while True:
    packet, client = server.recvfrom(65535)
    with lock:
        if client not in peers:
            upstream = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            upstream.bind(("0.0.0.0", 0))
            peers[client] = upstream
            threading.Thread(target=from_central, args=(client, upstream), daemon=True).start()
            print(f"client={client} upstream={upstream.getsockname()}", flush=True)
        upstream = peers[client]
    upstream.sendto(packet, UPSTREAM)
