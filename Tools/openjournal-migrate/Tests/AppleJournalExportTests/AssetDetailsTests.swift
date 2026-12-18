import Foundation
import Testing

@testable import AppleJournalExport

/// A temporary export root whose `Resources` holds `files` (name -> text).
private func makeRoot(_ files: [String: String]) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("oj-details-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
    for (name, text) in files {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }
    return root
}

private func details(_ json: String, kind: AssetKind = .workoutIcon) throws -> AssetDetails? {
    let root = try makeRoot(["Resources/A1.json": json])
    defer { try? FileManager.default.removeItem(at: root) }
    return AssetDetails.read(ExportAsset(id: "A1", kind: kind, file: nil, sidecar: nil), root: root)
}

@Suite struct AssetDetailsTests {
    @Test func readsWorkoutFields() throws {
        let d = try #require(
            try details(
                #"{"type": "Outdoor Walk", "distance": "2.1 km", "duration": 2040, "calories": 120,"#
                    + #" "caloriesBurnt": "120 kcal", "startTime": 787000000, "endTime": 787002040}"#))
        #expect(d.type == "Outdoor Walk")
        #expect(d.distance == "2.1 km")
        #expect(d.duration == 2040)
        #expect(d.numberOfWorkouts == nil)
        #expect(d.song == nil)
    }

    @Test func readsGroupWorkout() throws {
        let d = try #require(
            try details(#"{"numberOfWorkouts": 2, "totalGroupWorkoutDuration": 3600.5, "workouts": []}"#))
        #expect(d.numberOfWorkouts == 2)
        #expect(d.totalGroupWorkoutDuration == 3600.5)
        #expect(d.type == nil)
    }

    @Test func stepsAsNumberOrText() throws {
        let text = try #require(
            try details(
                #"{"activityType": "walking", "localizedActivityName": "Walking", "steps": "5120"}"#,
                kind: .motionActivity))
        #expect(text.activityType == "walking")
        #expect(text.localizedActivityName == "Walking")
        #expect(text.steps == "5,120")
        #expect(try details(#"{"steps": 5120}"#)?.steps == "5,120")
        #expect(try details(#"{"steps": 1234567}"#)?.steps == "1,234,567")
        #expect(try details(#"{"steps": 812}"#)?.steps == "812")
        #expect(try details(#"{"steps": " 42 "}"#)?.steps == "42")
        #expect(try details(#"{"steps": "about 5k"}"#)?.steps == "about 5k")
        #expect(try details(#"{"steps": true}"#)?.steps == nil)
    }

    @Test func numberTextUsesFixedGrouping() {
        #expect(AssetDetails.numberText(5120) == "5,120")
        #expect(AssetDetails.numberText(1_234_567) == "1,234,567")
        #expect(AssetDetails.numberText(999) == "999")
        #expect(AssetDetails.numberText(12.5) == "12.5")
        #expect(AssetDetails.numberText(-2000) == "-2,000")
    }

    @Test func readsMusicContactMood() throws {
        let music = try #require(
            try details(
                #"{"song": "Song", "artistName": "Artist", "albumName": "Album", "startTime": 1}"#,
                kind: .music))
        #expect(music.song == "Song")
        #expect(music.artistName == "Artist")
        #expect(music.albumName == "Album")
        #expect(try details(#"{"name": "Ana"}"#, kind: .contact)?.name == "Ana")
        let mood = try #require(try details(#"{"labels": "Calm", "associations": "Work"}"#, kind: .stateOfMind))
        #expect(mood.labels == "Calm")
        #expect(mood.associations == "Work")
    }

    @Test func badFieldKeepsOthers() throws {
        let d = try #require(try details(#"{"type": "Walk", "duration": "x", "numberOfWorkouts": "two"}"#))
        #expect(d.type == "Walk")
        #expect(d.duration == nil)
        #expect(d.numberOfWorkouts == nil)
        #expect(d == AssetDetails(type: "Walk"))
    }

    @Test func fallsBackToFileBaseName() throws {
        let root = try makeRoot([
            "Resources/GRID-1.json": "[1, 2]",
            "Resources/FILE-1.json": #"{"name": "From file"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = ExportAsset(id: "GRID-1", kind: .contact, file: "Resources/FILE-1.png", sidecar: nil)
        #expect(AssetDetails.read(asset, root: root)?.name == "From file")
        let idFirst = try makeRoot([
            "Resources/GRID-1.json": #"{"name": "From id"}"#,
            "Resources/FILE-1.json": #"{"name": "From file"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: idFirst) }
        #expect(AssetDetails.read(asset, root: idFirst)?.name == "From id")
    }

    @Test func noSidecarIsNil() throws {
        let root = try makeRoot(["Resources/LIST.json": "[]", "Resources/BROKEN.json": "{"])
        defer { try? FileManager.default.removeItem(at: root) }
        for id in ["NONE", "LIST", "BROKEN"] {
            #expect(AssetDetails.read(ExportAsset(id: id, kind: .music, file: nil, sidecar: nil), root: root) == nil)
        }
    }

    @Test func idCannotLeaveResources() throws {
        // The id is cut to its last path component, as in the parser's own lookup.
        let root = try makeRoot(["secret.json": #"{"name": "outside"}"#])
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = ExportAsset(id: "../secret", kind: .contact, file: nil, sidecar: nil)
        #expect(AssetDetails.read(asset, root: root) == nil)
        try Data(#"{"name": "inside"}"#.utf8).write(to: root.appendingPathComponent("Resources/secret.json"))
        #expect(AssetDetails.read(asset, root: root)?.name == "inside")
    }
}
