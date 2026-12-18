import AppleJournalExport
import CryptoKit
import Foundation

/// Writes `<out>/report.html`: one self-contained page to check the matches and decide the
/// review items. Pictures are local files under `<out>/thumbs/`; the page loads nothing
/// from the network, and its Content-Security-Policy forbids it. Each build gives the page and
/// `matches.json` a new report id; the page keeps its choices in the browser under that id and
/// saves them as `decisions.json` with the SHA-256 of `matches.json`.
public struct ReportWriter: Sendable {
    public let out: URL
    public let exportRoot: URL
    /// The comparer's cache folder (`<out>/cache`), where the Immich thumbnails are.
    public let cache: URL
    /// The thresholds the results were made with: a time match above `acceptDistance` is listed
    /// under "Check".
    public let config: MatcherConfig

    static let thumbPixels = 320
    static let workers = 4

    public init(out: URL, exportRoot: URL, cache: URL, config: MatcherConfig = MatcherConfig()) {
        self.out = out
        self.exportRoot = exportRoot
        self.cache = cache
        self.config = config
    }

    /// The automatic matches most worth a look: picture-only matches, and lone time matches
    /// whose pictures differ more than `acceptDistance`.
    func needsCheck(_ r: MatchResult) -> Bool {
        guard r.status == .matched else { return false }
        switch r.method {
        case .picture?: return true
        // A shifted time is as strong as an exact one.
        case .time?, .timeShifted?: return (r.distance ?? 0) > config.acceptDistance
        default: return false
        }
    }

    /// Writes the page for the entries that have results, and returns its URL. Needs the
    /// `matches.json` of the run in `out`: it gets the page's report id.
    public func write(entries: [ExportEntry], results: [MatchResult], parseIssues: Int)
        async throws -> URL
    {
        try FileManager.default.createDirectory(
            at: out.appendingPathComponent("thumbs"), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let byKey = MatchStore.index(results)
        var rows: [Row] = []
        for entry in entries {
            // Each key once: the first asset with a key is the one matched.
            var used = Set<String>()
            let items = entry.assets.compactMap { asset in
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                return used.insert(key).inserted
                    ? byKey[key].map { (asset: asset, result: $0) } : nil
            }
            if !items.isEmpty { rows.append(Row(entry: entry, items: items)) }
        }

        var files: [String] = []
        var seenFiles = Set<String>()
        var ids: [String] = []
        var seenIds = Set<String>()
        for row in rows {
            for item in row.items {
                if let f = item.asset.file, seenFiles.insert(f).inserted { files.append(f) }
                for id in [item.result.immichAssetId].compactMap({ $0 }) + item.result.candidates
                where seenIds.insert(id).inserted {
                    ids.append(id)
                }
            }
        }
        let pictures = Pictures(
            export: await exportThumbnails(files), immich: immichThumbnails(ids))

        let stamp = try MatchStore.stampReport(out: out)
        let url = out.appendingPathComponent("report.html")
        try Data(page(rows, pictures: pictures, parseIssues: parseIssues, stamp: stamp).utf8)
            .write(to: url, options: .atomic)
        return url
    }

    struct Row {
        let entry: ExportEntry
        let items: [(asset: ExportAsset, result: MatchResult)]
    }

    struct Pictures {
        /// Export file (relative to the root) -> page-relative thumbnail path.
        let export: [String: String]
        /// Immich id -> page-relative thumbnail path.
        let immich: [String: String]
    }

    // MARK: Pictures

    /// JPEG thumbnails of the export files, at most 320 px, made 4 at a time. A thumbnail
    /// that exists from an earlier run is kept.
    private func exportThumbnails(_ files: [String]) async -> [String: String] {
        var done: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            var next = 0
            func add() {
                guard next < files.count else { return }
                let file = files[next]
                next += 1
                group.addTask { (file, await self.exportThumbnail(file)) }
            }
            for _ in 0..<Self.workers { add() }
            for await (file, path) in group {
                if let path { done[file] = path }
                add()
            }
        }
        return done
    }

