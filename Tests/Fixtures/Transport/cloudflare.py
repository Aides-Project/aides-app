"""Isolated synthetic API. The only listener is a loopback socket."""
import json
from urllib.parse import urlsplit, parse_qs
import http.server
import pathlib
import ssl
import subprocess


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


pathlib.Path("config").write_text("""
[req]
distinguished_name = dn
[dn]
[root]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
[server]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:api.cloudflare.com,DNS:dash.cloudflare.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
            "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=api.cloudflare.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


account, zone = "a"*32, "b"*32
site = dict(id=zone, account=dict(id=account), status="active",
            name="test.example", name_servers=["ns.test.example"])


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, data):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(raw)))
        if status == 429:
            self.send_header("Retry-After", "21")
        self.end_headers()
        self.wfile.write(raw)

    def ok(self, result, **fields):
        self.respond(200, dict(success=True, result=result, **fields))

    def request(self):
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if url.path == "/oauth2/token":
            params = parse_qs(body.decode())
            assert "code_verifier" in params and "client_secret" not in params
            return self.respond(200, dict(access_token="fixture", token_type="Bearer", expires_in=3600,
                                          scope="account.read offline_access"))
        assert self.headers.get("Authorization") == "Bearer fixture"
        assert url.path.startswith("/client/v4/")
        path = url.path[len("/client/v4/"):]
        op = self.command
        query = parse_qs(url.query)
        with open("calls", "a") as f:
            print(op, path, file=f)
        if path.startswith("accounts/") and path.count("/") == 1:
            return self.ok(dict(id=account))
        if path == "graphql":
            query = json.loads(body)
            variables, document = query["variables"], query["query"]
            assert document.startswith("query ") and "mutation" not in document
            assert variables["start"] < variables["end"]
            if "httpRequestsAdaptiveGroups" in document:
                assert variables["tag"] == zone and variables["source"] == "eyeball"
                if pathlib.Path("missing").exists():
                    pathlib.Path("missing").unlink()
                    return self.respond(200, dict(errors=[dict(message="Not available for plan")]))
                stats = [dict(count=n, dimensions=dict(edgeResponseStatus=code, cacheStatus=status),
                              sum=dict(edgeResponseBytes=n*100)) for n, code, status in
                         [(90, 200, "hit"), (8, 404, "miss"), (2, 503, "miss")]]
                viewer = dict(zones=[dict(zoneTag=zone, httpRequestsAdaptiveGroups=stats)])
            elif "workersInvocationsAdaptive" in document:
                assert variables["tag"] == account and variables["name"] == "demo"
                viewer = dict(accounts=[dict(accountTag=account,
                               workersInvocationsAdaptive=[dict(sum=dict(requests=80, errors=3))])])
            elif "r2StorageAdaptiveGroups" in document:
                assert variables["tag"] == account and variables["name"] == "bucket"
                viewer = dict(accounts=[dict(accountTag=account, r2StorageAdaptiveGroups=[
                    dict(max=dict(objectCount=100, payloadSize=1024, metadataSize=128),
                         dimensions=dict(datetime=variables["start"]))])])
            else:
                assert variables["tag"] == zone and "firewallEventsAdaptiveGroups" in document
                viewer = dict(zones=[dict(zoneTag=zone, firewallEventsAdaptiveGroups=[dict(count=21)])])
            return self.respond(200, dict(data=dict(viewer=viewer), errors=None))
        if path == "zones":
            assert query["account.id"] == [account]
            page = int(query["page"][0])
            if page == 3:
                return self.respond(429, {})
            return self.ok([site], result_info=dict(page=page, total_pages=2))
        if path == "zones/" + zone:
            return self.ok(site)
        if path == "zones/" + "c"*32:
            return self.ok(dict(site, id="c"*32, account=dict(id="d"*32)))
        if path.startswith("zones/"+zone+"/settings/"):
            key = path.split("/")[-1]
            if key == "security_level":
                return self.respond(403, {})
            return self.ok(dict(id=key, value=300 if key == "browser_cache_ttl" else "on"))
        if path == "zones/"+zone+"/ssl/certificate_packs":
            return self.ok([dict(id="cert", status="active")])
        data = {
            "workers/scripts": [dict(id="demo", secret="never")],
            "workers/scripts/demo/versions": dict(items=[dict(id="v1")]),
            "workers/scripts/demo/deployments": dict(deployments=[dict(id="prod", versions=[dict(version_id="v1")])]),
            "pages/projects": [dict(name="site", deployment_configs=dict(secret="never"))],
            "pages/projects/site/deployments": [dict(id="preview", project_name="site")],
            "r2/buckets": dict(buckets=[dict(name="bucket")]),
        }
        if path.startswith("accounts/"+account+"/"):
            key = path.split("/", 2)[2]
            if key in data:
                return self.ok(data[key])
        return self.respond(403, {})

    do_POST = do_GET = do_PATCH = do_DELETE = request


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
