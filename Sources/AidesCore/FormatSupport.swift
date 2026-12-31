// Canvas and standalone previews build the whole Core directory as a single module.
#if SWIFT_PACKAGE && canImport(AidesFormatSupport)
@_exported import AidesFormatSupport

// Keep Core's API while the isolated format helper links only the wire values
// and validators it shares with the host.
public typealias StorageError = AidesFormatSupport.StorageError
public typealias ComponentJSON = AidesFormatSupport.ComponentJSON
package typealias ComponentJSONDocument = AidesFormatSupport.ComponentJSONDocument
package typealias FormatFailure = AidesFormatSupport.FormatFailure
package typealias PDFFormatSafety = AidesFormatSupport.PDFFormatSafety
#endif
