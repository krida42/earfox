# Earfox — specification

A native macOS app that records or imports audio, transcribes it cleanly with speaker names, has an LLM review the transcript, and can then format it.

UI labels are quoted in English below; the app is fully localized in French and English.

## Principles

- **The raw transcript is never overwritten.** Each step (review, formatting) produces its own layer, and every change keeps its original.
- **Nothing is lost silently.** Every change made by the LLM is visible, traceable and reversible.
- **Local or online, your choice.** Local models: one click to download, enable or delete. Online models: all you need is an API key.
- **A restrained interface.** Everything in its place, no clutter, gentle Apple-style animations, a cute tone (fox mascot).

## Flow

1. **Source**: record a call (microphone + Mac audio) or an in-person meeting (microphone only), or import an audio/video file.
2. **Transcription + diarization**: word-level timestamps, split by speaker.
3. **LLM review**: 3 levels — `safe correction` (applied, highlighted in blue, reversible), `suggestion` (proposed, not applied), `needs you` (a question, highlighted in amber, with ▶︎ to replay the passage). An "N to check" counter; ⌘↩ goes to the next one.
4. **Speakers** (optional): rename "Speaker 2" to "Julie" everywhere.
5. **Formatting** (optional): see below.
6. **Export**: copy, Markdown, TXT, SRT/VTT, JSON.

## Decisions

| Topic | Decision |
|---|---|
| Platform | Mac only, macOS 26 or later |
| Audio language | Detected automatically, can be forced |
| Interface language | French + English (String Catalog) |
| Captured audio | All Mac audio by default, with an "only this app" option |
| Echo cancellation | **Off by default**: macOS voice processing acts on the microphone itself, and lowers or cuts it in Discord, Zoom… while recording. Available for people using speakers, with a warning; any captured echo is removed during transcription |
| Starting a recording | Manual in v1: menu bar + global shortcut ⌃⌥⌘R (configurable in Settings, or none; ⌥⌘R alone is taken by VS Code, Cursor and Safari) |
| Live transcription | Not in v1: after the call |
| Audio | Kept after transcription, deleted manually |
| Recording mode | **Call** (microphone + Mac audio, 2 separate tracks) or **In Person** (microphone only); the last choice is remembered |
| Diarization | Done on each track separately, with no assumptions. A voice from the microphone is never confused with a voice from the call |
| Local transcription | See "Robust local transcription" below |
| "You" | Only a suggestion: in a call, if the microphone contains a single voice, your first name is pre-filled and can be changed |
| Voiceprints | v2; nothing is planned for it in the code yet (no structure) |
| Context + glossary | An optional "context" field before processing, sent to the LLM only (no transcription engine has a field for it) + a global glossary that grows with every accepted correction, sent to the transcription engine (Scribe keyterms, Whisper prompt) and to the LLM |
| Summary / action items / chapters | Out of scope for v1 |
| Theme | Light + dark, following the system |
| Number of voices | "Auto" by default (an estimate: one more voice is tried, and kept if it is clearly distinct), or forced from 1 to 10 |

## Robust local transcription

Whisper can stop before the end, return nothing at all, switch language from one block to the next (unintended translation) or invent a sentence during silence (for example a subtitle credit).

- **Main cause**: a WhisperKit-specific setting (`firstTokenLogProbThreshold`) rejected the normal decoding whenever speech did not start at the very beginning, then fell back to random sampling. It is disabled.
- **Diarization runs first**: it gives the speech passages. Loud passages it misses (detected from the audio energy) are transcribed too, without verification.
- **Whisper works in windows of ~28 s at most**, cut between two passages, never in the middle of one.
- **A single language**: detected once (or forced), then enforced everywhere.
- **Verification**: a speech passage without text is transcribed again on its own; if it is still empty, it appears as "Untranscribed passage (0:03–0:16)" and can be replayed. Never a global failure or a silent gap: if no passage has any text, the transcript consists only of these markers (kept, not reviewed automatically, to be transcribed again with another engine if needed).
- **Guard against inventions**: text located outside any speech is removed, as are Whisper's well-known stray phrases.
- **Tests**: recordings with 1, 2, 3, 4 and 6 synthetic voices, with ground truth, in `EarfoxTests/Fixtures`.

## LLM review

