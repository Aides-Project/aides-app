"""Synthetic weekly report for test-reading-remote.py. No server test routes."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import uuid


PACKAGE = Path(__file__).resolve().parents[1]
LOCK = "/Users/yijiang/Desktop/aides/with-aides-lock"
DEVELOPER = "/Applications/Xcode.app/Contents/Developer"
PLATFORM = DEVELOPER + "/Platforms/MacOSX.platform/Developer"
HELPER = DEVELOPER + "/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"


def uid():
    return str(uuid.uuid4()).upper()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def check_dir(path):
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid(), "Expected a private fixture folder")


def fixture(path):
    file = PACKAGE / "Tests/Fixtures" / path
    require(file.resolve(strict=True) == file and file.is_file(), "Expected an unlinked test resource")
    return file.read_bytes()


def import_week(a, data, area):
    # As in test-context.py, use the authenticated local desktop's staging
    # tokens for the test package and document. Import no paths from a peer.
    folder = data / "Context"
    folder.mkdir(mode=0o700, exist_ok=True)
    check_dir(folder)

    def stage(name, files):
        token = uid()
        encoded = {key: base64.b64encode(value).decode("ascii") for key, value in files.items()}
        with (folder / (token + ".json")).open("x") as stream:
            json.dump(dict(source=hashlib.sha256(name.encode()).hexdigest(), files=encoded, skipped=0), stream)
        return token

    revision = a("/context/components")["revision"]

    def edit(action, *args):
        nonlocal revision
        change = {action: {"_" + str(i): value for i, value in enumerate(args)}}
        result = a("/context/components", dict(revision=revision, change=change))
        revision = result["revision"]
        return result

    files = ("component.json", "connector/documents.json", "skills/review-spec/SKILL.md",
             "skills/review-spec/references/checklist.md")
    edit("install", stage("library", {name: fixture("Components/library/" + name) for name in files}))
    installation, = a("/components/manage", dict(action="catalog"))["installations"]
    a("/components/manage", dict(action="join", workspaceID=a.workspace, revision=revision, area=area,
                                  installation=installation["id"], generation=installation["generation"]))
    revision = a("/context/components")["revision"]
    binding = uid()
    edit("bind", dict(id=binding, area=area, component="library", kind="connector", entry="documents",
                      enabled=True, manual=False, eligible=False, version=0, projects=[]))
    week = fixture("ReadingBaseline/week.csv")
    doc, = edit("importFiles", binding, stage("reading", {"week.csv": week}))["documents"]
    require(doc["name"] == "week.csv" and doc["digest"] == hashlib.sha256(week).hexdigest(),
            "Imported CSV differs from the selected week")
    return doc["id"], week


def issue(root, scope, bundle, package):
    binary = bundle / "Contents/MacOS" / bundle.stem
    require(bundle.name in {"AidesServerTests.xctest", "AidesPackageTests.xctest"} and binary.is_file(),
            "Expected the matching prebuilt server test bundle")
    scratch = root / "report-fixture"
    scratch.mkdir(mode=0o700)
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(scratch), CFFIXED_USER_HOME=str(scratch),
               TMPDIR=str(scratch) + "/", LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
               AIDES_REMOTE_REPORT_ROOT=str(root), AIDES_REMOTE_REPORT_SCOPE=json.dumps(scope),
               GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", NO_PROXY="127.0.0.1")
    command = [LOCK, "/usr/bin/env", "DYLD_FRAMEWORK_PATH=" + PLATFORM + "/Library/Frameworks",
               "DYLD_LIBRARY_PATH=" + PLATFORM + "/usr/lib", HELPER, "--test-bundle-path", str(binary),
               "--skip-build", "--no-parallel", "--filter", "issueRemoteProjectReport",
               str(binary), "--testing-library", "swift-testing"]
    subprocess.run(command, env=env, cwd=package, stdin=subprocess.DEVNULL, check=True)
    check_dir(scratch)
    with os.fdopen(os.open(scratch / "issued.json", os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and info.st_nlink == 1 and
                0 < info.st_size < 65536, "Missing test report")
        return json.load(stream)


def report(a, server, root, area, project, chat, target, revision, *, bundle=None, package=None):
    require(root.parent == Path("/private/tmp") and re.fullmatch(r"aides-reading-[a-z0-9_]+", root.name),
            "Use the disposable reading fixture")
    check_dir(root)
    require(root.lstat().st_mode & 0o077 == 0 and server.data == root / "Application Support/Aides" and
            server.environment["AIDES_DATA_DIR"] == str(server.data) and server.environment["AIDES_HOST"] == "127.0.0.1",
            "Expected the private loopback host")
    check_dir(server.data.parent)
    check_dir(server.data)
    bundle = Path(bundle or server.binary.parent / "AidesServerTests.xctest").resolve(strict=True)
    package = Path(package or PACKAGE).resolve(strict=True)
    require("AIDES_TEST_COMPONENT_ROOT" not in server.environment, "Expected a fresh test host")
    server.stop()
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    try:
        server.start()
        document, week = import_week(a, server.data, area)
    finally:
        server.stop()
        del server.environment["AIDES_TEST_COMPONENT_ROOT"]

    scope = dict(workspace=a.workspace, device=a.device, area=area, project=project, chat=chat,
                 target=target, revision=revision, document=document)
    issued = issue(root, scope, bundle, package)
    access = issued["access"]
    require(access["workspaceID"] == a.workspace and access["areaID"] == area and access["chatID"] == chat and
            access["messageID"] and access["purpose"] == "saveAs" and access["reference"]["revision"] == 1,
            "Wrong owner or purpose for the generated report")
    markdown = base64.b64decode(issued["data"], validate=True)
    rows = [b"| " + row.replace(b",", b" | ") + b" |" for row in week.splitlines()[1:]]
    require(hashlib.sha256(markdown).hexdigest() == issued["digest"] and
            markdown.startswith(b"# Weekly reading report\n") and b"280 minutes this week" in markdown and
            len(rows) == 7 and markdown.splitlines()[-7:] == rows, "Unexpected weekly report contents")
    server.start()
    return dict(id=uid(), report=access, digest=issued["digest"], project=project, binding=revision,
                target=target, name="Report.md"), markdown


def submit(a, save_body):
    return a("/chat/reports/project", save_body)
