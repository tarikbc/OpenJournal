import OpenJournalCore
import PhotosUI
import SwiftUI
import UIKit

/// What the editor uses besides the repository: the photo library and Immich (through the media layer), place search
/// and names, this iPhone's location, Today's photos, and the app's open-editor registration (`AppModel`).
@MainActor
struct EditorServices {
    var library: LibraryPhotos?
    /// Immich's checksum search (`ImmichMedia.endpoint`): a library photo that Immich has becomes an Immich link.
    var immichSearch: (any ImmichAssetSearch)?
    /// Immich's asset info (`ImmichMedia.endpoint`): the points of the entry's Immich photos for the Place sheet.
    var immichLookup: (any ImmichAssetLookup)?
    var placeNames: PlaceNames?
    var placeSearch: any PlaceSearching
    var location: any CurrentLocating
    /// Makes the Today's photos model for a day; nil hides the button.
    var makeTodayPhotos: ((String) -> TodayPhotosModel)?
    /// Makes the "Your day" card's model for a journal day; nil (or a nil model: locked, or the card is off) shows no
    /// card.
    var makeYourDay: ((String) -> YourDayModel?)?
    /// Writes a mood check-in for a journal day to Apple Health (check-in, "yyyy-MM-dd"); nil while Settings › Your
    /// day › "Save moods to Apple Health" is off.
    var saveMood: ((MoodCheckIn, String) async -> Void)?
    /// The templates of the Template menu (the open journal's; the lock empties it). Nil or empty: no menu.
    var templates: TemplatesModel?
    /// Makes the voice panel (`AppModel.makeVoicePanel`) that hands each finished phrase to the given insert; nil hides
    /// the microphone button.
    var makeVoicePanel: ((@escaping @MainActor (String) -> Void) -> VoicePanelModel?)?
    /// Apple's on-device model for the mood sheet's suggestion; nil: the sheet never suggests.
    var moodInferrer: (any MoodInferring)?
    /// Done saved the entry: the app may ask the model about it in the background and offer its mood on the timeline
    /// (`AppModel.offerMood(after:)`). Nil: no Done line.
    var offerMood: (@MainActor (EditorDraft) -> Void)?
    /// The mood sheet showed the model's mood for the entry with this id: Done offers no line for it
    /// (`AppModel.markMoodOffered`).
    var moodOffered: (@MainActor (UUID) -> Void)?
    /// The open editor's "Your day" card's stress level for a journal day ("yyyy-MM-dd"), nil when it has none for that
    /// day (`AppModel.cardStressLevel`): the mood sheet's suggestion reads it as context.
    var stressLevel: (@MainActor (String) -> StressLevel?)?

    /// Done: stops the voice panel and waits for its last phrase (also a stop that already runs), then saves the draft
    /// (`EditorDraft.finish`: a second Done meanwhile is ignored). Once it is saved, the app may offer a mood for it
    /// (`offerMood`: it never waits for the model), and the mood sheet's check-in of this editor (`moodToWrite`) goes
    /// to Apple Health when the user allows it, once. Only Done writes: the saves when the app leaves the foreground or
    /// locks, Cancel and Discard never do.
    func finish(_ draft: EditorDraft, voice: VoicePanelModel? = nil) async -> EditorDraft.FinishResult {
        let result = await draft.finish(after: { await voice?.stop() })
        guard result == .saved else { return result }
        offerMood?(draft)
        guard let saveMood, let checkIn = draft.takeMoodToWrite() else { return result }
        await saveMood(checkIn, EntryDay.string(from: draft.day))
        return result
    }

    /// The mood sheet for the editor's Mood button: the entry's mood. For an entry with no mood and enough text
    /// (`EditorDraft.moodSuggestionText`), while Apple Intelligence can run, a new check-in that asks the model and
    /// picks its mood; a model error gives no answer, and its text is never shown or kept. When the card has a stress
    /// level for the entry's day (`stressLevel`), the model reads it after the text, as one context line
    /// (`MoodSuggestionText.withStressContext`). Once the sheet showed the model's mood, the entry counts as offered
    /// (`moodOffered`), also when the user cancels the sheet. Otherwise an empty new check-in.
    func moodSheet(for draft: EditorDraft) -> MoodSheetModel {
        let mood = draft.mood
        guard mood == nil, let inferrer = moodInferrer, let entryText = draft.moodSuggestionText,
            inferrer.availability() == .available
        else { return MoodSheetModel(current: mood) }
        let text = MoodSuggestionText.withStressContext(entryText, level: stressLevel?(draft.journalDay))
        let id = draft.entryID
        let moodOffered = moodOffered
        return MoodSheetModel(
            current: nil, suggestion: { try? await inferrer.suggest(for: text) },
            onSuggestionShown: { moodOffered?(id) })
    }