- **Trigger**: automatic after each transcription if the chosen model has its key ("Review automatically after transcription" setting, on by default). Otherwise, a "Review" button in the header.
- **Models**: Claude Opus 5.5 by default; Claude Fable 5.2, Claude Sonnet 5.5, Claude Haiku 5.5, GPT-6.2 Astra, GPT-6.2 Sol, GPT-5 mini, DeepSeek V4 Pro, and Apple Intelligence (on the Mac, no key, small context window) are also available. MLX (downloaded local LLMs): later, as it needs the Metal toolchain to build.
- **Retired model**: a previously chosen model that is no longer offered is never silently replaced by the default (which may cost more): it stays selected but "not ready", with a message asking to choose another one. Nothing is sent until another model is chosen.
- **What the LLM fixes**: misheard words (proper nouns, jargon, homophones, cut-off words), obvious inconsistencies. **Never**: rewording, fixing the grammar of spoken language, removing verbal tics (that is formatting), translating, changing speakers, touching untranscribed passages.
- **A separate layer**: `review.json`, next to `transcript.raw.json`. Each proposal keeps the original text. Transcribing again archives the review (`review-<date>.json`); the confirmation sheet says so beforehand. Decisions whose text comes back identical, at the same moment (within 1 s) and in a single place, are carried over to the new version; all its turns are then "not reviewed", and the next review (automatic or manual) keeps those decisions.
- **Display in the text**: safe correction = applied, light blue background; suggestion = original text with a dotted underline; needs you = amber background. A click opens a small card under the paragraph: before / after, the reason, and the actions (revert to the original, accept, ignore, choose another option, type your own, ▶︎ replay the passage).
- **Navigation**: "N to check" counter in the header; ⌘↩ goes to the next one.
- **Inspector** (right side, can be hidden): To Check · Context · Glossary.
- **Global glossary**: an accepted term is added automatically with its misheard form; the list can be edited in Settings › Review. Sent to the engine (Scribe keyterms) and to the LLM.
- **Context**: an optional field in the "Transcribe" card and in the inspector; sent to the LLM (no transcription engine has a field for it; the glossary terms are what goes to the engine). Changing it afterwards offers to run the review again.
- **Long recordings**: split into blocks of a few thousand words, with some surrounding text for meaning.

## Recording

- **Tracks**: during capture, mono 24 kHz CAF files written as the recording goes (recoverable after a crash); on stop, `tracks/mic.m4a`, `tracks/system.m4a` and an `audio.m4a` mix for playback.
- **After stopping**: transcription starts on its own with the default engine if it is ready. A capture recovered after a crash is added to the library without being transcribed (the "Transcribe" card waits).
- **Transcribing a call**: each track is transcribed separately (`tracks/<track>.transcript.json`, the true raw transcript of each track), then both are merged by timestamp into `transcript.raw.json`. Voices from the microphone and from the call are never mixed. Residual echo: a microphone passage that repeats the call at the same moment is removed from the merge; the number of removed words and their ranges are recorded in `recording.json` (`echoRemoval`). A track without speech does not make the other one fail; if both are empty, a new attempt transcribes them again (they are not reused).
- **"You"**: first name in Settings; in a call, if the microphone track has a single voice, that speaker gets the first name (editable).
- **Menu bar**: fox icon (red dot while recording, ring while preparing and finalizing); "Record a Call" / "Record a Meeting"; while recording, the duration and "Stop".
- **Global shortcut**: ⌃⌥⌘R by default (start/stop, last mode). Settings › Recording: ⌃⌥⌘R, ⇧⌥⌘R, ⌃⌥R, ⌥⌘R or none; if it is already taken, Settings says so and it is not shown anywhere else. Discreet feedback: a short system sound and a floating HUD-style panel, without a system notification. While preparing, it cancels; while finalizing, the request is held and the next recording starts right after (a second press cancels it).
- **Failures**: shown as a banner above the main area, which stays usable; the window opens if it was closed. After a failure on stop, the raw audio is kept (picked up at the next launch) and "Try Again" finalizes it right away.
- **Recovery at launch**: an interrupted capture is finalized and added to the library. A capture with no sound at all is filed away without a banner (terminal case). A capture that could not be finalized is listed in a banner, with its files kept; a track with a damaged header is set aside (`mic.caf.damaged`) and, if nothing else could be recovered from the folder, it stays listed at each launch.
- **Quitting** (⌘Q) while recording: the recording is stopped and kept. During a transcription, review or formatting: an alert explains that the result would be lost, and may already have been billed, with the choice to wait or quit anyway.
- **Window**: a "Record" button at the top of the sidebar, a choice of mode and audio source, then a recording view (levels, duration, Stop).

## Formatting (optional)

"Clean verbatim" style:

- **LLM**: punctuation and paragraphs only.
- **Fixed rules** (using word timestamps) for filler sounds:
  - "mmh", "mm-hmm" making up a whole turn = an answer → kept;
  - "euh", "um" and the like in the middle of a sentence → removed;
  - followed by a real pause → replaced with "…" (the hesitation is preserved).
