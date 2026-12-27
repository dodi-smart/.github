"""A private git host on 127.0.0.1, as strict about Authorization as GitHub.

    private-git.py <bare repo> <expected header value> <port file>

One header with the expected value is served by git http-backend. None is a 401.
Two are a 400, whatever they hold. The port goes to <port file> once it listens.
"""
import os
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

repo, expected, port_file = sys.argv[1:]


class Handler(BaseHTTPRequestHandler):
    def serve(self):
        sent = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        auth = self.headers.get_all("Authorization") or []
        if len(auth) > 1:
            return self.send_error(400, 'Duplicate header: "Authorization"')
        if auth != [expected]:
            return self.send_error(401)
        path, _, query = self.path.partition("?")
        reply = subprocess.run(
            ["git", "http-backend"],
            input=sent,
            stdout=subprocess.PIPE,
            env={
                **os.environ,
                "GIT_PROJECT_ROOT": os.path.dirname(repo),
                "GIT_HTTP_EXPORT_ALL": "1",
                "GIT_PROTOCOL": self.headers.get("Git-Protocol", ""),
                "REQUEST_METHOD": self.command,
                "PATH_INFO": path,
                "QUERY_STRING": query,
                "CONTENT_TYPE": self.headers.get("Content-Type", ""),
                "CONTENT_LENGTH": str(len(sent)),
            },
        ).stdout
        head, _, body = reply.partition(b"\r\n\r\n")
        self.send_response(200)
        for line in head.decode().split("\r\n"):
            self.send_header(*line.split(": ", 1))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = serve


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