    /// The page-relative path of an export file's thumbnail.
    /// The name changes with the file's size and modification time.
    static func exportThumbnailPath(root: URL, file: String) -> String {
        let key = FileStamp.key(root.appendingPathComponent(file), name: file)
        return "thumbs/e-\(key.prefix(32)).jpg"
    }

    private func exportThumbnail(_ file: String) async -> String? {
        let path = Self.exportThumbnailPath(root: exportRoot, file: file)
        let target = out.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: target.path) { return path }
        guard
            let image = try? await MediaFrames.picture(
                of: exportRoot.appendingPathComponent(file), maxPixel: Self.thumbPixels),
            let data = MediaFrames.jpeg(image),
            (try? data.write(to: target, options: .atomic)) != nil
        else { return nil }
        return path
    }

    /// Copies the cached Immich thumbnails. An id without one gets a placeholder on the page.
    private func immichThumbnails(_ ids: [String]) -> [String: String] {
        let fm = FileManager.default
        var done: [String: String] = [:]
        for id in ids {
            let path = "thumbs/i-\(VisionComparer.fileName(id)).jpg"
            let target = out.appendingPathComponent(path)
            if fm.fileExists(atPath: target.path) {
                done[id] = path
                continue
            }
            let source = VisionComparer.thumbnailFile(cache: cache, immichAssetId: id)
            if fm.fileExists(atPath: source.path), (try? fm.copyItem(at: source, to: target)) != nil {
                done[id] = path
            }
        }
        return done
    }

    // MARK: Page

    /// For a time match across time zones: the whole hours between the two clocks.
    static func shifted(_ seconds: TimeInterval) -> String {
        "same second, \(Int((seconds / 3600).rounded())) h shifted"
    }

    /// How far apart the journal photo and the Immich asset were taken.
    static func apart(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 1 { return "same second" }
        if s < 60 { return "taken \(s) s apart" }
        let m = Int((seconds / 60).rounded())
        if m < 60 { return "taken \(m) min apart" }
        let h = Int((seconds / 3600).rounded())
        if h < 48 { return "taken \(h) h apart" }
        return "taken \(Int((seconds / 86400).rounded())) days apart"
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for c in text {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(c)
            }
        }
        return out
    }

    private static func cspHash(_ text: String) -> String {
        "'sha256-\(Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString())'"
    }

    private func page(
        _ rows: [Row], pictures: Pictures, parseIssues: Int, stamp: ReportStamp
    ) -> String {
        let e = Self.escape
        let all = rows.flatMap(\.items)
        let counts = MatchCounts(all.map(\.result))
        let noDate = all.filter { $0.result.status != .skipped && $0.asset.sidecar?.date == nil }
            .count
        let checks = all.filter { needsCheck($0.result) }.count
        func stat(_ n: Int, _ label: String, _ cls: String? = nil) -> String {
            let attr = cls.map { #" class="\#($0)""# } ?? ""
            return #"<li\#(attr)><span class="n">\#(n)</span> \#(label)</li>"#
        }
        let csp =
            "default-src 'none'; img-src 'self' file:; style-src \(Self.cspHash(Self.css)); "
            + "script-src \(Self.cspHash(Self.script)); base-uri 'none'; form-action 'none'"

        var html = """
            <!DOCTYPE html>
            <html lang="en">
            <head>
            <meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(e(csp))">
            <meta name="referrer" content="no-referrer">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Journal media matches</title>
            <style>\(Self.css)</style>
            </head>
            <body data-filter="all" data-report-id="\(e(stamp.reportId))" data-matches="\(e(stamp.matches))">
            <header>
            <h1>Journal media matches</h1>
            <p class="tip">To decide only the uncertain items and the day fixes, one click each, run <code>openjournal-migrate review --out &lt;this folder&gt;</code> in Terminal.</p>
            <ul class="summary">\(stat(counts.total, "assets"))\(stat(counts.matched, "matched", "c-matched"))\(stat(checks, "to check", "c-review"))\(stat(counts.review, "review", "c-review"))\(stat(counts.unmatched, "unmatched", "c-unmatched"))\(stat(counts.skipped, "skipped"))</ul>
            <ul class="summary">\(stat(counts.byTime, "by time"))\(stat(counts.byTimeAndPicture, "by time and picture"))\(stat(counts.byTimeShifted, "by shifted time"))\(stat(counts.byPicture, "by picture"))\(stat(noDate, "no sidecar date"))\(stat(parseIssues, "parse issues"))</ul>
            <nav>
            <button type="button" class="on" data-filter-button="all">All</button>
            <button type="button" data-filter-button="check">Check</button>
            <button type="button" data-filter-button="review">Review only</button>
            <button type="button" data-filter-button="unmatched">Unmatched only</button>
            <span id="decided"></span>
            <button type="button" id="load-button">Load decisions</button>
            <input type="file" id="load" accept=".json,application/json" hidden>
            <button type="button" id="save">Save decisions</button>
            </nav>
            <p id="status" role="status"></p>
            </header>
            <main>

            """
        var index = 0
        for row in rows {
            let title = row.entry.title.map(e) ?? #"<span class="untitled">No title</span>"#
            html += #"<section class="entry"><h2><span class="day">\#(e(row.entry.day))</span>\#(title)</h2>"#
            html += #"<p class="file">\#(e(row.entry.sourceFile))</p>"#
            html += "\n"
            for item in row.items {
                index += 1
                html += asset(item.asset, item.result, index: index, pictures: pictures)
                html += "\n"
            }
            html += "</section>\n"
        }
        html += """
            </main>
            <script>\(Self.script)</script>
            </body>
            </html>

            """
        return html
    }

    private func figure(_ src: String?, caption: String) -> String {
        let e = Self.escape
        guard let src else {
            return #"<figure><div class="none">No picture</div><figcaption>\#(e(caption))</figcaption></figure>"#
        }
        return #"<figure><img src="\#(e(src))" alt="\#(e(caption))" loading="lazy" decoding="async"><figcaption>\#(e(caption))</figcaption></figure>"#
    }

    private func asset(
        _ asset: ExportAsset, _ r: MatchResult, index: Int, pictures: Pictures
    ) -> String {
        let e = Self.escape
        let ours = figure(
            asset.file.flatMap { pictures.export[$0] },
            caption: asset.kind == .video ? "Journal video" : "Journal")
        let check = needsCheck(r)
        let cls = "asset s-\(r.status.rawValue)" + (check ? " chk" : "")
        let held = r.status == .matched ? r.immichAssetId.map { #" data-immich-asset-id="\#(e($0))""# } ?? "" : ""
        let attrs =
            #"class="\#(cls)" data-asset-id="\#(e(r.assetId))" data-entry-file="\#(e(r.entryFile))"\#(held)"#
        let note = r.note.map { " · " + e($0) } ?? ""
        let flag = check ? #"<span class="flag">Check</span> "# : ""
        let isShifted = r.method == .timeShifted || r.method == .timeShiftedAndPicture
        let apart = r.timeDiff.map { " · " + e(isShifted ? Self.shifted($0) : Self.apart($0)) } ?? ""
        switch r.status {
        case .matched:
            let theirs = figure(r.immichAssetId.flatMap { pictures.immich[$0] }, caption: "Immich")
            let method: String
            switch r.method {
            case .time?: method = "time"
            case .timeAndPicture?: method = "time and picture"
            case .picture?: method = "picture"
            case .timeShifted?: method = "time"
            case .timeShiftedAndPicture?: method = "time and picture"
            case nil: method = "earlier decision"
            }
            let distance = r.distance.map { String(format: " · distance %.3f", $0) } ?? ""
            // A correction: keep the match (the default), another candidate, none, or leave out.
            let name = "o\(index)"
            let keep = #"<label class="choice no"><input type="radio" name="\#(name)" value="" data-keep checked><span>Keep the match</span></label>"#
            let override = #"<details class="override" data-decision="override"><summary>Wrong match or leave out</summary><div class="pics">\#(keep)\#(choices(r.candidates, name: name, pictures: pictures))</div></details>"#
            return #"<div \#(attrs)><div class="pics">\#(ours)\#(theirs)</div><p class="meta">\#(flag)Matched by \#(method)\#(distance)\#(apart)\#(note)</p>\#(override)</div>"#
        case .review:
            let name = "c\(index)"
            // Distance and time gap are those of candidate 1.
            let first =
                r.candidates.isEmpty || (r.distance == nil && r.timeDiff == nil)
                ? "" : " · candidate 1:" + (r.distance.map { String(format: " distance %.3f", $0) } ?? "")
                    + (r.timeDiff.map { (r.distance == nil ? " " : ", ") + Self.apart($0) } ?? "")
            let suggested = r.suggested == nil ? "" : " · suggested, pre-selected"
            return #"<fieldset \#(attrs) data-decision="review"><legend>Review</legend><div class="pics">\#(ours)\#(choices(r.candidates, name: name, pictures: pictures, selected: r.suggested))</div><p class="meta">Choose the same picture\#(first)\#(suggested)\#(note)</p></fieldset>"#
        case .unmatched:
            return #"<div \#(attrs)><div class="pics">\#(ours)</div><p class="meta">Not found in Immich\#(note)</p>\#(leaveOut(index))</div>"#
        case .skipped:
            return #"<div \#(attrs)><div class="pics">\#(ours)</div><p class="meta">Skipped: \#(e(asset.kind.rawValue))</p>\#(leaveOut(index))</div>"#
        }
    }

    /// Import (the default) or leave out, for an item with nothing else to decide.
    private func leaveOut(_ index: Int) -> String {
        let name = "x\(index)"
        return #"<div class="leave" data-decision="other"><label><input type="radio" name="\#(name)" value="" data-keep checked> Import</label><label><input type="radio" name="\#(name)" value="" data-omit> Leave out</label></div>"#
    }

    /// One radio per candidate (with its picture), then "Not in Immich" and "Leave out" (the
    /// import neither links nor uploads it). `selected` starts checked.
    private func choices(
        _ ids: [String], name: String, pictures: Pictures, selected: String? = nil
    ) -> String {
        let e = Self.escape
        var html = ""
        for (i, id) in ids.prefix(Matcher.maxReviewCandidates).enumerated() {
            let on = id == selected
            let caption = "Candidate \(i + 1) · \(id.prefix(8))" + (on ? " · suggested" : "")
            html += #"<label class="choice"><input type="radio" name="\#(name)" value="\#(e(id))"\#(on ? " checked" : "")>\#(figure(pictures.immich[id], caption: caption))</label>"#
        }
        html += #"<label class="choice no"><input type="radio" name="\#(name)" value="" data-none><span>Not in Immich</span></label>"#
        html += #"<label class="choice no"><input type="radio" name="\#(name)" value="" data-omit><span>Leave out</span></label>"#
        return html
    }

    // MARK: Style and script (hashed into the Content-Security-Policy)

    static let css = """
        :root{color-scheme:light dark;--bg:#f7f7f5;--fg:#1d1d1f;--muted:#6e6e73;--line:#d9d9dd;\
        --card:#fff;--ok:#1f7a3a;--warn:#a85d00;--bad:#b3261e;--skip:#8e8e93}
        @media (prefers-color-scheme:dark){:root{--bg:#161617;--fg:#f2f2f2;--muted:#a1a1a6;\
        --line:#3a3a3c;--card:#1f1f21;--ok:#5bd17f;--warn:#ffb340;--bad:#ff6961}}
        *{box-sizing:border-box}
        body{margin:0;font:14px/1.4 -apple-system,system-ui,sans-serif;background:var(--bg);color:var(--fg)}
        header{position:sticky;top:0;z-index:1;background:var(--bg);border-bottom:1px solid var(--line);padding:12px 20px}
        h1{font-size:18px;margin:0 0 6px}
        .tip{margin:0 0 6px;color:var(--muted);font-size:13px}
        .tip code{font:12px ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--fg)}
        .summary{display:flex;flex-wrap:wrap;gap:2px 16px;list-style:none;margin:0 0 4px;padding:0;color:var(--muted)}
        .summary .n{color:var(--fg);font-weight:600;font-variant-numeric:tabular-nums}
        .c-matched .n{color:var(--ok)}.c-review .n{color:var(--warn)}.c-unmatched .n{color:var(--bad)}
        nav{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-top:8px}
        button{font:inherit;padding:4px 10px;border:1px solid var(--line);border-radius:6px;background:var(--card);color:var(--fg);cursor:pointer}
        button.on{border-color:var(--fg);font-weight:600}
        #decided{margin-left:auto;color:var(--muted);font-variant-numeric:tabular-nums}
        #save{background:var(--fg);color:var(--bg);border-color:var(--fg)}
        #status{margin:4px 0 0;color:var(--muted);font-size:12px}
        #status:empty{display:none}
        main{padding:4px 20px 40px}
        .entry{border-bottom:1px solid var(--line);padding:12px 0}
        .entry h2{font-size:15px;margin:0}
        .day{color:var(--muted);font-weight:400;margin-right:8px;font-variant-numeric:tabular-nums}
        .untitled{color:var(--muted);font-weight:400;font-style:italic}
        .file{color:var(--muted);font-size:12px;margin:2px 0 6px;overflow-wrap:anywhere}
        .asset{border:1px solid var(--line);border-left:4px solid var(--skip);border-radius:8px;background:var(--card);padding:8px 10px;margin:8px 0;min-width:0}
        .s-matched{border-left-color:var(--ok)}.s-review{border-left-color:var(--warn)}.s-unmatched{border-left-color:var(--bad)}
        legend{font-weight:600;color:var(--warn);padding:0 4px}
        .pics{display:flex;flex-wrap:wrap;gap:10px;align-items:flex-start}
        figure{margin:0;width:160px}
        figure img,.none{display:block;width:160px;height:120px;object-fit:contain;background:var(--line);border-radius:4px}
        .none{display:flex;align-items:center;justify-content:center;color:var(--muted);font-size:12px}
        figcaption{font-size:12px;color:var(--muted);margin-top:2px;overflow-wrap:anywhere}
        .s-skipped figure{width:80px}.s-skipped figure img,.s-skipped .none{width:80px;height:60px}
        .choice{display:flex;flex-direction:column;gap:2px;padding:4px;border:2px solid transparent;border-radius:8px;cursor:pointer}
        .choice:has(input:checked){border-color:var(--warn)}
        .choice.no{justify-content:center;min-height:150px}
        .meta{margin:6px 0 0;color:var(--muted);font-size:12px}
        .flag{color:var(--warn);font-weight:600}
        .override{margin-top:6px}
        .override summary{cursor:pointer;color:var(--muted);font-size:12px}
        .override .pics{margin-top:6px}
        .s-matched:has(.override input:checked:not([data-keep])){border-left-color:var(--bad)}
        .leave{display:flex;gap:14px;margin-top:6px;font-size:12px;color:var(--muted)}
        .leave label{display:flex;gap:4px;align-items:center;cursor:pointer}
        .asset:has([data-omit]:checked){opacity:.55}
        body[data-filter="review"] .asset:not(.s-review),body[data-filter="unmatched"] .asset:not(.s-unmatched){display:none}
        body[data-filter="review"] .entry:not(:has(.s-review)),body[data-filter="unmatched"] .entry:not(:has(.s-unmatched)){display:none}
        body[data-filter="check"] .asset:not(.chk){display:none}
        body[data-filter="check"] .entry:not(:has(.chk)){display:none}
        """

    static let script = """
        (function () {
          var body = document.body;
          var fingerprint = body.dataset.matches;
          var storeKey = 'openjournal-decisions:' + body.dataset.reportId;
          var buttons = document.querySelectorAll('[data-filter-button]');
          buttons.forEach(function (b) {
            b.addEventListener('click', function () {
              body.dataset.filter = b.dataset.filterButton;
              buttons.forEach(function (o) { o.classList.toggle('on', o === b); });
            });
          });
          var items = document.querySelectorAll('[data-decision]');
          var byKey = {};
          items.forEach(function (f) {
            var a = f.closest('.asset');
            byKey[a.dataset.entryFile + '|' + a.dataset.assetId] = f;
          });
          var reviews = document.querySelectorAll('[data-decision="review"]').length;
          var count = document.getElementById('decided');
          var status = document.getElementById('status');
          var load = document.getElementById('load');
          // Each entry: kind (review, override or omit), assetId, entryFile, immichAssetId
          // (null for "Not in Immich" and for omit). Kept matches and undecided items are left out.
          function decisions() {
            var out = [];
            items.forEach(function (f) {
              var c = f.querySelector('input[type=radio]:checked');
              if (!c || c.hasAttribute('data-keep')) { return; }
              var a = f.closest('.asset');
              var omit = c.hasAttribute('data-omit');
              out.push({ kind: omit ? 'omit' : f.dataset.decision, assetId: a.dataset.assetId,
                entryFile: a.dataset.entryFile, immichAssetId: omit || c.value === '' ? null : c.value });
            });
            return out;
          }
          // Checks the choice that decision d stands for. False when the item or the choice is gone.
          function choose(d) {
            var f = d && byKey[d.entryFile + '|' + d.assetId];
            if (!f) { return false; }
            var radios = f.querySelectorAll('input[type=radio]');
            for (var i = 0; i < radios.length; i++) {
              var r = radios[i];
              var hit = d.kind === 'omit' ? r.hasAttribute('data-omit')
                : d.immichAssetId === null ? r.hasAttribute('data-none')
                : r.value !== '' && r.value === d.immichAssetId;
              if (hit) { r.checked = true; return true; }
            }
            var held = f.closest('.asset').dataset.immichAssetId;
            var keep = f.querySelector('input[data-keep]');
            if (keep && d.kind !== 'omit' && d.immichAssetId !== null && held === d.immichAssetId) {
              keep.checked = true;
              return true;
            }
            return false;
          }
          function remember() {
            try { localStorage.setItem(storeKey, JSON.stringify(decisions())); } catch (e) {}
          }
          function update() {
            var chosen = 0, marked = 0, omitted = 0;
            items.forEach(function (f) {
              var c = f.querySelector('input[type=radio]:checked');
              if (f.dataset.decision === 'review' && c) { chosen++; }
              if (c && c.hasAttribute('data-omit')) { omitted++; }
              else if (f.dataset.decision === 'override' && c && !c.hasAttribute('data-keep')) { marked++; }
            });
            count.textContent = chosen + ' of ' + reviews + ' review items chosen, ' + marked +
              ' wrong matches marked, ' + omitted + ' left out';
          }
          try {
            var kept = JSON.parse(localStorage.getItem(storeKey) || '[]');
            if (Array.isArray(kept)) { kept.forEach(choose); }
          } catch (e) {}
          document.addEventListener('change', function (ev) {
            if (ev.target === load) { return; }
            remember();
            update();
          });
          update();
          document.getElementById('save').addEventListener('click', function () {
            var file = { schema: 1, matches: fingerprint, decisions: decisions() };
            var blob = new Blob([JSON.stringify(file, null, 2) + '\\n'], { type: 'application/json' });
            var a = document.createElement('a');
            a.href = URL.createObjectURL(blob);
            a.download = 'decisions.json';
            body.appendChild(a);
            a.click();
            a.remove();
            setTimeout(function () { URL.revokeObjectURL(a.href); }, 1000);
            status.textContent = 'Saved decisions.json. Move it next to matches.json.';
          });
          // Load decisions: the page takes the choices of a saved file (other items go back to
          // their first state).
          document.getElementById('load-button').addEventListener('click', function () { load.click(); });
          load.addEventListener('change', function () {
            var picked = load.files && load.files[0];
            if (!picked) { return; }
            var reader = new FileReader();
            reader.addEventListener('load', function () {
              var data = null;
              try { data = JSON.parse(reader.result); } catch (e) {}
              var list = Array.isArray(data) ? data
                : data && Array.isArray(data.decisions) ? data.decisions : null;
              if (!list) { status.textContent = 'This file is not a decisions file.'; return; }
              document.querySelectorAll('input[type=radio]').forEach(function (r) {
                r.checked = r.defaultChecked;
              });
              var done = list.filter(choose).length;
              remember();
              update();
              var same = data && data.matches === fingerprint;
              status.textContent = 'Loaded ' + done + ' of ' + list.length + ' choices.' +
                (same ? '' : ' The file is from another report: check the choices before you save.');
            });
            reader.readAsText(picked);
            load.value = '';
          });
        })();
        """
}
