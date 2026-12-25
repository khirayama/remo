import CryptoKit
import Foundation

/// Photos taken at the same place (coordinates rounded to ~11 m) become one
/// timeline record while each follows the previous one within this gap. The
/// previous grouping merged a whole local day, so a morning and an evening
/// photo at home shared one record shown at the evening time. Same rule as
/// apps/android PhotoGrouping.kt.
let photoSessionGap: TimeInterval = 30 * 60

/// A library photo as the grouping sees it. `previousEventID` is the record
/// it was assigned to by the last index run.
struct GroupablePhoto {
    let id: String
    let takenAt: Date
    let mediaType: MediaType
    let coordinate: (Double, Double)?
    let previousEventID: String?
}

/// What one scan changed in the archived photos: the rows to keep (photos
/// still missing from the library plus the ones that just left it), the
/// assets that came back, and the rows to insert.
struct PhotoArchiveUpdate {
    let archived: [String: ArchivedPhoto]
    /// Asset id to the record id it had while archived; a restored photo keeps it.
    let restored: [String: String]
    let added: [ArchivedPhoto]
}

/// Works out which photos left the library but can stay in their record.
/// Only a full library view is trusted to show deletions (`trustDeletions`),
/// and only a photo whose preview was already uploaded has a digest worth
/// keeping. An asset without one stays missing: its record shrinks or becomes
/// stale exactly as before. A photo found in the library again wins over its
/// archived row. The result is computed before grouping, so the record of a
/// just-deleted photo is not treated as stale.
func updateArchivedPhotos(previous: [String: IndexedPhoto], libraryIDs: Set<String>, archived: [String: ArchivedPhoto], trustDeletions: Bool) -> PhotoArchiveUpdate {
    var kept = archived.filter { !libraryIDs.contains($0.key) }
    var restored: [String: String] = [:]
    for (id, photo) in archived where libraryIDs.contains(id) { restored[id] = photo.eventID }
    var added: [ArchivedPhoto] = []
    if trustDeletions {
        for (id, photo) in previous where !libraryIDs.contains(id) {
            guard !photo.digest.isEmpty, let takenAt = photo.takenAt else { continue }
            let row = ArchivedPhoto(
                id: id,
                eventID: photo.eventID,
                takenAt: takenAt,
                latitude: photo.latitude,
                longitude: photo.longitude,
                mediaType: photo.mediaType ?? .photo,
                digest: photo.digest,
            )
            if kept[id] == nil { added.append(row) }
            kept[id] = row
        }
    }
    return PhotoArchiveUpdate(archived: kept, restored: restored, added: added)
}

/// With access to selected photos only, a photo that is not visible anymore may
/// still be in the library. It keeps its place in its record, which would
/// otherwise be counted again from the photos still selected.
func unseenPhotos(previous: [String: IndexedPhoto], libraryIDs: Set<String>, archived: [String: ArchivedPhoto], fullAccess: Bool) -> [GroupablePhoto] {
    guard !fullAccess else { return [] }
    return previous.compactMap { id, photo in
        guard !libraryIDs.contains(id), archived[id] == nil, let takenAt = photo.takenAt else { return nil }
        return GroupablePhoto(id: id, takenAt: takenAt, mediaType: photo.mediaType ?? .photo, coordinate: photo.coordinate, previousEventID: photo.eventID)
    }
}

struct PhotoGroupAssignment {
    let eventID: String
    let photoIDs: [String]
    let startedAt: Date
    let latitude: Double?
    let longitude: Double?
    let mediaType: MediaType
    /// A record whose photos moved here while another group kept its id: its
    /// location correction applies here too.
    let inheritsFrom: String?

    var count: Int { photoIDs.count }
}

private final class OpenPhotoGroup {
    let coordinateKey: String
    let mediaType: MediaType
    let coordinate: (Double, Double)?
    var photos: [GroupablePhoto] = []
    var earliest = Date.distantFuture

    init(coordinateKey: String, mediaType: MediaType, coordinate: (Double, Double)?) {
        self.coordinateKey = coordinateKey
        self.mediaType = mediaType
        self.coordinate = coordinate
    }
}

private func photoCoordinateKey(_ coordinate: (Double, Double)?) -> String {
    coordinate.map { String(format: "%.4f|%.4f", locale: Locale(identifier: "en_US_POSIX"), $0.0, $0.1) } ?? "none"
}

