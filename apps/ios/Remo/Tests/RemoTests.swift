import CoreLocation
import Photos
import XCTest
@testable import Remo

final class RemoTests: XCTestCase {
    func testAppConfigHasBaseURL() { XCTAssertFalse(AppConfig.apiBaseURL.absoluteString.isEmpty) }
    func testLocationRecordDefaults() { let entry = LogEntry(); XCTAssertEqual(entry.displayTitle, "位置情報"); XCTAssertEqual(entry.photoCount, 0) }
    func testPhotoRecordDefaults() { let entry = LogEntry(photoCount: 1, source: .photo); XCTAssertEqual(entry.displayTitle, "写真"); XCTAssertEqual(entry.photoCount, 1) }
    func testZeroCoordinateIsIgnored() { let entry = LogEntry(latitude: 0, longitude: 0); XCTAssertNil(entry.latitude); XCTAssertNil(entry.longitude) }
    func testRecordUsesStringIDsAcrossClients() { XCTAssertEqual(LogEntry(id: "device:event-1").id, "device:event-1") }

    func testTimelineImportDecodesClientExport() throws {
        let data = Data("""
        {"schemaVersion":1,"events":[
          {"id":" event-1 ","startedAt":"2026-09-01T01:02:03.000Z","source":"photo","photoCount":-2,"latitude":120,"longitude":139.7}
        ]}
        """.utf8)

        let imported = try TimelineImport.decode(data: data, importedAt: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(imported[0].id, "event-1")
        XCTAssertEqual(imported[0].photoCount, 0)
        XCTAssertNil(imported[0].latitude)
        XCTAssertNil(imported[0].longitude)
        XCTAssertEqual(imported[0].updatedAt.timeIntervalSince1970, 1_800_000_000, accuracy: 0.001)
    }

    func testTimelineImportSkipsIDsLongerThanTheAPILimit() throws {
        let long = String(repeating: "x", count: 121)
        let data = Data("""
        {"schemaVersion":1,"events":[
          {"id":"kept","startedAt":"2026-09-01T01:02:03.000Z","source":"location"},
          {"id":"\(long)a","startedAt":"2026-09-01T01:02:03.000Z","source":"location"},
          {"id":"\(long)b","startedAt":"2026-09-01T01:02:03.000Z","source":"location"}
        ]}
        """.utf8)

        let imported = try TimelineImport.decode(data: data, importedAt: Date(timeIntervalSince1970: 1_800_000_000))

        // Truncating would map both long ids to the same record.
        XCTAssertEqual(imported.map(\.id), ["kept"])
    }

    func testCapturePolicyRejectsStaleFixes() {
        let last = CapturePolicy.FixTime(timestamp: 0.999, monoMs: 999)
        let next = CapturePolicy.FixTime(timestamp: 1, monoMs: 1_000_000)
        XCTAssertTrue(CapturePolicy.isFreshFix(next, now: 2, last: last))
        XCTAssertFalse(CapturePolicy.isFreshFix(next, now: 32.001, last: last))
        XCTAssertFalse(CapturePolicy.isFreshFix(last, now: 2, last: last))
    }

    func testCapturePolicyRequiresContinuousStationaryEvidence() {
        let samples = (0..<19).map { index in
            CapturePolicy.Sample(elapsedTime: Double(index * 10), latitude: 35.6812, longitude: 139.7671, speedMps: 0.2, accuracyMeters: 10)
        }
        XCTAssertTrue(CapturePolicy.isStationary(samples, now: 180))
        XCTAssertFalse(CapturePolicy.isStationary(samples.enumerated().map { index, sample in
            index == 10 ? CapturePolicy.Sample(elapsedTime: sample.elapsedTime, latitude: sample.latitude, longitude: sample.longitude, speedMps: sample.speedMps, accuracyMeters: 60) : sample
        }, now: 180))
    }

    func testLocationSamplesRemainIndividualRecords() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(startedAt: start.addingTimeInterval(5 * 60), latitude: 35.6814, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(startedAt: start.addingTimeInterval(15 * 60), latitude: 35.6812, longitude: 139.7675, source: .location, updatedAt: start),
            LogEntry(startedAt: start.addingTimeInterval(16 * 60), latitude: 35.69, longitude: 139.78, source: .location, updatedAt: start),
        ]
        let points = locationLogs(entries)

        XCTAssertEqual(points.count, 4)
        XCTAssertEqual(points.map(\.id), [entries[0].id, entries[1].id, entries[2].id, entries[3].id])
    }

    func testRouteOpacityFadesInAlongTheDrawnLine() {
        XCTAssertEqual(routeOpacity(travelled: 0, total: 100), 0.25, accuracy: 0.0001)
        XCTAssertEqual(routeOpacity(travelled: 100, total: 100), 0.95, accuracy: 0.0001)
        XCTAssertLessThan(routeOpacity(travelled: 30, total: 100), routeOpacity(travelled: 60, total: 100))
    }

