import AidesCore
import Testing
@testable import AidesDesktop

struct ApplePhotosLibraryTests {
    @Test func selectionNeverNeedsLibraryAccess() {
        for permission in [AppleAccess.denied, .restricted, .limited, .unavailable] {
            let access = PhotosAccess(albums: permission, adding: .denied)
            #expect(access.operations == ["pick", "get", "export"])
        }
        let adding = PhotosAccess(albums: .denied, adding: .authorized)
        #expect(adding.operations == ["pick", "get", "export", "import"])
        let fresh = PhotosAccess(albums: .notDetermined, adding: .notDetermined)
        #expect(fresh.operations == PhotosGrant.operations)
    }

    @Test func unsignedProcessCannotQueryOrAuthorizePhotos() async throws {
        guard !ApplePrivacy.permits(profile: "apple.photos", operation: "list") else { return }
        let service = SystemPhotosLibrary()
        #expect(service.access.albums == .unavailable)
        #expect(service.access.adding == .unavailable)
        await #expect(throws: AppleFailure.revoked) { try await service.albums() }
    }
}
