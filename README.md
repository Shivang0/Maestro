# Maestro

A passive, always-on-top macOS overlay that watches your screen, remembers what
you do, and at moments of decision whispers what the masters of that domain
would do — blended from a curated canon and biased against your defaults.

This repo is the hackathon MVP: shopping, communications, calendar.

## Architecture (1-pager)

```
NSWorkspace + AppleScript URL + CGWindowList + Vision OCR
    │
    ▼
TriggerEngine (3 rules, per-rule debounce)
    │
    ▼
RetrievalService (NLEmbedding · cosine top-K · canon + persona)
    │
    ▼
PIIScrubber (emails, phones, addresses, cards) → AuditLog (JSONL)
    │
    ▼
Anthropic Messages API (claude-haiku-4-5, emit_whisper tool)
    │
    ▼
WhisperPanelController (NSPanel @ statusBar level, all Spaces, never steals focus)
```

All observation, embeddings, persona, canon, audit logs stay on disk. The only
thing leaving the Mac is `{domain, 3 persona facts, canon block, scrubbed OCR
≤500 chars, slider value}` per trigger.

## Quick start (no Xcode required)

The `app` target builds the `.app` directly via `swiftc` against the macOS SDK
that ships with Command Line Tools — full Xcode is not needed for a Debug build.

```bash
cp .env.example .env                       # paste your ANTHROPIC_API_KEY
make install-brain                         # populates ~/CanonBrain/ from bundled defaults
make obsidian-smoke                        # writes 3 sample whispers to your Obsidian vault — verify the integration
make run                                   # compiles, codesigns ad-hoc, and launches Maestro.app
```

If you have full Xcode installed and prefer to open the project there:

```bash
brew install xcodegen
make project                               # generates Maestro.xcodeproj
open Maestro.xcodeproj                     # then Cmd+R
```

When the app first runs you must grant:

1. **Screen Recording** — System Settings → Privacy & Security → Screen Recording
2. **Accessibility** — System Settings → Privacy & Security → Accessibility
3. **Automation** — first AppleScript URL probe will prompt for Safari/Chrome/Arc

For demo Macs, grant these the night before and **reboot** to clear stale TCC
state.

## Hotkeys

| Combo | What it does |
|------|--------------|
| ⌥⌘Space | Toggle the whisper panel visibility |
| ⌥⌘. | Fire the next canned whisper from `replay.json` (no network) |
| ⌥⌘K | Open settings dialog |

## Replay Mode (stage-safe demo)

Live triggers are best-effort. For stage you should rely on `Resources/replay.json`
+ ⌥⌘. — the panel renders three canned `Whisper` objects in order, with zero
network dependency. Edit `~/CanonBrain/replay.json` to override at runtime.

Each replay press:

1. Renders the next canned whisper in the floating panel
2. Appends a JSONL entry to `~/CanonBrain/.audit/prompts.jsonl`
3. Writes a markdown note into `<obsidian-vault>/Maestro/<timestamp>-<domain>.md`
4. Adds a one-line entry under `## Maestro whispers` in today's `Daily/<date>.md`
5. Updates the per-domain Map of Content note `Maestro/_MOC-<domain>.md`

## Obsidian integration

Maestro ships with `obsidian-second-brain`-style writes:

- **Vault detection**: reads `~/Library/Application Support/obsidian/obsidian.json`
  and prefers your iCloud-synced vault. Override with `MAESTRO_OBSIDIAN_VAULT=<path>`.
- **AI-first frontmatter**: `type`, `date`, `domain`, `cite`, `canon_bias`, `tags`,
  `ai-first: true` — every note is structured for future-Claude retrieval.
- **Wikilinks**: every cited author (`[[KONDO]]`), app (`[[Google Chrome]]`),
  domain (`[[Communications]]`), and your name (`[[Shivang]]`) are linked.
- **Daily rollup** under `Daily/YYYY-MM-DD.md` and a per-domain MOC at
  `Maestro/_MOC-<domain>.md`.
