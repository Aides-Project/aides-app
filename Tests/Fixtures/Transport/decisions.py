"""One disposable loopback client per paired identity. No token reaches argv or logs."""
import http.client
import json
import sys


def main():
    token = None
    for line in sys.stdin:
        request = json.loads(line)
        connection = http.client.HTTPConnection("127.0.0.1", request["port"], timeout=10)
        try:
            headers = {"Content-Type": "application/json"}
            if token:
                headers["Authorization"] = "Bearer " + token
            data = json.dumps(request["body"]) if "body" in request else None
            connection.request(request["method"], "/api/v1/" + request["path"], data, headers)
            response = connection.getresponse()
            value = json.loads(response.read())
            if request["path"] == "pair" and response.status == 200:
                token = value.pop("token")
            print(json.dumps({"status": response.status, "value": value}), flush=True)
        finally:
            connection.close()


if __name__ == "__main__":
    main()
