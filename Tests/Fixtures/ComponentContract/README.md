# Component v1 conformance corpus

These ten ZIPs and vectors.json are byte-for-byte outputs of
[Aides-Project/components at d0e4c73](https://github.com/Aides-Project/components/tree/d0e4c7342949bce0755542b4fd9a94f14c4bcdf5/conformance).
The adjacent MIT license covers this fixture set. Two archives should install, seven contain invalid
manifests, and one is an incompatible prototype. Never install these fixtures in a personal workspace.

In an independent checkout of the linked revision run `node conformance/export.mts`
and `node --test cli/test/vectors.test.mts`. Compare dist/conformance with the ZIPs and vectors.json
here before updating the corpus. Do not derive the expected results from the Swift implementation.

The normal Swift test job runs ComponentContractTests offline without a sibling repository.
It verifies every digest and checks the install boundary against each expected error code and field.
The Observations test uses a synthetic HTTPS transport. Storage, approval and script execution use
the same implementation as the app.

## Apple v1

The Apple fixtures are separate from the ZIP corpus. Compare the following
files byte-for-byte with a reviewed components checkout before updating them.
Run `swift test --filter 'AppleRouteTests|AppleContractTests|HostContractTests'`
to check the Swift route table, declared permissions, package validation and
pre-0.8.1 compatibility. These tests never request macOS access.

| Local fixture | Source in Aides-Project/components |
| --- | --- |
| apple-panel-labels.json | specifications/v1/apple-panel-labels.json |
| apple-routes.json | specifications/v1/apple-routes.json |
| apple.json | conformance/apple/vectors.json |
| apple-weather-pages.json | conformance/apple/weather-pages.json |

The earlier mixed Agent/View/Widget forecast descriptor remains a rejection
case. Apple forecasts require a dedicated native data source. The separate
Open-Meteo operation uses its own connector and caller rules.
