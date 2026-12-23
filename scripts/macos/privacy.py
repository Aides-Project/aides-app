"""Stage and verify the privacy resources and signature of the macOS desktop host."""
import datetime
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
BUNDLE = "org.typogalaxy.aides"
WEATHER = "com.apple.developer.weatherkit"
TEAM = "com.apple.developer.team-identifier"
APPLICATION = "com.apple.application-identifier"
DESKTOP = {
    "com.apple.security.automation.apple-events": True,
    "com.apple.security.personal-information.addressbook": True,
    "com.apple.security.personal-information.calendars": True,
    "com.apple.security.personal-information.location": True,
    "com.apple.security.personal-information.photos-library": True,
}
LANGUAGES = ("en", "zh-Hans")
PROFILE = "embedded.provisionprofile"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def enabled(name):
    value = os.getenv(name, "0")
    require(value in ("0", "1"), f"{name} must be 0 or 1")
    return value == "1"


def configuration():
    weather = enabled("AIDES_ENABLE_WEATHERKIT")
    music = enabled("AIDES_ENABLE_MUSICKIT")
    profile = os.getenv("AIDES_WEATHERKIT_PROFILE", "")
    require(bool(profile) == weather, "AIDES_WEATHERKIT_PROFILE is required only for WeatherKit")
    identity = os.getenv("AIDES_CODESIGN_IDENTITY", "")
    development = identity.startswith("Apple Development: ")
    if weather or music:
        require(development or identity.startswith("Developer ID Application: "),
                "Apple services require an Apple Development or Developer ID signature")
        if development:
            require(not os.getenv("AIDES_UPDATE_FEED_URL") and not os.getenv("AIDES_UPDATE_PUBLIC_KEY")
                    and not enabled("AIDES_NOTARIZE"), "Apple Development is for local testing only")
    return weather, music, profile, development


def output(*args):
    # Do not print provisioning metadata, certificate details or profile paths in CI.
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout


def profile_grants(profile, team=None, certificate=None, *, development=False):
    teams = profile.get("TeamIdentifier")
    require(isinstance(teams, list) and len(teams) == 1 and re.fullmatch("[A-Z0-9]{10}", teams[0]),
            "Expected one team in the WeatherKit profile")
    require(team is None or team == teams[0], "WeatherKit profile team mismatch")
    require("OSX" in profile.get("Platform", []), "Expected a macOS profile")
    devices = profile.get("ProvisionedDevices")
    if development:
        # macOS checks this Mac's membership on launch. Don't collect hardware identifiers.
        require(isinstance(devices, list) and devices and not profile.get("ProvisionsAllDevices"),
                "Local Apple Development requires a device-bound provisioning profile")
    else:
        require(not devices and profile.get("ProvisionsAllDevices") is True,
                "WeatherKit distribution requires a macOS Developer ID profile")
    expires = profile.get("ExpirationDate")
    require(isinstance(expires, datetime.datetime) and expires > datetime.datetime.utcnow(),
            "Expired WeatherKit profile")
    if certificate is not None:
        require(certificate in profile.get("DeveloperCertificates", []), "WeatherKit signing certificate mismatch")
    expected = {WEATHER: True, TEAM: teams[0], APPLICATION: teams[0] + "." + BUNDLE}
    grants = profile.get("Entitlements", {})
    require(all(grants.get(k) == v for k, v in expected.items()) and grants.get(WEATHER) is True,
            "WeatherKit is missing or the profile belongs to a different App ID")
    # Never copy the profile's entire allowlist into the executable.
    return expected


def load_profile(path):
    require(path.is_file() and not path.is_symlink(), "Missing WeatherKit provisioning profile")
    return plistlib.loads(output("/usr/bin/security", "cms", "-D", "-i", path))


def validate_info(info):
    require(info.get("CFBundleIdentifier") == BUNDLE and info.get("CFBundleExecutable") == "AidesDesktop",
            "Unexpected desktop identity")
    # macOS requires the general purpose string. The Core Location SDK also
    # specifies the when-in-use key for requestWhenInUseAuthorization().
    purposes = {k for k in info if k.startswith("NSLocation") and k.endswith("UsageDescription")}
    require(purposes == {"NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"}
            and all(isinstance(info[k], str) and info[k].strip() for k in purposes),
            "Expected only macOS and when-in-use location descriptions")
    if info.get("CFBundleShortVersionString") == "0.8.1":
        require(int(info["CFBundleVersion"]) >= 18, "Aides 0.8.1 requires build 18 or later")


