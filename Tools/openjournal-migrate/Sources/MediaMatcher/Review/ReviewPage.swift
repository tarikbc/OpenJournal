/// The review page: static text in the binary. The page loads its items from `api/state`,
/// shows one item per screen, and sends each choice to `api/decide`. "Show more from Immich"
/// asks `api/more` for more candidates; a video plays from `vid/…` when its play control is
/// pressed (never before). It uses only its own script, style, pictures and videos (the
/// server's Content-Security-Policy allows nothing else), and sets all text with `textContent`.
enum ReviewPage {
    static let html = #"""
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="referrer" content="no-referrer">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Journal review</title>
        <link rel="stylesheet" href="app.css">
        <script src="app.js" defer></script>
        </head>
        <body>
        <header class="bar">
        <div class="brand">Journal review</div>
        <div class="progress" aria-label="Progress"><div class="track"><div class="fill" id="fill"></div></div><span id="count">…</span></div>
        <div class="left" id="left"></div>
        <button type="button" class="done" id="done" title="Save and close the review">Done</button>
        </header>
        <main id="main"><p class="loading">Loading…</p></main>
        <div class="zoom" id="zoom" hidden></div>
        <div class="player" id="player" role="dialog" aria-label="Video" hidden></div>
        <div class="toast" id="toast" role="status" aria-live="polite"></div>
        </body>
        </html>

