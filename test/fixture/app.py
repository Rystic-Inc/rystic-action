"""The licensed tests' app: a web service that reads GitHub.

GET /health answers ok. GET /open-pulls answers {"open": n}, the number of open
pull requests on tb-owner/tb-repo, read from FIXTURE_GITHUB_API.
"""

import json
import os
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API = os.environ.get("FIXTURE_GITHUB_API", "http://localhost:20481")
PORT = int(os.environ.get("PORT", "8000"))


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            return self.reply(200, {"ok": True})
        if self.path == "/open-pulls":
            req = urllib.request.Request(
                API + "/repos/tb-owner/tb-repo/pulls?state=open",
                headers={"Authorization": "token ghp_placeholder", "Accept": "application/vnd.github+json"},
            )
            with urllib.request.urlopen(req, timeout=10) as resp:
                pulls = json.load(resp)
            return self.reply(200, {"open": len(pulls)})
        return self.reply(404, {"error": "not found"})

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    print(f"app listening on :{PORT}, GitHub at {API}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
