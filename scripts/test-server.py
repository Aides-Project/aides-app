#!/usr/bin/env python3
"""Exercise AidesServer on loopback with temporary data and synthetic models."""

import argparse
import http.client
import json
from pathlib import Path
import re
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import parse_qs, urlsplit


INPUT_POLICY_VERSION = 4


class SmokeFailure(Exception):
    pass


def require(condition, description):
    if not condition:
        raise SmokeFailure(description)


def find(items, **fields):
    return next((item for item in items if all(item.get(key) == value for key, value in fields.items())), None)


def wait_for(check, description, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(0.12)
    raise SmokeFailure(description)


class Client:
    def __init__(self, port, token=None):
        self.port = port
        self.token = token

    def request(self, method, route, payload=None, status=200, *, timeout=5):
        headers = {"Accept": "application/json"}
        body = None
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        if payload is not None:
            body = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"

        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        try:
            connection.request(method, "/api/v1" + route, body=body, headers=headers)
            response = connection.getresponse()
            require(response.status == status, f"{method} {route}: expected {status}, got {response.status}")
            return json.loads(response.read())
        finally:
            connection.close()

    def state(self):
        return self.request("GET", "/state")

    def post(self, route, payload, status=200):
        return self.request("POST", route, payload, status=status)

    def submit(self, route, payload, status=200):
        # The dedicated envelope also prevents an old server from accepting
        # new input while ignoring the client's policy version.
        message = dict(payload, inputPolicyVersion=INPUT_POLICY_VERSION)
        message.setdefault("requestID", str(uuid.uuid4()).upper())
        if "expectedRoute" not in message and "modelID" in message:
            profile = find(self.state()["models"], id=message["modelID"])
            require(profile and profile["kind"] == "mock", "Select a synthetic model or supply its confirmed route")
            message["expectedRoute"] = dict(modelID=profile["id"], kind=profile["kind"], model=profile["model"])
        return self.post(route, {"explicitInput": message}, status)


class IsolatedServer:
    def __init__(self, binary, temporary):
        self.binary = binary
        self.data = temporary / "data"
        self.log_path = temporary / "server.log"
        self.environment = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(temporary),
            "CFFIXED_USER_HOME": str(temporary),
            "TMPDIR": str(temporary),
            "AIDES_DATA_DIR": str(self.data),
            "AIDES_HOST": "127.0.0.1",
        }
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            self.port = listener.getsockname()[1]
        self.environment["AIDES_MODEL_CACHE_DIR"] = str(temporary / "weights")
        self.command_prefix = []
        self.pass_fds = ()
        self.environment["AIDES_PORT"] = str(self.port)
        self.process = None

    def invite(self):
        result = subprocess.run(
            [str(self.binary), "invite"], env=self.environment, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10,
        )
        require(result.returncode == 0,
                f"Server invite command exited with status {result.returncode}\n{result.stderr[-4096:].strip()}")
        code = result.stdout.strip()
        require(re.fullmatch(r"[a-f0-9]{64}", code), "Server CLI did not issue an invitation")
        return code

    def start(self):
        with self.log_path.open("wb") as log:
            self.process = subprocess.Popen(
                [*self.command_prefix, str(self.binary), "serve"], env=self.environment, pass_fds=self.pass_fds,
                stdout=log, stderr=subprocess.STDOUT,
            )
        client = Client(self.port)

        def ready():
            status = self.process.poll()
            require(status is None, f"Server exited before becoming ready (status {status})")
            try:
                return client.request("GET", "/health").get("status") == "ok"
            except (ConnectionError, TimeoutError):
                return False

        try:
            wait_for(ready, "Server did not become ready")
        except SmokeFailure as error:
            with self.log_path.open("rb") as log:
                log.seek(max(0, self.log_path.stat().st_size - 4096))
                output = log.read(4096).decode(errors="replace").strip()
            raise SmokeFailure(f"{error}\n{output}") from error
        return client

    def stop(self):
        if self.process is None:
            return
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=5)
        self.process = None


def wait_for_task(client, identifier, status):
    def check():
        task = find(client.state()["tasks"], id=identifier)
        if task is None:
            return None
        if task["status"] == status:
            return task
        if task["status"] in {"failed", "cancelled", "completed"}:
            raise SmokeFailure(f'Task ended in {task["status"]} while waiting for {status}')
        return None

    return wait_for(check, f"Task never reached {status}")


