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
        self.send_header("Content-Type", "application/json")
        if status == 429:
            self.send_header("Retry-After", "21")
        self.end_headers()
        self.wfile.write(raw)

    def ok(self, result, **fields):
        self.respond(200, dict(success=True, result=result, **fields))

    def event(self, kind):
        with open("oauth-events", "a") as log:
            print(kind, file=log)

    def request(self):
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        mode_file = pathlib.Path("oauth-mode")
        mode = mode_file.read_text() if mode_file.exists() else "normal"
        if url.path in {"/oauth2/token", "/oauth2/revoke"}:
            assert self.headers["Host"] == "dash.cloudflare.com"
            assert self.command == "POST" and not self.headers.get("Authorization")
            params = parse_qs(body.decode(), strict_parsing=True)
            assert params.pop("client_id") == ["e"*32]
            if url.path == "/oauth2/revoke":
                assert params in ({"token": ["start"], "token_type_hint": ["access_token"]},
                                  {"token": ["first"], "token_type_hint": ["refresh_token"]},
                                  {"token": ["next"], "token_type_hint": ["refresh_token"]})
                self.event("revoke-" + ("rotated" if params["token"] == ["next"] else "initial"))
                return self.respond(503 if mode == "revoke-fails" else 200, {})
            refresh = params.get("grant_type") == ["refresh_token"]
            if refresh:
                assert params == {"grant_type": ["refresh_token"], "refresh_token": ["first"]}
                self.event("rotate")
            else:
                assert set(params) == {"code", "code_verifier", "redirect_uri", "grant_type"}
                assert params["code"] == ["synthetic"] and params["grant_type"] == ["authorization_code"]
                assert params["redirect_uri"] == ["http://127.0.0.1:50123/oauth/cloudflare"]
                import hashlib, base64
                expected = hashlib.sha256(params["code_verifier"][0].encode()).digest()
                assert base64.urlsafe_b64encode(expected).decode().rstrip("=") == pathlib.Path("challenge").read_text()
                self.event("exchange")
            scope = "zone.read offline_access account-settings.read"
            if mode == "wrong-name":
                scope = "zone.read offline_access account.read"
            if mode == "dns":
                scope += " dns.read"
            if mode == "missing":
                scope = "zone.read offline_access"
            if mode == "extra":
                scope += " dns.write"
            if mode == "duplicate":
                scope += " zone.read"
            payload = dict(access_token="current" if refresh else "start", token_type="Bearer",
                           expires_in=3600 if refresh else 45, scope=scope,
                           refresh_token="next" if refresh and mode != "reuse" else "first")
            if mode == "no-scope":
                del payload["scope"]
            if mode == "no-refresh":
                del payload["refresh_token"]
            return self.respond(200, payload)
        if self.headers.get("Authorization") in {"Bearer start", "Bearer current"}:
            assert self.headers["Host"] == "api.cloudflare.com" and self.command == "GET"
            if url.path.startswith("/client/v4/accounts/"):
                self.event("identity")
                if mode == "forbidden":
                    return self.respond(403, {})
                return self.respond(200, dict(result=dict(id=("d"*32 if mode == "changed" else account)),
                                              errors=[{}] if mode == "errors" else [], success=True))
            assert self.headers.get("Authorization") == "Bearer current"
            if url.path == "/client/v4/zones/" + zone:
                self.event("zone")
                if mode == "restricted":
                    return self.respond(403, {})
                return self.ok(site)
            if url.path == "/client/v4/zones/" + "c"*32:
                self.event("other-zone")
                return self.ok(dict(site, id="c"*32, account=dict(id="d"*32)))
            if url.path == "/client/v4/zones/" + zone + "/dns_records":
                self.event("dns")
                return self.ok([])
            raise AssertionError("unexpected resource")
        if self.headers.get("Authorization") == "Bearer readonly":
            assert self.command == "GET"
            base = "/client/v4/zones/" + "c"*32
            if url.path == base:
                return self.ok(dict(site, id="c"*32, account=dict(id="d"*32)))
            assert url.path == base + "/dns_records"
            return self.ok([])
        assert self.headers.get("Authorization") == "Bearer fixture"
        assert url.path.startswith("/client/v4/")
        path = url.path[len("/client/v4/"):]
        op = self.command
        query = parse_qs(url.query)
        with open("calls", "a") as f:
            print(op, path, file=f)
        if path.startswith("accounts/") and path.count("/") == 1:
            return self.ok(dict(id=account))
        records = "zones/"+zone+"/dns_records"
        record_id = "e"*32
        if path == "zones/"+zone+"/purge_cache":
            assert op == "POST" and json.loads(body) == dict(files=["https://www.test.example/asset.js"])
            return self.ok(dict(id=zone))
        if path == records or path == records + "/" + record_id:
            file = pathlib.Path("record")
            item = json.loads(file.read_text()) if file.exists() else None
            if op == "GET":
                if path == records:
                    if "name.exact" in query:
                        assert query["name.exact"] == ["www.test.example"]
                    return self.ok([item] if item else [], result_info=dict(total_count=int(bool(item))))
                if pathlib.Path("concurrent").exists():
                    pathlib.Path("concurrent").unlink()
                    item["content"] = "192.0.2.8"
                    file.write_text(json.dumps(item))
                return self.ok(item)
            if op == "DELETE":
                file.unlink()
                return self.ok(dict(id=record_id))
            assert (op == "POST" and not item) or (op == "PATCH" and item)
            item = json.loads(body)
            assert set(item) == {"type", "name", "content", "ttl", "proxied"}
            item.update(id=record_id, modified_on="2026-12-20T10:00:00Z")
            file.write_text(json.dumps(item))
            if item["content"] == "192.0.2.6":
                self.close_connection = True
                return
            return self.ok(item)
        if path == "graphql":
            query = json.loads(body)
            variables, document = query["variables"], query["query"]
            assert document.startswith("query ") and "mutation" not in document
            assert variables["start"] < variables["end"]
            if "httpRequestsAdaptiveGroups" in document:
                assert variables["tag"] == zone and variables["source"] == "eyeball"
                restriction = pathlib.Path("restrict-after-day")
                if restriction.exists():
                    if restriction.read_text():
                        restriction.unlink()
                        return self.respond(403, {})
                    restriction.write_text("restrict")
                if pathlib.Path("missing").exists():
                    pathlib.Path("missing").unlink()
                    return self.respond(503, {})
                stats = [dict(count=n, dimensions=dict(edgeResponseStatus=code, cacheStatus=status),
                              sum=dict(edgeResponseBytes=n*100)) for n, code, status in
                         [(90, 200, "hit"), (8, 404, "miss"), (2, 503, "miss")]]
                viewer = dict(zones=[dict(zoneTag=zone, httpRequestsAdaptiveGroups=stats)])
                fault = pathlib.Path("traffic-fault")
                if fault.exists():
                    spec = json.loads(fault.read_text())
                    if spec["after"]:
                        spec["after"] -= 1
                        fault.write_text(json.dumps(spec))
                    else:
                        fault.unlink()
                        error = dict(message=spec["message"] + " never-raw", path=["never-raw"],
                                     extensions=dict(code="unrecognized-never-raw"))
                        return self.respond(spec["status"], dict(data=dict(viewer=viewer), errors=[error]))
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
