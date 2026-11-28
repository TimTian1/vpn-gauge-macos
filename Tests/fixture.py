"""Serve synthetic Mihomo responses over local TCP."""
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from itertools import count
from pathlib import Path


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def handle(self):
        try:
            super().handle()
        except ConnectionResetError:
            pass  # A denied request may reset an idle HTTP/1.1 connection.

    def do_GET(self):
        if self.path.startswith("/reuse/"):
            self.reuse_request()
            return
        if self.path.startswith("/paced/"):
            self.paced_body(int(self.path.rsplit("/", 1)[1]), download=True)
            return
        if self.path == "/configs":
            if self.headers.get("Authorization") != "Bearer fixture-only":
                self.send_error(401)
                return
            body = json.loads((root / "runtime-ports.json").read_text())
        elif self.path == "/proxies":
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
        if self.path.startswith("/reuse/"):
            self.reuse_request()
            return
        if self.path == "/paced":
            self.paced_body(size, download=False)
            return
        count = len(self.rfile.read(size))
        if self.path in ("/timeout-after-upload", "/idle-after-upload", "/cancel-after-upload"):
            # Accept every byte but never acknowledge the request. Observe the
            # client closing its connection when the deadline or cancel fires.
            case = self.path[1:]
            (root / (case + ".received")).write_text(str(count))
            self.connection.settimeout(15)
            try:
                closed = self.rfile.read(1) == b""
            except ConnectionResetError:
                closed = True
            except TimeoutError:
                closed = False
            if closed:
                (root / (case + ".closed")).touch()
            return
        with (root / "payload-received").open("a") as log:
            log.write(f"{count}\n")
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def reuse_request(self):
        _, _, name, action = self.path.split("/")
        if not hasattr(self, "connection_number"):
            # One handler serves every request on one accepted TCP socket.
            self.connection_number = next(connection_numbers)
        posted = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        response = bytes(32 * 1024) if action == "download" else b""
        with (root / ("reuse-" + name)).open("a") as log:
            receipt = {"socket": self.connection_number, "port": self.client_address[1],
                       "method": self.command, "posted": len(posted)}
            log.write(json.dumps(receipt) + "\n")
        self.send_response(200)
        self.send_header("Content-Length", str(len(response)))
        if action == "close":
            self.send_header("Connection", "close")
        self.end_headers()
        if response:
            self.wfile.write(response)

    def paced_body(self, size, download):
        # Pace the actual body in both directions. An upload receives its HTTP
        # acknowledgement only after the server has consumed the last byte.
        record = root / f"paced-{self.command}-{size}"
        record.with_suffix(".started").touch()
        transferred = 0
        try:
            if download:
                self.send_response(200)
                self.send_header("Content-Length", str(size))
                self.end_headers()
            while transferred < size:
                time.sleep(0.15)  # 4 KiB per tick is about 0.22 Mbps.
                length = min(4096, size - transferred)
                if download:
                    transferred += self.wfile.write(bytes(length))
                else:
                    chunk = self.rfile.read(length)
                    if not chunk:
                        return
                    transferred += len(chunk)
            temporary = record.with_suffix(".tmp")
            temporary.write_text(str(transferred))
            temporary.replace(record.with_suffix(".complete"))
            if not download:
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass  # The client can time out before the old large body completes.


root = Path(sys.argv[1])
connection_numbers = count(1)
tcp = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(root / "port.tmp").write_text(str(tcp.server_port))
os.rename(root / "port.tmp", root / "port")
tcp.serve_forever()
