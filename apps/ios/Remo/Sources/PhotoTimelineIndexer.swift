import Foundation
import Photos

struct PhotoImportResult {
    let entries: [LogEntry]
    /// Photo records this device created that no longer match any photo; removed by the caller.
    var staleEventIDs: Set<String> = []
    /// New record id to the record whose location correction it takes over.
    var inheritedCorrections: [String: String] = [:]
}

/// What one scan decided about records whose photos are gone.
struct StalePhotoDeletion: Equatable {
    /// Records to remove now.
    let delete: Set<String>
    /// Missing records held back until the next completed scan confirms them.
    let deferred: Set<String>
}

/// A single scan can see a partial library: iCloud photos still downloading,
/// Photos rebuilding after an update, or a limited-access fetch. Deleting a
/// record then tombstones it and removes its cloud preview for good, so a
/// large disappearance waits for the next completed scan. A record confirmed
/// missing twice in a row is deleted however many there are.
func stalePhotoDeletions(candidates: Set<String>, current: Set<String>, previousRecords: Int, deferred: Set<String>) -> StalePhotoDeletion {
    let confirmed = deferred.subtracting(current)
    let fresh = candidates.subtracting(deferred)
    // More than max(20, 10%) of the records the last scan knew about is not
    // something a few deleted photos can explain.
    let limit = max(20, Int(Double(previousRecords) * 0.1))
    if fresh.count > limit {
        return StalePhotoDeletion(delete: confirmed, deferred: deferred.subtracting(confirmed).union(fresh))
    }
    return StalePhotoDeletion(delete: candidates.union(confirmed), deferred: [])
}

/// "Delete everything" excludes the photos already taken by then: they are
/// still in the library, and importing them again would undo the deletion.
func isImportablePhoto(takenAt: Date, cutoff: Date?) -> Bool {
    cutoff.map { takenAt > $0 } ?? true
}

@MainActor
final class PhotoTimelineIndexer: ObservableObject {
    @Published private(set) var isIndexing = false
    @Published private(set) var progress = 0
    @Published private(set) var total = 0
    @Published private(set) var status = "写真の読み込みはまだ実行されていません"

    private let index: PhotoIndexDatabase
    /// PHAsset local identifier to its timeline record, from the last scan.
    private static var assignments: [String: String]?
    /// Records a scan wanted to delete but held back because too many
    /// disappeared at once; the next scan confirms them before deleting.
    private static var deferredStale: Set<String> = []
    /// Changes whenever a scan found the library different from the stored index.
    private(set) static var generation = 0
    /// The last scan held deletions back until another scan confirms them.
    static var hasDeferredDeletions: Bool { !deferredStale.isEmpty }

    /// Changes whenever the assignments are thrown away; a scan that started before must not write.
    private(set) static var deletionGeneration = 0
    private static let cutoffKey = "remo.photos.cutoff"