def wait_for_reply(client, thread, expected):
    def check():
        conversation = find(client.state()["threads"], id=thread)
        return find(conversation["messages"], role="assistant", text=expected)

    return wait_for(check, "Conversation reply was missing or had the wrong local context")


def add_model(client, name, kind, model, endpoint=""):
    state = client.post("/models", {"name": name, "kind": kind, "model": model, "endpoint": endpoint})
    return find(state["models"], name=name)["id"]


def mock_turn(model_id, model, text, **fields):
    route = dict(modelID=model_id, kind="mock", model=model)
    return dict(explicitInput=dict(text=text, modelID=model_id, requestID=str(uuid.uuid4()).upper(),
                                   inputPolicyVersion=INPUT_POLICY_VERSION, expectedRoute=route, **fields))


def register_local_desktop(server, client, device_id):
    workspace = client.request("GET", "/sync/bootstrap")["cursor"]["workspaceID"]
    proof = subprocess.run(
        [str(server.binary), "desktop-proof", workspace, device_id],
        env=server.environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=10,
    )
    require(proof.returncode == 0, "Could not create a local desktop proof")
    reply = client.post("/device-files", {
        "action": "register", "workspace": workspace, "localProof": proof.stdout.strip(),
        "profile": {"id": device_id, "alias": "Local", "version": 1,
                    "lastSeen": "2025-01-01T00:00:00Z"},
    })
    require(reply.get("folderProtocol") == 1, "Expected folder protocol 1")
    require(reply["board"].get("host") == device_id, "The server did not verify the local desktop")
    return workspace