    func testRawRouteKeepsEveryLocationSample() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "start", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "middle", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.6815, longitude: 139.7675, source: .location, updatedAt: start),
            LogEntry(id: "photo", startedAt: start.addingTimeInterval(15 * 60), latitude: 35.682, longitude: 139.768, source: .photo, updatedAt: start),
            LogEntry(id: "end", startedAt: start.addingTimeInterval(20 * 60), latitude: 35.69, longitude: 139.78, source: .location, updatedAt: start),
        ]

        let segments = buildRawRouteSegments(entries)

        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0].to.latitude, 35.6815, accuracy: 0.000001)
        XCTAssertEqual(segments[1].to.latitude, 35.682, accuracy: 0.000001)
        XCTAssertEqual(segments[2].to.latitude, 35.69, accuracy: 0.000001)
    }

    func testGeotaggedPhotosParticipateInMovementAndStayProcessing() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "location-1", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "photo", startedAt: start.addingTimeInterval(5 * 60), latitude: 35.6813, longitude: 139.7671, photoCount: 1, source: .photo, updatedAt: start),
            LogEntry(id: "location-2", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.68135, longitude: 139.7672, source: .location, updatedAt: start),
        ]

        let raw = buildRawRouteSegments(entries)
        let stays = buildStayClusters(entries)

        XCTAssertEqual(raw.count, 2)
        XCTAssertEqual(raw[0].from.latitude, 35.6812, accuracy: 0.000001)
        XCTAssertEqual(stays.count, 1)
        XCTAssertTrue(stays[0].entries.contains { $0.entry.id == "photo" })
    }

    func testLowConfidenceLocationsRemainRawButAreOmittedFromProcessedMovement() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "start", startedAt: start, latitude: 35.6812, longitude: 139.7671, accuracyMeters: 10, source: .location, updatedAt: start),
            LogEntry(id: "low-confidence", startedAt: start.addingTimeInterval(60), latitude: 35.682, longitude: 139.7671, accuracyMeters: 120, source: .location, updatedAt: start),
            LogEntry(id: "end", startedAt: start.addingTimeInterval(120), latitude: 35.6813, longitude: 139.7672, accuracyMeters: 10, source: .location, updatedAt: start),
        ]

        let raw = buildRawRouteSegments(entries)
        let movement = buildMovementSegments(entries)

        XCTAssertEqual(raw.count, 2)
        XCTAssertEqual(raw[0].to.latitude, 35.682, accuracy: 0.000001)
        XCTAssertEqual(movement.count, 1)
        XCTAssertEqual(movement[0].from.latitude, 35.6812, accuracy: 0.000001)
        XCTAssertEqual(movement[0].to.latitude, 35.6813, accuracy: 0.000001)
    }

    func testNearbyCorrectedLocationsBecomeStayAndStationaryLinesAreOmitted() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "stay-1", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "stay-2", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.68145, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "stay-3", startedAt: start.addingTimeInterval(20 * 60), latitude: 35.68135, longitude: 139.7672, source: .location, updatedAt: start),
            LogEntry(id: "move", startedAt: start.addingTimeInterval(30 * 60), latitude: 35.684, longitude: 139.77, source: .location, updatedAt: start),
        ]

        let stays = buildStayClusters(entries)
        let movement = buildMovementSegments(entries)

        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].entries.count, 3)
        XCTAssertEqual(stays[0].duration, 20 * 60, accuracy: 0.000001)
        XCTAssertEqual(movement.count, 1)
        XCTAssertEqual(movement[0].from.latitude, 35.68135, accuracy: 0.000001)
        XCTAssertEqual(movement[0].to.latitude, 35.684, accuracy: 0.000001)
    }

    func testProcessedMovementStaysConnectedAcrossAStay() {
        let start = Date(timeIntervalSince1970: 0)
        let movement = buildMovementSegments([
            LogEntry(id: "before", startedAt: start, latitude: 35.684, longitude: 139.77, source: .location),
            LogEntry(id: "stay-1", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "stay-2", startedAt: start.addingTimeInterval(20 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "stay-3", startedAt: start.addingTimeInterval(30 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "after", startedAt: start.addingTimeInterval(40 * 60), latitude: 35.684, longitude: 139.77, source: .location),
        ])

        XCTAssertEqual(movement.count, 2)
        XCTAssertEqual(movement[0].to.latitude, movement[1].from.latitude, accuracy: 0.000001)
        XCTAssertEqual(movement[0].to.longitude, movement[1].from.longitude, accuracy: 0.000001)
        XCTAssertEqual(movement[0].to.latitude, 35.6812, accuracy: 0.000001)
    }

    func testNearbySeparateStaysBecomeRecurringPlaceVisits() {
        let start = Date(timeIntervalSince1970: 0)
        let places = buildStayPlaces([
            LogEntry(id: "home-1", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "home-2", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "home-3", startedAt: start.addingTimeInterval(20 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "between-1", startedAt: start.addingTimeInterval(30 * 60), latitude: 35.683, longitude: 139.769, source: .location),
            LogEntry(id: "between-2", startedAt: start.addingTimeInterval(40 * 60), latitude: 35.685, longitude: 139.77, source: .location),
            LogEntry(id: "between-3", startedAt: start.addingTimeInterval(50 * 60), latitude: 35.687, longitude: 139.772, source: .location),
            LogEntry(id: "home-near-1", startedAt: start.addingTimeInterval(60 * 60), latitude: 35.6818, longitude: 139.7671, source: .location),
            LogEntry(id: "home-near-2", startedAt: start.addingTimeInterval(70 * 60), latitude: 35.6818, longitude: 139.7671, source: .location),
            LogEntry(id: "home-near-3", startedAt: start.addingTimeInterval(80 * 60), latitude: 35.6818, longitude: 139.7671, source: .location),
            LogEntry(id: "work-1", startedAt: start.addingTimeInterval(100 * 60), latitude: 35.69, longitude: 139.78, source: .location),
            LogEntry(id: "work-2", startedAt: start.addingTimeInterval(110 * 60), latitude: 35.69, longitude: 139.78, source: .location),
            LogEntry(id: "work-3", startedAt: start.addingTimeInterval(120 * 60), latitude: 35.69, longitude: 139.78, source: .location),
        ])

        XCTAssertEqual(places.count, 2)
        XCTAssertEqual(places[0].visitCount, 2)
        XCTAssertEqual(places[0].visits.count, 2)
        XCTAssertEqual(places[1].visitCount, 1)
    }

    func testTimelineActivitiesAreChronologicalAndCarryPhotosWithinTheirRanges() {
        let start = Date(timeIntervalSince1970: 0)
        let activities = buildTimelineActivities([
            LogEntry(id: "before", startedAt: start, latitude: 35.684, longitude: 139.77, source: .location),
            LogEntry(id: "travel-photo", startedAt: start.addingTimeInterval(5 * 60), latitude: 35.6841, longitude: 139.7701, photoCount: 1, source: .photo),
            LogEntry(id: "stay-1", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "stay-2", startedAt: start.addingTimeInterval(20 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "stay-photo", startedAt: start.addingTimeInterval(25 * 60), latitude: 35.6813, longitude: 139.7671, photoCount: 1, source: .photo),
            LogEntry(id: "stay-3", startedAt: start.addingTimeInterval(30 * 60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "after-photo", startedAt: start.addingTimeInterval(40 * 60), latitude: 35.6841, longitude: 139.7701, photoCount: 1, source: .photo),
            LogEntry(id: "after", startedAt: start.addingTimeInterval(50 * 60), latitude: 35.688, longitude: 139.775, source: .location),
        ])

        XCTAssertEqual(activities.map(\.kind), [.movement, .stay, .movement])
        XCTAssertEqual(activities[0].photos.map(\.id), ["travel-photo"])
        XCTAssertEqual(activities[1].photos.map(\.id), ["stay-photo"])
        XCTAssertEqual(activities[2].photos.map(\.id), ["after-photo"])
        XCTAssertEqual(activities[1].duration, 20 * 60, accuracy: 0.000001)
    }

    func testConsecutiveMovementActivitiesAreMergedIntoOneRoute() {
        let start = Date(timeIntervalSince1970: 0)
        let activities = buildTimelineActivities([
            LogEntry(id: "start", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "middle", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.684, longitude: 139.77, source: .location),
            LogEntry(id: "end", startedAt: start.addingTimeInterval(20 * 60), latitude: 35.688, longitude: 139.775, source: .location),
        ])

        XCTAssertEqual(activities.count, 1)
        XCTAssertEqual(activities[0].kind, .movement)
        XCTAssertEqual(activities[0].duration, 20 * 60, accuracy: 0.000001)
        XCTAssertEqual(activities[0].path.count, 3)
        XCTAssertEqual(activities[0].path[1].latitude, 35.684, accuracy: 0.000001)
    }

    func testProcessedMovementFadesWithDistanceFromNow() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "old", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "middle", startedAt: start.addingTimeInterval(30 * 60), latitude: 35.684, longitude: 139.77, source: .location, updatedAt: start),
            LogEntry(id: "new", startedAt: start.addingTimeInterval(55 * 60), latitude: 35.69, longitude: 139.78, source: .location, updatedAt: start),
        ]

        let movement = buildMovementSegments(entries)

        XCTAssertEqual(movement[0].startOpacity, 0.25, accuracy: 0.0001)
        XCTAssertEqual(movement[1].startOpacity, movement[0].opacity, accuracy: 0.0001)
        XCTAssertLessThan(movement[0].opacity, movement[1].opacity)
        XCTAssertEqual(movement[1].opacity, 0.95, accuracy: 0.0001)
        XCTAssertEqual(movement[1].endedAt, start.addingTimeInterval(55 * 60))
    }

    func testStayCircleRadiusGrowsButHasAMaximum() {
        XCTAssertLessThan(stayCircleRadiusMeters(5 * 60), stayCircleRadiusMeters(60 * 60))
        XCTAssertEqual(stayCircleRadiusMeters(365 * 24 * 60 * 60), 75, accuracy: 0.000001)
    }

    func testIsolatedGPSSpikeIsCorrectedForDisplay() {
        let start = Date(timeIntervalSince1970: 0)
        let previous = LogEntry(id: "previous", startedAt: start, latitude: 35.6812, longitude: 139.7671, accuracyMeters: 10, source: .location, updatedAt: start)
        let spike = LogEntry(id: "spike", startedAt: start.addingTimeInterval(60), latitude: 35.7, longitude: 139.8, accuracyMeters: 50, source: .location, updatedAt: start)
        let next = LogEntry(id: "next", startedAt: start.addingTimeInterval(120), latitude: 35.6813, longitude: 139.7672, accuracyMeters: 10, source: .location, updatedAt: start)

        let corrected = correctedLocationLogs([previous, spike, next])

        XCTAssertTrue(corrected[1].corrected)
        XCTAssertEqual(corrected[1].latitude, (previous.latitude! + next.latitude!) / 2, accuracy: 0.000001)
        XCTAssertEqual(corrected[1].longitude, (previous.longitude! + next.longitude!) / 2, accuracy: 0.000001)
        XCTAssertEqual(spike.latitude!, 35.7, accuracy: 0.000001)
    }

    func testModerateSpikeIsCorrectedWhenWiderLocalWindowIsStable() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "before-2", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "before-1", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "spike", startedAt: start.addingTimeInterval(120), latitude: 35.682, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-1", startedAt: start.addingTimeInterval(180), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-2", startedAt: start.addingTimeInterval(240), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
        ]

        let corrected = correctedLocationLogs(entries)

        XCTAssertTrue(corrected[2].corrected)
        XCTAssertEqual(corrected[2].latitude, 35.6812, accuracy: 0.000001)
        XCTAssertEqual(corrected[2].longitude, 139.7671, accuracy: 0.000001)
        XCTAssertEqual(entries[2].latitude!, 35.682, accuracy: 0.000001)
    }

    func testRepeatedShortExcursionIsCorrectedWhenBothSidesReturnToAnchor() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "before-2", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "before-1", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "spike-1", startedAt: start.addingTimeInterval(120), latitude: 35.682, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "spike-2", startedAt: start.addingTimeInterval(180), latitude: 35.682, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-1", startedAt: start.addingTimeInterval(240), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-2", startedAt: start.addingTimeInterval(300), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
        ]

        let corrected = correctedLocationLogs(entries)

        XCTAssertTrue(corrected[2].corrected)
        XCTAssertTrue(corrected[3].corrected)
        XCTAssertEqual(corrected[2].latitude, 35.6812, accuracy: 0.000001)
        XCTAssertEqual(corrected[3].latitude, 35.6812, accuracy: 0.000001)
    }

    func testSustainedMultiSampleMovementRemainsRawData() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "before-2", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "before-1", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "move-1", startedAt: start.addingTimeInterval(120), latitude: 35.6812, longitude: 139.769, source: .location, updatedAt: start),
            LogEntry(id: "move-2", startedAt: start.addingTimeInterval(180), latitude: 35.6812, longitude: 139.771, source: .location, updatedAt: start),
            LogEntry(id: "move-3", startedAt: start.addingTimeInterval(240), latitude: 35.6812, longitude: 139.773, source: .location, updatedAt: start),
            LogEntry(id: "after-1", startedAt: start.addingTimeInterval(300), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-2", startedAt: start.addingTimeInterval(360), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
        ]

        let corrected = correctedLocationLogs(entries)

        XCTAssertTrue(corrected[2...4].allSatisfy { !$0.corrected })
    }

    func testModerateLocalDeviationIsCorrectedAsDisplayNoise() {
        let start = Date(timeIntervalSince1970: 0)
        let entries = [
            LogEntry(id: "before-2", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "before-1", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "ambiguous", startedAt: start.addingTimeInterval(120), latitude: 35.68185, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-1", startedAt: start.addingTimeInterval(180), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
            LogEntry(id: "after-2", startedAt: start.addingTimeInterval(240), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start),
        ]

        let corrected = correctedLocationLogs(entries)

        XCTAssertTrue(corrected[2].corrected)
        XCTAssertEqual(corrected[2].latitude, 35.6812, accuracy: 0.000001)
    }

    func testNearbyPhotoRecordsBecomeOneDisplayCluster() {
        let start = Date(timeIntervalSince1970: 0)
        let first = LogEntry(id: "photo-1", startedAt: start, latitude: 35.6812, longitude: 139.7671, photoCount: 1, source: .photo, updatedAt: start)
        let nearby = LogEntry(id: "photo-2", startedAt: start.addingTimeInterval(5 * 60), latitude: 35.6815, longitude: 139.7671, photoCount: 2, source: .photo, updatedAt: start)
        let distant = LogEntry(id: "photo-3", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.69, longitude: 139.78, photoCount: 1, source: .photo, updatedAt: start)

        let clusters = clusterPhotoLogs([first, nearby, distant])

        XCTAssertEqual(clusters.count, 2)
        XCTAssertEqual(clusters.first?.photoCount, 3)
        XCTAssertEqual(clusters.first?.entries.map(\.id), ["photo-1", "photo-2"])
        XCTAssertEqual([first, nearby, distant].map(\.id), ["photo-1", "photo-2", "photo-3"])
    }

    func testLocationRecordsDoNotSplitPhotoClusters() {
        let start = Date(timeIntervalSince1970: 0)
        let firstLocation = LogEntry(id: "location-1", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start)
        let firstLocation2 = LogEntry(id: "location-1b", startedAt: start.addingTimeInterval(5 * 60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start)
        let firstLocation3 = LogEntry(id: "location-1c", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start)
        let secondLocation = LogEntry(id: "location-2", startedAt: start.addingTimeInterval(30 * 60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start)
        let secondLocation2 = LogEntry(id: "location-2b", startedAt: start.addingTimeInterval(35 * 60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start)
        let secondLocation3 = LogEntry(id: "location-2c", startedAt: start.addingTimeInterval(40 * 60), latitude: 35.6812, longitude: 139.7671, source: .location, updatedAt: start)
        let firstPhoto = LogEntry(id: "photo-1", startedAt: start.addingTimeInterval(5 * 60), latitude: 35.6812, longitude: 139.7671, photoCount: 1, source: .photo, updatedAt: start)
        let secondPhoto = LogEntry(id: "photo-2", startedAt: start.addingTimeInterval(35 * 60), latitude: 35.6812, longitude: 139.7671, photoCount: 1, source: .photo, updatedAt: start)

        let clusters = clusterPhotoLogs([firstLocation, firstLocation2, firstLocation3, secondLocation, secondLocation2, secondLocation3, firstPhoto, secondPhoto])

        XCTAssertEqual(clusters.count, 1)
        XCTAssertEqual(clusters.first?.entries.map(\.id), ["photo-1", "photo-2"])
    }

    func testPhotoLocationSuggestionInterpolatesNearbyPositionLogs() {
        let start = Date(timeIntervalSince1970: 0)
        let photo = LogEntry(id: "photo", startedAt: start.addingTimeInterval(5 * 60), latitude: 35.7, longitude: 139.8, originalLatitude: 35.7, originalLongitude: 139.8, photoCount: 1, source: .photo)
        let entries = [
            LogEntry(id: "before", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "after", startedAt: start.addingTimeInterval(10 * 60), latitude: 35.6822, longitude: 139.7681, source: .location),
            photo,
        ]

        let suggestion = suggestPhotoLocation(photo, from: entries)

        XCTAssertEqual(suggestion?.latitude ?? 0, 35.6817, accuracy: 0.000001)
        XCTAssertEqual(suggestion?.longitude ?? 0, 139.7676, accuracy: 0.000001)
        XCTAssertEqual(suggestion?.timeDistance ?? 0, 5 * 60, accuracy: 0.000001)
        XCTAssertGreaterThan(suggestion?.distanceFromOriginalMeters ?? 0, 1_000)
    }

    func testPhotoLocationSuggestionRequiresAccurateLogWithinWindow() {
        let start = Date(timeIntervalSince1970: 0)
        let photo = LogEntry(id: "photo", startedAt: start, latitude: 35.6812, longitude: 139.7671, photoCount: 1, source: .photo)
        XCTAssertNil(suggestPhotoLocation(photo, from: [LogEntry(id: "far", startedAt: start.addingTimeInterval(16 * 60), latitude: 35.6812, longitude: 139.7671)]))
        XCTAssertNil(suggestPhotoLocation(photo, from: [LogEntry(id: "bad", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, accuracyMeters: 101, source: .location)]))
    }

    func testPhotoLocationSuggestionUsesCorrectedLocationCoordinate() {
        let start = Date(timeIntervalSince1970: 0)
        let photo = LogEntry(id: "photo", startedAt: start.addingTimeInterval(150), latitude: 35.7, longitude: 139.8, photoCount: 1, source: .photo)
        let entries = [
            LogEntry(id: "before-2", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "before-1", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "spike", startedAt: start.addingTimeInterval(120), latitude: 35.7, longitude: 139.8, source: .location),
            photo,
            LogEntry(id: "after-1", startedAt: start.addingTimeInterval(180), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "after-2", startedAt: start.addingTimeInterval(240), latitude: 35.6812, longitude: 139.7671, source: .location),
        ]

        let suggestion = suggestPhotoLocation(photo, from: entries)

        XCTAssertEqual(suggestion?.latitude ?? 0, 35.6812, accuracy: 0.000001)
        XCTAssertEqual(suggestion?.longitude ?? 0, 139.7671, accuracy: 0.000001)
    }

    func testDisplayPhotoLogsUsesProcessedLocationWithoutChangingTheRecord() {
        let start = Date(timeIntervalSince1970: 0)
        let photo = LogEntry(id: "photo-display", startedAt: start.addingTimeInterval(150), latitude: 35.7, longitude: 139.8, originalLatitude: 35.7, originalLongitude: 139.8, locationSource: .exif, photoCount: 1, source: .photo)
        let entries = [
            LogEntry(id: "before-2", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "before-1", startedAt: start.addingTimeInterval(60), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "spike", startedAt: start.addingTimeInterval(120), latitude: 35.7, longitude: 139.8, source: .location),
            photo,
            LogEntry(id: "after-1", startedAt: start.addingTimeInterval(180), latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "after-2", startedAt: start.addingTimeInterval(240), latitude: 35.6812, longitude: 139.7671, source: .location),
        ]
        let displayedPhoto = displayPhotoLogs(entries).first { $0.id == photo.id }!

        XCTAssertEqual(displayedPhoto.latitude!, 35.6812, accuracy: 0.000001)
        XCTAssertEqual(displayedPhoto.longitude!, 139.7671, accuracy: 0.000001)
        XCTAssertEqual(photo.latitude!, 35.7, accuracy: 0.000001)
        XCTAssertEqual(photo.longitude!, 139.8, accuracy: 0.000001)
    }

    func testRestoredExifPhotoKeepsStoredPositionOnDisplay() {
        let start = Date(timeIntervalSince1970: 0)
        let photo = LogEntry(id: "photo-restored", startedAt: start.addingTimeInterval(60), latitude: 35.7, longitude: 139.8, originalLatitude: 35.7, originalLongitude: 139.8, locationSource: .exif, photoLocationAutoPlacementDisabled: true, photoCount: 1, source: .photo)
        let displayedPhoto = displayPhotoLogs([
            LogEntry(id: "before", startedAt: start, latitude: 35.6812, longitude: 139.7671, source: .location),
            LogEntry(id: "after", startedAt: start.addingTimeInterval(120), latitude: 35.6812, longitude: 139.7671, source: .location),
            photo,
        ]).first { $0.id == photo.id }!

        XCTAssertEqual(displayedPhoto.latitude!, 35.7, accuracy: 0.000001)
        XCTAssertEqual(displayedPhoto.longitude!, 139.8, accuracy: 0.000001)
    }

    func testDisplayFormattingMatchesAndroid() {
        XCTAssertEqual(formatDistance(189.7), "189 m")
        XCTAssertEqual(formatDistance(24_912), "24.9 km")
        XCTAssertEqual(formatDistance(nil), "距離不明")
        XCTAssertEqual(activityDurationLabel(30), "1分未満")
        XCTAssertEqual(activityDurationLabel(3 * 3600 + 60), "3時間1分")
        XCTAssertEqual(mediaSummary(photoCount: 7, videoCount: 3), "写真 7枚 · 動画 3本")

        let now = RemoFormat.calendar.date(from: DateComponents(year: 2026, month: 9, day: 26, hour: 12))!
        let yesterday = RemoFormat.calendar.date(byAdding: .day, value: -1, to: now)!
        XCTAssertEqual(formatDaySubtitle(now, now: now), "2026年 · 今日")
        XCTAssertEqual(formatDaySubtitle(yesterday, now: now), "2026年 · 昨日")
        XCTAssertEqual(formatDayTitle(yesterday), "9月25日（金）")
    }

    func testAddressTextIsNormalizedForDisplay() {
        XCTAssertEqual(normalizeAddressText(" 桜坂１丁目１５−８ "), "桜坂1丁目15-8")
        XCTAssertTrue(isHouseNumber("15-8"))
        XCTAssertFalse(isHouseNumber("桜坂1丁目"))
    }

    func testRouteRenderPathsJoinConnectedLinesOfTheSameKind() {
        let a = CLLocationCoordinate2D(latitude: 35, longitude: 139)
        let b = CLLocationCoordinate2D(latitude: 35.001, longitude: 139)
        let c = CLLocationCoordinate2D(latitude: 35.002, longitude: 139)
        let segments = [
            RouteSegment(id: "1", from: a, to: b, gap: 10, opacity: 0.5),
            RouteSegment(id: "2", from: b, to: c, gap: 10, opacity: 0.6),
            RouteSegment(id: "3", from: c, to: a, gap: untrackedGap, opacity: 0.7),
            RouteSegment(id: "4", from: b, to: c, gap: 10, opacity: 0.8),
        ]

        let paths = routeRenderPaths(segments, dimmed: false)
        XCTAssertEqual(paths.map(\.points.count), [3, 2, 2])
        XCTAssertEqual(paths[0].alphas, [0.5, 0.5, 0.6])
        XCTAssertEqual(routeRenderPaths(segments, dimmed: true)[0].alphas[0], 0.1, accuracy: 0.0001)
    }

    func testGradientStopsKeepBothEndsAndThinTheMiddle() {
        let alphas = (0...1_000).map { 0.25 + 0.7 * CGFloat($0) / 1_000 }
        let stops = gradientStops(alphas)
        XCTAssertEqual(stops.first, 0)
        XCTAssertEqual(stops.last, 1_000)
        XCTAssertLessThan(stops.count, 31)
    }

    func testReplayShortensLongWaits() throws {
        let a = CLLocationCoordinate2D(latitude: 35, longitude: 139)
        let b = CLLocationCoordinate2D(latitude: 35.1, longitude: 139)
        let c = CLLocationCoordinate2D(latitude: 35.2, longitude: 139)
        let start = Date(timeIntervalSince1970: 0)
        // 10 minutes of moving, then a 5-hour stay that plays back as 10 minutes.
        let replay = try XCTUnwrap(RouteReplay([
            RouteSegment(id: "1", from: a, to: b, gap: 10 * 60, opacity: 1, endedAt: start.addingTimeInterval(10 * 60)),
            RouteSegment(id: "2", from: b, to: c, gap: 5 * 3600, opacity: 1, endedAt: start.addingTimeInterval(5 * 3600 + 10 * 60)),
        ]))
        XCTAssertEqual(replay.clock, 20 * 60, accuracy: 0.0001)
        let halfway = replay.frame(at: 0.5)
        XCTAssertEqual(halfway.head.latitude, 35.1, accuracy: 0.000001)
        XCTAssertEqual(halfway.time, start.addingTimeInterval(10 * 60))
        XCTAssertEqual(halfway.drawn.count, 3)
        XCTAssertEqual(replay.frame(at: 0.75).head.latitude, 35.15, accuracy: 0.000001)
        XCTAssertEqual(replay.frame(at: 1).head.latitude, 35.2, accuracy: 0.000001)
        XCTAssertNil(RouteReplay([]))
    }

    func testReplayProgressInvertsTheCompressedClock() throws {
        let a = CLLocationCoordinate2D(latitude: 35.0, longitude: 139.0)
        let b = CLLocationCoordinate2D(latitude: 35.1, longitude: 139.0)
        let c = CLLocationCoordinate2D(latitude: 35.2, longitude: 139.0)
        let start = Date(timeIntervalSince1970: 0)
        let replay = try XCTUnwrap(RouteReplay([
            RouteSegment(id: "1", from: a, to: b, gap: 10 * 60, opacity: 1, endedAt: start.addingTimeInterval(10 * 60)),
            RouteSegment(id: "2", from: b, to: c, gap: 5 * 3600, opacity: 1, endedAt: start.addingTimeInterval(5 * 3600 + 10 * 60)),
        ]))
        XCTAssertEqual(replay.progress(at: start.addingTimeInterval(5 * 60)), 0.25, accuracy: 0.0001)
        XCTAssertEqual(replay.progress(at: start.addingTimeInterval(10 * 60)), 0.5, accuracy: 0.0001)
        // Halfway through the long stay is halfway through its shortened playback.
        XCTAssertEqual(replay.progress(at: start.addingTimeInterval(160 * 60)), 0.75, accuracy: 0.0001)
        XCTAssertEqual(replay.progress(at: start.addingTimeInterval(-1)), 0)
        XCTAssertEqual(replay.progress(at: .distantFuture), 1)
    }

    func testReplayKeepsTheLatestPhotoUpForItsWindow() throws {
        let start = Date(timeIntervalSince1970: 0)
        let replay = try XCTUnwrap(RouteReplay([
            RouteSegment(id: "1", from: CLLocationCoordinate2D(latitude: 35.0, longitude: 139.0), to: CLLocationCoordinate2D(latitude: 35.2, longitude: 139.0), gap: 100, opacity: 1, endedAt: start.addingTimeInterval(100)),
        ]))
        let times = [10, 20, 90].map { start.addingTimeInterval($0) }
        // Each 10% of the day is 2.4 seconds of playback.
        XCTAssertNil(replay.recentlyReached(times, progress: 0.05, window: replayPhotoPopDuration))
        XCTAssertEqual(replay.recentlyReached(times, progress: 0.15, window: replayPhotoPopDuration), 0)
        XCTAssertEqual(replay.recentlyReached(times, progress: 0.25, window: replayPhotoPopDuration), 1)
        XCTAssertNil(replay.recentlyReached(times, progress: 0.5, window: replayPhotoPopDuration))
        XCTAssertEqual(replay.recentlyReached(times, progress: 1, window: replayPhotoPopDuration), 2)
    }

    // MARK: - Stay detection

    /// One sample every `step` seconds from `start` at a fixed coordinate.
    private func samples(_ prefix: String, _ start: Date, _ count: Int, _ step: TimeInterval, latitude: Double = 35.6812, longitude: Double = 139.7671, accuracyMeters: Double? = nil) -> [LogEntry] {
        (0..<count).map { index in
            LogEntry(id: "\(prefix)-\(index)", startedAt: start.addingTimeInterval(Double(index) * step), latitude: latitude, longitude: longitude, accuracyMeters: accuracyMeters, source: .location, updatedAt: start)
        }
    }

    private let origin = Date(timeIntervalSince1970: 0)

    func testStayContinuesAcrossShortDriftThatNeverGoesFar() {
        let logs = samples("before", origin, 9, 60)
            + samples("drift", origin.addingTimeInterval(9 * 60), 4, 60, latitude: 35.6825)
            + samples("after", origin.addingTimeInterval(13 * 60), 8, 60)
        let stays = buildStayClusters(logs)
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].startedAt, origin)
        XCTAssertEqual(stays[0].endedAt, origin.addingTimeInterval(20 * 60))
        XCTAssertTrue(stays[0].entries.contains { $0.entry.id == "drift-0" })
        XCTAssertTrue(buildMovementSegments(logs).isEmpty)
    }

    func testStayContinuesAcrossBriefFarExcursion() {
        let stays = buildStayClusters(
            samples("before", origin, 9, 60)
                + samples("jump", origin.addingTimeInterval(8.5 * 60), 3, 30, latitude: 35.6912)
                + samples("after", origin.addingTimeInterval(10.5 * 60), 8, 60)
        )
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].duration, 17.5 * 60, accuracy: 0.001)
    }

    func testRealShortVisitAFewHundredMetersAwayStaysSeparate() {
        let stays = buildStayClusters(
            samples("home", origin, 11, 120)
                + samples("neighbor", origin.addingTimeInterval(22 * 60), 4, 120, latitude: 35.6839)
                + samples("back", origin.addingTimeInterval(30 * 60), 6, 120)
        )
        XCTAssertEqual(stays.map { $0.startedAt.timeIntervalSince(origin) / 60 }, [0, 22, 30])
        XCTAssertEqual(stays.map { $0.endedAt.timeIntervalSince(origin) / 60 }, [20, 28, 40])
    }

    func testNeighboringStaysTooCloseToTellApartAreJoined() {
        let stays = buildStayClusters(
            samples("home", origin, 30, 60)
                + samples("next-door", origin.addingTimeInterval(30 * 60), 10, 60, latitude: 35.6825)
                + samples("home-again", origin.addingTimeInterval(40 * 60), 10, 60)
        )
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].startedAt, origin)
        XCTAssertEqual(stays[0].endedAt, origin.addingTimeInterval(49 * 60))
        XCTAssertEqual(stays[0].coordinate.latitude, 35.6812, accuracy: 0.00001)
    }

    func testOneStayStaysAtTheDominantPlaceWhileFixesFlip() {
        // Mostly the other fix, returning to the hotel every fourth sample.
        let flip = (0..<40).map { index in
            LogEntry(id: "flip-\(index)", startedAt: origin.addingTimeInterval(90 * 60 + Double(index) * 30), latitude: index % 4 == 3 ? 35.6812 : 35.6833, longitude: 139.7671, source: .location, updatedAt: origin)
        }
        let logs = samples("hotel", origin, 90, 60) + flip + samples("hotel-again", origin.addingTimeInterval(110 * 60), 60, 60)
        let stays = buildStayClusters(logs)
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].duration, (2 * 60 + 49) * 60, accuracy: 0.001)
        XCTAssertEqual(stays[0].coordinate.latitude, 35.6812, accuracy: 0.00001)
        XCTAssertEqual(buildTimelineActivities(logs).map(\.kind), [.stay])
    }

    func testStaleFixThatSnapsBackWhileMovingIsCorrected() {
        let logs = (0..<9).map { index in
            index == 4
                ? LogEntry(id: "stale", startedAt: origin.addingTimeInterval(40), latitude: 35.6812, longitude: 139.7671, accuracyMeters: 20, source: .location, updatedAt: origin)
                : LogEntry(id: "drive-\(index)", startedAt: origin.addingTimeInterval(Double(index) * 10), latitude: 35.6812 + Double(index) * 0.002, longitude: 139.7671, source: .location, updatedAt: origin)
        }
        let stale = correctedPositionLogs(logs).first { $0.entry.id == "stale" }!
        XCTAssertTrue(stale.corrected)
        XCTAssertEqual(stale.latitude, 35.6812 + 4 * 0.002, accuracy: 0.000001)
    }

    /// One accurate fix every `step` seconds going north, 12m to either side of the street in turn.
    private func zigzag(_ prefix: String, _ count: Int, step: TimeInterval, latitudeStep: Double) -> [LogEntry] {
        (0..<count).map { index in
            LogEntry(id: "\(prefix)-\(index)", startedAt: origin.addingTimeInterval(Double(index) * step), latitude: 35.6812 + Double(index) * latitudeStep, longitude: 139.7671 + (index % 2 == 1 ? 0.000133 : -0.000133), accuracyMeters: 10, source: .location, updatedAt: origin)
        }
    }

    func testWalkIsDrawnThroughTheMiddleOfZigzaggingFixes() {
        // A walk at about 1.4 m/s.
        let logs = zigzag("walk", 12, step: 10, latitudeStep: 0.000126)
        let segments = buildMovementSegments(logs)

        // Both ends are drawn where they were recorded.
        XCTAssertEqual(segments.first?.from.longitude, logs[0].longitude)
        XCTAssertEqual(segments.last?.to.longitude, logs[11].longitude)
        for segment in segments.dropFirst().dropLast() { XCTAssertLessThan(abs(segment.to.longitude - 139.7671), 0.00003) }
        for segment in segments { XCTAssertGreaterThan(segment.to.latitude, segment.from.latitude) }
    }

    func testDriveAndFixesAroundAHoleAreDrawnAsRecorded() {
        for logs in [zigzag("drive", 8, step: 10, latitudeStep: 0.00135), zigzag("sparse", 8, step: 60, latitudeStep: 0.00063)] {
            let drawn = buildMovementSegments(logs).map(\.to)
            XCTAssertEqual(drawn.map(\.latitude), logs.dropFirst().map { $0.latitude! })
            XCTAssertEqual(drawn.map(\.longitude), logs.dropFirst().map { $0.longitude! })
        }
    }

    func testWalkThatTurnsAroundNearbyIsNotAStay() {
        // 110m up the street and back, over and over: never farther than 80m from the middle.
        let logs = (0..<40).map { index in
            LogEntry(id: "lap-\(index)", startedAt: origin.addingTimeInterval(Double(index) * 10), latitude: 35.6812 + Double(abs(index % 16 - 8)) * 0.000126, longitude: 139.7671, accuracyMeters: 10, source: .location, updatedAt: origin)
        }
        XCTAssertTrue(buildStayClusters(logs).isEmpty)
    }

    func testStayWhoseFixesWanderAboutThePlaceIsKept() {
        // A stroll around a square 50m across: always moving, hardly making headway.
        let logs = (0..<40).map { index in
            LogEntry(id: "square-\(index)", startedAt: origin.addingTimeInterval(Double(index) * 10), latitude: 35.6812 + sin(Double(index) / 8) * 0.000225, longitude: 139.7671 + cos(Double(index) / 8) * 0.000277, accuracyMeters: 10, source: .location, updatedAt: origin)
        }
        XCTAssertEqual(buildStayClusters(logs).count, 1)
    }

    func testFixThatLandsBehindAWalkIsCorrected() {
        // A walk north at about 1.4 m/s; one fix reports a place 50m back.
        let logs = (0..<12).map { index -> LogEntry in
            let latitude: Double = 35.6812 + Double(index) * 0.000126
            let stale = index == 5
            return LogEntry(id: "walk-\(index)", startedAt: origin.addingTimeInterval(Double(index) * 10), latitude: stale ? latitude - 0.00045 : latitude, longitude: 139.7671, accuracyMeters: stale ? 20 : 10, source: .location, updatedAt: origin)
        }
        let corrected = correctedPositionLogs(logs)
        XCTAssertEqual(corrected.filter { $0.corrected }.map { $0.entry.id }, ["walk-5"])
        XCTAssertEqual(corrected[5].latitude, 35.6812 + 5 * 0.000126, accuracy: 0.000001)
    }

    func testLongSamplingGapThatEndsWhereItStartedIsBridged() {
        let stays = buildStayClusters(
            samples("evening", origin, 3, 120)
                + samples("morning", origin.addingTimeInterval(8 * 60 * 60), 2, 60, latitude: 35.6813)
                + [LogEntry(id: "leave", startedAt: origin.addingTimeInterval(8 * 60 * 60 + 5 * 60), latitude: 35.69, longitude: 139.78, source: .location, updatedAt: origin)]
        )
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].startedAt, origin)
        XCTAssertEqual(stays[0].endedAt, origin.addingTimeInterval(8 * 60 * 60 + 60))
    }

    func testSamplingGapLongerThanHalfADayIsNotBridged() {
        let stays = buildStayClusters(samples("evening", origin, 4, 120) + samples("next-day", origin.addingTimeInterval(13 * 60 * 60), 2, 60))
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].endedAt, origin.addingTimeInterval(6 * 60))
    }

    func testInaccurateIndoorFixesWidenTheStayRadius() {
        let logs = (0..<11).map { index in
            LogEntry(id: "indoor-\(index)", startedAt: origin.addingTimeInterval(Double(index) * 60), latitude: index % 2 == 1 ? 35.6820 : 35.6812, longitude: 139.7671, accuracyMeters: 95, source: .location, updatedAt: origin)
        }
        let stays = buildStayClusters(logs)
        XCTAssertEqual(stays.count, 1)
        XCTAssertEqual(stays[0].entries.count, 11)
    }

    func testVisitHistoryCollectsRevisitsAcrossDaysNewestFirst() throws {
        let formatter = ISO8601DateFormatter()
        func at(_ value: String) -> Date { formatter.date(from: value)! }
        let history = buildStayVisitHistory(
            samples("day1-home", at("2026-08-29T12:00:00Z"), 3, 600)
                + samples("day2-work", at("2026-08-30T12:00:00Z"), 3, 600, latitude: 35.69, longitude: 139.78)
                + samples("day2-next-door", at("2026-08-30T14:00:00Z"), 3, 600, latitude: 35.6826)
                + samples("day3-home", at("2026-08-31T12:00:00Z"), 3, 600)
                + samples("day3-work", at("2026-08-31T13:00:00Z"), 3, 600, latitude: 35.69, longitude: 139.78)
                + samples("day3-home-again", at("2026-08-31T14:00:00Z"), 3, 600, latitude: 35.6813)
                + samples("elsewhere", at("2026-08-28T12:00:00Z"), 3, 600, latitude: 35.7, longitude: 139.8),
            target: CLLocationCoordinate2D(latitude: 35.6812, longitude: 139.7671),
        )
        XCTAssertEqual(history.visits.map(\.startedAt), [at("2026-08-31T14:00:00Z"), at("2026-08-31T12:00:00Z"), at("2026-08-29T12:00:00Z")])
        XCTAssertEqual(history.dayCount, 2)
        XCTAssertEqual(history.totalDuration, 3 * 20 * 60, accuracy: 0.001)
    }
}