    /// Kept outside the photo index, which "delete everything" empties. Only a
    /// later "delete everything" moves it.
    static func photoCutoff(defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: cutoffKey) as? Date
    }

    static func excludePhotos(takenUpTo date: Date, defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: cutoffKey)
    }

    init(index: PhotoIndexDatabase = .shared) {
        self.index = index
    }

    /// Scans the library into photo records. `existingEventIDs` are the photo
    /// records already on this device.
    func indexAll(existingEventIDs: Set<String> = []) async -> PhotoImportResult {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else { return PhotoImportResult(entries: []) }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let assets = [PHAssetMediaType.image, .video].flatMap { mediaType in
            let fetched = PHAsset.fetchAssets(with: mediaType, options: options)
            return (0..<fetched.count).map { fetched.object(at: $0) }
        }
        isIndexing = true; progress = 0; total = assets.count
        status = assets.isEmpty ? "写真・動画がありません" : "写真・動画をタイムラインに追加中…"
        defer { isIndexing = false }

        let previous = index.assignedPhotos()
        let previousAssignments = previous.mapValues { $0.eventID }
        let sessionGrouping = index.sessionGrouping
        let libraryIDs = Set(assets.map(\.localIdentifier))

        // A photo deleted from the library keeps its record (and cloud
        // preview) when its preview was already uploaded. This is decided
        // before grouping so the record is not stale in this same scan. Only a
        // full, non-empty library view is trusted to show real deletions.
        let archive = updateArchivedPhotos(
            previous: previous,
            libraryIDs: libraryIDs,
            archived: index.archivedPhotos(),
            trustDeletions: authorization == .authorized && !assets.isEmpty && sessionGrouping,
        )
        if !archive.restored.isEmpty { index.removeArchived(assetIDs: Array(archive.restored.keys)) }
        index.archive(archive.added)

        let cutoff = Self.photoCutoff()
        let generation = Self.deletionGeneration
        var photos: [GroupablePhoto] = []
        photos.reserveCapacity(assets.count + archive.archived.count)
        for asset in assets {
            if Task.isCancelled || generation != Self.deletionGeneration { return PhotoImportResult(entries: []) }
            let id = asset.localIdentifier
            // An asset restored from Recently Deleted keeps the record it had
            // while it was archived.
            let photo = Self.groupable(asset, previousEventID: previous[id]?.eventID ?? archive.restored[id], previousTakenAt: previous[id]?.takenAt)
            if isImportablePhoto(takenAt: photo.takenAt, cutoff: cutoff) { photos.append(photo) }
            progress += 1
            if progress.isMultiple(of: 500) {
                status = "写真をタイムラインに追加中… (\(progress))/\(total)"
                await Task.yield()
            }
        }
        // The scan yields while it reads the library; a deletion can run then.
        guard generation == Self.deletionGeneration else { return PhotoImportResult(entries: []) }
        let importedCount = photos.count
        // Archived photos group exactly like library photos, so their record
        // keeps the same id, start time, location and count.
        for photo in archive.archived.values {
            photos.append(GroupablePhoto(id: photo.id, takenAt: photo.takenAt, mediaType: photo.mediaType, coordinate: photo.coordinate, previousEventID: photo.eventID))
        }

        let groups = groupLibraryPhotos(photos, existingEventIDs: existingEventIDs, legacyEventID: sessionGrouping ? nil : { photo in
            legacyPhotoEventID(takenAt: photo.takenAt, coordinate: photo.coordinate, mediaType: photo.mediaType)
        })
        var assigned: [String: String] = [:]
        for group in groups { for id in group.photoIDs where libraryIDs.contains(id) { assigned[id] = group.eventID } }
        let now = Date()
        let entries = groups.map { group in
            LogEntry(id: group.eventID, startedAt: group.startedAt, latitude: group.latitude, longitude: group.longitude, originalLatitude: group.latitude, originalLongitude: group.longitude, locationSource: hasUsableCoordinates(group.latitude, group.longitude) ? .exif : nil, mediaType: group.mediaType, photoCount: group.count, source: .photo, updatedAt: now)
        }.sorted { $0.startedAt > $1.startedAt }

        // Records this device created for photos that are no longer in any
        // group (deleted photos, regrouped sessions, migrated day records).
        // Only full library access shows every photo.
        let current = Set(groups.map(\.eventID))
        let legacy = sessionGrouping ? Set<String>() : Set(photos.map { legacyPhotoEventID(takenAt: $0.takenAt, coordinate: $0.coordinate, mediaType: $0.mediaType) })
        let stale = authorization == .authorized && !assets.isEmpty ? Set(previousAssignments.values).union(legacy).subtracting(current) : []
        let deletion = stalePhotoDeletions(
            candidates: stale,
            current: current,
            previousRecords: Set(previousAssignments.values).count,
            deferred: Self.deferredStale,
        )
        Self.deferredStale = deletion.deferred

        // Records that lost a photo since the last scan. As with stale records,
        // only full library access shows every photo.
        let shrunk = authorization == .authorized && !assets.isEmpty
            ? Set(previousAssignments.filter { assigned[$0.key] != $0.value }.values)
            : []
        if assigned != previousAssignments || !sessionGrouping || !index.hasAssetMetadata {
            index.replaceAssignments(assigned, photos: photos.filter { libraryIDs.contains($0.id) }, changedEvents: shrunk)
            Self.generation += 1
        }
        Self.assignments = assigned
        status = "\(importedCount)件（写真と動画）をタイムラインに追加しました"
        var inherited: [String: String] = [:]
        for group in groups { if let origin = group.inheritsFrom { inherited[group.eventID] = origin } }
        return PhotoImportResult(entries: entries, staleEventIDs: deletion.delete, inheritedCorrections: inherited)
    }

    private static func groupable(_ asset: PHAsset, previousEventID: String?, previousTakenAt: Date?) -> GroupablePhoto {
        let date = takenAt(creationDate: asset.creationDate, modificationDate: asset.modificationDate, firstSeen: previousTakenAt)
        let coordinate = asset.location.map { ($0.coordinate.latitude, $0.coordinate.longitude) }.flatMap { hasUsableCoordinates($0.0, $0.1) ? $0 : nil }
        return GroupablePhoto(id: asset.localIdentifier, takenAt: date, mediaType: asset.mediaType == .video ? .video : .photo, coordinate: coordinate, previousEventID: previousEventID)
    }

    /// The time a photo is recorded at. An asset without a date keeps the one
    /// the index stored when it was first seen: a fresh scan time every time
    /// would rewrite the record and upload it again on every scan.
    static func takenAt(creationDate: Date?, modificationDate: Date?, firstSeen: Date?, now: Date = Date()) -> Date {
        creationDate ?? modificationDate ?? firstSeen ?? now
    }

    /// The timeline record the last scan assigned `asset` to.
    static func eventID(for asset: PHAsset) -> String? {
        if assignments == nil { assignments = PhotoIndexDatabase.shared.assignments() }
        return assignments?[asset.localIdentifier]
    }

    static func forgetAssignments() {
        assignments = [:]
        deferredStale = []
        generation += 1
        deletionGeneration += 1
        PhotoIndexDatabase.shared.clear()
    }
}
