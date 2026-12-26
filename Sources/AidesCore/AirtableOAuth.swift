/// Airtable compares the complete redirect URI, including its loopback port.
/// A busy listener must fail the attempt instead of picking another port.
package enum AirtableOAuth {
    package static let callbackPort = 43827
}