- **`_CLAUDE.md` index** at `Maestro/_CLAUDE.md` describes the folder's purpose.

Run `make obsidian-smoke` to dry-fire 3 sample whispers and confirm the writes
reach your vault before stage.

## What leaves your Mac

Per trigger, the Anthropic POST body contains exactly:

- domain id (`shopping` / `comms` / `calendar`)
- 3 persona-fact strings, retrieved from `~/CanonBrain/Profile/persona.md`
- the full canon block for the domain (≤800 tokens)
- a PII-scrubbed OCR snippet (≤500 chars)
- the bias-slider value (0–100)

Every outbound prompt is appended to `~/CanonBrain/.audit/prompts.jsonl`. Open
it any time from the menu bar via "Show what I sent."

## Domains

### Shopping
- **Trigger:** Amazon `/dp/<ASIN>` or Etsy `/listing/` URLs.
- **Canon:** Kondo · Newport · Wirecutter · Robin · Leonard.
- **Cite format:** `KONDO·WIRECUTTER`

### Communications
- **Trigger:** Mail / Gmail compose / Slack / Messages window with apology
  preamble OCR (`just wanted`, `sorry to bother`, `no worries if not`,
  `ASAP`, ≥3-word ALL CAPS).
- **Canon:** Stone/Patton/Heen · Captain Awkward · Rosenberg · Perel · Grant.
- **Cite format:** `STONE·PATTON·HEEN`

### Calendar
- **Trigger:** Google Calendar `eventedit` URL OR window title contains
  "New Event"/"Schedule" with a duration field.
- **Canon:** Newport · Burkeman · Grant · Graham · Ferriss.
- **Cite format:** `NEWPORT·FERRISS`

## File layout

```
Maestro/
├── Maestro/                # Swift sources (one folder per concern)
│   ├── MaestroApp.swift
│   ├── MaestroCoordinator.swift
│   ├── Domain/
│   ├── Triggers/
│   ├── Retrieval/
│   ├── Privacy/
│   ├── Reasoning/
│   ├── UI/
│   ├── Hotkeys/
│   ├── Replay/
│   └── Support/
├── Resources/replay.json   # canned demo whispers
├── CanonBrain/             # bundled defaults; copied to ~/CanonBrain/
│   ├── Canon/{shopping,comms,calendar}.md
│   └── Profile/persona.md
├── Scripts/install-canonbrain.sh
├── project.yml             # XcodeGen
├── Makefile
└── .env.example
```

## Stage demo (60s, locked)

1. Open Amazon product page (item the user has previously returned).
2. ⌥⌘. → "*You returned a Stanley 40oz on March 14 — 'lid leaks.' Wirecutter's
   pick is the Hydro Flask 32oz Wide Mouth, $33. Skip this.*" — `WIRECUTTER · KONDO`
3. Drag bias slider to 10 → ⌥⌘. fires next replay; demonstrate the slider's
   live read on the panel header.
4. Switch to Gmail compose with apology-laden draft.
5. ⌥⌘. → comms whisper.
6. Switch to Calendar new-event modal → ⌥⌘. → calendar whisper.

Live API path is the *backup*. Replays are primary on stage.

## Cost

Live whispers: `claude-haiku-4-5`, ~600 in / ~80 out. Daily persona summary:
`claude-sonnet-4-6`, ~3k in / ~250 out. Embeddings are Apple `NLEmbedding`
(on-device, free). Total expected hackathon spend: under \$5.

## What we did not ship

- Mobile / Windows / Linux. macOS-only.
- Voice/audio capture. Screen + OCR only.
- Auto-execution of suggestions. Whisper only.
- Free-form chat. The whisper *is* the UI.
- Vision API. Outbound is text only.
- screenpipe daemon integration (planned; the retrieval layer is ready to read
  from `~/.screenpipe/db.sqlite` once wired).

## License

Hackathon MVP — internal use only until further notice.
