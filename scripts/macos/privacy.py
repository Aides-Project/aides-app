"""Stage and verify the privacy resources and signature of the macOS desktop host."""
import datetime
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from typing import NamedTuple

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
PROFILE = "embedded.provisionprofile"
SERVICE_KEYS = {"AidesAppleServiceSigning", "AidesAppleServiceTeam", "AidesMusicKitEnabled",
                "AidesWeatherKitEnabled", "AidesWeatherKitProfileSHA256", "AidesWeatherKitProfileExpires"}


class Review(NamedTuple):
    team: str
    checked: str
    profile_sha256: str = ""


# Repository review of registration for BUNDLE, independent for each service
# and signing class. Never insert profile contents or signing secrets here.
# Developer ID WeatherKit additionally requires Apple to support that channel.
SERVICE_REVIEWS = {
    ("MusicKit", "development"): None,
    ("MusicKit", "developerID"): None,
    ("WeatherKit", "development"): None,
    ("WeatherKit", "developerID"): None,
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def enabled(name):
    value = os.getenv(name, "0")
    require(value in ("0", "1"), f"{name} must be 0 or 1")
    return value == "1"


def service_info(weather, music, development):
    signing = "development" if development else "developerID"
    info = {}
    for name, active in (("WeatherKit", weather), ("MusicKit", music)):
        if not active:
            continue
        review = SERVICE_REVIEWS[name, signing]
        require(isinstance(review, Review) and re.fullmatch("[A-Z0-9]{10}", review.team)
                and datetime.date.fromisoformat(review.checked) <= datetime.date.today(),
                f"No reviewed {signing} registration for {name}")
        require(info.setdefault("AidesAppleServiceTeam", review.team) == review.team,
                "Apple services registered to different teams")
        info["AidesAppleServiceSigning"] = signing
        info[f"Aides{name}Enabled"] = True
        if name == "WeatherKit":
            require(re.fullmatch("[0-9a-f]{64}", review.profile_sha256),
                    "Missing reviewed WeatherKit profile digest")
            info["AidesWeatherKitProfileSHA256"] = review.profile_sha256
    return info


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
        require(os.getenv("AIDES_RELEASE_CHANNEL") != "github",
                "The ad hoc GitHub channel cannot enable Apple services")
        service_info(weather, music, development)
        if development:
            require(not os.getenv("AIDES_RELEASE_CHANNEL") and not os.getenv("AIDES_UPDATE_FEED_URL")
                    and not os.getenv("AIDES_UPDATE_PUBLIC_KEY")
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
    platforms = profile.get("Platform")
    require(isinstance(platforms, list) and "OSX" in platforms, "Expected a macOS profile")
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
        certificates = profile.get("DeveloperCertificates")
        require(isinstance(certificates, list) and certificate in certificates, "WeatherKit signing certificate mismatch")
    expected = {WEATHER: True, TEAM: teams[0], APPLICATION: teams[0] + "." + BUNDLE}
    grants = profile.get("Entitlements", {})
    require(isinstance(grants, dict) and all(grants.get(k) == v for k, v in expected.items()) and grants.get(WEATHER) is True,
            "WeatherKit is missing or the profile belongs to a different App ID")
    # Never copy the profile's entire allowlist into the executable.
    return expected


def load_profile(path, digest):
    require(path.is_file() and not path.is_symlink(), "Missing WeatherKit provisioning profile")
    data = path.read_bytes()
    require(hashlib.sha256(data).hexdigest() == digest, "WeatherKit profile is not the reviewed file")
    return plistlib.loads(subprocess.run(["/usr/bin/security", "cms", "-D"], input=data, check=True,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout)


def validate_info(info):
    require(info.get("CFBundleIdentifier") == BUNDLE and info.get("CFBundleExecutable") == "AidesDesktop",
            "Unexpected desktop identity")
    # macOS requires the general purpose string. The Core Location SDK also
    # specifies the when-in-use key for requestWhenInUseAuthorization().
    purposes = {k for k in info if k.startswith("NSLocation") and k.endswith("UsageDescription")}
    require(purposes == {"NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"}
            and all(isinstance(info[k], str) and info[k].strip() for k in purposes),
            "Expected only macOS and when-in-use location descriptions")
    purpose = info.get("NSAppleMusicUsageDescription")
    require(isinstance(purpose, str) and purpose.strip(), "Expected an Apple Music usage description")
    if info.get("CFBundleShortVersionString") == "0.9.4":
        require(int(info["CFBundleVersion"]) >= 29, "Aides 0.9.4 requires build 29 or later")


def reviewed_strings(root):
    """macOS permission prompts use separately reviewed InfoPlist.strings.

    Never source a permission description from in-app message translations.
    """
    result = {}
    for folder in sorted(root.glob("*.lproj")):
        tag = folder.stem
        file = folder / "InfoPlist.strings"
        require(re.fullmatch(r"[a-z]{2,8}(?:-[A-Za-z0-9]{1,8})*", tag)
                and not folder.is_symlink() and folder.is_dir()
                and not file.is_symlink() and file.is_file(), "Invalid privacy localization")
        result[tag] = file
    require({"en", "zh-Hans"} <= result.keys(), "Missing reviewed privacy localization")
    return result


def prepare(app, target):
    weather, music, profile, development = configuration()
    contents = app / "Contents"
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    validate_info(info)
    require(not SERVICE_KEYS.intersection(info), "Unexpected preconfigured Apple services")
    grants = DESKTOP.copy()
    info.update(service_info(weather, music, development))
    if weather:
        source = Path(profile)
        require(source.is_file() and not source.is_symlink(), "Invalid WeatherKit profile path")
        shutil.copyfile(source, contents / PROFILE)
        data = load_profile(contents / PROFILE, info["AidesWeatherKitProfileSHA256"])
        grants.update(profile_grants(data, info["AidesAppleServiceTeam"], development=development))
        info["AidesWeatherKitProfileExpires"] = data["ExpirationDate"]
    if weather or music:
        plist.write_bytes(plistlib.dumps(info))
    for locale, file in reviewed_strings(HERE / "Resources").items():
        directory = contents / "Resources" / (locale + ".lproj")
        directory.mkdir()
        shutil.copyfile(file, directory / "InfoPlist.strings")
    target.write_bytes(plistlib.dumps(grants))


def entitlements(path):
    data = output("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", path)
    return plistlib.loads(data) if data else {}


def verify(app, *, configured=False):
    contents = app / "Contents"
    output("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    validate_info(info)
    localized = {key: value for key, value in info.items() if key.endswith("UsageDescription")}
    expected = reviewed_strings(HERE / "Resources")
    installed = reviewed_strings(contents / "Resources")
    require(installed.keys() == expected.keys(), "Unexpected privacy localization")
    for locale, path in installed.items():
        require(path.read_bytes() == expected[locale].read_bytes(),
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
    require(not profile.is_symlink(), "Invalid embedded profile")
    if configured:
        weather, music, _, development = configuration()
        require((profile.exists(), "AidesMusicKitEnabled" in info) == (weather, music),
                "Packaged Apple services differ from the build request")
        if weather or music:
            require(info.get("AidesAppleServiceSigning") == ("development" if development else "developerID"),
                    "Unexpected Apple service signing class")
    if profile.exists() or SERVICE_KEYS.intersection(info):
        development = bool(re.search(r"^Authority=Apple Development: ", signature, re.MULTILINE))
        distribution = bool(re.search(r"^Authority=Developer ID Application: ", signature, re.MULTILINE))
        require(hardened and (development or distribution),
                "Apple services require a hardened Apple Development or Developer ID signature")
        if development:
            require("SUFeedURL" not in info and "SUPublicEDKey" not in info,
                    "Apple Development cannot sign an update-enabled app")
        weather = profile.exists()
        music = "AidesMusicKitEnabled" in info
        claims = service_info(weather, music, development)
        team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", signature, re.MULTILINE)
        require(team and team[1] == claims.get("AidesAppleServiceTeam"), "Unreviewed Apple service team")
        issuer, leaf_kind = ("1", "12") if development else ("6", "13")
        requirement = (f'anchor apple generic and certificate leaf[subject.OU] = "{team[1]}" '
                       f'and certificate 1[field.1.2.840.113635.100.6.2.{issuer}] exists '
                       f'and certificate leaf[field.1.2.840.113635.100.6.1.{leaf_kind}] exists')
        output("/usr/bin/codesign", "--verify", "-R=" + requirement, app)
        if weather:
            with tempfile.TemporaryDirectory() as folder:
                output("/usr/bin/codesign", "-d", "--extract-certificates=" + folder + "/cert", app)
                leaf = (Path(folder) / "cert0").read_bytes()
            data = load_profile(profile, claims["AidesWeatherKitProfileSHA256"])
            expected.update(profile_grants(data, team[1], leaf, development=development))
            claims["AidesWeatherKitProfileExpires"] = data["ExpirationDate"]
        require(all(info.get(key) is True for key in claims if key.endswith("Enabled"))
                and {k: info[k] for k in SERVICE_KEYS.intersection(info)} == claims,
                "Signed Apple service configuration mismatch")
    require(entitlements(app) == expected, "Unexpected desktop entitlements")
    for helper in ("AidesServer", "AidesComponentRunner", "AidesCanvasRunner", "AidesFormatRunner", "AidesOffice", "AidesLinuxVM"):
        path = contents / "Helpers" / helper
        if helper == "AidesLinuxVM" and not path.exists():
            continue
        grants = entitlements(path)
        require(not (set(grants) & (DESKTOP.keys() | {WEATHER})), "Desktop access leaked to " + helper)


if __name__ == "__main__":
    try:
        if len(sys.argv) == 2 and sys.argv[1] == "check":
            weather, music, profile, development = configuration()
            if weather:
                claims = service_info(weather, music, development)
                data = load_profile(Path(profile), claims["AidesWeatherKitProfileSHA256"])
                profile_grants(data, claims["AidesAppleServiceTeam"], development=development)
        elif len(sys.argv) == 4 and sys.argv[1] == "prepare":
            prepare(Path(sys.argv[2]), Path(sys.argv[3]))
        elif len(sys.argv) == 3 and sys.argv[1] in ("verify", "verify-configured"):
            verify(Path(sys.argv[2]), configured=sys.argv[1] == "verify-configured")
        else:
            sys.exit("Usage: privacy.py check | prepare <app> <entitlements> | verify[-configured] <app>")
    except ValueError as error:
        sys.exit(str(error))
    except (OSError, KeyError, TypeError, subprocess.CalledProcessError, plistlib.InvalidFileException):
        sys.exit("Could not verify the desktop signature, privacy resources or Apple service profile.")
