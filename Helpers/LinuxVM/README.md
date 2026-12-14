# Optional isolated Linux verification

The standard desktop and server still target macOS 15. This independent
Swift package pins [Apple Containerization 0.60.0](https://github.com/apple/containerization/tree/0.60.0)
at `c00e784c9a1f7b60dd1338cfa0a59ec489d56982`. Its README specifies Apple
silicon, macOS 26 and Xcode 26. Use a Swift 6.2 or newer toolchain.
Only `Contents/Helpers/AidesLinuxVM` gets the
[virtualization entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.virtualization).
AidesServer and the desktop stay outside this package's dependency graph.
The VM identity check is shared by source symlink.

## Explicit preparation

Run from the repository root. The first command only shows size and purpose.
The download command is an explicit opt-in for an isolated build. The server
and packaging scripts never fetch guest images or install a system service.

```sh
python3 scripts/macos/prepare-linux-vm.py
work="$(mktemp -d)"
python3 scripts/macos/prepare-linux-vm.py --approve-download "$work/guest"
export AIDES_LINUX_VM_ASSETS="$work/guest"
export AIDES_LINUX_VM_SWIFTPM_DIR="$work/swift"
python3 scripts/macos/prepare-linux-vm.py --verify "$AIDES_LINUX_VM_ASSETS"
bash scripts/macos/test-linux-vm.sh
```

Reuse previously verified assets by pointing `AIDES_LINUX_VM_ASSETS` at their
directory. Only three files are copied into `Contents/Resources/LinuxVM`.
Each guest invocation also verifies the hashes. The script pins the hashes
and byte counts. The compressed downloads total 359,129,570 bytes, excluding
Swift package sources and transport overhead.

| Source | Download bytes | Installed asset |
| --- | ---: | --- |
| [Kata 3.17.0 arm64](https://github.com/kata-containers/kata-containers/releases/tag/3.17.0) | 290,581,648 | Linux 6.12.28-153, 14,750,208 bytes |
| Apple `ghcr.io/apple/containerization/vminit:0.60.0` | 64,409,853 | `init.tgz` |
| Docker `library/alpine:3.22.2` | 4,138,069 | `alpine.tgz` |

The [Apple kernel selection](https://github.com/apple/container/blob/3f2060e460d8848d242fbe437056845669c7d816/Sources/ContainerPersistence/DefaultsStore.swift)
specifies the archive and member. The SHA-256 values were measured from the
official HTTPS release and its extracted kernel. The GitHub release API did
not list a separate signed checksum. Both OCI layers use content digests
from their respective Linux arm64 manifests. Their manifest digests are
`7f175304426a38a00070b270470c2e19698be6bde21dc4cf101b7c2daa73a775` and
`24bb3511a0db7b5114a4aee033c65a8a4148f39b7b80a398e548546db967a36f`.

Set `AIDES_ENABLE_LINUX_VM=1` when preparing the isolated context Preview or
package to include Linux support. Leave it unset for ordinary builds. Without
approved assets the helper cannot launch a guest. Check redistribution terms
and applicable source and notice requirements before distributing an image.
The test builds use local ad hoc signatures. They verify bundle integrity,
nested identities and entitlements. Ad hoc signatures provide no publisher
identity. Protect the installation against replacement by other local users.

## Execution and checks

The server rechecks the permit and live authorization before dispatch,
during the run and after completion. Process launch has a clean environment,
an independent process group, closed unrelated descriptors and a watchdog.
The host passes at most 16 KiB of UTF-8 script data through descriptor 3.
The only output frame holds a version, an exit code and at most 16 KiB of
untrusted combined output. No guest files are imported. Report writing and
verification are separate, authorized project operations.

* The Seatbelt backend uses the deprecated system sandbox-exec utility,
  probes actual read, write, TCP and fork denials before user code, then
  runs only the system POSIX shell with built-ins. It admits no project
  mount and no writable host paths. It samples CPU and resident memory
  independently of shell resource limits. Sampling is not a hard allocation
  ceiling. Run `bash scripts/macos/test-sandbox.sh` to test the real profile.
* Linux execution requires an explicit Linux permit. The server checks a
  signed sibling in a sealed app and validates the live child before
  sending script bytes. A closed pipe cannot launch an empty job. The helper checks its calling server, parent liveness and
  platform. Direct execution, changed images, an absent helper or missing
  entitlements fail closed. No macOS retry occurs.
* Each call starts a fresh VM with one CPU and 512 MiB RAM. The guest process
  has a 256 MiB budget, UID 65534, no requested capabilities, no external
  network interfaces, no socket shares, and a 1 MiB tmpfs for the script.
  Its staged bytes are checked before execution. Both block images are
  per-call files. Their names are removed before starting the workload.
  The helper has a nine-second watchdog within the ten-second server bound.
* The standalone test signs a disposable bundle with a fixture caller and
  the actual release helper. It checks output, guest identity, routing,
  capability masks, fresh storage, cancellation, timeout, parent loss,
  missing assets and invalid signatures. The permit is a test double.
  The script does not test online model behavior or production approvals.
