import CryptoKit
import Foundation
import Photos
import UIKit

private let remotePhotoCache = NSCache<NSString, UIImage>()

/// The cache is scoped by account so one account's photos are never served to another.
func remotePhotoCacheKey(accountID: String, eventID: String, digest: String) -> NSString {
    "\(accountID):\(eventID):\(digest)" as NSString
}

/// A small least-recently-used cache of preview digests by record.
struct RemoteDigestCache {
    let limit: Int
    private var values: [String: [String]] = [:]
    /// Least recently used first.
    private var order: [String] = []

    init(limit: Int) { self.limit = limit }

    mutating func value(for key: String) -> [String]? {
        guard let value = values[key] else { return nil }
        touch(key)
        return value
    }

    /// An empty answer can mean the preview is not uploaded yet, so it is
    /// asked for again next time instead of remembered.
    mutating func insert(_ digests: [String], for key: String) {
        guard !digests.isEmpty else { return }
        values[key] = digests
        touch(key)
        while order.count > limit { values[order.removeFirst()] = nil }
    }

    mutating func removeAll() {
        values = [:]
        order = []
    }

    private mutating func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}

@MainActor
enum PhotoBackup {
    static func clearRemoteCache() {
        remotePhotoCache.removeAllObjects()
        remoteDigestLists.removeAll()
        VideoClipCache.shared.removeAll()
    }

    /// The previews the backup holds for a record, so a row that appears again
    /// does not ask again. Bounded, and dropped with the cached images.
    private static var remoteDigestLists = RemoteDigestCache(limit: 200)
    /// The foreground sync and the background task share the upload; only one pass runs at a time.
    private static var uploading = false

    /// What a preview upload means for the rest of the pass.
    enum Disposition: Equatable {
        case uploaded
        case unauthorized
        /// Rate limited or the server is unavailable: stop and retry later.
        case stopPass
        /// This record alone cannot be uploaded now: skip it and continue.
        case skip
    }

    /// Classifies an upload result. 507 is checked before the 5xx range: it
    /// means this record is too large for the backup, not that the API is down.
    static func disposition(for status: Int?) -> Disposition {
        guard let status else { return .stopPass }
        if status == 401 { return .unauthorized }
        if (200..<300).contains(status) { return .uploaded }
        if status == 507 { return .skip }
        if status == 429 || (500..<600).contains(status) { return .stopPass }
        if (400..<500).contains(status) { return .skip }
        return .stopPass
    }

    /// Identifies one uploaded preview: account, asset, its modification and record.
    static func uploadMarker(account: String, asset: PHAsset, eventID: String) -> String {
        "remo.photo-uploaded.\(account).\(asset.localIdentifier).\(asset.modificationDate?.timeIntervalSince1970 ?? 0).\(eventID)"
    }

    private static func url(_ eventID: String, digest: String? = nil) -> URL {
        var result = AppConfig.apiBaseURL.appendingPathComponent("api/v1/photos").appendingPathComponent(eventID)
        if let digest { result.appendPathComponent(digest) }
        return result
    }

    private static func request(_ url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func jpeg(_ image: UIImage) -> Data? {
        for size in [640.0, 512.0, 384.0] {
            let scale = min(1, size / max(image.size.width, image.size.height))
            let target = CGSize(width: max(1, (image.size.width * scale).rounded()), height: max(1, (image.size.height * scale).rounded()))
            // One point is one pixel. At the screen's scale the image is three
            // times as large, and a detailed photo never fits the size limit.
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: target, format: format)
            let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
            for quality in [0.76, 0.62, 0.48] {
                if let data = resized.jpegData(compressionQuality: quality), data.count <= 160_000 { return data }
            }
        }
        return nil
    }

    /// What the last complete pass covered; nothing is scanned again until one of these changes.
    private struct CompletedPass: Equatable {
        let account: String
        let indexGeneration: Int
        let photoRecords: Set<String>
        /// An edit that clears a rejection makes its previews worth trying again.
        let rejectedRecords: Set<String>
        let assetCount: Int
    }
    private static var completedPass: CompletedPass?

