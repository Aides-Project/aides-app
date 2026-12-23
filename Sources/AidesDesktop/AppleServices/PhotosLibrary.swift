import AidesCore
import Foundation
@preconcurrency import Photos
import Synchronization

struct PhotosAccess: Sendable {
    let albums: AppleAccess
    let adding: AppleAccess

    var operations: [String] {
        PhotosGrant.operations.filter {
            if PhotosGrant.albumActions.contains($0) { return [.authorized, .notDetermined].contains(albums) }
            if $0 == "import" { return [.authorized, .notDetermined].contains(adding) }
            return true
        }
    }
}

enum PhotosChange: Sendable {
    case createAlbum(String)
    case save(PhotosImage)
    case membership(PhotosAlbum, PhotosAsset, destination: PhotosAlbum?)
}

protocol PhotosLibrary: Sendable {
    var access: PhotosAccess { get }
    func authorize(albums: Bool) async
    func albums() async throws -> [PhotosAlbum]
    func check(_ album: PhotosAlbum, asset: PhotosAsset?) async throws
    func page(_ page: PhotosPage, in album: PhotosAlbum) async throws -> (items: [PhotosAsset], more: Bool)
    func image(_ asset: PhotosAsset, in album: PhotosAlbum) async throws -> PhotosImage?
    func commit(_ change: PhotosChange, request: AppleServiceRequest) async throws -> String
}

