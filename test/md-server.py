#!/usr/bin/env python3
"""The lab's stand-in for Scaleway's metadata server: GET /user_data/<key>
answers the file out/md/<caller's address>/<key>, and only to a caller on a
privileged source port, like Scaleway's. run.sh rewrites a node's files to
change its metadata (a new runtime key, a rebuilt node)."""
import http.server, os, sys

ROOT = sys.argv[1]

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ip, port = self.client_address[:2]
        key = self.path.removeprefix("/user_data/")
        path = os.path.join(ROOT, ip, key)
        if port >= 1024:
            self.send_response(403); self.end_headers(); return
        if "/" in key or not os.path.isfile(path):
            self.send_response(404); self.end_headers(); return
        body = open(path, "rb").read()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass

http.server.ThreadingHTTPServer(("0.0.0.0", 80), H).serve_forever()
