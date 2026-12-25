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
    /// records already on this device. A large library takes a while to read,
    /// so all of it happens away from the main thread.
    func indexAll(existingEventIDs: Set<String> = []) async -> PhotoImportResult {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else { return PhotoImportResult(entries: []) }
        isIndexing = true
        defer { isIndexing = false }
        let deletions = Self.deletionGeneration
        let scan = await Self.scan(
            index: index,
            fullAccess: authorization == .authorized,
            cutoff: Self.photoCutoff(),
            existingEventIDs: existingEventIDs,
            deferredStale: Self.deferredStale,
        )
        // Everything can be deleted while the scan runs: nothing it found is kept.
        guard let scan, deletions == Self.deletionGeneration else { return PhotoImportResult(entries: []) }
        await Self.save(scan, in: index)
        guard deletions == Self.deletionGeneration else {
            index.clear()
            return PhotoImportResult(entries: [])
        }
        Self.deferredStale = scan.deferredStale
        if scan.assignmentsChanged { Self.generation += 1 }
        Self.assignments = scan.assigned
        return scan.result
    }

    /// What a scan found, before any of it is stored.
    private struct Scan {
        let result: PhotoImportResult
        let assigned: [String: String]
        let assignmentsChanged: Bool
        /// The photos `assigned` covers.
        let photos: [GroupablePhoto]
        let shrunkRecords: Set<String>
        let archive: PhotoArchiveUpdate
        let deferredStale: Set<String>
    }

    private nonisolated static func scan(index: PhotoIndexDatabase, fullAccess: Bool, cutoff: Date?, existingEventIDs: Set<String>, deferredStale: Set<String>) async -> Scan? {
        let assets = PhotoLibraryStore.fetchAssets()
        let previous = index.assignedPhotos()
        let previousAssignments = previous.mapValues { $0.eventID }
        let sessionGrouping = index.sessionGrouping
        let libraryIDs = Set(assets.map(\.localIdentifier))
        // Only a full, non-empty library view shows every photo.
        let complete = fullAccess && !assets.isEmpty

        // A photo deleted from the library keeps its record (and cloud
        // preview) when its preview was already uploaded. This is decided
        // before grouping so the record is not stale in this same scan.
        let archive = updateArchivedPhotos(
            previous: previous,
            libraryIDs: libraryIDs,
            archived: index.archivedPhotos(),
            trustDeletions: complete && sessionGrouping,
        )

        var photos: [GroupablePhoto] = []
        photos.reserveCapacity(assets.count + archive.archived.count)
        for asset in assets {
            if Task.isCancelled { return nil }
            let id = asset.localIdentifier
            // An asset restored from Recently Deleted keeps the record it had
            // while it was archived.
            let photo = groupable(asset, previousEventID: previous[id]?.eventID ?? archive.restored[id], previousTakenAt: previous[id]?.takenAt)
            if isImportablePhoto(takenAt: photo.takenAt, cutoff: cutoff) { photos.append(photo) }
        }
        photos += unseenPhotos(previous: previous, libraryIDs: libraryIDs, archived: archive.archived, fullAccess: fullAccess)
        // Archived photos group exactly like library photos, so their record
        // keeps the same id, start time, location and count.
        let archived = archive.archived.values.map { photo in
            GroupablePhoto(id: photo.id, takenAt: photo.takenAt, mediaType: photo.mediaType, coordinate: photo.coordinate, previousEventID: photo.eventID)
        }

        let groups = groupLibraryPhotos(photos + archived, existingEventIDs: existingEventIDs, legacyEventID: sessionGrouping ? nil : { photo in
            legacyPhotoEventID(takenAt: photo.takenAt, coordinate: photo.coordinate, mediaType: photo.mediaType)
        })
        var assigned: [String: String] = [:]
        for group in groups { for id in group.photoIDs where archive.archived[id] == nil { assigned[id] = group.eventID } }
        let now = Date()
        let entries = groups.map { group in
            LogEntry(id: group.eventID, startedAt: group.startedAt, latitude: group.latitude, longitude: group.longitude, originalLatitude: group.latitude, originalLongitude: group.longitude, locationSource: hasUsableCoordinates(group.latitude, group.longitude) ? .exif : nil, mediaType: group.mediaType, photoCount: group.count, source: .photo, updatedAt: now)
        }.sorted { $0.startedAt > $1.startedAt }

        // Records this device created for photos that are no longer in any
        // group (deleted photos, regrouped sessions, migrated day records).
        let current = Set(groups.map(\.eventID))
        let legacy = sessionGrouping ? Set<String>() : Set((photos + archived).map { legacyPhotoEventID(takenAt: $0.takenAt, coordinate: $0.coordinate, mediaType: $0.mediaType) })
        let stale = complete ? Set(previousAssignments.values).union(legacy).subtracting(current) : []
        let deletion = stalePhotoDeletions(
            candidates: stale,
            current: current,
            previousRecords: Set(previousAssignments.values).count,
            deferred: deferredStale,
        )
        var inherited: [String: String] = [:]
        for group in groups { if let origin = group.inheritsFrom { inherited[group.eventID] = origin } }
        return Scan(
            result: PhotoImportResult(entries: entries, staleEventIDs: deletion.delete, inheritedCorrections: inherited),
            assigned: assigned,
            assignmentsChanged: assigned != previousAssignments || !sessionGrouping || !index.hasAssetMetadata,
            photos: photos,
            // Records that lost a photo since the last scan.
            shrunkRecords: complete ? Set(previousAssignments.filter { assigned[$0.key] != $0.value }.values) : [],
            archive: archive,
            deferredStale: deletion.deferred,
        )
    }

    private nonisolated static func save(_ scan: Scan, in index: PhotoIndexDatabase) async {
        index.removeArchived(assetIDs: Array(scan.archive.restored.keys))
        index.archive(scan.archive.added)
        if scan.assignmentsChanged {
            index.replaceAssignments(scan.assigned, photos: scan.photos, changedEvents: scan.shrunkRecords)
        }
    }

    private nonisolated static func groupable(_ asset: PHAsset, previousEventID: String?, previousTakenAt: Date?) -> GroupablePhoto {
        let date = takenAt(creationDate: asset.creationDate, modificationDate: asset.modificationDate, firstSeen: previousTakenAt)
        let coordinate = asset.location.map { ($0.coordinate.latitude, $0.coordinate.longitude) }.flatMap { hasUsableCoordinates($0.0, $0.1) ? $0 : nil }
        return GroupablePhoto(id: asset.localIdentifier, takenAt: date, mediaType: asset.mediaType == .video ? .video : .photo, coordinate: coordinate, previousEventID: previousEventID)
    }

    /// The time a photo is recorded at. An asset without a date keeps the one
    /// the index stored when it was first seen: a fresh scan time every time
    /// would rewrite the record and upload it again on every scan.
    nonisolated static func takenAt(creationDate: Date?, modificationDate: Date?, firstSeen: Date?, now: Date = Date()) -> Date {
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