def exercise(server):
    invite = server.invite()
    anonymous = server.start()
    anonymous.request("GET", "/state", status=401)
    owner = anonymous.post("/pair", {"code": invite, "name": "Smoke owner"})
    anonymous.post("/pair", {"code": invite, "name": "Reused invitation"}, status=403)

    client = Client(server.port, owner["token"])
    anonymous.post("/models/chatgpt/sign-in", {}, status=401)
    # Even an exact loopback Host header is insufficient for the old server-side callback.
    client.post("/models/chatgpt/sign-in", {}, status=403)
    register_local_desktop(server, client, owner["deviceID"])
    address = urlsplit(client.post("/models/chatgpt/sign-in", {})["url"])
    auth = parse_qs(address.query)
    require(address.hostname == "auth.openai.com" and address.path == "/api/accounts/authorize",
            "ChatGPT sign-in did not use the official authorization endpoint")
    require(auth["redirect_uri"] == [f"http://127.0.0.1:{server.port}/auth/callback"],
            "ChatGPT sign-in did not use the expected loopback callback")
    for callback in ("/auth/callback?state=invalid&code=fixture",
                     "/auth/callback?state=" + auth["state"][0] + "&error=access_denied"):
        browser = http.client.HTTPConnection("127.0.0.1", server.port, timeout=5)
        try:
            browser.request("GET", callback)
            response = browser.getresponse()
            require(response.status == 400 and b"could not connect" in response.read(),
                    "Invalid or cancelled sign-in created a ChatGPT connection")
        finally:
            browser.close()
    require(client.state().get("chatGPTAccount") is None, "Cancelled login was recorded as connected")
    print("PASS ChatGPT login requires pairing and rejects invalid or cancelled callbacks")
    guest_invite = client.post("/pair/invites", {})["code"]
    guest = anonymous.post("/pair", {"code": guest_invite, "name": "Smoke guest"})
    guest_client = Client(server.port, guest["token"])
    guest_client.request("GET", "/state")
    guest_client.post("/models/chatgpt/sign-in", {}, status=403)
    client.request("DELETE", "/devices/" + guest["deviceID"])
    guest_client.request("GET", "/state", status=401)
    for route in ("/toolkit/catalog", "/device-files", "/memory"):
        client.request("GET", route, status=404)
    for route in ("/toolkit/invocations", "/tasks", "/schedules", "/reviews", "/code-proposals"):
        client.post(route, {}, status=404)

    state = client.post("/threads", {"title": "Fixture chat", "role": "task"})
    conversation = find(state["threads"], title="Fixture chat")["id"]
    require(all(thread["role"] == "task" for thread in state["threads"]), "A new workspace exposed a special conversation role")
    client.post("/threads", {"title": "Old project route", "role": "project"}, status=400)
    state = client.post("/chats", {"title": "Fixture follow-up", "role": "task"})
    follow_up = find(state["threads"], title="Fixture follow-up")
    events = client.request("GET", f'/events?after={state["revision"] - 1}')
    require(events["revision"] >= state["revision"], "Event state did not include the latest revision")

    mock = add_model(client, "Mock A", "mock", "mock-a")
    client.post("/models", {
        "name": "Old API fixture", "kind": "openAI", "model": "fixture-chat",
        "endpoint": "https://api.openai.com/v1",
    }, status=400)
    require(client.state()["settings"]["defaultModelID"] == mock, "First local model was not selected as default")
    path = f"/threads/{conversation}/messages"
    first = {"text": "Start an isolated smoke test.", "modelID": mock}
    before = client.state()
    require(before.get("inputPolicyVersion") == INPUT_POLICY_VERSION, "Unexpected host input policy")
    client.post(path, first, status=409)
    client.post(path, {"explicitInput": dict(first, inputPolicyVersion=INPUT_POLICY_VERSION - 1)}, status=409)
    rejected = client.state()
    require(rejected["tasks"] == before["tasks"] and
            find(rejected["threads"], id=conversation)["messages"] == find(before["threads"], id=conversation)["messages"],
            "A rejected policy version created work or stored a message")
    # The first eligible turn has no prior material to discover.
    restricted = exercise_titles(client, mock)
    client.submit(path, first)
    wait_for_reply(client, conversation, "Test model received: Start an isolated smoke test.")
    require(find(client.state()["threads"], title="Fixture chat") is not None,
            "The server renamed an explicitly titled chat")
    print("PASS pairing, removed routes, revision sync, input policy and offline mock reply")

    other = add_model(client, "Mock B", "mock", "mock-b")
    route = f'/threads/{follow_up["id"]}'
    require(follow_up.get("modelID") is None, "A new conversation selected a model automatically")
    anonymous.post(route + "/model", {"modelID": other}, status=401)
    client.post(route + "/model", {"modelID": str(uuid.uuid4())}, status=400)
    state = client.post(route + "/model", {"modelID": other})
    require(find(state["threads"], id=follow_up["id"])["modelID"] == other, "The selection was not saved")
    client.submit(route + "/messages", {"text": "No model selected."}, status=400)
    state = client.submit(route + "/messages", {"text": "Keep my chosen model.", "modelID": other})
    reply = state["tasks"][-1]
    require(reply["modelID"] == other, "A reply did not use the chosen conversation model")
    wait_for_task(client, reply["id"], "completed")
    client.submit(route + "/messages", {"text": "Old tool request", "modelID": other,
                                        "toolkitResourceID": str(uuid.uuid4())}, status=400)
    client.post("/settings", {"defaultModelID": other, "preference": "Use short replies."})
    server.stop()
    server.start()
    state = client.state()
    require(find(state["threads"], id=restricted)["title"] == "New Chat",
            "The restricted chat acquired an automatic title after restart")
    require(find(state["threads"], id=follow_up["id"])["modelID"] == other, "Restart lost the conversation model")
    require(state["settings"]["preference"] == "Use short replies.", "Restart lost the preference")
    print("PASS chats, selected models and preferences survive a restart")
    exercise_areas(server, client, anonymous, follow_up["id"])


