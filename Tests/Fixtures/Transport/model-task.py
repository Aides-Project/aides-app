"""Receive the final synthetic model HTTP body only on IPv4 loopback."""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

class Endpoint(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        with Path("requests.log").open("ab") as stream:
            stream.write(body + b"\n")
        result = json.dumps({"items":[{"id":0,"text":"欢迎 ⟦0.0⟧"}]},ensure_ascii=False)
        response = json.dumps({"status":"completed","output":[{"type":"message","role":"assistant",
            "content":[{"type":"output_text","text":result}]}],"usage":{"input_tokens":64,"output_tokens":22}})
        self.send_response(200)
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response.encode("ascii"))

    def log_message(self,*args):
        pass

server = HTTPServer(("127.0.0.1",0),Endpoint)
print(server.server_address[1],flush=True)
server.serve_forever()
