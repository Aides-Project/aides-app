"""No network access, TCC requests or Launch Services registration."""
import datetime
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

PROBE = '''
import Foundation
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
        for changed in [{"Platform": ["iOS"]}, {"ProvisionsAllDevices": False},
                        {"ExpirationDate": datetime.datetime(2000, 1, 1)},
                        {"TeamIdentifier": ["DEF1234567"]}, {"DeveloperCertificates": [b"other"]},
                        {"Entitlements": {**grants, "com.apple.developer.weatherkit": False}},
                        {"Entitlements": {**grants, "com.apple.application-identifier": team + ".*"}}]:
            with self.assertRaises(ValueError):
                get_grants({**data, **changed}, team, b"fixture")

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
                        {"AIDES_UPDATE_PUBLIC_KEY": "fixture"}):
            with patch.dict(os.environ, {**settings, **changed}, clear=True), self.assertRaises(ValueError):
                configuration()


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
            subprocess.run(["xcrun", "swiftc", "-swift-version", "6", source,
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

            for helper in ("AidesServer", "AidesComponentRunner", "AidesFormatRunner", "AidesOffice"):
                helper_path = contents / "Helpers" / helper
                shutil.copy(exe, helper_path)
                sign(helper_path, False)
            sign(app, True)
            privacy["verify"](app)
            results = probe(exe)
            self.assertEqual(results[:-1], ["calendar", "reminders", "contacts", "photos",
                                            "pages", "numbers", "keynote", "notes", "locate"])
            self.assertTrue(results[-1].startswith("Aides looks up"))
            self.assertTrue(probe(exe, "zh-Hans")[-1].startswith("Aides 会查找"))
            for lang, prefix in (("en", "Aides uses this Mac"), ("zh-Hans", "当你在地图")):
                descriptions = probe(exe, lang, "--location-descriptions")[-3:-1]
                self.assertTrue(descriptions[0].startswith(prefix))
                self.assertEqual(descriptions[0], descriptions[1])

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

            metadata["AidesMusicKitEnabled"] = True
            info.write_bytes(plistlib.dumps(metadata))
            sign(app, True)
            self.assertNotIn("music", probe(exe))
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
