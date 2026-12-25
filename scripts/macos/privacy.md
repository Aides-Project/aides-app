# Desktop privacy and service signing

Aides runs Apple framework requests and Apple Events in the **AidesDesktop** process on the selected Mac. Launch the installed bundle through Finder or Launch Services when testing consent. Running the executable in a shell can attribute consent to the terminal. The App Server, component runners and Office helper have no desktop resource entitlements. Xcode’s Aides Canvas target and the preview script have separate identities and no system service grants.

The app targets macOS 15 and later. The main bundle contains English descriptions and English and Simplified Chinese InfoPlist.strings. macOS chooses the prompt language. The component language setting only affects the component. The [Hardened Runtime resource grants](https://developer.apple.com/documentation/xcode/configuring-the-hardened-runtime) let the desktop request calendar and reminder, contact, location, photo library and automation access. Each user still decides in macOS. Ask only while connecting a source on that Mac. Use [write-only calendar access](https://developer.apple.com/documentation/eventkit/accessing-the-event-store) for adding events when no readback is requested. Selecting an image with PhotosPicker or manually choosing a map location requires no photo library or location grant respectively.

## Signing controls

The standard development image is ad hoc signed. It cannot establish a persistent Developer ID across updates. macOS may ask again after replacing the app. Developer ID builds use Hardened Runtime and preserve the existing nested signatures and notarization checks. Only Aides.app gets the generated desktop entitlements. Never copy a complete profile entitlement list to an executable.

Both account-dependent services default to off. The protected release settings can request only registrations reviewed in the tagged checkout. `SERVICE_REVIEWS` in `privacy.py` has separate `development` and `developerID` entries per service for `org.typogalaxy.aides`. Each starts at `None`. After confirming registration in the appropriate Apple team, record the public ten-character team ID and ISO review date as `Review(team, checked)`. WeatherKit additionally requires the lowercase SHA-256 digest of the exact approved profile as the third argument. Review a replacement profile again. Never add its contents to source control.

Leave their environment variables unset in any build without a verified registration. Use an Apple Development identity only for local tests on registered devices, with no update feed or notarization. A distribution build requires a Developer ID Application identity and explicit service eligibility for that distribution method.

- Set `AIDES_ENABLE_WEATHERKIT=1` and supply `AIDES_WEATHERKIT_PROFILE` as a path to the approved provisioning profile for `org.typogalaxy.aides`. Check both [WeatherKit service and capability](https://developer.apple.com/help/account/services/weatherkit/) on the registered App ID. Packaging checks the profile’s platform, distribution scope, expiry, team, explicit App ID, signing certificate and WeatherKit grant. Use a device-bound profile for local testing. The [macOS capabilities table](https://developer.apple.com/help/account/reference/supported-capabilities-macos/) does not currently list Developer ID support for WeatherKit. Keep it off in distribution unless Apple explicitly supports that channel and issues a matching distribution profile. Packaging embeds an accepted profile in Contents/embedded.provisionprofile. [macOS validates restricted entitlements](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles) at launch.
- Set `AIDES_ENABLE_MUSICKIT=1` only after checking [MusicKit in App Services](https://developer.apple.com/help/account/services/musickit/) for that App ID. [Apple does not issue a MusicKit entitlement](https://developer.apple.com/forums/thread/784114). The signed configuration records this choice. Use only approved library metadata and playlist operations. Do not download audio. The adapter must still check authorization and handle subscription, account or service refusal before presenting available actions.

No flag grants user consent, proves successful service registration or authorizes a billing change. Avoid logging profiles, keys or personal data. Keep signing credentials and profiles outside the repository.

## Building a registered candidate

Use an isolated macOS checkout. After separate review of the target service, set `AIDES_CODESIGN_IDENTITY` to the full Apple Development identity and opt in to only the intended service as described above. Leave the release channel, updater configuration and notarization variables unset. Supply a local profile path only for WeatherKit. Run the following commands with the same environment.

```sh
python3 -I scripts/macos/privacy.py check
bash scripts/check-oauth-registrations.sh
bash scripts/macos/package.sh
bash scripts/macos/verify-mlx-dmg.sh dist/*-development.dmg
```

The GitHub ad hoc step receives neither service. For a separately approved Developer ID distribution, the protected production step reads the two optional enable variables (default `0`). Only when WeatherKit is explicitly enabled does the workflow supply the protected `AIDES_WEATHERKIT_PROFILE_BASE64` secret. The signing job stages it privately, checks it before importing signing credentials and removes the staging directory on exit. The approved profile remains inside the signed app, so a device-bound test profile must never enter distribution.

The verifier compares the requested services to the signed app, checks both the Apple certificate chain and team, then repeats the registration and profile checks on the mounted image. The desktop independently checks [certificate requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements), signed service flags, team and signing class. WeatherKit also requires the signed grant, expected profile digest and valid expiry. These checks do not read environment overrides at runtime. If WeatherKit is unavailable, choosing Open-Meteo is a separate user decision with separate limits and attribution.

## Verifying a build

Run the local checks from the repository root on macOS.

```sh
node --test scripts/macos/deliver/privacy.test.mjs
python3 -I scripts/macos/privacy.py verify /path/to/Aides.app
```

The tests exercise both signing classes with synthetic review and profile data. They compile isolated ad hoc probe executables and inspect locale resolution, process identity and disabled services. This cannot establish Apple registration, service availability or user consent. They never request system access. Both disk image verification scripts check the same resources and grants against the current checkout.

For user acceptance, use a separate test account and synthetic records. Install the exact candidate through Finder. Confirm no new system prompts on launch. Choose an explicit source on the execution Mac, refuse access and confirm that operations stop there. Keep unrelated sources available. Restore access manually under System Settings → Privacy & Security, reconnect the resource and check the result there. Repeat after revoking access, changing the target device, locking the screen and upgrading. Test a provisioned build separately for each account-dependent service. Record the build, signature kind and errors without account or record identifiers.