    /// Uploads previews of photos that are not backed up yet and tells the
    /// server which previews each changed record still has. `pending` is true
    /// while work remains; `more` asks for another pass soon; `storageFull`
    /// means a preview was refused because the backup reached its limit.
    static func uploadPending(assets: [PHAsset], database: LogDatabase) async throws -> (pending: Bool, more: Bool, storageFull: Bool) {
        // The running pass covers the same records.
        guard !uploading else { return (true, false, false) }
        uploading = true
        defer { uploading = false }
        guard let token = KeychainToken.load(), let account = AuthStore.storedUserID() else { return (false, false, false) }
        let active = Set(database.photoEntries().map(\.id))
        // A record the server refused cannot hold a preview; uploading one
        // would only be refused too.
        let rejected = database.rejectedEntryIDs()
        let pass = CompletedPass(account: account, indexGeneration: PhotoTimelineIndexer.generation, photoRecords: active, rejectedRecords: rejected, assetCount: assets.count)
        // Walking the whole library on every backup is wasted work when neither
        // the library nor the records changed since everything was uploaded.
        // Video frames keep their own markers and may still be unfinished.
        if completedPass == pass {
            let frames = try await VideoFrameBackup.uploadPending(assets: assets, records: active.subtracting(rejected), account: account, token: token)
            return (false, frames.more, frames.storageFull)
        }
        let index = PhotoIndexDatabase.shared
        var markers = index.uploadedMarkers()
        /// Digests already stored with the assignments, so learning one does
        /// not write the index on every pass.
        var assetDigests = index.assetDigests()
        let manifests = index.pendingManifests()
        /// Digests of archived photos by record: they are never uploaded again
        /// but must stay in the manifest so the backup does not prune them.
        let archivedDigests = index.archivedDigests()
        /// Digests of the previews each record waiting for a manifest still has.
        var digests: [String: [String]] = [:]
        /// Records with a photo whose preview could not be produced: their manifest waits.
        /// So does a record with an assigned photo that is not among `assets`: it
        /// was deleted or hidden after the last scan (a background pass does not
        /// scan), and a manifest without it would remove its preview before the
        /// next scan can archive it.
        let present = Set(assets.map(\.localIdentifier))
        var incomplete = Set(index.assignments().filter { !present.contains($0.key) }.values)
        var uploaded = 0
        var unavailable = false
        /// A preview this record cannot upload now; the pass still tries it again later.
        var skipped = false
        var storageFull = false
        // Videos upload their poster frame the same way: PHImageManager
        // returns a thumbnail for a video asset, so only the image filter is
        // gone here.
        for asset in assets {
            if uploaded >= 200 || Task.isCancelled { return (true, true, storageFull) }
            guard let eventID = PhotoTimelineIndexer.eventID(for: asset), active.contains(eventID), !rejected.contains(eventID) else { continue }
            let marker = uploadMarker(account: account, asset: asset, eventID: eventID)
            // Markers were one UserDefaults key per photo before the photo index kept them.
            if markers[marker] == nil, UserDefaults.standard.bool(forKey: marker) {
                markers[marker] = ""
                index.markUploaded(marker, digest: "")
                UserDefaults.standard.removeObject(forKey: marker)
            }
            // A preview uploaded before digests were kept is uploaded once more
            // when its record needs a manifest, to learn its digest.
            if let known = markers[marker], !known.isEmpty || !manifests.contains(eventID) {
                if !known.isEmpty {
                    // The digest is also kept with the assignment: if the photo
                    // is later deleted from the library, the record can keep
                    // this preview instead of shrinking.
                    if assetDigests[asset.localIdentifier] != known {
                        index.setAssetDigest(asset.localIdentifier, eventID: eventID, digest: known)
                        assetDigests[asset.localIdentifier] = known
                    }
                    if manifests.contains(eventID) { digests[eventID, default: []].append(known) }
                }
                continue
            }
            guard let image = await PhotoLibraryStore.thumbnail(for: asset, size: CGSize(width: 640, height: 640), allowNetwork: true, contentMode: .aspectFit),
                  let data = jpeg(image) else {
                unavailable = true
                incomplete.insert(eventID)
                continue
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            var upload = request(url(eventID, digest: digest), token: token)
            upload.httpMethod = "PUT"
            upload.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            upload.httpBody = data
            guard let (body, response) = try? await AppConfig.data(for: upload), let http = response as? HTTPURLResponse else {
                // A network failure stops this pass; the next one retries.
                return (true, false, storageFull)
            }
            switch disposition(for: http.statusCode) {
            case .uploaded:
                break
            case .unauthorized:
                throw SyncError.unauthorized
            case .stopPass:
                // Rate limited or the server is unavailable: stop and retry later.
                return (true, false, storageFull)
            case .skip:
                // This one record cannot be uploaded now (too large, unknown,
                // out of quota); the rest of the pass, and the manifests, go on.
                skipped = true
                if LifeEventSync.isStorageLimit(status: http.statusCode, data: body) { storageFull = true }
                continue
            }
            index.markUploaded(marker, digest: digest)
            index.setAssetDigest(asset.localIdentifier, eventID: eventID, digest: digest)
            markers[marker] = digest
            assetDigests[asset.localIdentifier] = digest
            if manifests.contains(eventID) { digests[eventID, default: []].append(digest) }
            uploaded += 1
            await Task.yield()
        }
        var manifestsPending = false
        for eventID in manifests {
            guard active.contains(eventID) else {
                // The record is gone; deleting it removed its previews.
                index.clearPendingManifest(eventID)
                continue
            }
            // Archived photos are already in the backup: their digests keep
            // the manifest from removing them, and they never make a record
            // wait for an upload.
            let current = Array(Set(digests[eventID] ?? []).union(archivedDigests[eventID] ?? []))
            // A record always keeps at least one photo. An empty list means its
            // photos were not seen in this pass (library access changed), and
            // sending it would remove every preview.
            guard !incomplete.contains(eventID), !current.isEmpty else { manifestsPending = true; continue }
            if try await sendManifest(eventID: eventID, digests: current, token: token) { index.clearPendingManifest(eventID) }
            else { manifestsPending = true }
        }
        if !unavailable && !skipped && !manifestsPending { completedPass = pass }
        // After the previews. Unfinished frames are retried, but the photos
        // themselves are backed up, so `pending` does not include them.
        let frames = try await VideoFrameBackup.uploadPending(assets: assets, records: active.subtracting(rejected), account: account, token: token)
        return (unavailable || skipped || manifestsPending, frames.more, storageFull || frames.storageFull)
    }

    /// Tells the server which previews a record still has; it removes the others.
    private static func sendManifest(eventID: String, digests: [String], token: String) async throws -> Bool {
        var manifest = request(url(eventID), token: token)
        manifest.httpMethod = "PUT"
        manifest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        manifest.httpBody = try JSONSerialization.data(withJSONObject: ["digests": digests])
        guard let (_, response) = try? await AppConfig.data(for: manifest), let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 401 { throw SyncError.unauthorized }
        // 404: the record is not in the backup (yet); there is nothing to remove.
        return (200..<300).contains(http.statusCode) || http.statusCode == 404
    }

    static func remoteThumbnail(eventID: String) async -> UIImage? {
        guard let digest = await remoteIDs(eventID: eventID).first else { return nil }
        return await remoteImage(eventID: eventID, digest: digest)
    }

    static func remoteIDs(eventID: String) async -> [String] {
        guard let accountID = AuthStore.storedUserID() else { return [] }
        let key = "\(accountID):\(eventID)"
        if let cached = remoteDigestLists.value(for: key) { return cached }
        guard let token = KeychainToken.load() else { return [] }
        do {
            let (data, response) = try await AppConfig.data(for: request(url(eventID), token: token))
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
            let ids = object["data"] as? [String] ?? []
            remoteDigestLists.insert(ids, for: key)
            return ids
        } catch { return [] }
    }

    static func remoteImage(eventID: String, digest: String) async -> UIImage? {
        guard let accountID = AuthStore.storedUserID() else { return nil }
        let cacheKey = remotePhotoCacheKey(accountID: accountID, eventID: eventID, digest: digest)
        if let cached = remotePhotoCache.object(forKey: cacheKey) { return cached }
        guard let token = KeychainToken.load() else { return nil }
        do {
            let (data, response) = try await AppConfig.data(for: request(url(eventID, digest: digest), token: token))
            guard (response as? HTTPURLResponse)?.statusCode == 200, let image = UIImage(data: data) else { return nil }
            remotePhotoCache.setObject(image, forKey: cacheKey)
            return image
        } catch { return nil }
    }
}
