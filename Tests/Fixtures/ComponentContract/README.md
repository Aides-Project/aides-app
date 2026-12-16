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
