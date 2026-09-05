"""A tiny HTTP service for the API-console acceptance test.

It exists to give the console something real to call and — more importantly — to provide a second,
independent record of what happened. Checking that the app *says* it got 200 proves nothing about
whether a request was made; the server's log is the other end of the wire.
"""

import http.server, json, socketserver, sys

PORT = int(sys.argv[1])
LOG = sys.argv[2]


class Handler(http.server.BaseHTTPRequestHandler):
    def _record(self):
        with open(LOG, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path}) + "\n")

    def do_GET(self):
        self._record()
        body = json.dumps({"status": "ok", "service": "orders"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        self._record()
        self.send_response(201)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", PORT), Handler) as httpd:
    httpd.serve_forever()
