"""Serve synthetic Mihomo responses over local TCP."""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == "/proxies":
            kinds = {"Node": "Hysteria2", "Bypass": "Direct", "Group": "Selector",
                     "Block": "Reject", "Experimental": "Unrecognized"}
            body = {"proxies": {k: {"type": v} for k, v in kinds.items()}}
        elif self.path == "/connections":
            samples = [
                ("proxied", ["Node", "Group"], "31001"),
                ("direct", ["Bypass", "Group"], "31002"),
                ("unknown", ["Experimental", "Node"], "31003"),
                ("blocked", ["Block"], "31004"),
                ("no-chain", [], "31005"),
                ("direct-leaf", ["Bypass", "Node"], "31006"),
                ("selector-leaf", ["Group", "Node"], "31007"),
            ]
            body = {"connections": [
                {"id": flow, "upload": 100, "download": 120, "chains": chain,
                 "metadata": {"sourcePort": port, "host": "speed.cloudflare.com",
                              "destinationPort": "443", "sourceIP": "127.0.0.1"}}
                for flow, chain, port in samples
            ]}
        else:
            self.send_error(404)
            return
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        size = int(self.headers["Content-Length"])
        count = len(self.rfile.read(size))
        (root / "payload-received").write_text(str(count))
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()


root = Path(sys.argv[1])
tcp = HTTPServer(("127.0.0.1", 0), Handler)
(root / "port.tmp").write_text(str(tcp.server_port))
os.rename(root / "port.tmp", root / "port")
tcp.serve_forever()