    /// Cancel: dictation stops first, as Stop does (`stopWithoutWaiting`: the phrase that the transcriber still
    /// finishes goes in), then the draft says whether the editor closes at once or asks "Discard changes?" first.
    func cancel(_ draft: EditorDraft, voice: VoicePanelModel?) -> EditorDraft.CancelResult {
        voice?.stopWithoutWaiting()
        return draft.cancel()
    }

    /// Discard, after Cancel (`EditorDraft.discard`). It never writes to Apple Health.
    func discard(_ draft: EditorDraft) async -> EditorDraft.DiscardResult {
        await draft.discard()
    }
}

/// The editor (screen 3): Cancel, the journal day, Done; the photos and videos in a row (tap to view, drag or the
/// context menu to reorder, remove); the title; the places; the "Your day" card (`YourDayCard`); a small "Template"
/// menu (only while the entry is new and blank: `EditorDraft.canApplyTemplate`); the text as rich text (bullets, bold
/// and italic, stored as Markdown: `RichTextController`); the note "Encrypted on this iPhone", or the voice panel
/// (`VoicePanel`) while dictating; and a floating glass toolbar: Today's photos, the photo library, Place, Mood
/// (`MoodSheet`), Text style, and Dictate. (The Template menu is not in the toolbar: seven buttons do not fit a 375-pt
/// wide iPhone.)
///
/// It edits a draft that the app made and registered (`AppModel.openEditor`). The app saves that draft when it leaves
/// the foreground and before the device lock, and unregisters it when the editor's sheet is dismissed, never when a
/// viewer or sheet opens over the editor.
struct EditorView: View {
    let isNew: Bool
    let services: EditorServices
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let draft: EditorDraft
    @State private var editor = RichTextController()
    /// A new entry put the cursor in its text once (a viewer closing over the editor does not do it again).
    @State private var focusedOnOpen = false
    @State private var saveFailed = false
    @State private var confirmDiscard = false
    /// Discard could not undo what was stored while the editor was open: the entry changed on another device.
    @State private var discardKept = false
    @State private var showDayPicker = false
    @State private var todayPhotos: TodayPhotosModel?
    @State private var placePicker: PlacePickerModel?
    @State private var moodSheet: MoodSheetModel?
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var libraryProblem: LibraryAddResult?
    @State private var viewer: ViewerTarget?
    /// The "Your day" card's model, made once for this editor (`showYourDay`): nil when the card is off, the journal
    /// is locked, or after "Not now". The view holds it; the app keeps only a weak link to clear it when the sheet
    /// closes (`AppModel.editorClosed`) and at the lock.
    @State private var yourDay: YourDayModel?
    @State private var madeYourDay = false
    /// The card's stress tile opened its sheet (`StressDetailSheet`). The sheet reads the card's model, never a copy.
    @State private var showsStress = false
    /// The voice panel, made at the first tap on the microphone button (the permissions are asked then). The app keeps
    /// only a weak link to stop it at the lock and when the sheet closes.
    @State private var voice: VoicePanelModel?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case title }

    private struct ViewerTarget: Identifiable {
        let id = UUID()
        let media: [MediaRef]
        let index: Int
    }

    init(draft: EditorDraft, isNew: Bool, services: EditorServices, onSaved: @escaping () -> Void) {
        self.draft = draft
        self.isNew = isNew
        self.services = services
        self.onSaved = onSaved
    }

    var body: some View {
        @Bindable var draft = draft
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                if !draft.media.isEmpty || draft.addingFromLibrary > 0 {
                    mediaRow
                        .padding(.top, 12)
                }
                TextField("Title", text: $draft.title)
                    .font(.title.bold())
                    .focused($focus, equals: .title)
                    .submitLabel(.next)
                    .onSubmit { editor.focus() }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .accessibilityIdentifier("entryTitleField")
                if !draft.places.isEmpty {
                    placeChips
                        .padding(.top, 10)
                }
                if let yourDay, yourDay.choice != .off, yourDay.phase != .cleared {
                    YourDayCard(
                        model: yourDay, draft: draft,
                        onPrompt: { prompt in
                            draft.insertPrompt(prompt)
                            editor.focus()
                        },
                        onBullet: { bullet in draft.insertBullet(bullet) },
                        onHide: { self.yourDay = nil },
                        onStress: { showsStress = true }
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }
                templateMenu
                // A new entry's text starts with an empty bullet; the text view has the accessibility identifier
                // "entryBodyEditor".
                RichTextEditor(controller: editor, markdown: draft.text) { draft.text = $0 }
                    .overlay(alignment: .topLeading) {
                        if draft.text.isEmpty {
                            Text("Start writing…")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 15)
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(.systemBackground))
            .safeAreaBar(edge: .bottom) { bottomBar }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { topBar }
            .animation(.snappy, value: editor.isEditing)
            .animation(.snappy, value: draft.media)
            .animation(.snappy, value: draft.canApplyTemplate)
            .sheet(item: $todayPhotos) { model in
                TodayPhotosView(model: model) { selection in
                    draft.add(media: selection.media, places: selection.places)
                }
            }
            .sheet(item: $placePicker) { model in
                PlacePickerView(model: model) { place in draft.addPlace(place) }
            }
            .sheet(item: $moodSheet) { model in
                MoodSheet(model: model, onSave: { draft.setMood($0) }, onRemove: { draft.removeMood() })
            }
            .sheet(isPresented: $showsStress) {
                if let yourDay {
                    StressDetailSheet(model: yourDay, draft: draft)
                }
            }
            .fullScreenCover(item: $viewer) { target in
                MediaViewer(media: target.media, selection: target.index)
            }
            // A sheet or the full-screen viewer over the editor stops dictation, as Stop does: the microphone is never
            // on behind it.
            .onChange(of: isCovered) { _, covered in
                if covered { voice?.stopWithoutWaiting() }
            }
            .alert("Entry kept", isPresented: $discardKept) {
                Button("OK") { dismiss() }
            } message: {
                Text("It changed on another device since it was saved here, so its newest version stays.")
            }
            .alert("Could not save", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Your text is still here. Try again.")
            }
            .alert(libraryProblemTitle, isPresented: libraryProblemBinding, presenting: libraryProblem) { problem in
                if problem.noAccess {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                } else if problem.limited {
                    Button("Choose more photos") { Task { await LimitedLibraryPicker.present() } }
                }
                Button("OK", role: .cancel) {}
            } message: { problem in
                Text(Self.libraryProblemMessage(problem))
            }
            .onChange(of: pickerItems) { _, items in addPicked(items) }
            .onChange(of: draft.day) { _, day in
                guard let yourDay else { return }
                Task { await yourDay.setDay(EntryDay.string(from: day)) }
            }
            .task { await focusNewEntry() }
            .task { await showYourDay() }
        }
        // A swipe down must never drop typed text.
        .interactiveDismissDisabled(draft.asksBeforeClosing)
    }

    // MARK: Top bar

    @ToolbarContentBuilder private var topBar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button { cancel() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Cancel")
                .accessibilityIdentifier("cancelButton")
                .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                    // Done: waits for photos still being added, saves, and closes.
                    if draft.canFinish { Button("Keep changes") { done() } }
                    Button("Discard", role: .destructive) { discard() }
                    Button("Keep editing", role: .cancel) {}
                } message: {
                    if let note = Self.discardNote(
                        isNew: isNew, savedWhileOpen: draft.savedWhileOpen, addingPhotos: draft.addingFromLibrary > 0)
                    {
                        Text(note)
                    }
                }
        }
        ToolbarItem(placement: .principal) {
            Button { showDayPicker = true } label: {
                HStack(spacing: 6) {
                    Text(Self.dayTitle(draft.day))
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.bold))
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 4)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Entry day, \(Self.dayLongTitle(draft.day))")
            .accessibilityHint("Changes the day of this entry")
            .accessibilityIdentifier("entryDayButton")
            .popover(isPresented: $showDayPicker) { dayPicker }
        }
        ToolbarItem(placement: .confirmationAction) {
            // Done during "Adding photos" waits for them, then saves: the button shows that it waits.
            Button { done() } label: {
                if draft.isWaitingForPhotos {
                    ProgressView()
                } else {
                    Image(systemName: "checkmark")
                }
            }
            .buttonStyle(.glassProminent)
            // Not while the voice panel's stop waits for its last phrase.
            .disabled(!draft.canFinish || voice?.isFinishing == true)
            .accessibilityLabel("Done")
            .accessibilityValue(draft.isWaitingForPhotos ? "Adding photos" : "")
            .accessibilityIdentifier("doneButton")
        }
    }

    /// Any past journal day; the future is not offered.
    private var dayPicker: some View {
        DatePicker(
            "Day",
            selection: Binding(
                get: { draft.day },
                set: { date in
                    draft.pickDay(date)
                    showDayPicker = false
                }),
            in: ...Self.endOfDay(draft.latestDate), displayedComponents: .date
        )
        .datePickerStyle(.graphical)
        .labelsHidden()
        // The toolbar draws its items in one color; the calendar shows the app's accent.
        .tint(Color("AccentColor"))
        .padding()
        .frame(minWidth: 320)
        .presentationCompactAdaptation(.popover)
        .accessibilityIdentifier("entryDayPicker")
    }

    static func endOfDay(_ date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(bySettingHour: 23, minute: 59, second: 59, of: date) ?? date
    }

    /// "Tue, 16 Dec" (in the iPhone's language).
    static func dayTitle(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    static func dayLongTitle(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }

    // MARK: Media row

    /// Smaller while typing in the text, so more of the text shows above the keyboard.
    private var tileSide: CGFloat { editor.isEditing ? 56 : 112 }

    private var mediaRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.tiles(draft.media)) { tile in
                    mediaTile(tile.ref, index: tile.index)
                }
                if draft.addingFromLibrary > 0 {
                    ProgressView()
                        .frame(width: tileSide, height: tileSide)
                        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 8, style: .continuous))
                        .accessibilityLabel("Adding photos")
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollClipDisabled()
        .frame(height: tileSide)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.summary(media: draft.media, places: []))
        .accessibilityIdentifier("editorMediaRow")
    }

    private func mediaTile(_ ref: MediaRef, index: Int) -> some View {
        let count = draft.media.count
        let shape = Self.tileShape(index: index, count: count, side: tileSide)
        let compact = editor.isEditing
        return MediaImageView(ref: ref, size: .thumbnail)
            .frame(width: tileSide, height: tileSide)
            .clipShape(shape)
            .overlay(alignment: .bottomLeading) {
                if let badge = Self.badge(ref, compact: compact) {
                    HStack(spacing: 3) {
                        if ref.type == .video { Image(systemName: "play.fill").font(.system(size: 8)) }
                        if !badge.isEmpty { Text(badge) }
                    }
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(Color.black.opacity(0.85))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.72), in: .capsule)
                    .padding(compact ? 3 : 6)
                }
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    draft.removeMedia(at: index)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: compact ? 8 : 11, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .frame(width: compact ? 20 : 28, height: compact ? 20 : 28)
                        .glassEffect(.regular.tint(.white.opacity(0.4)).interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .padding(compact ? 3 : 6)
            }
            .contentShape(shape)
            .onTapGesture { viewer = ViewerTarget(media: draft.media, index: index) }
            .contextMenu {
                Button { draft.moveMedia(at: index, by: -1) } label: { Label("Move Left", systemImage: "arrow.left") }
                    .disabled(!draft.canMoveMedia(at: index, by: -1))
                Button { draft.moveMedia(at: index, by: 1) } label: { Label("Move Right", systemImage: "arrow.right") }
                    .disabled(!draft.canMoveMedia(at: index, by: 1))
                Button(role: .destructive) { draft.removeMedia(at: index) } label: {
                    Label("Remove", systemImage: "trash")
                }
            }
            .draggable(draft.dragToken(forMediaAt: index)) {
                MediaImageView(ref: ref, size: .thumbnail)
                    .frame(width: 72, height: 72)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
            }
            .dropDestination(for: String.self) { tokens, _ in
                guard let token = tokens.first, let source = draft.mediaIndex(forDragToken: token) else { return }
                draft.moveMedia(from: source, to: index)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.tileLabel(ref, index: index, count: count))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens it full screen")
            .accessibilityAction(named: "Remove") { draft.removeMedia(at: index) }
            .accessibilityAction(named: "Move left") { draft.moveMedia(at: index, by: -1) }
            .accessibilityAction(named: "Move right") { draft.moveMedia(at: index, by: 1) }
            .accessibilityIdentifier("editorMediaTile")
    }

    /// One tile of the media row.
    struct MediaTile: Identifiable {
        /// Position and link: an entry can hold the same link twice, and each tile stays its own.
        struct ID: Hashable {
            let index: Int
            let link: MediaLink
        }

        let index: Int
        let ref: MediaRef
        var id: ID { ID(index: index, link: ref.link) }
    }

    static func tiles(_ media: [MediaRef]) -> [MediaTile] {
        media.enumerated().map { MediaTile(index: $0.offset, ref: $0.element) }
    }

    /// The row's outer corners are round like a card; the inner ones are small.
    static func tileShape(index: Int, count: Int, side: CGFloat) -> UnevenRoundedRectangle {
        let big = (side * 0.23).rounded()
        let small = (side * 0.07).rounded()
        let first = index == 0
        let last = index == count - 1
        return UnevenRoundedRectangle(
            topLeadingRadius: first ? big : small, bottomLeadingRadius: first ? big : small,
            bottomTrailingRadius: last ? big : small, topTrailingRadius: last ? big : small, style: .continuous)
    }

    /// "On iPhone" for a photo still only on this iPhone, an empty badge (the play symbol) for a video; nil otherwise.
    static func badge(_ ref: MediaRef, compact: Bool) -> String? {
        if case .pending = ref.link { return compact ? nil : MediaImageModel.onIPhoneText }
        return ref.type == .video ? "" : nil
    }

    static func tileLabel(_ ref: MediaRef, index: Int, count: Int) -> String {
        let kind =
            switch ref.type {
            case .photo: "Photo"
            case .video: "Video"
            case .livePhoto: "Live Photo"
            }
        var parts = ["\(kind) \(index + 1) of \(count)"]
        if case .pending = ref.link { parts.append("still on this iPhone") }
        return parts.joined(separator: ", ")
    }

    /// "3 photos · 1 video · 1 place".
    static func summary(media: [MediaRef], places: [Place]) -> String {
        let videos = media.filter { $0.type == .video }.count
        let photos = media.count - videos
        return [
            photos > 0 ? TodayPhotosModel.plural(photos, "photo") : nil,
            videos > 0 ? TodayPhotosModel.plural(videos, "video") : nil,
            places.isEmpty ? nil : TodayPhotosModel.plural(places.count, "place"),
        ].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Places

    private var placeChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(draft.places, id: \.self) { place in
                    HStack(spacing: 6) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(place.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Button { draft.removePlace(place) } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove place \(place.name)")
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .padding(.vertical, 5)
                    .background(Color(.secondarySystemBackground), in: .capsule)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("editorPlaceChip")
                }
            }
            .padding(.horizontal, 20)
        }
        .scrollClipDisabled()
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if let voice, voice.state != .idle {
                VoicePanel(model: voice)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if focus == nil && !editor.isEditing {
                Label("Encrypted on this iPhone. Syncs when online.", systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .accessibilityIdentifier("editorEncryptedNote")
            }
            toolbar
        }
        .padding(.bottom, 6)
        .animation(.snappy, value: voice?.state)
    }

    private var toolbar: some View {
        GlassEffectContainer {
            HStack(spacing: 4) {
                if let makeTodayPhotos = services.makeTodayPhotos {
                    Button {
                        todayPhotos = makeTodayPhotos(EntryDay.string(from: draft.day))
                    } label: {
                        ToolIcon(systemImage: "sun.max")
                            .foregroundStyle(Color.accentColor)
                            .background(Color.accentColor.opacity(0.14), in: .circle)
                    }
                    .accessibilityLabel("Today's photos")
                    .accessibilityIdentifier("editorTodayPhotosButton")
                }
                if services.library != nil {
                    PhotosPicker(
                        selection: $pickerItems, maxSelectionCount: 30, selectionBehavior: .ordered,
                        matching: .any(of: [.images, .videos, .livePhotos]), preferredItemEncoding: .current,
                        photoLibrary: .shared()
                    ) {
                        ToolIcon(systemImage: "photo.on.rectangle")
                    }
                    .accessibilityLabel("Photo library")
                    .accessibilityIdentifier("editorPhotoLibraryButton")
                }
                Button { openPlacePicker() } label: { ToolIcon(systemImage: "mappin.and.ellipse") }
                    .accessibilityLabel("Add place")
                    .accessibilityIdentifier("editorPlaceButton")
                moodButton
                Menu {
                    ForEach(TextStyle.allCases, id: \.self) { style in
                        Toggle(isOn: styleBinding(style)) {
                            Label(style.title, systemImage: style.systemImage)
                        }
                        .accessibilityIdentifier("textStyle-\(style.rawValue)")
                    }
                } label: {
                    ToolIcon(systemImage: "textformat")
                }
                .menuOrder(.fixed)
                .accessibilityLabel("Text style")
                .accessibilityIdentifier("editorTextStyleButton")
                voiceButton
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .padding(4)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    // MARK: Mood

    /// Opens the mood sheet on the entry's mood, or a new check-in that may suggest one (`EditorServices.moodSheet`).
    /// Without a mood the face is an outline, with one it is filled (`MoodIcon`), and the value is the mood text.
    private var moodButton: some View {
        let mood = draft.mood
        return Button { moodSheet = services.moodSheet(for: draft) } label: {
            MoodIcon(hasMood: mood != nil)
        }
        .accessibilityLabel("Mood")
        .accessibilityValue(mood?.extra.text ?? "")
        .accessibilityIdentifier("editorMoodButton")
    }

    // MARK: Template

    /// A small "Template" capsule above the text with the templates by name, while the entry is new and blank: a
    /// choice replaces the starting text (the title stays the day's). Typed text, a typed title, a photo, a place or an
    /// extra hides it.
    @ViewBuilder private var templateMenu: some View {
        if draft.canApplyTemplate, let templates = services.templates?.templates, !templates.isEmpty {
            Menu {
                ForEach(templates) { template in
                    Button(template.name) { draft.applyTemplate(template) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Template")
                        .font(.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemBackground), in: .capsule)
            }
            .menuOrder(.fixed)
            .accessibilityLabel("Template")
            .accessibilityIdentifier("editorTemplateButton")
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .transition(.opacity)
        }
    }

    // MARK: Voice

    /// Dictate: the voice panel starts listening at the cursor, or stops. Only with a transcriber.
    @ViewBuilder private var voiceButton: some View {
        if services.makeVoicePanel != nil {
            let listening = voice?.isListening == true
            Button { toggleVoice() } label: {
                ToolIcon(systemImage: listening ? "mic.fill" : "mic")
                    .foregroundStyle(listening ? Color.accentColor : Color.primary)
            }
            .accessibilityLabel("Dictate")
            .accessibilityValue(listening ? "Listening" : "")
            .accessibilityIdentifier("editorVoiceButton")
        }
    }

    /// The first tap makes the panel (again after the app closed it); each finished phrase goes in at the text view's
    /// cursor (`insertPhrase`), as an edit with undo.
    private func toggleVoice() {
        if voice == nil || voice?.isClosed == true {
            voice = services.makeVoicePanel?({ [editor] phrase in editor.insertPhrase(phrase) })
        }
        guard let voice else { return }
        Task { await voice.toggle() }
    }

    // MARK: Text style

    /// On when the selection (or the cursor's word or line) has the style; a change applies it in the text view.
    private func styleBinding(_ style: TextStyle) -> Binding<Bool> {
        Binding(
            get: { editor.activeStyles.contains(style) },
            set: { _ in editor.toggle(style) })
    }

    // MARK: Actions

    private func openPlacePicker() {
        placePicker = PlacePickerModel(
            media: draft.media, chosen: draft.places, search: services.placeSearch, location: services.location,
            placeNames: services.placeNames,
            photoPoints: PhotoPoints(library: services.library, immich: services.immichLookup))
    }

    private func addPicked(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        pickerItems = []
        let identifiers = items.compactMap(\.itemIdentifier)
        let unreadable = items.count - identifiers.count
        guard let library = services.library else { return }
        let immich = services.immichSearch
        Task {
            var result = await draft.addFromLibrary(identifiers, library: library, immich: immich)
            result.failed += unreadable
            if result.failed > 0 { libraryProblem = result }
        }
    }

    private var libraryProblemBinding: Binding<Bool> {
        Binding(get: { libraryProblem != nil }, set: { if !$0 { libraryProblem = nil } })
    }

    private var libraryProblemTitle: String {
        guard let problem = libraryProblem else { return "" }
        if problem.noAccess { return "OpenJournal cannot read your photos" }
        return problem.failed == 1 ? "Could not add 1 photo" : "Could not add \(problem.failed) photos"
    }

    static func libraryProblemMessage(_ problem: LibraryAddResult) -> String {
        if problem.noAccess {
            return "Allow access to Photos in Settings to add photos from the library. OpenJournal never uploads them."
        }
        if problem.limited {
            return "OpenJournal sees only the photos you chose. Choose more photos, then add them again."
        }
        return "They could not be read on this iPhone. Try again."
    }

    /// A new entry opens ready for the first topic: the cursor at the end of its starting text (after Topics' empty
    /// bullet), the keyboard up. An entry that is opened to read or edit does not take the focus.
    private func focusNewEntry() async {
        guard isNew, !focusedOnOpen, draft.isTextBlank else { return }
        focusedOnOpen = true
        await editor.focusWhenShown()
    }

    /// Makes the "Your day" card once for this editor, then reads its day when it shows open. Nothing is read while it
    /// is collapsed, before "Show my day", or when its day is already read; a load that runs is joined. Shown again
    /// (after the full-screen viewer), a load that the viewer cancelled starts again.
    private func showYourDay() async {
        if !madeYourDay {
            madeYourDay = true
            yourDay = services.makeYourDay?(EntryDay.string(from: draft.day))
        }
        guard let yourDay, yourDay.phase != .ready else { return }
        await yourDay.load()
    }

    /// Today's photos, the place picker, the mood sheet, the stress sheet or the full-screen viewer is open over the
    /// editor.
    private var isCovered: Bool {
        todayPhotos != nil || placePicker != nil || moodSheet != nil || showsStress || viewer != nil
    }

    /// Dictation stops before "Discard changes?" shows (`EditorServices.cancel`).
    private func cancel() {
        switch services.cancel(draft, voice: voice) {
        case .close: dismiss()
        case .askToDiscard: confirmDiscard = true
        }
    }

    /// What Discard also undoes, when the editor saved while it was open (the app left the foreground).
    /// What Discard also undoes, when the editor saved while it was open (the app left the foreground), and that
    /// photos are still being added (Discard drops them).
    static func discardNote(isNew: Bool, savedWhileOpen: Bool, addingPhotos: Bool = false) -> String? {
        let saved: String? =
            !savedWhileOpen
            ? nil
            : isNew
                ? "This entry was saved when you left the app. Discard deletes it."
                : "Changes were saved when you left the app. Discard puts the entry back as it was."
        let note = [saved, addingPhotos ? "Photos are still being added." : nil].compactMap { $0 }
        return note.isEmpty ? nil : note.joined(separator: " ")
    }

    private func discard() {
        Task {
            switch await services.discard(draft) {
            case .discarded: dismiss()
            case .kept: discardKept = true
            }
        }
    }

    private func done() {
        Task {
            // The words said just before Done go in first.
            switch await services.finish(draft, voice: voice) {
            case .saved:
                dismiss()
                onSaved()
            case .failed:
                saveFailed = true
            case .ignored:
                break
            }
        }
    }
}

/// The mood button's face: the outline without a mood, filled with one. The face symbols follow the appearance where
/// they draw: in light mode "face.smiling" is the outline and "face.smiling.inverse" the filled face, in dark mode the
/// other way round.
private struct MoodIcon: View {
    let hasMood: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let outline = colorScheme == .dark ? "face.smiling.inverse" : "face.smiling"
        let filled = colorScheme == .dark ? "face.smiling" : "face.smiling.inverse"
        ToolIcon(systemImage: hasMood ? filled : outline)
    }
}

/// A round button face of the editor's toolbar.
private struct ToolIcon: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.title3)
            .frame(width: 52, height: 52)
            .contentShape(.circle)
    }
}
