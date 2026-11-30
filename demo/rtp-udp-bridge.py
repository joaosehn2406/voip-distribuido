#!/usr/bin/env python3
"""Forward Windows RTP/RTCP on 11000/11100 ranges to host media nodes.

Published UDP ports work on Docker Desktop for Windows when direct host-network
UDP replies do not. A socket per softphone endpoint preserves the relay's
source pinning and forwards its responses back through the published port.
"""
import socket
import threading
import os

GATEWAY = os.environ["VOIP_GATEWAY"]


def serve(original):
    published = original + 1000
    server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    server.bind(("0.0.0.0", published))
    peers = {}

    def from_media(client, upstream):
        while True:
            try:
                packet, _ = upstream.recvfrom(65535)
                server.sendto(packet, client)
            except OSError:
                return

    while True:
        packet, client = server.recvfrom(65535)
        if client not in peers:
            upstream = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            upstream.bind(("0.0.0.0", 0))
            peers[client] = upstream
            threading.Thread(target=from_media, args=(client, upstream), daemon=True).start()
            print(f"port={published} client={client} upstream={upstream.getsockname()}", flush=True)
        peers[client].sendto(packet, (GATEWAY, original))


for base in (10000, 10100):
    for port in range(base, base + 40):
        threading.Thread(target=serve, args=(port,), daemon=True).start()

print("RTP bridge ready: 11000-11039 and 11100-11139", flush=True)
threading.Event().wait()
