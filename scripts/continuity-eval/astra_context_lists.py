"""Offline replies for AstraContextLists. Never use this path for live trials."""

import json

_BASE = ("In Tasks, find the titles of all tasks with status open. In Notes, what are the bodies of notes "
         "with those exact titles? Return only the matching note bodies, one per line.")
QUESTIONS = {
    "direct": _BASE,
    "joined": _BASE + " Filter on the execution host. Do not send the model intermediate join values or unrelated columns.",
    "retry": _BASE + " Before checking the status, look for task title AbsentA and then task title AbsentB in separate searches. If neither exists, continue with the open tasks.",
}


def _require(value):
    if not value:
        raise ValueError("Unexpected offline list frame")


def _pages(blocks):
    # Planning status embeds one preview after a host label. The reply can
    # instead have individual references. Use only complete, decoded pages.
    decoder = json.JSONDecoder()
    for block in blocks:
        text = block["text"]
        for index, char in enumerate(text):
            if char != "{":
                continue
            try:
                page, _ = decoder.raw_decode(text, index)
            except ValueError:
                continue
            if (page.get("partial") is False and "revision" in page and
                    isinstance(page.get("items"), list) and page.get("total") == len(page["items"])):
                yield page


def simulate(variant: str, data: dict, prior: list[dict]) -> str:
    """Supply just a message's text to the isolated exchange. No cached handles."""
    question = QUESTIONS[variant]
    message, = data["input"]
    content = message["content"]
    chunks = [content] if isinstance(content, str) else [part["text"] for part in content]
    _require(message["role"] == "user" and chunks[-1] == question)
    header = "Context data (use only for its stated purpose):\n"
    blocks = [json.loads(chunk[len(header):]) for chunk in chunks[:-1] if chunk.startswith(header)]
    offers = [o for b in blocks for o in b.get("offers", []) if o["op"] == "read_operation"]
    pages = list(_pages(blocks))

    def column(name):
        return [row[name] for page in pages for row in page["items"] if set(row) == {name}]

    def handle(label):
        found, = [o["handle"] for o in offers if label in o["name"]]
        return found

    def read(label, key, value, field):
        return {"op": "read_operation", "handle": handle(label),
                "input": {"filter": {key: value}, "limit": 25 if label == "Tasks" else 10},
                "column": field}

    step = len(prior)
    warmup = 2 if variant == "retry" else 0
    if not offers:
        _require('{"action":"answer"}' not in data["instructions"])
        bodies = column("body")
        _require(len(bodies) == len(set(bodies)) == 2)
        return "\n".join(bodies)
    if 0 < step <= warmup:
        _require(any(p["total"] == 0 and p.get("applied", {}).get("titleEquals") == ("AbsentA", "AbsentB")[step - 1]
                     for p in pages))
    if step < warmup:
        result = {"requests": [read("Tasks", "title", ("AbsentA", "AbsentB")[step], "title")]}
    elif step == warmup:
        tasks = read("Tasks", "status", "open", "title")
        if variant == "joined":
            _require('"compose"' in data["instructions"])
            del tasks["op"]
            result = {"compose": [tasks, {"handle": handle("Notes"), "input": {"limit": 10},
                                          "match": "title", "column": "body"}]}
        else:
            result = {"requests": [tasks]}
    elif variant != "joined" and step == warmup + 1:
        titles = column("title")
        _require(len(titles) == len(set(titles)) == 2)
        result = {"requests": [read("Notes", "title", name, "body") for name in titles]}
    else:
        _require(step == warmup + (1 if variant == "joined" else 2))
        _require(len(set(column("body"))) == 2)
        result = {"action": "answer"}
    return json.dumps(result, separators=(",", ":"))