def exercise_titles(client, model_id):
    fallback = "New Chat"
    opening = "Explain why the sky is blue."
    chat_id = str(uuid.uuid4()).upper()
    state = client.post("/chats", {"id": chat_id, "title": opening, "role": "task", "automaticallyTitle": True})
    require(find(state["threads"], id=chat_id)["title"] == fallback,
            "An older client's provisional first line was published before admission")
    path = f"/chats/{chat_id}/messages"
    submitted = client.submit(path, {"text": opening, "modelID": model_id})
    require(find(submitted["threads"], id=chat_id)["title"] == fallback,
            "Submitting the first message waited for the model-generated title")

    generated = "Test model received: " + opening
    wait_for_reply(client, chat_id, generated)
    trace = client.request("GET", "/context/trace/" + submitted["tasks"][-1]["id"])
    require(trace["calls"] == 1 and not trace["restricted"] and not trace["sources"],
            "The first automatic title did not start from a clean turn")
    wait_for(lambda: find(client.state()["threads"], id=chat_id)["title"] == generated,
             "The isolated server did not publish the generated title")
    client.submit(path, {"text": "A later message", "modelID": model_id})
    wait_for_reply(client, chat_id, "Test model received: A later message")
    state = client.state()
    require(find(state["threads"], id=chat_id)["title"] == generated,
            "A later message changed the generated title")
    require(sum(task.get("threadID") == chat_id for task in state["tasks"]) == 2,
            "Generating a title created another visible reply task")
    # Now there is another chat to discover. The plain echo mock cannot
    # answer a planning request, so this turn has a restricted fallback.
    other = str(uuid.uuid4()).upper()
    client.post("/chats", {"id": other, "title": opening, "role": "task", "automaticallyTitle": True})
    submitted = client.submit(f"/chats/{other}/messages", {"text": opening, "modelID": model_id})
    wait_for_reply(client, other, generated)
    trace = client.request("GET", "/context/trace/" + submitted["tasks"][-1]["id"])
    require(trace["calls"] == 2 and trace["restricted"] and trace["omissions"] and not trace["sources"],
            "The failed plan did not produce a restricted, source-free answer")
    require(find(client.state()["threads"], id=other)["title"] == fallback,
            "A restricted reply was reused for automatic titling")
    print("PASS asynchronous first title, unchanged later title and restricted fallback")
    return other


