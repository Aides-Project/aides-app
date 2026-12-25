/// Keep value interpolation, debug printing and recursive dumps from expanding
/// secrets. This intentionally leaves explicit vault serialization unchanged.
protocol RedactedCredential: CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {}

extension RedactedCredential {
    var description: String { "\(Self.self)(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

extension HostAccountSecret: RedactedCredential {}
extension OAuthProof: RedactedCredential {}
extension OAuthRegistration: RedactedCredential {}
extension OAuthProvider.Grant: RedactedCredential {}
extension OAuthCallback: RedactedCredential {}
extension OAuthCallback.Response: RedactedCredential {}
extension GoogleDrivePicker: RedactedCredential {}
extension GoogleDrivePicker.Response: RedactedCredential {}
// Service responses can contain bearer credentials, cookies and ticket URLs.
extension ServiceResponse: RedactedCredential {}
