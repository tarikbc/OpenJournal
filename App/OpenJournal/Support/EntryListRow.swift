import OpenJournalCore
import SwiftUI

/// One entry in a list (a search result, an entry of a place): the first photo or video (or a quiet tile), the title,
/// a footer line, and some text. Without a title, the text leads. At the largest text sizes the picture goes above the
/// text, and the text gets more lines.
struct EntryListRow: View {
    /// The first photo or video; nil shows a quiet tile with `tileSymbol`.
    let media: MediaRef?
    let tileSymbol: String
    let title: AttributedString?
    /// The date, and maybe a place (`footer(day:title:rest:)`). Empty: no footer line.
    let footer: String
    /// Empty: no text line.
    let text: AttributedString

    @Environment(\.dynamicTypeSize) private var typeSize
    /// The thumbnail grows with the text size, up to a limit.
    @ScaledMetric(relativeTo: .headline) private var scaledThumbnail: CGFloat = 56

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        let layout = isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            thumbnail(side: min(scaledThumbnail, 96))
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(isLarge ? 4 : 2)
                }
                if !footer.isEmpty {
                    Text(footer)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(isLarge ? 3 : 1)
                }
                if !text.characters.isEmpty {
                    Text(text)
                        .font(title == nil ? .body : .subheadline)
                        .foregroundStyle(title == nil ? .primary : .secondary)
                        .lineLimit(isLarge ? 8 : 3)
                }
            }
            .multilineTextAlignment(.leading)
        }
        .padding(.vertical, 2)
    }

    /// "16 December 2026 · Pinheiros market": the journal day in the iPhone's long style, then the parts of `rest` that
    /// are there. Without the date when the title is the day's default title (`EntryDay.isDateTitle`): it already says
    /// the date.
    static func footer(day: String, title: String?, rest: [String?] = [], locale: Locale = .current) -> String {
        let date = EntryDay.isDateTitle(title, of: day, locale: locale)
            ? nil : EntryDay.dateTitle(day, style: .long, locale: locale)
        return ([date] + rest).compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func thumbnail(side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Group {
            if let media {
                MediaImageView(ref: media, size: .thumbnail)
            } else {
                ZStack {
                    Rectangle().fill(Color(.tertiarySystemFill))
                    Image(systemName: tileSymbol)
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
    }
}