/// PhotoKit identifiers remain on the executing Mac. No unscoped asset
/// fetches, smart/shared collections, hidden assets or background downloads.
actor SystemPhotosLibrary: PhotosLibrary {
    nonisolated var access: PhotosAccess {
        guard ApplePrivacy.permits(profile: "apple.photos", operation: "list") else {
            return .init(albums: .unavailable, adding: .unavailable)
        }
        func current(_ level: PHAccessLevel) -> AppleAccess {
            switch PHPhotoLibrary.authorizationStatus(for: level) {
            case .notDetermined: .notDetermined
            case .authorized: .authorized
            case .limited: .limited
            case .denied: .denied
            case .restricted: .restricted
            @unknown default: .unavailable
            }
        }
        return .init(albums: current(.readWrite), adding: current(.addOnly))
    }

    func authorize(albums: Bool) async {
        guard !Task.isCancelled, (albums ? access.albums : access.adding) == .notDetermined else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: albums ? .readWrite : .addOnly)
    }

    private func requireAlbums() throws {
        try Task.checkCancellation()
        guard access.albums == .authorized else { throw AppleFailure.revoked }
    }

    private func descriptor(_ collection: PHAssetCollection) -> PhotosAlbum? {
        guard collection.assetCollectionType == .album, collection.assetCollectionSubtype == .albumRegular,
              let name = collection.localizedTitle, !name.isEmpty, name.utf8.count <= 96,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.unicodeScalars.contains(where: { $0.properties.isBidiControl }) else { return nil }
        return .init(identifier: collection.localIdentifier, title: name,
                     canAdd: collection.canPerform(.addContent), canRemove: collection.canPerform(.removeContent))
    }

    func albums() throws -> [PhotosAlbum] {
        try requireAlbums()
        let options = PHFetchOptions()
        options.fetchLimit = 1025
        let items = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
        guard items.count <= 1024 else { throw AppleFailure.tooLarge }
        let albums = try (0..<items.count).compactMap { index in
            try Task.checkCancellation()
            return descriptor(items.object(at: index))
        }
        try requireAlbums()
        return albums.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func collection(_ album: PhotosAlbum) throws -> PHAssetCollection {
        try requireAlbums()
        let items = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album.identifier], options: nil)
        guard let value = items.firstObject, items.count == 1, descriptor(value) == album
        else { throw AppleFailure.revoked }
        return value
    }

    private func describe(_ item: PHAsset) throws -> PhotosAsset {
        guard item.mediaType == .image, !item.isHidden, item.sourceType == .typeUserLibrary,
              let date = item.creationDate, let modified = item.modificationDate,
              item.pixelWidth > 0, item.pixelHeight > 0 else { throw AppleFailure.unsupported }
        return .init(identifier: item.localIdentifier, modified: modified, date: date,
                     width: item.pixelWidth, height: item.pixelHeight)
    }

    private func member(_ asset: PhotosAsset, of album: PhotosAlbum) throws -> PHAsset? {
        let options = PHFetchOptions()
        options.fetchLimit = 1
        options.predicate = NSPredicate(format: "localIdentifier == %@", asset.identifier)
        let match = PHAsset.fetchAssets(in: try collection(album), options: options)
        guard let item = match.firstObject else { return nil }
        guard try describe(item) == asset else { throw AppleFailure.conflict }
        return item
    }

    func check(_ album: PhotosAlbum, asset: PhotosAsset?) throws {
        if let asset {
            guard try member(asset, of: album) != nil else { throw AppleFailure.conflict }
        } else { _ = try collection(album) }
    }

    func page(_ page: PhotosPage, in album: PhotosAlbum) throws -> (items: [PhotosAsset], more: Bool) {
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = .typeUserLibrary
        options.includeHiddenAssets = false
        options.fetchLimit = page.offset + PhotosPage.size + 1
        options.predicate = NSPredicate(format: "mediaType == %d AND creationDate >= %@ AND creationDate < %@",
                                        PHAssetMediaType.image.rawValue, page.start as NSDate, page.end as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false),
                                   NSSortDescriptor(key: "localIdentifier", ascending: true)]
        let result = PHAsset.fetchAssets(in: try collection(album), options: options)
        guard page.offset <= result.count else { throw AppleFailure.conflict }
        let end = min(result.count, page.offset + PhotosPage.size)
        let pageItems = try (page.offset..<end).map { index in
            try Task.checkCancellation()
            return try describe(result.object(at: index))
        }
        try check(album, asset: nil)
        return (pageItems, end < result.count)
    }

    func image(_ asset: PhotosAsset, in album: PhotosAlbum) async throws -> PhotosImage? {
        try PhotosImage.checkSize(width: asset.width, height: asset.height)
        guard let item = try member(asset, of: album) else { throw AppleFailure.conflict }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.version = .current
        options.deliveryMode = .highQualityFormat
        let (stream, sink) = AsyncThrowingStream<Data, Error>.makeStream()
        let manager = PHImageManager.default()
        let id = manager.requestImageDataAndOrientation(for: item, options: options) { data, _, _, info in
            if info?[PHImageCancelledKey] as? Bool == true { sink.finish(throwing: AppleFailure.cancelled) }
            else if let data, info?[PHImageErrorKey] == nil {
                sink.yield(data)
                sink.finish()
            } else if info?[PHImageResultIsInCloudKey] as? Bool == true { sink.finish() }
            else { sink.finish(throwing: AppleFailure.unavailable) }
        }
        defer { manager.cancelImageRequest(id) }
        for try await data in stream {
            try check(album, asset: asset)
            let image = try PhotosImage(data)
            try check(album, asset: asset)
            return image
        }
        try check(album, asset: asset)
        return nil
    }

    func commit(_ change: PhotosChange, request: AppleServiceRequest) async throws -> String {
        let call = request.invocation
        guard call.approver != nil, call.mutation, call.profile == "apple.photos" else { throw AppleFailure.unauthorized }
        try await request.check()
        var edit: (PHAssetCollection, PHAsset, Bool)?
        switch change {
        case .save:
            guard call.operation == "import", access.adding == .authorized else { throw AppleFailure.revoked }
        case .createAlbum:
            guard call.operation == "createalbum" else { throw AppleFailure.unauthorized }
            try requireAlbums()
        case let .membership(album, asset, destination):
            guard let item = try member(asset, of: album) else { throw AppleFailure.conflict }
            if let destination {
                guard call.operation == "addtoalbum", destination.canAdd, destination.identifier != album.identifier,
                      try member(asset, of: destination) == nil else { throw AppleFailure.conflict }
                edit = (try collection(destination), item, true)
            } else {
                guard call.operation == "removefromalbum", album.canRemove else { throw AppleFailure.unauthorized }
                edit = (try collection(album), item, false)
            }
        }
        let membership = edit
        let receipt = Mutex<String?>(nil)
        try Task.checkCancellation()
        guard request.expires > Date() else { throw AppleFailure.timeout }
        do {
            try await PHPhotoLibrary.shared().performChanges { [self] in
                guard request.expires > Date(),
                      (call.operation == "import" ? access.adding : access.albums) == .authorized else { return }
                if let (collection, item, adding) = membership {
                    guard let update = PHAssetCollectionChangeRequest(for: collection) else { return }
                    if adding { update.addAssets([item] as NSArray) }
                    else { update.removeAssets([item] as NSArray) }
                    receipt.withLock { $0 = collection.localIdentifier }
                } else if case .createAlbum(let title) = change {
                    let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    receipt.withLock { $0 = request.placeholderForCreatedAssetCollection.localIdentifier }
                } else if case .save(let image) = change {
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, data: image.jpeg, options: nil)
                    // Add-only access does not entitle us to an identifier.
                    receipt.withLock { $0 = "submitted" }
                }
            }
            try await request.check()
            guard let id = receipt.withLock({ $0 }) else { throw AppleFailure.unknown }
            switch change {
            case .save:
                guard access.adding == .authorized else { throw AppleFailure.unknown }
                // Even if some other binding has read access, import is
                // add-only. Do not inspect the new library item.
                return "submitted"
            case .createAlbum(let name):
                try requireAlbums()
                let result = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil)
                guard let created = result.firstObject, descriptor(created)?.title == name else { throw AppleFailure.unknown }
            case let .membership(album, asset, destination):
                let selected = destination ?? album
                guard selected.identifier == id, (try member(asset, of: selected) != nil) == (destination != nil)
                else { throw AppleFailure.unknown }
                if destination != nil { try check(album, asset: asset) }
            }
            return "verified"
        } catch { throw AppleFailure.unknown }
    }
}