        """#

    static let css = #"""
        :root{color-scheme:light dark;--accent:#5B4BDB;--accent-line:#5B4BDB;--accent-soft:rgba(91,75,219,.10);
        --bg:#f5f5f7;--card:#fff;--fg:#1d1d1f;--muted:#6e6e73;--line:#e3e3e8;--hover:#c9c9d2;
        --shadow:0 1px 2px rgba(0,0,0,.05),0 6px 20px rgba(0,0,0,.06)}
        @media (prefers-color-scheme:dark){:root{--accent-line:#8a7ff0;--accent-soft:rgba(138,127,240,.16);
        --bg:#141416;--card:#1f1f23;--fg:#f2f2f4;--muted:#a1a1aa;--line:#34343b;--hover:#4a4a53;--shadow:none}}
        *{box-sizing:border-box}
        html,body{height:100%}
        body{margin:0;display:flex;flex-direction:column;background:var(--bg);color:var(--fg);
        font:15px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,sans-serif;-webkit-font-smoothing:antialiased}
        button{font:inherit;color:inherit;cursor:pointer}
        .bar{display:flex;align-items:center;gap:24px;padding:12px 24px;background:var(--card);border-bottom:1px solid var(--line)}
        .brand{font-weight:600;white-space:nowrap}
        .progress{flex:1;max-width:560px;display:flex;align-items:center;gap:12px}
        .track{flex:1;height:6px;border-radius:3px;background:var(--line);overflow:hidden}
        .fill{height:100%;width:0;background:var(--accent);transition:width .25s ease}
        #count{font-weight:600;font-variant-numeric:tabular-nums;white-space:nowrap}
        .left{margin-left:auto;color:var(--muted);font-size:13px;white-space:nowrap}
        .done{border:1px solid var(--line);background:var(--card);border-radius:8px;padding:6px 16px;font-weight:600}
        .done:hover{border-color:var(--hover)}
        main{flex:1;min-height:0;display:flex;flex-direction:column;padding:20px 24px 14px}
        .loading,.muted{color:var(--muted)}
        .kicker{font-size:12px;font-weight:700;letter-spacing:.07em;text-transform:uppercase;color:var(--accent-line)}
        h2{margin:0;font-size:24px;font-weight:650;line-height:1.25}
        h3{margin:0;font-size:16px;font-weight:600}
        .untitled{color:var(--muted);font-style:italic;font-weight:500}
        kbd{font:600 11px ui-monospace,SFMono-Regular,Menlo,monospace;border:1px solid var(--line);border-bottom-width:2px;
        border-radius:5px;padding:1px 5px;margin-left:8px;color:var(--muted);background:transparent}
        .photo{flex:1;min-height:0;display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.55fr);gap:24px}
        .photo.many{grid-template-columns:minmax(0,.8fr) minmax(0,2fr)}
        .mine{min-height:0;display:flex;flex-direction:column;gap:14px}
        .frame{position:relative;flex:1;min-height:0;display:flex;align-items:center;justify-content:center;padding:8px;
        background:var(--card);border-radius:16px;box-shadow:var(--shadow);overflow:hidden;user-select:none;-webkit-user-select:none}
        .frame img,.tile img{width:100%;height:100%;object-fit:contain;display:block;-webkit-user-drag:none}
        .tag{position:absolute;left:12px;bottom:12px;padding:3px 9px;border-radius:999px;font-size:12px;font-weight:600;
        background:rgba(0,0,0,.6);color:#fff}
        .tag+.tag{left:auto;right:12px}
        .about{display:flex;flex-direction:column;gap:4px}
        .about p{margin:0;color:var(--muted)}
        .about .hint{color:var(--fg);font-size:14px}
        .tiles{min-height:0;display:grid;gap:14px;grid-auto-rows:minmax(0,1fr)}
        .tiles.n1{grid-template-columns:minmax(0,1fr)}
        .tiles.n2,.tiles.n3,.tiles.n4{grid-template-columns:repeat(2,minmax(0,1fr))}
        .tiles.n5{grid-template-columns:repeat(3,minmax(0,1fr))}
        .tile{position:relative;min-height:0;padding:8px;border:3px solid transparent;border-radius:16px;background:var(--card);
        box-shadow:var(--shadow);overflow:hidden;user-select:none;-webkit-user-select:none;touch-action:none;
        transition:border-color .12s ease,transform .08s ease}
        .tile:hover{border-color:var(--hover)}
        .tile:active{transform:scale(.99)}
        .tile.suggested{border-color:var(--accent-line)}
        .tile.chosen{border-color:var(--accent-line);background:var(--accent-soft)}
        .num{position:absolute;top:10px;left:10px;min-width:26px;height:26px;padding:0 7px;border-radius:13px;display:flex;
        align-items:center;justify-content:center;font-size:13px;font-weight:700;background:rgba(0,0,0,.6);color:#fff}
        .chip{position:absolute;top:10px;right:10px;padding:3px 10px;border-radius:999px;font-size:12px;font-weight:700;
        background:var(--accent);color:#fff}
        .chosen .chip,.card.chosen .chip{background:var(--accent)}
        .none{display:flex;align-items:center;justify-content:center;width:100%;height:100%;color:var(--muted);font-size:13px}
        .actions{display:flex;align-items:center;gap:10px;padding-top:14px}
        .actions button,.choices button,.end button{border:1px solid var(--line);background:var(--card);border-radius:10px;
        padding:10px 16px;font-weight:500}
        .actions button:hover,.choices button:hover,.end button:hover{border-color:var(--hover)}
        .actions button.chosen{border-color:var(--accent-line);background:var(--accent-soft)}
        .spacer{flex:1}
        .keys{margin:8px 0 0;color:var(--muted);font-size:12px;text-align:center}
        .date,.which,.end{flex:1;min-height:0;width:100%;max-width:1120px;margin:0 auto;display:flex;flex-direction:column;
        align-items:center;justify-content:center;gap:16px;text-align:center}
        .reason{margin:0;max-width:640px;color:var(--muted)}
        .badge{display:inline-block;margin-left:10px;padding:2px 9px;border-radius:999px;font-size:12px;font-weight:700;
        vertical-align:middle;background:var(--accent-soft);color:var(--accent-line)}
        .strip{display:flex;gap:10px;justify-content:center;height:min(36vh,340px);max-width:100%;overflow:hidden}
        .strip img{height:100%;width:auto;max-width:420px;object-fit:cover;border-radius:12px;box-shadow:var(--shadow)}
        .choices{display:flex;flex-wrap:wrap;justify-content:center;gap:12px}
        .choices button{font-size:17px;padding:14px 24px}
        .choices button.chosen{outline:3px solid var(--accent-line);outline-offset:2px}
        .primary{background:var(--accent)!important;border-color:var(--accent)!important;color:#fff;font-weight:600!important}
        .primary kbd{color:#fff;border-color:rgba(255,255,255,.55)}
        .cards{display:flex;flex-wrap:wrap;justify-content:center;gap:16px;width:100%}
        .card{position:relative;flex:1 1 280px;max-width:440px;display:flex;flex-direction:column;gap:8px;padding:14px;text-align:left;
        border:3px solid transparent;border-radius:16px;background:var(--card);box-shadow:var(--shadow)}
        .card:hover{border-color:var(--hover)}
        .card.chosen{border-color:var(--accent-line);background:var(--accent-soft)}
        .card .num{position:static;align-self:flex-start}
        .card .strip{height:150px;justify-content:flex-start}
        .card .strip img{max-width:220px}
        .card p{margin:0;color:var(--muted);font-size:14px}
        .end p{margin:0;color:var(--muted)}
        .end .big{font-size:44px;font-weight:700;font-variant-numeric:tabular-nums}
        .zoom{position:fixed;inset:0;z-index:10;display:flex;align-items:center;justify-content:center;gap:16px;padding:24px;
        background:rgba(0,0,0,.9);pointer-events:none}
        .zoom[hidden]{display:none}
        .zoom figure{margin:0;display:flex;flex-direction:column;align-items:center;gap:8px;color:#fff;font-size:13px}
        .zoom img{max-width:calc(50vw - 40px);max-height:calc(100vh - 80px);object-fit:contain}
        .zoom.one img{max-width:calc(100vw - 48px)}
        .toast{position:fixed;left:50%;bottom:22px;transform:translateX(-50%);padding:8px 14px;border-radius:8px;font-size:13px;
        background:var(--fg);color:var(--bg);opacity:0;transition:opacity .2s;pointer-events:none}
        .toast.show{opacity:1}
        .toast.error{background:#c0392b;color:#fff}
        .play{position:absolute;left:50%;top:50%;z-index:2;width:64px;height:64px;margin:-32px 0 0 -32px;border-radius:50%;
        display:flex;align-items:center;justify-content:center;padding-left:4px;font-size:24px;line-height:1;
        background:rgba(0,0,0,.6);color:#fff;box-shadow:0 2px 14px rgba(0,0,0,.35);cursor:pointer;
        transition:background .12s ease,transform .08s ease}
        .play:hover{background:var(--accent)}
        .play:active{transform:scale(.94)}
        .tiles.more{overflow-y:auto;overscroll-behavior:contain;grid-template-columns:repeat(auto-fill,minmax(170px,1fr));
        grid-auto-rows:auto;align-content:start;padding:3px}
        .tiles.more .tile{height:190px}
        .tiles.more .play{width:44px;height:44px;margin:-22px 0 0 -22px;font-size:17px}
        .tile .tag{left:10px;bottom:10px}
        .divider{grid-column:1/-1;padding-top:8px;font-size:12px;font-weight:700;letter-spacing:.07em;text-transform:uppercase;
        color:var(--muted)}
        .player{position:fixed;inset:0;z-index:20;display:flex;flex-direction:column;align-items:center;justify-content:center;
        gap:12px;padding:24px;background:rgba(0,0,0,.92)}
        .player[hidden]{display:none}
        .reel{display:flex;gap:16px;align-items:center;justify-content:center;max-width:100%}
        .reel figure{margin:0;display:flex;flex-direction:column;align-items:center;gap:8px;color:#fff;font-size:13px}
        .reel video{display:block;max-width:calc(50vw - 40px);max-height:calc(100vh - 150px);border-radius:8px;background:#000}
        .reel.one video{max-width:calc(100vw - 48px)}
        .reel .none{min-width:320px;min-height:180px;color:#ccc}
        .player .actions{padding-top:0}
        @media (max-width:820px){.photo{grid-template-columns:1fr;grid-template-rows:minmax(0,.8fr) minmax(0,1.2fr)}
        .left{display:none}}

        """#

    static let script = #"""
        (function () {
          'use strict';
          var items = [], counts = null, current = 0, busy = false, finished = false;
          // search: the server can look in Immich for more candidates (it has the API key).
          var search = false, searching = false;
          // The items shown before, so Back returns to them even after a jump ahead.
          var shown = [];
          var main = document.getElementById('main');
          var zoom = document.getElementById('zoom');
          var player = document.getElementById('player');
          // The page behind the player: no focus, click or key reaches it while a video plays.
          var behind = [document.querySelector('.bar'), main];
          var toastNode = document.getElementById('toast');
          // Pictures are fetched once into memory (blob: URLs): the server sends no-store, so the
          // browser keeps no copy on disk, and a picture fetched ahead shows at once.
          var blobs = {};

          function el(tag, cls, text) {
            var n = document.createElement(tag);
            if (cls) { n.className = cls; }
            if (text !== undefined && text !== null) { n.textContent = text; }
            return n;
          }
          function key(label, k) {
            var b = el('span', null, label);
            var f = document.createDocumentFragment();
            f.appendChild(b);
            if (k) { f.appendChild(el('kbd', null, k)); }
            return f;
          }
          // again: the picture is shown now, so a failed one is fetched once more (only once).
          function load(src, again) {
            var old = blobs[src];
            if (!old || (again && old.failed && !old.retried)) {
              var entry = { url: null, failed: false, retried: !!old };
              entry.promise = fetch(src, { cache: 'no-store', credentials: 'omit' }).then(function (r) {
                if (!r.ok) { throw new Error('HTTP ' + r.status); }
                return r.blob();
              }).then(function (b) {
                entry.url = URL.createObjectURL(b);
                return entry.url;
              });
              entry.promise.catch(function () { entry.failed = true; });
              blobs[src] = entry;
            }
            return blobs[src];
          }
          function picture(src, alt) {
            var img = el('img');
            img.alt = alt;
            img.decoding = 'async';
            img.draggable = false;
            function none() {
              var n = el('div', 'none', 'No picture');
              if (img.parentNode) { img.parentNode.replaceChild(n, img); }
            }
            img.addEventListener('error', none);
            var entry = load(src, true);
            if (entry.url) { img.src = entry.url; }
            else { entry.promise.then(function (u) { img.src = u; }, function () { setTimeout(none, 0); }); }
            return img;
          }
          function journalSrc(n) { return 'img/j/' + n; }
          function immichSrc(n) { return 'img/i/' + n; }
          function title(text) {
            return text ? el('h2', null, text) : el('h2', 'untitled', 'No title');
          }
          function toast(text, error) {
            toastNode.textContent = text;
            toastNode.className = 'toast show' + (error ? ' error' : '');
            clearTimeout(toast.timer);
            toast.timer = setTimeout(function () { toastNode.className = 'toast'; }, error ? 5000 : 1200);
          }

          // Header: progress and what is left.
          function header() {
            var total = counts.dates + counts.photos;
            var left = counts.datesLeft + counts.photosLeft;
            var done = total - left;
            document.getElementById('fill').style.width = (total ? done / total * 100 : 100) + '%';
            document.getElementById('count').textContent = done + ' / ' + total;
            var parts = [];
            if (counts.dates) { parts.push(counts.datesLeft ? 'Dates: ' + counts.datesLeft + ' left' : 'Dates: done'); }
            if (counts.photos) { parts.push(counts.photosLeft ? 'Photos: ' + counts.photosLeft + ' left' : 'Photos: done'); }
            document.getElementById('left').textContent = parts.join(' · ');
          }

          // Hold a picture to see it large; a hold never counts as a click.
          function holdable(node, sources) {
            var timer = null, zoomed = false;
            node.addEventListener('pointerdown', function (ev) {
              if (ev.button !== 0) { return; }
              zoomed = false;
              try { node.setPointerCapture(ev.pointerId); } catch (e) {}
              timer = setTimeout(function () { zoomed = true; showZoom(sources()); }, 280);
            });
            function end() {
              clearTimeout(timer);
              timer = null;
              if (zoomed) { hideZoom(); }
            }
            node.addEventListener('pointerup', end);
            node.addEventListener('pointercancel', function () { end(); zoomed = false; });
            node.addEventListener('click', function (ev) {
              if (zoomed) { ev.preventDefault(); ev.stopImmediatePropagation(); zoomed = false; }
            }, true);
          }
          function showZoom(list) {
            zoom.textContent = '';
            zoom.className = 'zoom' + (list.length === 1 ? ' one' : '');
            list.forEach(function (p) {
              var f = el('figure');
              f.appendChild(picture(p.src, p.label));
              f.appendChild(el('figcaption', null, p.label));
              zoom.appendChild(f);
            });
            zoom.hidden = false;
          }
          function hideZoom() { zoom.hidden = true; zoom.textContent = ''; }

          function videoSrc(kind, n) { return 'vid/' + kind + '/' + n; }
          function hasJournal(it) { return it.journal !== undefined && it.journal !== null; }

          // A play control on a picture. Pressing it never picks the picture or zooms it.
          function playButton(label, run) {
            var b = el('span', 'play', '\u25B6\uFE0E');
            b.setAttribute('role', 'button');
            b.setAttribute('aria-label', label);
            b.title = label;
            b.addEventListener('pointerdown', function (ev) { ev.stopPropagation(); });
            b.addEventListener('click', function (ev) { ev.preventDefault(); ev.stopPropagation(); run(); });
            return b;
          }

          // Videos play large over the page. A video loads only now, never ahead; closing the
          // player stops it and its download. While it is open the page behind is inert and focus
          // stays in the player (it starts on Close), so a key never picks a tile behind it.
          function openPlayer(list, pick) {
            hideZoom();
            closePlayer();
            var row = el('div', 'reel' + (list.length === 1 ? ' one' : ''));
            list.forEach(function (v) {
              var f = el('figure');
              var video = el('video');
              video.controls = true;
              video.tabIndex = 0;
              video.playsInline = true;
              video.preload = 'auto';
              video.muted = !!v.muted;
              video.addEventListener('error', function () {
                if (video.parentNode && !player.hidden) {
                  video.parentNode.replaceChild(el('div', 'none', 'This video cannot play here'), video);
                }
              });
              video.src = v.src;
              f.appendChild(video);
              f.appendChild(el('figcaption', null, v.label));
              row.appendChild(f);
              var started = video.play();
              if (started && started.catch) { started.catch(function () {}); }
            });
            player.appendChild(row);
            var buttons = [];
            if (pick) { buttons.push({ label: 'Pick this one', key: null, cls: 'primary', run: function () { closePlayer(); pick(); } }); }
            buttons.push({ label: 'Close', key: 'Esc', run: closePlayer });
            var bar = actions(buttons);
            player.appendChild(bar);
            if (document.activeElement && document.activeElement.blur) { document.activeElement.blur(); }
            behind.forEach(function (n) { n.inert = true; n.setAttribute('aria-hidden', 'true'); });
            player.hidden = false;
            bar.lastChild.focus();
          }
          function closePlayer() {
            if (player.hidden) { return; }
            player.hidden = true;
            Array.prototype.forEach.call(player.querySelectorAll('video'), function (v) {
              v.pause();
              v.removeAttribute('src');
              v.load();
            });
            player.textContent = '';
            behind.forEach(function (n) { n.inert = false; n.removeAttribute('aria-hidden'); });
            // Focus goes nowhere: a key after closing never lands on the tile that was played.
            if (document.activeElement && document.activeElement.blur) { document.activeElement.blur(); }
          }
          // The things in the player that take focus, in order.
          function playerStops() {
            return Array.prototype.filter.call(player.querySelectorAll('video, button'), function (n) {
              return !n.disabled;
            });
          }
          player.addEventListener('click', function (ev) { if (ev.target === player) { closePlayer(); } });
          // Focus that leaves the player (for a browser without inert) comes back to it.
          document.addEventListener('focusin', function (ev) {
            if (!player.hidden && !player.contains(ev.target)) {
              var stops = playerStops();
              if (stops.length) { stops[stops.length - 1].focus(); }
            }
          });

          // A candidate's video next to the journal video (muted, so only one is heard).
          function compare(it, src, label, pick) {
            var list = [];
            if (it.video && hasJournal(it)) { list.push({ src: videoSrc('j', it.journal), label: 'Journal video', muted: true }); }
            list.push({ src: src, label: label });
            openPlayer(list, pick);
          }

          // "Show more from Immich": the next page of candidates near the photo's time.
          function moreLabel(it) {
            if (!it.extra) { return 'Show more from Immich'; }
            return it.more ? 'Show more' : null;
          }
          function more(it) {
            if (!player.hidden || searching || finished) { return; }
            if (!search) { toast('Show more needs IMMICH_API_KEY. Start the review with the key.', true); return; }
            searching = true;
            var have = it.extra ? it.extra.length : 0;
            toast('Looking in Immich…');
            post('api/more', { item: it.id, offset: have }).then(function (res) {
              searching = false;
              var found = res.candidates || [];
              found.forEach(function (c) {
                c.title = res.title;
                if (c.picked) { it.pick = c.id; }
              });
              it.extra = (it.extra || []).concat(found);
              it.more = !!res.more;
              if (found.length) { it.firstNew = have; toastNode.className = 'toast'; }
              else { toast(have ? 'Nothing more in Immich.' : 'Nothing more in Immich near this photo.'); }
              if (current < items.length && items[current] === it) { show(current); }
            }).catch(function (err) {
              searching = false;
              toast(err && err.message === 'HTTP 503' ? 'Show more needs IMMICH_API_KEY.' : 'Could not search Immich. Try again.', true);
            });
          }

          function actions(list) {
            var bar = el('div', 'actions');
            list.forEach(function (a) {
              if (a === '-') { bar.appendChild(el('span', 'spacer')); return; }
              var b = el('button', a.cls || null);
              b.type = 'button';
              b.appendChild(key(a.label, a.key));
              b.addEventListener('click', a.run);
              bar.appendChild(b);
            });
            return bar;
          }
          function nav() {
            return [
              '-',
              { label: '← Back', key: null, run: back },
              { label: 'Skip', key: 'S', run: skip }
            ];
          }

          function renderPhoto(it) {
            var extra = it.extra || [];
            var box = el('section', 'photo' + (it.candidates.length >= 4 || extra.length ? ' many' : ''));
            var mine = el('div', 'mine');
            var frame = el('div', 'frame');
            var ours = hasJournal(it) ? journalSrc(it.journal) : null;
            var videos = !!it.video;
            if (ours) {
              frame.appendChild(picture(ours, 'Journal photo'));
              holdable(frame, function () { return [{ src: ours, label: 'Journal' }]; });
              if (it.video) {
                frame.appendChild(playButton('Play the journal video', function () {
                  openPlayer([{ src: videoSrc('j', it.journal), label: 'Journal video' }], null);
                }));
              }
            } else {
              frame.appendChild(el('div', 'none', 'No picture'));
            }
            frame.appendChild(el('span', 'tag', it.video ? 'Journal video' : 'Journal'));
            mine.appendChild(frame);
            var about = el('div', 'about');
            about.appendChild(el('div', 'kicker', 'Which one is this photo?'));
            about.appendChild(title(it.title));
            about.appendChild(el('p', null, [it.day, it.context ? 'candidate 1: ' + it.context : null]
              .filter(Boolean).join(' · ')));
            if (it.hint) { about.appendChild(el('p', 'hint', it.hint)); }
            if (it.choice === 'x' && !extra.some(function (e) { return e.id === it.pick; })) {
              about.appendChild(el('p', 'hint', '✓ Your pick is one from “Show more from Immich”. Press Show more to see it.'));
            }
            mine.appendChild(about);
            box.appendChild(mine);

            var tiles = el('div', 'tiles ' + (extra.length ? 'more' : 'n' + it.candidates.length));
            it.candidates.forEach(function (n, i) {
              var t = el('button', 'tile');
              t.type = 'button';
              t.setAttribute('aria-label', 'Candidate ' + (i + 1));
              if (i === it.suggested) { t.classList.add('suggested'); }
              if (it.choice === 'c' + i) { t.classList.add('chosen'); }
              t.appendChild(picture(immichSrc(n), 'Candidate ' + (i + 1)));
              t.appendChild(el('span', 'num', String(i + 1)));
              if (it.choice === 'c' + i) { t.appendChild(el('span', 'chip', '✓ Your pick')); }
              else if (i === it.suggested) { t.appendChild(el('span', 'chip', 'Suggested')); }
              if (it.candidateTypes && it.candidateTypes[i] === 'VIDEO') {
                videos = true;
                t.appendChild(playButton('Play candidate ' + (i + 1), function () {
                  compare(it, videoSrc('i', n), 'Candidate ' + (i + 1), function () { decide('c' + i); });
                }));
              }
              holdable(t, function () {
                var list = ours ? [{ src: ours, label: 'Journal' }] : [];
                return list.concat([{ src: immichSrc(n), label: 'Candidate ' + (i + 1) }]);
              });
              t.addEventListener('click', function () { decide('c' + i); });
              tiles.appendChild(t);
            });
            // The extra candidates, under a line for each search ("Within 3 hours", …).
            var heading = null, first = null;
            extra.forEach(function (e, k) {
              var line = null;
              if (e.title !== heading) {
                heading = e.title;
                line = el('div', 'divider', 'More from Immich · ' + e.title);
                tiles.appendChild(line);
              }
              var picked = it.choice === 'x' && it.pick === e.id;
              var t = el('button', 'tile extra' + (picked ? ' chosen' : ''));
              t.type = 'button';
              t.setAttribute('aria-label', 'From Immich, ' + e.label);
              t.appendChild(picture(immichSrc(e.n), 'From Immich, ' + e.label));
              t.appendChild(el('span', 'tag', e.label));
              if (picked) { t.appendChild(el('span', 'chip', '✓ Your pick')); }
              if (e.video) {
                videos = true;
                t.appendChild(playButton('Play this video', function () {
                  compare(it, videoSrc('i', e.n), e.label, function () { decide('x', e.id); });
                }));
              }
              holdable(t, function () {
                var list = ours ? [{ src: ours, label: 'Journal' }] : [];
                return list.concat([{ src: immichSrc(e.n), label: e.label }]);
              });
              t.addEventListener('click', function () { decide('x', e.id); });
              if (k === it.firstNew) { first = line || t; }
              tiles.appendChild(t);
            });
            box.appendChild(tiles);
            main.appendChild(box);
            if (first && first.scrollIntoView) { first.scrollIntoView({ block: 'start' }); }
            delete it.firstNew;
            var buttons = [
              { label: 'Not in Immich', key: 'N', run: function () { decide('none'); }, cls: it.choice === 'none' ? 'chosen' : null },
              { label: 'Leave out', key: 'L', run: function () { decide('omit'); }, cls: it.choice === 'omit' ? 'chosen' : null }
            ];
            var moreText = moreLabel(it);
            if (moreText) { buttons.push({ label: moreText, key: 'M', run: function () { more(it); } }); }
            main.appendChild(actions(buttons.concat(nav())));
            main.appendChild(el('p', 'keys', 'Click the same photo to pick it · Hold a photo to see it large' +
              (videos ? ' · \u25B6\uFE0E plays a video' : '') + ' · Keys 1–' + it.candidates.length +
              (it.suggested !== undefined && it.suggested !== null ? ' · Enter picks the suggested one' : '') +
              (moreText ? ' · M shows more' : '')));
          }

          function strip(photos, alt) {
            if (!photos || !photos.length) { return el('p', 'muted', 'No photos'); }
            var s = el('div', 'strip');
            photos.forEach(function (n) {
              var img = picture(journalSrc(n), alt);
              s.appendChild(img);
            });
            return s;
          }

          function renderMove(it) {
            var box = el('section', 'date');
            var kick = el('div', 'kicker', 'Wrong day?');
            if (it.strong) { kick.appendChild(el('span', 'badge', 'Likely')); }
            box.appendChild(kick);
            box.appendChild(title(it.title));
            box.appendChild(el('p', 'reason', it.reason));
            box.appendChild(strip(it.photos, 'Entry photo'));
            if (it.choice === 'other') { box.appendChild(el('p', 'reason', 'Already answered: decisions.json moves this to another day. A click here replaces that answer.')); }
            var choices = el('div', 'choices');
            var move = el('button', 'primary' + (it.choice === 'move' ? ' chosen' : ''));
            move.type = 'button';
            move.appendChild(key('Move to ' + it.to, 'Enter'));
            move.addEventListener('click', function () { decide('move'); });
            var keep = el('button', it.choice === 'keep' ? 'chosen' : null);
            keep.type = 'button';
            keep.appendChild(key('Keep ' + it.day, 'K'));
            keep.addEventListener('click', function () { decide('keep'); });
            choices.appendChild(move);
            choices.appendChild(keep);
            box.appendChild(choices);
            main.appendChild(box);
            main.appendChild(actions(nav()));
          }

          function renderWhich(it) {
            var box = el('section', 'which');
            box.appendChild(el('div', 'kicker', 'Wrong day?'));
            box.appendChild(el('h2', null, 'Which entry belongs to ' + it.empty + '?'));
            box.appendChild(el('p', 'reason', it.reason));
            if (it.choice === 'other') { box.appendChild(el('p', 'reason', 'Already answered: decisions.json moves this to another day. A click here replaces that answer.')); }
            var cards = el('div', 'cards');
            it.entries.forEach(function (e, i) {
              var c = el('button', 'card' + (it.choice === 'e' + i ? ' chosen' : ''));
              c.type = 'button';
              c.appendChild(el('span', 'num', String(i + 1)));
              c.appendChild(e.title ? el('h3', null, e.title) : el('h3', 'untitled', 'No title'));
              c.appendChild(el('p', null, e.day + ' · ' + e.hint));
              if (e.photos.length) { c.appendChild(strip(e.photos.slice(0, 4), 'Entry photo')); }
              c.addEventListener('click', function () { decide('e' + i); });
              cards.appendChild(c);
            });
            box.appendChild(cards);
            var choices = el('div', 'choices');
            var keep = el('button', it.choice === 'keep' ? 'chosen' : null);
            keep.type = 'button';
            keep.appendChild(key(it.keep, 'K'));
            keep.addEventListener('click', function () { decide('keep'); });
            choices.appendChild(keep);
            box.appendChild(choices);
            main.appendChild(box);
            main.appendChild(actions(nav()));
          }

          function renderEnd() {
            current = items.length;
            var left = counts.datesLeft + counts.photosLeft;
            var box = el('section', 'end');
            box.appendChild(el('div', 'big', left ? String(left) : '✓'));
            box.appendChild(el('h2', null, left ? (left === 1 ? '1 item left' : left + ' items left') : 'All done'));
            box.appendChild(el('p', null, 'Every choice is already saved in decisions.json.'));
            var row = el('div', 'choices');
            if (left) {
              var again = el('button');
              again.type = 'button';
              again.appendChild(key('Review the skipped ones', null));
              again.addEventListener('click', function () { go(firstOpen(0)); });
              row.appendChild(again);
            }
            var fin = el('button', 'primary');
            fin.type = 'button';
            fin.appendChild(key('Finish', null));
            fin.addEventListener('click', finish);
            row.appendChild(fin);
            box.appendChild(row);
            main.appendChild(box);
            main.appendChild(actions([{ label: '← Back', key: null, run: back }]));
          }

          function renderFinished() {
            finished = true;
            main.textContent = '';
            var box = el('section', 'end');
            box.appendChild(el('div', 'big', '✓'));
            box.appendChild(el('h2', null, 'Saved'));
            box.appendChild(el('p', null, 'Your choices are in decisions.json. You can close this tab.'));
            main.appendChild(box);
            document.getElementById('done').disabled = true;
          }

          function sources(it) {
            var srcs = [];
            if (it.type === 'photo') {
              if (it.journal !== undefined && it.journal !== null) { srcs.push(journalSrc(it.journal)); }
              it.candidates.forEach(function (n) { srcs.push(immichSrc(n)); });
              (it.extra || []).forEach(function (e) { srcs.push(immichSrc(e.n)); });
            } else if (it.type === 'move') {
              (it.photos || []).forEach(function (n) { srcs.push(journalSrc(n)); });
            } else {
              it.entries.forEach(function (e) { e.photos.slice(0, 4).forEach(function (n) { srcs.push(journalSrc(n)); }); });
            }
            return srcs;
          }

          // Fetch the pictures of the next items ahead; free those far behind.
          function prefetch(at) {
            var keep = {};
            for (var i = Math.max(0, at - 1); i < Math.min(items.length, at + 4); i++) {
              sources(items[i]).forEach(function (s) { keep[s] = true; load(s, false); });
            }
            // Keep the pictures Back goes to as well.
            var before = shown.length ? items[shown[shown.length - 1]] : null;
            if (before) { sources(before).forEach(function (s) { keep[s] = true; }); }
            Object.keys(blobs).forEach(function (s) {
              if (keep[s]) { return; }
              if (blobs[s].url) { URL.revokeObjectURL(blobs[s].url); }
              delete blobs[s];
            });
          }

          function show(i) {
            hideZoom();
            closePlayer();
            main.textContent = '';
            if (i === null || i === undefined || i >= items.length) { renderEnd(); return; }
            current = Math.max(0, i);
            var it = items[current];
            if (it.type === 'photo') { renderPhoto(it); }
            else if (it.type === 'move') { renderMove(it); }
            else { renderWhich(it); }
            if (document.activeElement && document.activeElement.blur) { document.activeElement.blur(); }
            prefetch(current);
          }

          function firstOpen(from) {
            for (var i = from; i < items.length; i++) { if (!items[i].choice) { return i; } }
            for (var j = 0; j < Math.min(from, items.length); j++) { if (!items[j].choice) { return j; } }
            return null;
          }

          // Forward: remember where we were. Back: return there (else to the item before).
          function go(i) {
            if (current < items.length) {
              shown.push(current);
              if (shown.length > 1000) { shown.shift(); }
            }
            show(i);
          }
          function back() {
            if (shown.length) { show(shown.pop()); }
            else { show(current > 0 ? current - 1 : 0); }
          }
          function skip() { go(current + 1); }

          function post(path, body) {
            return fetch(path, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify(body),
              credentials: 'omit',
              cache: 'no-store'
            }).then(function (r) {
              if (!r.ok) { throw new Error('HTTP ' + r.status); }
              return r.json();
            });
          }

          // One click: save the choice, then go to the next open item. id: the Immich id of an
          // extra candidate (choice x).
          function decide(choice, id) {
            // Nothing is picked while a video plays ("Pick this one" closes the player first).
            if (!player.hidden || busy || finished || current >= items.length) { return; }
            busy = true;
            var it = items[current];
            var body = { item: it.id, choice: choice };
            if (id !== undefined) { body.immichAssetId = id; }
            post('api/decide', body).then(function (res) {
              it.choice = res.choice;
              if (res.choice === 'x') { it.pick = id; }
              counts = res.counts;
              header();
              busy = false;
              go(firstOpen(current + 1));
            }).catch(function () {
              busy = false;
              toast('Could not save this choice. Is the review still running in Terminal?', true);
            });
          }

          function finish() {
            if (busy || finished) { return; }
            busy = true;
            post('api/done', {}).then(function (res) {
              counts = res.counts;
              header();
              renderFinished();
            }).catch(function () {
              busy = false;
              toast('The review is not running any more. Your choices are saved.', true);
            });
          }
          document.getElementById('done').addEventListener('click', finish);

          document.addEventListener('keydown', function (ev) {
            if (ev.metaKey || ev.ctrlKey || ev.altKey || finished || !counts) { return; }
            // While a video plays, keys belong to the player; Esc closes it and Tab stays in it.
            // A key aimed anywhere else does nothing.
            if (!player.hidden) {
              if (ev.key === 'Escape') { ev.preventDefault(); closePlayer(); return; }
              if (ev.key === 'Tab') {
                ev.preventDefault();
                var stops = playerStops();
                if (!stops.length) { return; }
                var at = stops.indexOf(document.activeElement);
                var next = at < 0 ? 0 : (at + (ev.shiftKey ? stops.length - 1 : 1)) % stops.length;
                stops[next].focus();
                return;
              }
              if (!player.contains(ev.target)) { ev.preventDefault(); }
              return;
            }
            var k = ev.key, handled = true;
            // Enter on a focused button is that button's own click.
            var focus = document.activeElement;
            if (k === 'Enter' && focus && focus !== document.body) { return; }
            // A held key decides once: auto-repeat only moves with the arrows.
            if (ev.repeat && k !== 'ArrowLeft' && k !== 'ArrowRight') { ev.preventDefault(); return; }
            var it = current < items.length ? items[current] : null;
            if (k === 'ArrowLeft') { back(); }
            else if (k === 'ArrowRight' || k === 's' || k === 'S') { if (it) { skip(); } }
            else if (!it) { handled = false; }
            else if (it.type === 'photo') {
              var d = parseInt(k, 10);
              if (d >= 1 && d <= it.candidates.length && String(d) === k) { decide('c' + (d - 1)); }
              else if (k === 'Enter' && it.suggested !== undefined && it.suggested !== null) { decide('c' + it.suggested); }
              else if (k === 'n' || k === 'N') { decide('none'); }
              else if (k === 'l' || k === 'L') { decide('omit'); }
              else if ((k === 'm' || k === 'M') && moreLabel(it)) { more(it); }
              else { handled = false; }
            } else if (it.type === 'move') {
              if (k === 'Enter' || k === 'm' || k === 'M' || k === '1') { decide('move'); }
              else if (k === 'k' || k === 'K' || k === '2') { decide('keep'); }
              else { handled = false; }
            } else {
              var e = parseInt(k, 10);
              if (e >= 1 && e <= it.entries.length && String(e) === k) { decide('e' + (e - 1)); }
              else if (k === 'k' || k === 'K') { decide('keep'); }
              else { handled = false; }
            }
            if (handled) { ev.preventDefault(); }
          });
          document.addEventListener('keyup', function (ev) { if (ev.key === 'Escape') { hideZoom(); } });

          fetch('api/state', { cache: 'no-store', credentials: 'omit' }).then(function (r) {
            if (!r.ok) { throw new Error('HTTP ' + r.status); }
            return r.json();
          }).then(function (data) {
            items = data.items;
            counts = data.counts;
            search = !!data.search;
            header();
            show(data.start === null ? items.length : data.start);
          }).catch(function () {
            main.textContent = '';
            main.appendChild(el('p', 'loading', 'Cannot load the review. Is openjournal-migrate review still running?'));
          });
        })();

        """#
}
