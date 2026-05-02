# Maestro MVP — Implementation Plan

**Status:** scaffolded · 2026-05-01
**Owner of code:** C (with shared canon files from B and persona/audit from A)

## Goals

Ship a 60-second stage demo of an always-on-top macOS overlay that whispers
expert-canon-biased advice at three universal moments of decision: shopping,
communications, calendar.

## Build sequence

1. **Project + permissions** — `project.yml` (XcodeGen), `Info.plist` with
   `LSUIElement = true`, `NSAppleEventsUsageDescription`, `NSScreenCaptureDescription`.
   Entitlements: `app-sandbox: false`, `automation.apple-events: true`,
   `network.client: true`.
2. **Overlay UI** — `WhisperPanelController` owns a non-activating `NSPanel`
   at `.statusBar` level with `[.canJoinAllSpaces, .stationary, .ignoresCycle,
   .fullScreenAuxiliary]`. SwiftUI `WhisperView` renders italic suggestion,
   faded alternative, ALL-CAPS cite, 0–100 bias slider. Fade 250ms / hide 12s
   / hover 60s.
3. **Trigger engine** — 1.2s polling timer. `SystemSnapshot` reads frontmost
   app via `NSWorkspace`, browser URL via AppleScript, window title via
   `CGWindowListCopyWindowInfo`, OCR via `VNRecognizeTextRequest` over a
   `SCScreenshotManager` capture. `TriggerRule` protocol; one rule per domain.
   Per-rule debounce: 8s / 12s / 15s.
4. **Retrieval** — Apple `NLEmbedding` (sentence model, .english). Embed
   canon chunks at first read; cache by mtime. Cosine top-3 persona facts +
   top-2 canon chunks at trigger time.
5. **Privacy gate** — `PIIScrubber` regex over emails / phones / addresses /
   cards / SSNs. Hard truncate to 500 chars. `AuditLog` JSONL append.
6. **Reasoning** — `AnthropicClient` POSTs to `v1/messages` with
   `tool_choice: emit_whisper`, parses `content[].input` for the tool call,
   one retry with 600ms backoff. `PromptAssembler` enforces PRD §12 template
   verbatim with anti-sycophancy guards.
7. **Replay Mode** — `ReplayPlayer` round-robins three canned `Whisper`s
   from `Resources/replay.json` (or `~/CanonBrain/replay.json` override).
   Wired to ⌥⌘. via `HotkeyManager` (Carbon).
8. **Hotkeys + menu bar** — Carbon `RegisterEventHotKey` for ⌥⌘Space, ⌥⌘.,
   ⌥⌘K. `MenuBarController` for Settings · Show what I sent · Pause/Resume ·
   Quit.

## Things explicitly skipped

- screenpipe daemon. We left the retrieval layer agnostic to the source so
  Person A can attach it later by appending observations into the persona-fact
  pool.
- sqlite-vec. Apple `NLEmbedding` is in-process and fast enough for top-K over
  ≤30 chunks; we don't need a vector DB at this scale.
- Streaming the Anthropic response into the UI. Tool-call only; we await the
  final input. Latency is dominated by the model, not the network.
- Daily persona summary cron. Hand-authored `persona.md` is sufficient for the
  demo. The `DispatchSourceTimer` skeleton can land later.

## Risk register

| Risk | Mitigation |
|------|------------|
| Live API rate limit / outage on stage | ⌥⌘. replay path is primary, API is backup |
| Trigger over-fires | Per-rule debounce + 30-min same-domain dismissal cooldown |
| Whisper sounds preachy | System prompt anti-sycophancy guards, 22-word hard truncate post-decode |
| Permission flow eats demo time | Pre-grant + reboot demo Mac the night before |
| OCR leaks PII | Regex scrub → 500-char truncate → audit-log replay before send |

## Acceptance check

`make smoke` validates files exist + replay.json parses. `make run` builds and
launches. Manual checklist: hotkeys fire, panel renders over Chrome+Safari,
audit log appends, slider visibly changes whisper at 10 vs 95.
