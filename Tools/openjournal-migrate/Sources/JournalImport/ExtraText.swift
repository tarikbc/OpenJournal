import AppleJournalExport
import Foundation
import OpenJournalCore

/// The one-line `Extra` of a workout, activity, music, contact or state of mind item (plan
/// Decision 2). Parts join with " · "; empty parts are skipped.
///
/// | Kind | Extra kind | Parts |
/// |---|---|---|
/// | `workoutIcon`, `workoutRoute` | `workout` | type (else "Workout"), distance, duration |
/// | the same, a group workout | `workout` | "<n> workouts", the total duration |
/// | `motionActivity` | `activity` | localized activity name (else the activity type), "<steps> steps" |
/// | `music` | `music` | song, artist, album |
/// | `contact` | `contact` | name |
/// | `stateOfMind` | `mood` | labels, associations |
public enum ExtraText {
    /// The extra, or nil when the kind is not one of these or every part read from the details is
    /// empty (the "Workout" default alone is not a detail).
    public static func extra(kind: AssetKind, details: AssetDetails) -> Extra? {
        switch kind {
        case .workoutIcon, .workoutRoute:
            if let count = details.numberOfWorkouts, count > 0 {
                let total = duration(details.totalGroupWorkoutDuration ?? details.duration)
                let label = AssetDetails.numberText(Double(count)) + (count == 1 ? " workout" : " workouts")
                return make("workout", [label, total])
            }
            let type = clean(details.type)
            let read = [type, clean(details.distance), duration(details.duration)]
            guard read.contains(where: { $0 != nil }) else { return nil }
            return make("workout", [type ?? "Workout", read[1], read[2]])
        case .motionActivity:
            let name = clean(details.localizedActivityName) ?? clean(details.activityType)
            return make("activity", [name, clean(details.steps).map { $0 + " steps" }])
        case .music:
            return make("music", [clean(details.song), clean(details.artistName), clean(details.albumName)])
        case .contact:
            return make("contact", [clean(details.name)])
        case .stateOfMind:
            return make("mood", [clean(details.labels), clean(details.associations)])
        case .photo, .livePhoto, .video, .thirdPartyMedia, .audio, .multiPinMap, .genericMap, .link, .unknown:
            return nil
        }
    }

    /// The kinds `extra(kind:details:)` makes an extra for.
    static func makesExtra(_ kind: AssetKind) -> Bool {
        switch kind {
        case .workoutIcon, .workoutRoute, .motionActivity, .music, .contact, .stateOfMind: return true
        default: return false
        }
    }

    private static func make(_ kind: String, _ parts: [String?]) -> Extra? {
        let kept = parts.compactMap { $0 }
        return kept.isEmpty ? nil : Extra(kind: kind, text: kept.joined(separator: " · "))
    }

    /// The text on one line and trimmed; nil when nothing is left.
    static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return line.isEmpty ? nil : line
    }

    /// Whole minutes, rounded, at least 1 for any positive time: under 60 → "N min", else "H h"
    /// plus " M min" when M > 0. Nil for zero, a negative time, NaN or more than about 31 years.
    static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0, seconds < 1e9 else { return nil }
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest > 0 ? "\(hours) h \(rest) min" : "\(hours) h"
    }
}
