import OpenJournalCore
import SwiftUI

/// Search (screen 7): the filter chips, the matching places, and the matching entries by month, newest first, with the
/// matched words marked. It takes the place of the timeline's cards while the search is open. A place searches for
/// that place; a row opens the reading view. Everything shown comes from `SearchModel`, in memory only: no text here
/// can be selected or copied.
struct SearchResultsView: View {
    let model: SearchModel

    static let privacyNote = "Search runs on this iPhone only."

    /// The marked words: the accent (#5B4BDB) in light mode; in dark mode a lighter tint of it, which reads at 6.4:1
    /// on the dark rows (the accent itself gives 2.8:1).
    static let markColor = Color(
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0x9E / 255, green: 0x95 / 255, blue: 0xEA / 255, alpha: 1)
                : UIColor(red: 0x5B / 255, green: 0x4B / 255, blue: 0xDB / 255, alpha: 1)
        })

    var body: some View {
        let results = model.results
        List {
            if results.isEmpty {
                Section { emptyState }
                    .listRowBackground(Color.clear)
            }
            if !results.places.isEmpty {
                Section("Places") {
                    ForEach(results.places) { place in
                        Button { model.query = place.name } label: { PlaceMatchRow(place: place) }
                            .accessibilityIdentifier("searchPlaceRow")
                    }
                }
            }
            ForEach(results.months) { month in
                Section(Timeline.monthTitle(month.month)) {
                    ForEach(month.hits) { hit in
                        NavigationLink(value: TimelineRoute.entry(hit.id)) { SearchHitRow(hit: hit) }
                            .accessibilityIdentifier("searchResultRow")
                    }
                }
            }
            Section {
            } footer: {
                Label(Self.privacyNote, systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("searchPrivacyNote")
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.immediately)
        .safeAreaBar(edge: .top) { SearchChips(model: model) }
        .accessibilityIdentifier("searchResults")
    }

    @ViewBuilder private var emptyState: some View {
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isSearching {
            // "No results" only once the search for these words has ended.
            Color.clear.frame(height: 1)
        } else if !query.isEmpty {
            ContentUnavailableView(
                "No results for “\(query)”", systemImage: "magnifyingglass",
                description: Text("Check the spelling, or try fewer words."))
        } else if model.isActive {
            ContentUnavailableView("No entries", systemImage: "line.3.horizontal.decrease")
        } else {
            ContentUnavailableView(
                "Search your journal", systemImage: "magnifyingglass",
                description: Text("Titles, text and places. Accents and capitals do not matter."))
        }
    }

    /// The text with its marks in bold and the mark color.
    static func attributed(_ text: HighlightedText) -> AttributedString {
        var result = AttributedString()
        var cursor = text.text.startIndex
        for mark in text.marks where mark.lowerBound >= cursor && mark.upperBound <= text.text.endIndex {
            result += AttributedString(String(text.text[cursor..<mark.lowerBound]))
            var marked = AttributedString(String(text.text[mark]))
            marked.inlinePresentationIntent = .stronglyEmphasized
            marked.foregroundColor = markColor
            result += marked
            cursor = mark.upperBound
        }
        result += AttributedString(String(text.text[cursor...]))
        return result
    }
}

/// The filter chips: All, With photos, Places, and one per year with entries. "All" turns every filter off; a year
/// chip picks that year, or turns it off again.
struct SearchChips: View {
    let model: SearchModel

    var body: some View {
        let filter = model.filter
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                GlassChip("All", identifier: "searchChip-all", isOn: filter.isEmpty) { model.filter = SearchFilter() }
                GlassChip("With photos", identifier: "searchChip-photos", isOn: filter.withPhotos) {
                    model.filter.withPhotos.toggle()
                }
                GlassChip("Places", identifier: "searchChip-places", isOn: filter.withPlaces) {
                    model.filter.withPlaces.toggle()
                }
                ForEach(model.years, id: \.self) { year in
                    GlassChip(String(year), identifier: "searchChip-\(year)", isOn: filter.year == year) {
                        model.filter.year = filter.year == year ? nil : year
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
    }
}

/// A place whose name has every word: a tap searches for it.
private struct PlaceMatchRow: View {
    let place: PlaceMatch

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "mappin.and.ellipse")
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
                .accessibilityHidden(true)
            Text(place.name)
                .foregroundStyle(Color.primary)
            Spacer(minLength: 8)
            Text(place.entryCount == 1 ? "1 entry" : "\(place.entryCount) entries")
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
                .monospacedDigit()
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Searches for this place")
    }
}

/// One matching entry (`EntryListRow`): the first photo or video (or a quiet tile), the marked title, the date and the
/// first place, and the marked part of the text.
struct SearchHitRow: View {
    let hit: SearchHit

    var body: some View {
        EntryListRow(
            media: hit.firstMedia, tileSymbol: hit.placeNames.isEmpty ? "text.alignleft" : "mappin.and.ellipse",
            title: hit.title.map(SearchResultsView.attributed), footer: footer,
            text: SearchResultsView.attributed(hit.snippet))
    }

    /// "16 December 2026 · Pinheiros market" (the journal day in the iPhone's language).
    private var footer: String {
        [EntryDay.dateTitle(hit.day, style: .long), hit.placeNames.first].compactMap { $0 }.joined(separator: " · ")
    }
}