def exercise_areas(server, client, anonymous, standalone_chat):
    # Seed records in the format used before Areas, while the server is stopped.
    server.stop()
    project_id = str(uuid.uuid4()).upper()
    chat_id = str(uuid.uuid4()).upper()
    message_id = str(uuid.uuid4()).upper()
    stamp = "2026-12-01T00:00:00Z"
    directory = "/Users/fixture/Legacy Project"
    with sqlite3.connect(server.data / "aides.sqlite3") as database:
        payload = json.loads(database.execute("SELECT payload FROM state WHERE id = 1").fetchone()[0])
        payload["app"].pop("areas", None)
        payload["app"]["projects"].append({
            "id": project_id, "name": "Legacy project", "directory": directory,
            "createdAt": stamp, "watching": True,
        })
        payload["app"]["threads"].append({
            "id": chat_id, "title": "Legacy project chat", "role": "project",
            "projectID": project_id,
            "messages": [{"id": message_id, "text": "Preserved history", "role": "user", "createdAt": stamp}],
        })
        database.execute("UPDATE state SET payload = ? WHERE id = 1", (json.dumps(payload).encode(),))
    server.start()

    state = client.state()
    old_project = find(state["projects"], id=project_id)
    old_chat = find(state["threads"], id=chat_id)
    require(state["areas"] == [], "An old workspace did not default to no Areas")
    require(old_project and old_project.get("areaID") is None and old_project.get("directory") is None,
            "The legacy project was lost, assigned to an Area, or leaked its old local directory")
    require(old_chat and old_chat["projectID"] == project_id and old_chat["messages"][0]["id"] == message_id,
            "The old workspace lost its project chat or message identifiers")
    require(find(state["threads"], id=standalone_chat).get("areaID") is None,
            "The old standalone chat did not remain in Home")

    invite = client.post("/pair/invites", {})["code"]
    pairing = anonymous.post("/pair", {"code": invite, "name": "Second Area client"})
    second = Client(server.port, pairing["token"])
    initial_revision = second.state()["revision"]

    alpha = str(uuid.uuid4()).upper()
    beta = str(uuid.uuid4()).upper()
    novel_project = str(uuid.uuid4()).upper()
    independent = str(uuid.uuid4()).upper()
    child = str(uuid.uuid4()).upper()
    alpha_form = {"id": alpha, "name": "Research", "icon": "book"}
    anonymous.post("/areas", alpha_form, status=401)
    client.post("/areas", {"name": "  ", "icon": "folder"}, status=400)
    client.post("/areas", {"name": "Area", "icon": "invalid"}, status=400)
    client.post("/areas", alpha_form)
    client.post("/areas", {**alpha_form, "name": "Duplicate ID"}, status=409)
    client.post("/areas", {"id": beta, "name": "Design", "icon": "paintbrush"})

    client.post("/projects", {"name": "No Area"}, status=400)
    client.post("/projects", {"name": "Missing Area", "areaID": str(uuid.uuid4())}, status=404)
    client.post("/projects", {"id": novel_project, "name": "References", "areaID": alpha})
    client.post("/chats", {"id": independent, "title": "Sketch", "role": "task", "areaID": beta})
    client.post("/chats", {
        "title": "Crossed Areas", "role": "task", "projectID": novel_project, "areaID": beta,
    }, status=400)
    client.post("/chats", {"title": "Missing project", "role": "task", "projectID": str(uuid.uuid4())},
                status=404)
    client.post("/chats", {"id": child, "title": "Notes", "role": "task", "projectID": novel_project})

    state = client.post(f"/projects/{project_id}/area", {"areaID": beta})
    require(find(state["projects"], id=project_id)["areaID"] == beta, "Adoption did not attach the project")
    require(find(state["threads"], id=chat_id)["areaID"] == beta, "Adoption did not move the linked chat")
    client.post(f"/projects/{project_id}/area", {"areaID": alpha}, status=409)
    client.post(f"/areas/{alpha}", {"name": "Reading", "icon": "star"})

    synced = second.request("GET", f"/events?after={initial_revision}")
    require(synced["revision"] > initial_revision, "The second client did not receive Area changes")
    require([item["id"] for item in synced["areas"]] == [alpha, beta] and
            [item["sortOrder"] for item in synced["areas"]] == [0, 1], "Area order did not sync")
    require(find(synced["threads"], id=child)["areaID"] == alpha and
            find(synced["threads"], id=independent)["areaID"] == beta,
            "Project inheritance or independent Chat scoping did not sync")

    server.stop()
    with sqlite3.connect(server.data / "aides.sqlite3") as database:
        payload = json.loads(database.execute("SELECT payload FROM state WHERE id = 1").fetchone()[0])
        require(find(payload["app"]["projects"], id=project_id)["directory"] == directory,
                "Project adoption modified its archived directory reference")
    server.start()
    restored = second.state()
    area = find(restored["areas"], id=alpha)
    require(area["name"] == "Reading" and area["icon"] == "star" and area["sortOrder"] == 0,
            "Area settings or order did not survive restart")
    old_chat = find(restored["threads"], id=chat_id)
    require(old_chat["projectID"] == project_id and old_chat["areaID"] == beta and
            old_chat["messages"][0]["id"] == message_id,
            "The adopted old chat lost its association or history on restart")
    print("PASS two Area scopes, cross-client sync, settings and order after restart, and old workspace adoption")

    archived = find(second.post(f"/chats/{chat_id}/archive", {})["threads"], id=chat_id)
    require(archived.get("archivedAt") and not archived.get("report"), "Archiving without a report failed")
    require(archived["projectID"] == project_id and archived["areaID"] == beta and
            archived["messages"][0]["id"] == message_id, "Archiving lost the chat's history or origin")
    repeated = find(second.post(f"/chats/{chat_id}/archive", {})["threads"], id=chat_id)
    require(repeated["archivedAt"] == archived["archivedAt"], "Rearchiving changed its original date")
    second.submit(f"/chats/{chat_id}/messages", {"text": "Archived chats are read-only.",
                                                "modelID": restored["settings"]["defaultModelID"]}, status=404)
    print("PASS one-click archive preserves project history and rejects new messages")



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="Path to a built AidesServer")
    args = parser.parse_args()
    binary = args.binary.expanduser().resolve()
    if not binary.is_file():
        parser.error("The AidesServer binary does not exist")

    try:
        with tempfile.TemporaryDirectory(prefix="aides-smoke-") as directory:
            server = IsolatedServer(binary, Path(directory).resolve())
            try:
                exercise(server)
            finally:
                server.stop()
    except SmokeFailure as error:
        print(f"FAIL {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        # Unexpected exceptions can contain raw request data or command output.
        print(f"FAIL smoke test could not complete ({type(error).__name__})", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