def prepare(app, target):
    weather, music, profile, development = configuration()
    contents = app / "Contents"
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    validate_info(info)
    grants = DESKTOP.copy()
    if weather:
        shutil.copyfile(profile, contents / PROFILE)
        grants.update(profile_grants(load_profile(contents / PROFILE), development=development))
    if music:
        info["AidesMusicKitEnabled"] = True
        plist.write_bytes(plistlib.dumps(info))
    for locale in LANGUAGES:
        name = locale + ".lproj"
        directory = contents / "Resources" / name
        directory.mkdir()
        shutil.copyfile(HERE / "Resources" / name / "InfoPlist.strings", directory / "InfoPlist.strings")
    target.write_bytes(plistlib.dumps(grants))


def entitlements(path):
    data = output("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", path)
    return plistlib.loads(data) if data else {}


def verify(app):
    contents = app / "Contents"
    output("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    validate_info(info)
    localized = {key: value for key, value in info.items() if key.endswith("UsageDescription")}
    for locale in LANGUAGES:
        name = locale + ".lproj"
        path = contents / "Resources" / name / "InfoPlist.strings"
        require(path.read_bytes() == (HERE / "Resources" / name / "InfoPlist.strings").read_bytes(),
                f"Unexpected privacy localization for {locale}")
        entries = plistlib.loads(output("/usr/bin/plutil", "-convert", "xml1", "-o", "-", path))
        require(set(entries) == set(localized) and all(v.strip() for v in entries.values()),
                f"Incomplete privacy localization for {locale}")
        if locale == "en":
            require(entries == localized, "English privacy localization and Info.plist disagree")

    signature = subprocess.run(["/usr/bin/codesign", "-dvvv", app], check=True,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE).stderr.decode()
    flags = re.search(r"^CodeDirectory .* flags=0x([0-9a-f]+)", signature, re.MULTILINE)
    require(flags, "Missing desktop signature flags")
    hardened = bool(int(flags[1], 16) & 0x10000)  # kSecCodeSignatureRuntime
    require(hardened or "Signature=adhoc" in signature.splitlines(), "Missing Hardened Runtime")
    profile = contents / PROFILE
    expected = DESKTOP.copy()
    if profile.exists() or "AidesMusicKitEnabled" in info:
        development = bool(re.search(r"^Authority=Apple Development: ", signature, re.MULTILINE))
        distribution = bool(re.search(r"^Authority=Developer ID Application: ", signature, re.MULTILINE))
        require(hardened and (development or distribution),
                "Apple services require a hardened Apple Development or Developer ID signature")
        if development:
            require("SUFeedURL" not in info and "SUPublicEDKey" not in info,
                    "Apple Development cannot sign an update-enabled app")
        output("/usr/bin/codesign", "--verify", "-R=anchor apple generic", app)
        require(info.get("AidesMusicKitEnabled", True) is True, "Invalid MusicKit configuration")
        if profile.exists():
            team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", signature, re.MULTILINE)
            require(team, "Missing Developer ID team")
            with tempfile.TemporaryDirectory() as folder:
                output("/usr/bin/codesign", "-d", "--extract-certificates=" + folder + "/cert", app)
                leaf = (Path(folder) / "cert0").read_bytes()
            expected.update(profile_grants(load_profile(profile), team[1], leaf, development=development))
    require(entitlements(app) == expected, "Unexpected desktop entitlements")
    for helper in ("AidesServer", "AidesComponentRunner", "AidesFormatRunner", "AidesOffice", "AidesLinuxVM"):
        path = contents / "Helpers" / helper
        if helper == "AidesLinuxVM" and not path.exists():
            continue
        grants = entitlements(path)
        require(not (set(grants) & (DESKTOP.keys() | {WEATHER})), "Desktop access leaked to " + helper)


if __name__ == "__main__":
    try:
        if len(sys.argv) == 2 and sys.argv[1] == "check":
            configuration()
        elif len(sys.argv) == 4 and sys.argv[1] == "prepare":
            prepare(Path(sys.argv[2]), Path(sys.argv[3]))
        elif len(sys.argv) == 3 and sys.argv[1] == "verify":
            verify(Path(sys.argv[2]))
        else:
            sys.exit("Usage: privacy.py check | prepare <app> <entitlements> | verify <app>")
    except ValueError as error:
        sys.exit(str(error))
    except (OSError, KeyError, TypeError, subprocess.CalledProcessError, plistlib.InvalidFileException):
        sys.exit("Could not verify the desktop signature, privacy resources or Apple service profile.")
