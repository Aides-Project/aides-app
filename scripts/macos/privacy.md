# Desktop privacy and service signing

Aides runs Apple framework requests and Apple Events in the **AidesDesktop** process on the selected Mac. Launch the installed bundle through Finder or Launch Services when testing consent. Running the executable in a shell can attribute consent to the terminal. The App Server, component runners and Office helper have no desktop resource entitlements. Xcode’s Aides Canvas target and the preview script have separate identities and no system service grants.

The app targets macOS 15 and later. The main bundle contains English descriptions and English and Simplified Chinese InfoPlist.strings. macOS chooses the prompt language. The component language setting only affects the component. The [Hardened Runtime resource grants](https://developer.apple.com/documentation/xcode/configuring-the-hardened-runtime) let the desktop request calendar and reminder, contact, location, photo library and automation access. Each user still decides in macOS. Ask only while connecting a source on that Mac. Use [write-only calendar access](https://developer.apple.com/documentation/eventkit/accessing-the-event-store) for adding events when no readback is requested. Selecting an image with PhotosPicker or manually choosing a map location requires no photo library or location grant respectively.

## Signing controls

The standard development image is ad hoc signed. It cannot establish a persistent Developer ID across updates. macOS may ask again after replacing the app. Developer ID builds use Hardened Runtime and preserve the existing nested signatures and notarization checks. Only Aides.app gets the generated desktop entitlements. Never copy a complete profile entitlement list to an executable.

Both account-dependent services default to off. Leave their environment variables unset in any build without a verified registration. Use an Apple Development identity only for local tests on registered devices, with no update feed or notarization. A distribution build requires a Developer ID Application identity and explicit service eligibility for that distribution method.

- Set `AIDES_ENABLE_WEATHERKIT=1` and supply `AIDES_WEATHERKIT_PROFILE` as a path to the approved provisioning profile for `org.typogalaxy.aides`. Check both [WeatherKit service and capability](https://developer.apple.com/help/account/services/weatherkit/) on the registered App ID. Packaging checks the profile’s platform, distribution scope, expiry, team, explicit App ID, signing certificate and WeatherKit grant. Use a device-bound profile for local testing. The [macOS capabilities table](https://developer.apple.com/help/account/reference/supported-capabilities-macos/) does not currently list Developer ID support for WeatherKit. Keep it off in distribution unless Apple explicitly supports that channel and issues a matching distribution profile. Packaging embeds an accepted profile in Contents/embedded.provisionprofile. [macOS validates restricted entitlements](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles) at launch.
- Set `AIDES_ENABLE_MUSICKIT=1` only after checking [MusicKit in App Services](https://developer.apple.com/help/account/services/musickit/) for that App ID. [Apple does not issue a MusicKit entitlement](https://developer.apple.com/forums/thread/784114). The signed configuration records this choice. The adapter must still check authorization and handle subscription, account or service refusal before presenting available actions.

No flag grants user consent, proves successful service registration or authorizes a billing change. Avoid logging profiles, keys or personal data. Keep signing credentials and profiles outside the repository.

## Verifying a build

Run the local checks from the repository root on macOS.

```sh
node --test scripts/macos/deliver/privacy.test.mjs
python3 -I scripts/macos/privacy.py verify /path/to/Aides.app
```

The tests sign isolated probe executables and inspect locale resolution, process identity and disabled services. They never request system access. Both disk image verification scripts check the same resources and grants against the current checkout.

For user acceptance, use a separate test account and synthetic records. Install the exact candidate through Finder. Confirm no new system prompts on launch. Choose an explicit source on the execution Mac, refuse access and confirm that operations stop there. Keep unrelated sources available. Restore access manually under System Settings → Privacy & Security, reconnect the resource and check the result there. Repeat after revoking access, changing the target device, locking the screen and upgrading. Test a provisioned build separately for each account-dependent service. Record the build, signature kind and errors without account or record identifiers.
