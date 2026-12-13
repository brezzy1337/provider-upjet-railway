#!/usr/bin/env python3
"""Local HTTPS stub of a Hermes context bundle, for hack/native-cluster.sh verify.

verify starts it (workload_context_bundle_runs), runs the context-bundle init
container's script against it and stops it by its pid. Python 3 standard
library only, like the script under test. Harness only: it serves made-up
text and knows one fake token.

    context-bundle-stub.py STATE_DIR PORT CERT KEY

Listens on 127.0.0.1:PORT with the certificate CERT and its key KEY. Nothing
secret is on its command line: the bearer token it expects is read from
STATE_DIR/token. Once it listens it creates STATE_DIR/ready.

How it answers is read from STATE_DIR/mode before every request, so the
harness changes the mode between two runs without a restart:

    serve LABEL          200 for the four bundle files
    missing LABEL NAME   as serve, but 404 for the file NAME
    redirect LABEL       302 for the four bundle files, to
                         /redirect-target/<file> on this server, which
                         answers 200 in this mode (so a redirect that was
                         followed would succeed, and would be in the log)

A bundle file is /api/deploy/hermes-context-bundle/<file>, <file> one of
SOUL.md, soul.md, system_prompt.md, doctrine.md, and its body is the line
"LABEL <file>". Without "Authorization: Bearer <token>" a bundle file answers
404, whatever the mode. Everything else answers 404.

Every request is one line of STATE_DIR/requests.log:

    GET <path> auth=<ok|bad|none> <status>

auth says whether the Authorization header was the expected one (ok), another
value (bad) or absent (none). The header's value is never written anywhere.

The stub ends by itself when the process that started it is gone, and after
ten minutes at the latest, so a harness that was killed leaves no listener.
"""
import http.server
import os
import ssl
import sys
import threading
import time

BASE = "/api/deploy/hermes-context-bundle"
REDIRECT = "/redirect-target"
FILES = ("SOUL.md", "soul.md", "system_prompt.md", "doctrine.md")
MAX_SECONDS = 600


def watchdog(parent):
    started = time.monotonic()
    while True:
        time.sleep(1)
        if os.getppid() != parent or time.monotonic() - started > MAX_SECONDS:
            os._exit(0)


def bundle_file(path, prefix):
    # The file name when path is <prefix>/<one of FILES>, or "".
    if path.startswith(prefix + "/") and path[len(prefix) + 1:] in FILES:
        return path[len(prefix) + 1:]
    return ""


def main():
    if len(sys.argv) != 5:
        print("usage: context-bundle-stub.py STATE_DIR PORT CERT KEY", file=sys.stderr)
        return 2
    state, port, cert, key = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
    with open(os.path.join(state, "token"), encoding="utf-8") as handle:
        token = handle.read().strip()
    if not token:
        print("empty token file in " + state, file=sys.stderr)
        return 2
    mode_path = os.path.join(state, "mode")
    log_path = os.path.join(state, "requests.log")

    class Handler(http.server.BaseHTTPRequestHandler):
        # A client that connects and says nothing must not hold the stub.
        timeout = 10

        def log_message(self, format, *args):
            pass

        def do_GET(self):
            header = self.headers.get("Authorization")
            if header is None:
                auth = "none"
            elif header == "Bearer " + token:
                auth = "ok"
            else:
                auth = "bad"
            try:
                with open(mode_path, encoding="utf-8") as handle:
                    mode = handle.read().split()
            except OSError:
                mode = []
            kind = mode[0] if mode else ""
            label = mode[1] if len(mode) > 1 else ""
            status, body, location = 404, b"", ""
            name = bundle_file(self.path, BASE)
            target = bundle_file(self.path, REDIRECT)
            if kind == "redirect" and target:
                status, body = 200, (label + " " + target + "\n").encode("utf-8")
            elif auth == "ok" and name:
                if kind == "serve" or (kind == "missing" and mode[2:3] != [name]):
                    status, body = 200, (label + " " + name + "\n").encode("utf-8")
                elif kind == "redirect":
                    status = 302
                    location = "https://127.0.0.1:" + str(port) + REDIRECT + "/" + name
            with open(log_path, "a", encoding="utf-8") as handle:
                handle.write("GET " + self.path + " auth=" + auth + " " + str(status) + "\n")
            self.send_response(status)
            if location:
                self.send_header("Location", location)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = http.server.HTTPServer(("127.0.0.1", port), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=watchdog, args=(os.getppid(),), daemon=True).start()
    with open(os.path.join(state, "ready"), "w", encoding="utf-8") as handle:
        handle.write("ready\n")
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
