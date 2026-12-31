"""No network access, TCC requests or Launch Services registration."""
import base64
import datetime
import hashlib
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

here = Path(__file__).resolve().parent
privacy = runpy.run_path(str(here / "privacy.py"))
get_grants = privacy["profile_grants"]
configuration = privacy["configuration"]
reviews = privacy["SERVICE_REVIEWS"]
Review = privacy["Review"]
TEAM = "ABC1234567"
CHECKED = "2025-01-01"
DIGEST = hashlib.sha256(b"fixture").hexdigest()

PROBE = '''
import Foundation
import Security
if let i = CommandLine.arguments.firstIndex(of: "--service-review") {
    let claims = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    let profile = URL(fileURLWithPath: CommandLine.arguments[i + 2])
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: claims), format: nil) as! [String: Any]
    if let rule = AppleServiceSigning.requirement(info: info, team: "ABC1234567") {
        print("valid-rule")
        var code: SecCode?
        precondition(SecCodeCopySelf([], &code) == errSecSuccess)
        precondition(SecCodeCheckValidity(code!, [], rule) != errSecSuccess)
    }
    if AppleServiceSigning.weatherExpiry(info: info, profile: profile) != nil { print("matching-profile") }
    if AppleServiceSigning.enabled(info["AidesMusicKitEnabled"]) { print("requested-music") }
    exit(0)
}
for profile in ["calendar", "reminders", "contacts", "photos", "pages", "numbers", "keynote", "notes", "music", "weather"] {
    if ApplePrivacy.permits(profile: "apple." + profile) { print(profile) }
}
if ApplePrivacy.permits(profile: "apple.maps", operation: "locate") { print("locate") }
precondition(ApplePrivacy.permits(profile: "apple.maps", operation: "search"))
precondition(ApplePrivacy.permits(profile: "apple.maps", operation: "route"))
if CommandLine.arguments.contains("--location-descriptions") {
    for key in ["NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"] {
        print(Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "absent")
    }
}
print(Bundle.main.object(forInfoDictionaryKey: "NSContactsUsageDescription") as? String ?? "absent")
'''