- **Kept by default**: verbal tics ("du coup", "en fait", "like", "you know") and interjections. A setting removes the tics.
- **Non-verbal sounds**: [laughter], [sigh]… when the engine detects them (Scribe does).
- **Guard**: word-by-word comparison with the reviewed version; only allowed removals get through.
- **Model**: the same as for the review (same key). Without it, formatting uses the fixed rules alone, and says so.
- **Three views: Raw / Reviewed / Clean**; in Clean, holding ⌥ shows the removed words in gray where they were.

## MCP server

`earfox-mcp` lets any MCP client (an AI app or agent) read the transcripts. It is a separate executable inside the app (`Earfox.app/Contents/Helpers/earfox-mcp`); nothing starts it until the user adds it to a client.

- **Read-only**: no writes, no network access, no Keychain access. It reads the library folder at each call, whether the app is open or not.
- **Client-neutral**: standard stdio transport, tools only (no resources, prompts or server instructions, which not every client reads), plain-text results, simple JSON schemas. The official Swift SDK serves both protocol generations (`initialize`, and stateless 2026-07-28).
- **Tools**: `list_recordings` (title and date filters), `search_transcripts` (passages containing every word or longer words that start with it, ignoring case, accents and the punctuation around the words, with the time and speaker), `get_transcript` (one page at a time).
- **Text served**: the reviewed text, that is the raw words with the proposals in effect. A review made for another version of the transcript is ignored, and `get_transcript` and `search_transcripts` say so. Untranscribed passages are shown.
- **Bounded results**: a page holds about 12,000 characters. Turns longer than 150 words are split into numbered passages; the numbers depend only on the raw transcript.
- **Nothing is hidden**: unreadable recordings are counted or listed, a file in a newer format is refused with a message, and so is an argument the tool does not know. A capture in progress is left out until it is saved.
- **Another library**: `--library <folder>` or `EARFOX_LIBRARY`.

## Stack

- SwiftUI, Swift 6 (MainActor isolation by default), project generated by XcodeGen (`project.yml`).
- Storage: one folder per recording in `~/Library/Application Support/Earfox/Library/<id>/` — `recording.json` (metadata, speakers, removed echo), the audio, `transcript.raw.json` (never modified; for a call, it is the merge of the tracks, and the true raw transcript of each track is in `tracks/<track>.transcript.json`), then the following layers (`review.json`, `formatted.json`). API keys live in the Keychain and are read off the main thread; a Keychain refusal is reported as such (never as a missing key), and a key never appears in a stored error message.
- Nothing is overwritten, everything is archived alongside: `transcript.raw-<date>.json` and `speakers.raw-<date>.json` (new transcription), `review-<date>.json`, `formatted-<date>.json`, `tracks/<track>.transcript-<date>.json`.
- A paid transcription is never lost: it is first written separately (`transcript.raw.pending.json`), or to `~/Library/Application Support/Earfox/Rescue/` if the folder is not writable (the error message mentions the copy). After a crash or a write failure, it is offered again, and a new attempt with the same engine picks it up instead of paying twice; with another engine, it is archived.
- Recording: Core Audio process taps (system audio) + microphone (optional echo cancellation, off by default), 2 tracks.

| Role | Local | Online |
|---|---|---|
| Transcription | WhisperKit (Whisper large-v3-turbo and smaller); Parakeet v3 through FluidAudio (later); Apple SpeechAnalyzer (later) | ElevenLabs Scribe v3; OpenAI gpt-4o-transcribe-diarize (retired by OpenAI on February 26, 2027; as of December 2026 its replacement, `gpt-transcribe`, does not separate voices) |
| Diarization | FluidAudio | Included in Scribe and OpenAI |
| LLM | Apple Intelligence (Foundation Models); MLX Swift later (needs the Metal toolchain) | Anthropic (Claude Opus 5.5 by default, Fable 5.2, Sonnet 5.5, Haiku 5.5), OpenAI (GPT-6.2 Astra and Sol, GPT-5 mini), DeepSeek (V4 Pro) |

Recommended chain: **Scribe → Claude**.

Only Whisper has a queue: local transcriptions run one at a time, and its models are unloaded after each one. Online transcriptions, reviews and formatting run in parallel. The model manager shows the disk space used and remaining.

## Design

- Apricot/coral accent color taken from the logo (a stronger version for legibility), very soft cream/peach backgrounds, touches of pink.
- The fox: app icon and mascot (empty screens, loading).
- Layout: sidebar (library, search, grouped by date) · center (document-style transcript, colored speaker bubbles, step indicator) · bottom (player with a waveform colored by speaker, current sentence highlighted) · right (inspector that can be hidden: to check, context, glossary).