final class PrivacyHardeningTests: XCTestCase {
    func testRemotePhotoCacheKeyIsScopedByAccount() {
        XCTAssertNotEqual(
            remotePhotoCacheKey(accountID: "a", eventID: "e", digest: "d"),
            remotePhotoCacheKey(accountID: "b", eventID: "e", digest: "d")
        )
    }

    func testPrivacyManifestDeclaresUploadedData() throws {
        let url = try XCTUnwrap(Bundle(for: PrivacyHardeningTests.self).url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
            ?? Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try XCTUnwrap(NSDictionary(contentsOf: url))
        let types = (plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]] ?? []).compactMap { $0["NSPrivacyCollectedDataType"] as? String }
        for t in ["Health", "Name", "UserID", "OtherUserContent", "PreciseLocation", "PhotosorVideos", "EmailAddress"] {
            XCTAssertTrue(types.contains("NSPrivacyCollectedDataType\(t)"), t)
        }
    }

    func testApiTokenDecodesExpiry() throws {
        let data = try XCTUnwrap(#"{"id":"t","name":"CLI","createdAt":1,"expiresAt":2,"scope":"read"}"#.data(using: .utf8))
        let token = try JSONDecoder().decode(ApiToken.self, from: data)
        XCTAssertEqual(token.expiresAt, 2)
    }

    func testApiTokenDecodesWithoutExpiryFromAnOlderApi() throws {
        let data = try XCTUnwrap(#"{"id":"t","name":"CLI","createdAt":1,"scope":"read"}"#.data(using: .utf8))
        let token = try JSONDecoder().decode(ApiToken.self, from: data)
        XCTAssertNil(token.expiresAt)
        XCTAssertFalse(token.issuedAndExpiryText.contains("まで有効"))
    }
}

/// The upload contract shared with the API: refused records, photo preview
/// statuses, sleep resends and the photo index used by the timeline views.
@MainActor
final class SyncContractTests: XCTestCase {
    // MARK: Refused records (C1 / IOS-07)

    func testBatchResponseListsOnlyRejectedEventsWithAnID() throws {
        let data = Data(#"""
        {"data":{"accepted":1,"changed":1,"deleted":0,"rejected":[
          {"kind":"event","index":0,"id":"bad-root","message":"startedAt is out of range"},
          {"kind":"event","index":1,"id":null,"message":"must be an object"},
          {"kind":"deletion","index":0,"id":"bad-delete","message":"invalid"}
        ]}}
        """#.utf8)
        XCTAssertEqual(LifeEventSync.rejectedEvents(data), [
            LifeEventSync.RejectedUpload(id: "bad-root", message: "startedAt is out of range"),
        ])
    }

    func testBatchResponseWithoutRejectionsAcceptsEverything() throws {
        let data = Data(#"{"data":{"accepted":2,"changed":2,"deleted":0}}"#.utf8)
        XCTAssertTrue(LifeEventSync.rejectedEvents(data).isEmpty)
        XCTAssertTrue(LifeEventSync.rejectedEvents(Data("not json".utf8)).isEmpty)
    }

    // MARK: Photo preview statuses (C2 / IOS-28)

    func testPhotoUploadStatusDecidesWhetherToStopOrSkip() {
        XCTAssertEqual(PhotoBackup.disposition(for: 200), .uploaded)
        XCTAssertEqual(PhotoBackup.disposition(for: 204), .uploaded)
        XCTAssertEqual(PhotoBackup.disposition(for: 401), .unauthorized)
        XCTAssertEqual(PhotoBackup.disposition(for: 429), .stopPass)
        XCTAssertEqual(PhotoBackup.disposition(for: 500), .stopPass)
        XCTAssertEqual(PhotoBackup.disposition(for: 503), .stopPass)
        XCTAssertEqual(PhotoBackup.disposition(for: nil), .stopPass)
        // One bad record is skipped, and 507 is quota, not an outage.
        for status in [400, 404, 413, 415, 507] {
            XCTAssertEqual(PhotoBackup.disposition(for: status), .skip, "\(status)")
        }
    }

    // MARK: Background task completion (IOS-01)

    func testBackgroundCompletionRunsOnce() {
        let completion = OnceCompletion()
        var results: [Bool] = []
        completion.run { results.append(false) }
        completion.run { results.append(true) }
        XCTAssertEqual(results, [false])
    }

    // MARK: Sleep resends (IOS-05)

    private func sleep(_ from: TimeInterval, _ to: TimeInterval) -> SleepSession {
        SleepSession(startedAt: Date(timeIntervalSince1970: from), endedAt: Date(timeIntervalSince1970: to))
    }

    func testSleepSendsOnlyNewOrChangedNights() {
        let night = sleep(1_700_000_000, 1_700_028_800)
        let sent = [SleepBackup.id(night): SleepBackup.signature(night)]
        XCTAssertTrue(SleepBackup.pending([night], sent: sent).isEmpty)

        // A night that ends later (the watch is still counting) is sent again.
        let extended = sleep(1_700_000_000, 1_700_032_400)
        XCTAssertEqual(SleepBackup.pending([night, extended], sent: sent), [extended])

        let newNight = sleep(1_700_100_000, 1_700_130_000)
        XCTAssertEqual(SleepBackup.pending([night, extended, newNight], sent: sent), [extended, newNight])
        XCTAssertEqual(SleepBackup.pending([night], sent: [:]), [night])
    }

    func testSleepSentMapIsPrunedToTheReadWindow() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let windowStart = now.addingTimeInterval(-7 * 86_400)
        let recent = sleep(now.timeIntervalSince1970 - 86_400, now.timeIntervalSince1970)
        let old = sleep(now.timeIntervalSince1970 - 30 * 86_400, now.timeIntervalSince1970 - 29 * 86_400)
        let pruned = SleepBackup.prunedSent(
            [SleepBackup.id(recent): SleepBackup.signature(recent), SleepBackup.id(old): SleepBackup.signature(old)],
            from: windowStart,
        )
        XCTAssertEqual(pruned, [SleepBackup.id(recent): SleepBackup.signature(recent)])
    }

    // MARK: Mass photo deletion (IOS-02)

    func testSmallPhotoDisappearanceIsDeletedAtOnce() {
        let candidates: Set<String> = ["a", "b"]
        let decision = stalePhotoDeletions(candidates: candidates, current: [], previousRecords: 100, deferred: [])
        XCTAssertEqual(decision.delete, candidates)
        XCTAssertTrue(decision.deferred.isEmpty)
    }

    func testMassPhotoDisappearanceWaitsForTheNextScan() {
        let candidates = Set((0..<100).map { "record-\($0)" })
        let first = stalePhotoDeletions(candidates: candidates, current: [], previousRecords: 100, deferred: [])
        XCTAssertTrue(first.delete.isEmpty)
        XCTAssertEqual(first.deferred, candidates)

        // The next completed scan still does not see them: the deletion is confirmed.
        let second = stalePhotoDeletions(candidates: [], current: [], previousRecords: 100, deferred: first.deferred)
        XCTAssertEqual(second.delete, candidates)
        XCTAssertTrue(second.deferred.isEmpty)
    }

    func testFewNewDisappearancesDoNotHoldBackConfirmedOnes() {
        let deferred: Set<String> = ["gone-1", "gone-2"]
        let decision = stalePhotoDeletions(candidates: ["fresh"], current: [], previousRecords: 100, deferred: deferred)
        XCTAssertEqual(decision.delete, ["gone-1", "gone-2", "fresh"])
        XCTAssertTrue(decision.deferred.isEmpty)
    }

    func testPhotosThatCameBackAreNotDeleted() {
        let deferred: Set<String> = ["back"]
        let decision = stalePhotoDeletions(candidates: [], current: ["back"], previousRecords: 10, deferred: deferred)
        XCTAssertTrue(decision.delete.isEmpty)
        XCTAssertTrue(decision.deferred.isEmpty)
    }

    // MARK: Today's stay recompute (IOS-10)

    func testTodayIsRecomputedAtMostEveryThirtySeconds() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(StayIndexStore.recomputeDelay(onlyToday: true, lastUpdateAt: now.addingTimeInterval(-10), now: now), 20, accuracy: 0.001)
        XCTAssertEqual(StayIndexStore.recomputeDelay(onlyToday: true, lastUpdateAt: now.addingTimeInterval(-31), now: now), 0, accuracy: 0.001)
        XCTAssertEqual(StayIndexStore.recomputeDelay(onlyToday: false, lastUpdateAt: now.addingTimeInterval(-1), now: now), 0, accuracy: 0.001)
        XCTAssertEqual(StayIndexStore.recomputeDelay(onlyToday: true, lastUpdateAt: nil, now: now), 0, accuracy: 0.001)
    }

    // MARK: Photos without a date (IOS-21)

    func testAPhotoWithoutADateKeepsTheTimeItWasFirstSeen() {
        let seen = Date(timeIntervalSince1970: 1_700_000_000)
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        XCTAssertEqual(PhotoTimelineIndexer.takenAt(creationDate: nil, modificationDate: nil, firstSeen: seen, now: now), seen)
        XCTAssertEqual(PhotoTimelineIndexer.takenAt(creationDate: nil, modificationDate: nil, firstSeen: nil, now: now), now)
        let modified = Date(timeIntervalSince1970: 1_700_050_000)
        XCTAssertEqual(PhotoTimelineIndexer.takenAt(creationDate: nil, modificationDate: modified, firstSeen: seen, now: now), modified)
    }

    // MARK: Photo asset index (IOS-04)

    private struct FakeAsset: PhotoAssetLike, Equatable {
        let localIdentifier: String
        let creationDate: Date?
        let mediaType: PHAssetMediaType
    }

    /// The implementation the index replaced: filter the whole library per record.
    private func referenceNearest(_ log: LogEntry, assets: [FakeAsset], calendar: Calendar) -> FakeAsset? {
        let candidates = assets.filter { asset in
            log.mediaType == .video ? asset.mediaType == .video : asset.mediaType == .image
        }
        if let exact = candidates.first(where: { $0.creationDate == log.startedAt }) { return exact }
        return candidates.filter { asset in
            guard let creationDate = asset.creationDate else { return false }
            return calendar.isDate(creationDate, inSameDayAs: log.startedAt)
        }.min { first, second in
            guard let firstDate = first.creationDate, let secondDate = second.creationDate else { return false }
            return abs(firstDate.timeIntervalSince(log.startedAt)) < abs(secondDate.timeIntervalSince(log.startedAt))
        }
    }

    func testAssetIndexMatchesFilteringTheWholeLibrary() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let base = Date(timeIntervalSince1970: 1_757_000_000) // 2025-09-01 09:33 JST
        func at(_ offset: TimeInterval) -> Date { base.addingTimeInterval(offset) }

        let assets = [
            FakeAsset(localIdentifier: "image-exact", creationDate: at(0), mediaType: .image),
            FakeAsset(localIdentifier: "image-before", creationDate: at(-3_600), mediaType: .image),
            FakeAsset(localIdentifier: "image-after", creationDate: at(3_600), mediaType: .image),
            FakeAsset(localIdentifier: "image-tie-later", creationDate: at(600), mediaType: .image),
            FakeAsset(localIdentifier: "image-tie-earlier", creationDate: at(-600), mediaType: .image),
            FakeAsset(localIdentifier: "image-tomorrow", creationDate: at(20 * 3_600), mediaType: .image),
            FakeAsset(localIdentifier: "video-exact", creationDate: at(0), mediaType: .video),
            FakeAsset(localIdentifier: "video-near", creationDate: at(-120), mediaType: .video),
            FakeAsset(localIdentifier: "image-no-date", creationDate: nil, mediaType: .image),
        ]
        let index = PhotoAssetIndex(assets: assets, calendar: calendar)
        let logs = [at(0), at(120), at(-120), at(3_000), at(10 * 3_600), at(20 * 3_600), at(86_400)].map { date in
            LogEntry(id: "at-\(date.timeIntervalSince1970)", startedAt: date, mediaType: .photo, source: .location, updatedAt: date)
        } + [at(30), at(-30)].map { date in
            LogEntry(id: "video-\(date.timeIntervalSince1970)", startedAt: date, mediaType: .video, source: .location, updatedAt: date)
        }
        for log in logs {
            XCTAssertEqual(index.nearest(to: log)?.localIdentifier, referenceNearest(log, assets: assets, calendar: calendar)?.localIdentifier, "\(log.id)")
        }
    }
}