class ServiceConfiguration(unittest.TestCase):
    def test_only_reviewed_privacy_directories_are_discovered(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for tag in ("en", "zh-Hans", "pt-PT"):
                path = root / (tag + ".lproj")
                path.mkdir()
                (path / "InfoPlist.strings").write_text("fixture")
            (root / "Language.ar.json").write_text("{}")
            self.assertEqual(set(privacy["reviewed_strings"](root)), {"en", "zh-Hans", "pt-PT"})
            (root / "fr.lproj").symlink_to(root / "pt-PT.lproj")
            with self.assertRaisesRegex(ValueError, "privacy localization"):
                privacy["reviewed_strings"](root)
            (root / "fr.lproj").unlink()
            (root / "en.lproj" / "InfoPlist.strings").unlink()
            with self.assertRaisesRegex(ValueError, "privacy localization"):
                privacy["reviewed_strings"](root)

    def test_location_purposes(self):
        info = plistlib.loads((here / "Info.plist").read_bytes())
        privacy["validate_info"](info)
        for key in ("NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"):
            for replacement in (None, "  ", True):
                changed = info.copy()
                if replacement is None:
                    del changed[key]
                else:
                    changed[key] = replacement
                with self.subTest(key=key, replacement=replacement), self.assertRaisesRegex(ValueError, "location"):
                    privacy["validate_info"](changed)
        for key in ("NSLocationAlwaysUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "location"):
                privacy["validate_info"]({**info, key: "Background"})

    def test_profile_scope(self):
        team = "ABC1234567"
        grants = {"com.apple.developer.team-identifier": team,
                  "com.apple.application-identifier": team + ".org.typogalaxy.aides",
                  "com.apple.developer.weatherkit": True}
        data = {"Platform": ["OSX"], "ProvisionsAllDevices": True,
                "TeamIdentifier": [team], "DeveloperCertificates": [b"fixture"],
                "ExpirationDate": datetime.datetime.utcnow() + datetime.timedelta(days=1),
                "Entitlements": dict(grants, unused=True)}
        self.assertEqual(get_grants(data, team, b"fixture"), grants)
        development = {**data, "ProvisionsAllDevices": False, "ProvisionedDevices": ["fixture-device"]}
        self.assertEqual(get_grants(development, team, b"fixture", development=True), grants)
        with self.assertRaises(ValueError):
            get_grants(development, team, b"fixture")
        with self.assertRaises(ValueError):
            get_grants(data, team, b"fixture", development=True)
        for changed in [{"Platform": "OSX"}, {"DeveloperCertificates": b"fixture"}, {"Platform": ["iOS"]}, {"ProvisionsAllDevices": False},
                        {"ExpirationDate": datetime.datetime(2000, 1, 1)},
                        {"TeamIdentifier": ["DEF1234567"]}, {"DeveloperCertificates": [b"other"]},
                        {"Entitlements": {**grants, "com.apple.developer.weatherkit": False}},
                        {"Entitlements": {**grants, "com.apple.application-identifier": team + ".*"}}]:
            with self.assertRaises(ValueError):
                get_grants({**data, **changed}, team, b"fixture")

    @patch.dict(reviews, {("WeatherKit", "development"): Review(TEAM, CHECKED, DIGEST)})
    def test_restricted_features_are_opt_in(self):
        for options in [{"AIDES_ENABLE_MUSICKIT": "1"}, {"AIDES_ENABLE_WEATHERKIT": "1"},
                        {"AIDES_ENABLE_WEATHERKIT": "1", "AIDES_WEATHERKIT_PROFILE": "demo"},
                        {"AIDES_WEATHERKIT_PROFILE": "demo"}, {"AIDES_ENABLE_MUSICKIT": "yes"}]:
            with patch.dict(os.environ, options, clear=True), self.assertRaises(ValueError):
                configuration()
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(configuration(), (False, False, "", False))
        settings = {"AIDES_ENABLE_WEATHERKIT": "1", "AIDES_WEATHERKIT_PROFILE": "fixture",
                    "AIDES_CODESIGN_IDENTITY": "Apple Development: Fixture"}
        with patch.dict(os.environ, settings, clear=True):
            self.assertEqual(configuration(), (True, False, "fixture", True))
        for changed in ({"AIDES_NOTARIZE": "1"}, {"AIDES_UPDATE_FEED_URL": "test"},
                        {"AIDES_UPDATE_PUBLIC_KEY": "fixture"}, {"AIDES_RELEASE_CHANNEL": "production"}):
            with patch.dict(os.environ, {**settings, **changed}, clear=True), self.assertRaises(ValueError):
                configuration()


    @patch.dict(reviews, dict.fromkeys(reviews), clear=True)
    def test_channel_review_and_service_isolation(self):
        dev = {"AIDES_CODESIGN_IDENTITY": "Apple Development: Example"}
        prod = {"AIDES_CODESIGN_IDENTITY": "Developer ID Application: Example"}
        weather = {"AIDES_ENABLE_WEATHERKIT": "1", "AIDES_WEATHERKIT_PROFILE": "fixture"}
        music = {"AIDES_ENABLE_MUSICKIT": "1"}
        for identity in (dev, prod):
            for service in (weather, music):
                with patch.dict(os.environ, {**identity, **service}, clear=True), self.assertRaisesRegex(ValueError, "reviewed"):
                    configuration()
        reviews["MusicKit", "developerID"] = Review(TEAM, CHECKED)
        reviews["WeatherKit", "development"] = Review(TEAM, CHECKED, DIGEST)
        for settings in ({**dev, **music}, {**prod, **weather}, {**prod, **music, "AIDES_RELEASE_CHANNEL": "github"}):
            with patch.dict(os.environ, settings, clear=True), self.assertRaises(ValueError):
                configuration()
        with patch.dict(os.environ, {**prod, **music}, clear=True):
            self.assertEqual(configuration(), (False, True, "", False))
        with patch.dict(os.environ, {**prod, **music, **weather}, clear=True):
            for invalid in (Review(TEAM, CHECKED), Review(TEAM, "2999-12-31", DIGEST),
                            Review("OTHER99999", CHECKED, DIGEST), Review("x", CHECKED, DIGEST)):
                reviews["WeatherKit", "developerID"] = invalid
                with self.assertRaises(ValueError):
                    configuration()
            reviews["WeatherKit", "developerID"] = Review(TEAM, CHECKED, DIGEST)
            self.assertEqual(configuration(), (True, True, "fixture", False))
        with tempfile.TemporaryDirectory() as temp:
            profile = Path(temp) / "weather"
            profile.write_bytes(b"wrong")
            with self.assertRaisesRegex(ValueError, "reviewed file"):
                privacy["load_profile"](profile, DIGEST)
            profile.write_bytes(b"fixture")
            with self.assertRaises(subprocess.CalledProcessError):
                privacy["load_profile"](profile, DIGEST)

    def test_release_stages_only_requested_profile_and_cleans_on_rejection(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            scripts = root / "scripts" / "macos"
            scripts.mkdir(parents=True)
            shutil.copy(here / "release.sh", scripts)
            for name in ("security", "AidesServer", "AidesCanvasRunner"):
                (root / name).write_text("#!/bin/sh\nexit 88\n")
                (root / name).chmod(0o700)
            # End before any keychain, signing or package operation.
            (scripts / "privacy.py").write_text("""
import os
from pathlib import Path
import sys
assert sys.argv[1:] == ["check"]
assert not set(os.environ).intersection({"AIDES_WEATHERKIT_PROFILE_BASE64", "AIDES_DEVELOPER_ID_P12",
    "AIDES_DEVELOPER_ID_PASSWORD", "AIDES_NOTARY_P8", "AIDES_SPARKLE_PRIVATE_KEY"})
assert os.environ.get("AIDES_ENABLE_MUSICKIT") == "1"
if os.environ.get("AIDES_ENABLE_WEATHERKIT") == "1":
    path = Path(os.environ["AIDES_WEATHERKIT_PROFILE"])
    assert path.read_bytes() == b"synthetic profile"
    assert path.stat().st_mode & 0o077 == 0
else:
    assert "AIDES_WEATHERKIT_PROFILE" not in os.environ
sys.exit(72)
""")
            env = {"PATH": f"{root}:/usr/bin:/bin", "RUNNER_TEMP": str(root),
                   "AIDES_CODESIGN_IDENTITY": "Developer ID Application: Example",
                   "AIDES_NOTARIZE": "1", "AIDES_ENABLE_MUSICKIT": "1",
                   "AIDES_UPDATE_PUBLIC_KEY": "coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss="}
            for name in ("SPARKLE_PRIVATE_KEY", "DEVELOPER_ID_P12", "DEVELOPER_ID_PASSWORD",
                         "NOTARY_P8", "NOTARY_KEY_ID", "NOTARY_ISSUER"):
                env["AIDES_" + name] = "synthetic"
            profile = {"AIDES_WEATHERKIT_PROFILE_BASE64": base64.b64encode(b"synthetic profile").decode()}
            weather = {"AIDES_ENABLE_WEATHERKIT": "1"}
            for changes, status in (({}, 72), ({**weather, **profile}, 72), (weather, 1), (profile, 1),
                                    ({"AIDES_WEATHERKIT_PROFILE": "local"}, 1)):
                result = subprocess.run(["bash", scripts / "release.sh", "Aides-Project/aides-app",
                                         "0.9.2", "27", root], env={**env, **changes}, capture_output=True)
                self.assertEqual(result.returncode, status)
                self.assertNotIn(b"synthetic", result.stdout + result.stderr)
                self.assertFalse(list(root.glob("aides-sign.*")))

    def test_staged_service_claims(self):
        for signing, authority in (("development", "Apple Development"), ("developerID", "Developer ID Application")):
            for weather, music in ((True, False), (False, True), (True, True)):
                with self.subTest(signing=signing, weather=weather, music=music), tempfile.TemporaryDirectory() as tmp:
                    app = Path(tmp) / "Aides.app"
                    contents = app / "Contents"
                    (contents / "Resources").mkdir(parents=True)
                    shutil.copy(here / "Info.plist", contents)
                    target = Path(tmp) / "entitlements"
                    profile = Path(tmp) / "fixture"
                    profile.write_bytes(b"fixture")
                    settings = {"AIDES_CODESIGN_IDENTITY": authority + ": Example",
                                "AIDES_ENABLE_WEATHERKIT": str(int(weather)),
                                "AIDES_ENABLE_MUSICKIT": str(int(music)),
                                "AIDES_WEATHERKIT_PROFILE": str(profile) if weather else ""}
                    data = {"Platform": ["OSX"], "TeamIdentifier": [TEAM],
                            "ExpirationDate": datetime.datetime(2099, 1, 1),
                            "Entitlements": {privacy["WEATHER"]: True, privacy["TEAM"]: TEAM,
                                             privacy["APPLICATION"]: TEAM + "." + privacy["BUNDLE"]}}
                    if signing == "development":
                        data["ProvisionedDevices"] = ["fixture"]
                    else:
                        data["ProvisionsAllDevices"] = True
                    registered = {("WeatherKit", signing): Review(TEAM, CHECKED, DIGEST),
                                  ("MusicKit", signing): Review(TEAM, CHECKED)}
                    with patch.dict(os.environ, settings, clear=True), patch.dict(reviews, registered), \
                            patch.dict(privacy["prepare"].__globals__, {"load_profile": lambda *_: data}):
                        privacy["prepare"](app, target)
                    claims = plistlib.loads((contents / "Info.plist").read_bytes())
                    grants = plistlib.loads(target.read_bytes())
                    self.assertEqual(claims["AidesAppleServiceSigning"], signing)
                    self.assertEqual(claims["AidesAppleServiceTeam"], TEAM)
                    self.assertEqual(claims.get("AidesMusicKitEnabled", False), music)
                    self.assertEqual(claims.get("AidesWeatherKitEnabled", False), weather)
                    self.assertEqual((contents / privacy["PROFILE"]).exists(), weather)
                    self.assertEqual(grants, {**privacy["DESKTOP"], **(data["Entitlements"] if weather else {})})
                    if weather:
                        self.assertEqual(claims["AidesWeatherKitProfileExpires"], data["ExpirationDate"])
                        self.assertEqual(claims["AidesWeatherKitProfileSHA256"], DIGEST)


class DesktopSignature(unittest.TestCase):
    def test_signed_bundle_and_executable_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            app = folder / "Aides.app"
            contents = app / "Contents"
            exe = contents / "MacOS" / "AidesDesktop"
            desktop = folder / "desktop.plist"
            info = contents / "Info.plist"
            source = folder / "main.swift"
            for subdir in ("Resources", "MacOS", "Helpers"):
                (contents / subdir).mkdir(parents=True)
            source.write_text(PROBE)
            subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-module-cache-path", folder / "modules", source,
                            here.parents[1] / "Sources/AidesDesktop/AppleServices/ApplePrivacy.swift",
                            "-o", exe], check=True)
            shutil.copyfile(here / "Info.plist", info)
            with patch.dict(os.environ, {}, clear=True):
                privacy["prepare"](app, desktop)

            def sign(path, entitled):
                args = ["codesign", "-f", "-s", "-"]
                if entitled:
                    args.extend(["--entitlements", desktop])
                subprocess.run(args + [path], check=True, stderr=subprocess.PIPE)

            def probe(path, language="en", *args):
                return subprocess.check_output([path, "-AppleLanguages", "(" + language + ")", *args],
                                               text=True).splitlines()

            for helper in ("AidesServer", "AidesComponentRunner", "AidesCanvasRunner", "AidesFormatRunner", "AidesOffice"):
                helper_path = contents / "Helpers" / helper
                shutil.copy(exe, helper_path)
                sign(helper_path, False)
            sign(app, True)
            privacy["verify"](app)
            requested = {"AIDES_ENABLE_MUSICKIT": "1", "AIDES_CODESIGN_IDENTITY": "Developer ID Application: Example"}
            with patch.dict(os.environ, requested, clear=True), \
                    patch.dict(reviews, {("MusicKit", "developerID"): Review(TEAM, CHECKED)}), \
                    self.assertRaisesRegex(ValueError, "build request"):
                privacy["verify"](app, configured=True)
            results = probe(exe)
            self.assertEqual(results[:-1], ["calendar", "reminders", "contacts", "photos",
                                            "pages", "numbers", "keynote", "notes", "locate"])
            self.assertTrue(results[-1].startswith("Aides looks up"))
            self.assertTrue(probe(exe, "zh-Hans")[-1].startswith("Aides 会查找"))
            for lang, prefix in (("en", "Aides uses this Mac"), ("zh-Hans", "当你在地图")):
                descriptions = probe(exe, lang, "--location-descriptions")[-3:-1]
                self.assertTrue(descriptions[0].startswith(prefix))
                self.assertEqual(descriptions[0], descriptions[1])

            # The Security framework must parse both rules and reject this ad hoc process.
            claims = folder / "review.plist"
            fixture = folder / "fixture"
            fixture.write_bytes(b"fixture")
            link = folder / "profile-link"
            link.symlink_to(fixture)

            def inspect(values, profile=fixture):
                claims.write_bytes(plistlib.dumps(values))
                return probe(exe, "en", "--service-review", claims, profile)

            for signing in ("development", "developerID"):
                requested = {("MusicKit", signing): Review(TEAM, CHECKED),
                             ("WeatherKit", signing): Review(TEAM, CHECKED, DIGEST)}
                with patch.dict(reviews, requested):
                    values = privacy["service_info"](True, True, signing == "development")
                values["AidesWeatherKitProfileExpires"] = datetime.datetime(2099, 1, 1)
                self.assertEqual(inspect(values), ["valid-rule", "matching-profile", "requested-music"])
                self.assertNotIn("matching-profile", inspect(values, link))
                self.assertNotIn("matching-profile", inspect(values, folder / "absent"))
                self.assertNotIn("matching-profile", inspect({**values, "AidesWeatherKitProfileSHA256": "0" * 64}))
                self.assertNotIn("matching-profile", inspect({**values, "AidesWeatherKitProfileExpires": datetime.datetime(2000, 1, 1)}))
                self.assertNotIn("requested-music", inspect({**values, "AidesMusicKitEnabled": 1}))
                self.assertNotIn("valid-rule", inspect({**values, "AidesAppleServiceTeam": "OTHER99999"}))
                self.assertNotIn("valid-rule", inspect({**values, "AidesAppleServiceSigning": "unknown"}))
                self.assertEqual("valid-rule" in inspect({**values, "SUFeedURL": "fixture"}), signing == "developerID")

            # Even an incorrectly entitled nested helper must fail the runtime identity check.
            sign(helper_path, True)
            sign(app, True)
            self.assertEqual(probe(helper_path)[:-1], [])
            with self.assertRaisesRegex(ValueError, "leaked"):
                privacy["verify"](app)
            sign(helper_path, False)
            sign(app, False)
            self.assertEqual(probe(exe)[:-1], [])
            with self.assertRaisesRegex(ValueError, "entitlements"):
                privacy["verify"](app)

            metadata = plistlib.loads(info.read_bytes())
            for key in ("NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"):
                with self.subTest(missing=key):
                    incomplete = metadata.copy()
                    del incomplete[key]
                    info.write_bytes(plistlib.dumps(incomplete))
                    sign(app, True)
                    # Localized strings alone must never satisfy the signed runtime check.
                    self.assertEqual(probe(exe, "zh-Hans")[:-1], [name for name in results[:-1] if name != "locate"])
                    with self.assertRaisesRegex(ValueError, "location"):
                        privacy["verify"](app)

            metadata.update({"AidesMusicKitEnabled": True, "AidesAppleServiceSigning": "developerID",
                             "AidesAppleServiceTeam": TEAM, "AidesWeatherKitEnabled": True})
            info.write_bytes(plistlib.dumps(metadata))
            sign(app, True)
            self.assertNotIn("music", probe(exe))
            self.assertNotIn("weather", probe(exe))
            with self.assertRaisesRegex(ValueError, "Developer ID"):
                privacy["verify"](app)

            del metadata["NSContactsUsageDescription"]
            info.write_bytes(plistlib.dumps(metadata))
            sign(app, True)
            self.assertNotIn("contacts", probe(exe))
            with self.assertRaisesRegex(ValueError, "localization"):
                privacy["verify"](app)


if __name__ == "__main__":
    unittest.main()