/// Groups photos into timeline records. A group keeps the record id most of
/// its photos had before, so a location correction survives regrouping and a
/// re-run produces the same ids; only a group of entirely new photos gets a
/// new id, derived from its first photo so every device indexing the same
/// library agrees on it. `legacyEventID` gives a never-assigned photo the id
/// the old day-based grouping used, which migrates those records in place.
/// Ids of records already on this device are preferred, so a timeline
/// restored from a backup (without the photo assignments) is matched instead
/// of duplicated.
func groupLibraryPhotos(_ photos: [GroupablePhoto], existingEventIDs: Set<String> = [], legacyEventID: ((GroupablePhoto) -> String)? = nil) -> [PhotoGroupAssignment] {
    var groups: [OpenPhotoGroup] = []
    var open: [String: OpenPhotoGroup] = [:]
    let ordered = photos.sorted { $0.takenAt != $1.takenAt ? $0.takenAt > $1.takenAt : $0.id > $1.id }
    for photo in ordered {
        let key = "\(photoCoordinateKey(photo.coordinate))|\(photo.mediaType.rawValue)"
        let group: OpenPhotoGroup
        if let current = open[key], current.earliest.timeIntervalSince(photo.takenAt) <= photoSessionGap {
            group = current
        } else {
            group = OpenPhotoGroup(coordinateKey: photoCoordinateKey(photo.coordinate), mediaType: photo.mediaType, coordinate: photo.coordinate)
            groups.append(group)
            open[key] = group
        }
        group.photos.append(photo)
        group.earliest = min(group.earliest, photo.takenAt)
    }

    var claimed = Set<String>()
    return groups.map { group in
        var counts: [String: Int] = [:]
        for photo in group.photos {
            if let candidate = photo.previousEventID ?? legacyEventID?(photo) { counts[candidate, default: 0] += 1 }
        }
        let candidates = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        let milliseconds = Int64((group.earliest.timeIntervalSince1970 * 1000).rounded())
        let derived = stablePhotoEventID("photo:v2:\(milliseconds)|\(group.coordinateKey)|\(group.mediaType.rawValue)")
        let eventID = candidates.first { !claimed.contains($0) && existingEventIDs.contains($0) }
            ?? (!claimed.contains(derived) && existingEventIDs.contains(derived) ? derived : nil)
            ?? candidates.first { !claimed.contains($0) }
            ?? derived
        claimed.insert(eventID)
        return PhotoGroupAssignment(
            eventID: eventID,
            photoIDs: group.photos.map(\.id),
            startedAt: group.earliest,
            latitude: group.coordinate?.0,
            longitude: group.coordinate?.1,
            mediaType: group.mediaType,
            inheritsFrom: candidates.first.flatMap { $0 == eventID ? nil : $0 }
        )
    }
}

/// The id the day-based grouping (before session grouping) gave a photo's record.
func legacyPhotoEventID(takenAt: Date, coordinate: (Double, Double)?, mediaType: MediaType, calendar: Calendar = .current) -> String {
    let components = calendar.dateComponents([.year, .month, .day], from: takenAt)
    let day = String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    let location = photoCoordinateKey(coordinate)
    return stablePhotoEventID("photo:" + (mediaType == .video ? "\(day)|\(location)|video" : "\(day)|\(location)"))
}

func stablePhotoEventID(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8)).prefix(16)
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-5\(hex.dropFirst(13).prefix(3))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
}

/// A photo record that took over photos from another record carries over that
/// record's location correction, unless it has its own already.
func inheritPhotoCorrections(_ entries: [LogEntry], inheritedFrom: [String: String], current: [LogEntry]) -> [LogEntry] {
    guard !inheritedFrom.isEmpty else { return entries }
    let byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return entries.map { entry in
        if let existing = byID[entry.id], let source = existing.locationSource,
           source != .exif || existing.photoLocationAutoPlacementDisabled == true { return entry }
        guard let sourceID = inheritedFrom[entry.id], let origin = byID[sourceID], let correction = origin.locationSource else { return entry }
        if correction == .exif && origin.photoLocationAutoPlacementDisabled != true { return entry }
        var inherited = entry
        inherited.latitude = origin.latitude
        inherited.longitude = origin.longitude
        inherited.locationSource = correction
        inherited.photoLocationAutoPlacementDisabled = origin.photoLocationAutoPlacementDisabled
        return inherited
    }
}
