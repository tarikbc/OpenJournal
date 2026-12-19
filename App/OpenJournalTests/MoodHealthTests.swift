import Foundation
import HealthKit
import OpenJournalCore
import Testing
@testable import OpenJournal

/// State of Mind in Apple Health: Apple's words map one to one to `MoodLabel` and `MoodAssociation`, the card shows
/// the day's daily mood (else its last momentary emotion), and a check-in is written as one `.dailyMood` sample.
/// Every test builds `HKStateOfMind` objects in memory or uses the demo writer: nothing reads or writes the iPhone's
/// Health data.
struct MoodHealthTests {
    private static let zone = TimeZone(identifier: "America/Sao_Paulo")!

    /// `hour:minute` on 19 December 2026 on the São Paulo clock.
    private static func at(_ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 19, hour: hour, minute: minute))
        else { preconditionFailure("not a time") }
        return date
    }

    private static func sample(
        _ kind: HKStateOfMind.Kind, at date: Date, valence: Double = 0.5, labels: [HKStateOfMind.Label] = [.calm],
        associations: [HKStateOfMind.Association] = []
    ) -> HKStateOfMind {
        HKStateOfMind(date: date, kind: kind, valence: valence, labels: labels, associations: associations)
    }

    /// Every word maps to Apple's and back to itself, and Apple's 38 labels and 18 associations are all covered (their
    /// raw values are 1 to 38 and 1 to 18).
    @Test func labelMappingIsTotal() {
        for label in MoodLabel.allCases {
            #expect(MoodLabel(healthKit: label.healthKit) == label)
        }
        #expect(Set(MoodLabel.allCases.map(\.healthKit.rawValue)) == Set(1...38))
        for rawValue in 1...38 {
            let healthKit = HKStateOfMind.Label(rawValue: rawValue)!
            #expect(MoodLabel(healthKit: healthKit)?.healthKit == healthKit)
        }

        for association in MoodAssociation.allCases {
            #expect(MoodAssociation(healthKit: association.healthKit) == association)
        }
        #expect(Set(MoodAssociation.allCases.map(\.healthKit.rawValue)) == Set(1...18))
        for rawValue in 1...18 {
            let healthKit = HKStateOfMind.Association(rawValue: rawValue)!
            #expect(MoodAssociation(healthKit: healthKit)?.healthKit == healthKit)
        }

        // By name: Apple's English words.
        #expect(MoodLabel.calm.healthKit == .calm)
        #expect(MoodLabel.indifferent.healthKit == .indifferent)
        #expect(MoodAssociation.selfCare.healthKit == .selfCare)
        #expect(MoodAssociation.currentEvents.healthKit == .currentEvents)
        #expect(MoodLabel(healthKit: HKStateOfMind.Label(rawValue: 999)!) == nil)
        #expect(MoodAssociation(healthKit: HKStateOfMind.Association(rawValue: 999)!) == nil)
    }

    /// The card reads State of Mind with the rest: its first load asks once more for it.
    @Test func readSetHasStateOfMind() {
        #expect(HealthKitReader.readTypes.contains(HKSampleType.stateOfMindType()))
    }

    /// Settings' "Save moods to Apple Health" asks only to write State of Mind: it never asks for the card's reads
    /// (Health access to read is asked only from the card).
    @Test func writeRequestAsksOnlyToShareStateOfMind() {
        #expect(HealthKitReader.writeShareTypes == [HKSampleType.stateOfMindType()])
        #expect(HealthKitReader.writeReadTypes.isEmpty)
    }

    /// The day's mood: its last daily mood, else its last momentary emotion; none without a sample.
    @Test func daysMoodPrefersTheDailyMood() {
        let early = Self.sample(.dailyMood, at: Self.at(9), labels: [.sad])
        let late = Self.sample(.dailyMood, at: Self.at(20), labels: [.happy])
        let emotion = Self.sample(.momentaryEmotion, at: Self.at(22), labels: [.stressed])
        #expect(HealthKitReader.dayMood([emotion, late, early]) === late)
        #expect(HealthKitReader.dayMood([late, early, emotion]) === late)

        let first = Self.sample(.momentaryEmotion, at: Self.at(10))
        #expect(HealthKitReader.dayMood([emotion, first]) === emotion)
        #expect(HealthKitReader.dayMood([]) == nil)
    }

    /// A sample reads as a check-in: the valence step of its value, and its words in order.
    @Test func sampleReadsAsCheckIn() {
        let sample = Self.sample(
            .dailyMood, at: Self.at(20), valence: 0.6, labels: [.calm, .grateful], associations: [.family, .work])
        #expect(
            HealthKitReader.checkIn(sample)
                == MoodCheckIn(valence: .pleasant, labels: [.calm, .grateful], associations: [.family, .work]))
        #expect(HealthKitReader.checkIn(sample).extra == Extra(kind: "mood", text: "Calm, Grateful · Family, Work"))

        let bare = Self.sample(.momentaryEmotion, at: Self.at(8), valence: -0.95, labels: [])
        #expect(HealthKitReader.checkIn(bare) == MoodCheckIn(valence: .veryUnpleasant))
    }

    /// The card's step is Apple's own classification of the sample (as the Health app shows it): Apple's seven
    /// classifications have the raw values of the steps, 1 to 7. Just under a bin's edge Apple and the step's bins can
    /// differ; the card follows Apple.
    @Test func valenceIsApplesClassification() {
        let pairs: [(HKStateOfMind.ValenceClassification, MoodValence)] = [
            (.veryUnpleasant, .veryUnpleasant), (.unpleasant, .unpleasant), (.slightlyUnpleasant, .slightlyUnpleasant),
            (.neutral, .neutral), (.slightlyPleasant, .slightlyPleasant), (.pleasant, .pleasant),
            (.veryPleasant, .veryPleasant),
        ]
        for (classification, step) in pairs {
            #expect(classification.rawValue == step.rawValue)
            #expect(MoodValence(rawValue: classification.rawValue) == step)
            // A sample at the step's value is that step.
            let sample = Self.sample(.dailyMood, at: Self.at(20), valence: step.value, labels: [])
            #expect(sample.valenceClassification == classification)
            #expect(HealthKitReader.checkIn(sample).valence == step)
        }

        // Just under the edge of Very Pleasant: Apple says Pleasant, the bins say Very Pleasant.
        let edge = 0.714_285_714_285_714_19
        let sample = Self.sample(.dailyMood, at: Self.at(20), valence: edge, labels: [])
        #expect(sample.valenceClassification == .pleasant)
        #expect(MoodValence(value: edge) == .veryPleasant)
        #expect(HealthKitReader.checkIn(sample).valence == .pleasant)
    }

    /// A check-in is written as one daily mood at `date`, with the step's value and Apple's words. Words that are not
    /// Apple's are not written to Health (they stay in the entry).
    @Test func checkInWritesOneDailyMood() {
        let checkIn = MoodCheckIn(
            valence: .slightlyPleasant, labels: [.calm, .hopeful], associations: [.work, .selfCare],
            otherLabels: ["Gratidão"], otherAssociations: ["Família"])
        let date = Self.at(20)

        let sample = HealthKitReader.sample(checkIn, at: date)

        #expect(sample.kind == .dailyMood)
        #expect(sample.startDate == date)
        #expect(sample.endDate == date)
        #expect(sample.valence == MoodValence.slightlyPleasant.value)
        #expect(sample.valenceClassification == .slightlyPleasant)
        #expect(sample.labels == [.calm, .hopeful])
        #expect(sample.associations == [.work, .selfCare])
        #expect(HealthKitReader.checkIn(sample) == MoodCheckIn(
            valence: .slightlyPleasant, labels: [.calm, .hopeful], associations: [.work, .selfCare]))
    }

    /// Health's sharing status for State of Mind, as the Settings switch needs it.
    @Test func writeStatusFollowsHealth() {
        #expect(HealthKitReader.writeStatus(.notDetermined) == .notAsked)
        #expect(HealthKitReader.writeStatus(.sharingDenied) == .denied)
        #expect(HealthKitReader.writeStatus(.sharingAuthorized) == .allowed)
    }

    /// The demo Health asks once, then records each write in memory (UI tests and screenshots); its copies share it.
    @Test func demoWriterRecordsWrites() async throws {
        let demo = DemoHealth()
        #expect(demo.writeStatus() == .notAsked)
        #expect(await demo.requestWrite() == .allowed)
        #expect(demo.writeStatus() == .allowed)

        let checkIn = MoodCheckIn(valence: .pleasant, labels: [.calm], associations: [.work])
        let copy = demo
        try await copy.save(checkIn, at: Self.at(20))

        #expect(demo.savedMoods.map(\.checkIn) == [checkIn])
        #expect(demo.savedMoods.map(\.date) == [Self.at(20)])
        #expect(DemoHealth().savedMoods.isEmpty)
    }
}
