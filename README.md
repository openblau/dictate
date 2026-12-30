# Dictate

Dictate is a macOS menu bar app for recording speech, transcribing it live at the cursor with [TinyASR](https://huggingface.co/TelegramMessenger/TinyASR), and inserting the final transcription into the focused text field.

While recording, Dictate shows the live transcript in a small overlay just below
the text cursor and an active microphone in the menu bar. By default, Dictate
streams live audio incrementally into TinyASR's native streaming session with
real-time partials and full-context open-sentence updates; once two consecutive
updates agree on a word and everything before it, a soft left-to-right sweep
develops it to full strength. Apps that do not report the cursor position, such
as Chrome's web fields, place the overlay at the field's first line, and apps
without an accessible field place it at the mouse pointer.

The text field itself is written once, when recording stops: Dictate runs one
final pass with the same loaded weights, develops the whole transcript in the
overlay, and inserts it at the cursor captured when recording began. Native
fields that answer Accessibility are edited in place. Web fields in Safari,
Chrome, and Electron apps such as Discord, plus fields that do not answer
Accessibility, such as Sublime Text's editor or GPU-rendered terminals, receive
the text as keystrokes while that app stays frontmost. Safari reports
Accessibility edits to web fields as successful without applying them, and rich
web editors such as X's composer ignore value writes, so keystrokes are the
reliable path. Final text is trimmed without rewriting identifiers, symbols, or
instructions; an LLM cleanup stage is not part of this workflow.

Hold the right Option key to record and release it to stop, or double-tap it to
lock recording on until the next right-Option press stops it. A single tap does
nothing, so right Option stays usable as an ordinary modifier. Dictate opens
and verifies the microphone silently, discards that warm-up audio, then plays a
short two-note ready chime; speech after the chime is what enters the recording. A distinct
stop cue plays once the microphone closes, including at the recording time
limit, while final transcription continues.

Dictate records from the input chosen under **Input** in the menu bar. The
default follows System Settings, which is rarely what you want if you speak into
an audio interface while the Mac's default input is still the built-in
microphone — pick the interface once and Dictate remembers it, falling back to
the system default whenever that device is unplugged. A recording that never
rises above silence is reported by name instead of submitted to the recognizer.

Dictate does not call a recording ready until microphone buffers have actually
reached its WAV file. If macOS changes an input route during startup or capture
— common when Bluetooth headphones switch profiles — Dictate resolves a fresh
CoreAudio device ID and retries within a fixed bound. An input-only AUHAL keeps
capture independent of playback, and a watchdog recovers stalled input even when
macOS does not send a route notification. Device setup, chime playback, resampling,
and disk writes run off the UI thread. The resampler flushes its trailing audio
on stop and format changes so key-up does not clip the final syllable.

### Custom words

Some names sound like ordinary words, so the recognizer hears them correctly
and still spells them wrong: a company called Bloxwap is transcribed as "block
swap". **Custom Words…** in the menu bar opens a list of spellings to apply.
Each entry pairs what Dictate hears with what it should write; add `block swap`
→ `Bloxwap` and every dictation writes the name correctly, in the live draft
and in the inserted text.

Matching ignores capitals, only matches whole words, and treats the gaps
between the heard words as optional, so one entry covers "block swap", "Block
Swap", "blockswap" and "block-swap". Target spellings are also fed directly
into TinyASR's built-in BPE shallow-fusion context biasing (so leaving the
left column blank boosts recognition without forcing a regex rewrite). Edits
are saved as you type and apply from the next recording.

## Requirements

- macOS 14+ on Apple Silicon or Intel (`arm64` and `x86_64` Universal 2)
- TinyASR INT4 runtime assets (~46 MB uncompressed / ~39 MiB download; included in packaged apps)
- Rust toolchain (`cargo`, `rustc`, `rustup`) for building the pinned `libtinyasr.a` XCFramework from source
- Python 3.9+ for model setup and bundle verification
- Accessibility access for auto-insert and synthetic paste fallback
- Microphone access

## Local Development

To build the self-contained Universal 2 app and deploy it to
`/Applications/Dictate.app`, run from the repository root or the `Dictate/`
Swift package directory:

```sh
bun dictate
```

This command bundles and verifies the pinned model, signs with the first Apple
Development identity in the local keychain when one is available, and stages
the new bundle before replacing the installed app. If Dictate is running, the
command quits it before deployment and restarts the installed build afterward
through the same verified macOS launch lifecycle.

The launcher identifies the running app by bundle identifier, waits for normal
AppKit cleanup and LaunchServices deregistration, and retries transient macOS
handoff failures such as error `-609`. It only reports success after the exact
new executable has remained running.

Without an Apple Development identity it falls back to ad-hoc signing, which
can require renewed Accessibility and microphone grants after deployment.

From a clean checkout, run:

```sh
./setup.sh
```

Setup builds the pinned universal `TinyASR.xcframework` from
[`dkaraush/tinyasr`](https://github.com/dkaraush/tinyasr), downloads and
verifies every file of the pinned TinyASR model pack, and then builds the
release executable. No separate transcription executable or Homebrew STT
formula is required. Setup prints the built executable path.
Use `bun dictate` to build and deploy the app, or `./bundle.sh` to build a local
app bundle with macOS permissions.
The built executable is located at:

```sh
"$(pwd)/Dictate/.build/release/Dictate"
```

The development executable infers the repository root from its SwiftPM
`.build` path, so it discovers models installed under `models/` without a
machine-specific source path. To build the signed local Universal 2 app bundle
instead, run:

```sh
./bundle.sh
open -a "$PWD/Dictate.app"
```

### Debugging in Xcode

Dictate needs a real app bundle to exercise: microphone access, accessibility,
and the menu-bar-only presentation all depend on it, so `swift run` cannot run
the app. To debug it with breakpoints, generate a development Xcode project:

```sh
brew install xcodegen   # once
./scripts/generate-xcodeproj.sh
open Dictate.xcodeproj
```

The project is generated from [project.yml](project.yml) and is not tracked;
regenerate it after adding or removing sources. It reads the same canonical
`Dictate/Info.plist` and entitlements the release path uses, and a build phase
injects `CFBundleVersion` and `CFBundleShortVersionString` from `VERSION`, so an
Xcode build reports the same version as a released one. Its scheme sets
`DICTATE_DEVELOPMENT_ROOT` to `$(SRCROOT)`, because a build running from
DerivedData cannot infer the checkout the way the SwiftPM executable does.

A bare `xcodegen generate` also works. Prefer the script: it additionally fails
when the names in `project.yml` drift from the canonical `Info.plist`, and it
resolves local signing, neither of which a plain `xcodegen` run can do.

Development builds are signed with your own Apple Development certificate, which
the script finds in your keychain and writes to an untracked `Local.xcconfig`.
When the keychain holds several teams, it prefers team `K78G42H4U2`; set
`DICTATE_DEVELOPMENT_TEAM` to choose a different one. This matters for more than trust prompts: an ad-hoc signature's designated
requirement pins the exact code hash, so every rebuild invalidates the
Accessibility and microphone grants and macOS re-prompts on the next paste, while
the stale entry still shows as enabled in System Settings. A certificate identity
keeps that requirement stable, so the grants survive rebuilds. Without a
certificate the project still builds ad-hoc, with that caveat.

After switching signing identities, clear the stale grant once:

```sh
tccutil reset Accessibility com.joeblau.dictate
```

Xcode builds are ad-hoc signed and for development only. Release artifacts still
come from `./bundle.sh`, which is what CI verifies.

See [docs/RELEASING.md](docs/RELEASING.md) for the architecture, signing,
notarization, and required-check policy.

## TinyASR transcription workflow

The app loads [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)
(`en-ru-uk` quantized INT4 Zipformer + Silero VAD + `tinylid` + `tinypar`)
through [`dkaraush/tinyasr`](https://github.com/dkaraush/tinyasr) compiled as a
zero-dependency Universal 2 (`arm64` + `x86_64`) static XCFramework with native
SIMD kernels for Apple Silicon (`i8mm` / `dotprod` / NEON) and Intel (`AVX-512`
/ `AVX2` / `AVX`). Loaded weights remain resident between recordings (~100 MiB
RAM), and startup prewarms the worker thread pool immediately after load.

During capture, live preview feeds 16 kHz mono PCM deltas directly into
TinyASR's native streaming session (`tinyasr_session`), emitting instant
partials and full-context open-sentence updates with built-in Silero VAD and
end-of-turn detection. When **Spoken Language** is set to **Automatic**,
`tinylid` identifies English, Russian, or Ukrainian automatically from speech
activity. On release, the final pass decodes the complete recording with
TinyASR's bounded-window full-context beam search (`beam=4`, ~120× realtime on
Apple Silicon).

Inference is completely offline. Setup is the only download step. Optional
automatic paragraph formatting (`tinypar`, >300 chars) and built-in BPE
shallow-fusion context biasing (using your Custom Words list) can be toggled
under **Accuracy & Models…**.

## Dependency discovery and preflight

Dictate resolves and loads local models before requesting microphone permission
or allocating recording files. Missing, incomplete, unreadable, or incorrectly
sized assets become visible setup errors. Native load failures remain distinct
from successful no-speech results. Startup logs include the backend version and
resolution source; paths remain private and dictated text is never logged.

Model directories are searched in this order:

1. `DICTATE_MODEL_PATH`, an explicit directory override (relative paths resolve
   against the working directory). An invalid override fails without fallback.
2. Bundled `Contents/Resources/models/tinyasr-en-ru-uk`.
3. `models/tinyasr-en-ru-uk` under `DICTATE_DEVELOPMENT_ROOT`, the
   checkout inferred from a SwiftPM executable, the working directory, and its
   parent.
4. `~/Library/Application Support/Dictate/models/tinyasr-en-ru-uk`.

An incomplete preferred directory fails without silently selecting other weights.
When migrating from Parakeet, rerun `./setup.sh` to install TinyASR and unset
any `DICTATE_MODEL_PATH` override pointing at `parakeet-ultra-coreml`.

## Pinned model supply chain

[`tinyasr-model.json`](Dictate/Sources/Dictate/Resources/tinyasr-model.json)
pins the Hugging Face model repository, immutable revision, and exact compressed
and uncompressed sizes and SHA-256 digests for all 4 runtime files
(`en-ru-uk.tzf`, `silero_vad.onnx`, `tinylid.bin`, `tinypar.tpar`).
[`dependencies.env`](dependencies.env) mirrors the reviewed model identity and
pins the exact `dkaraush/tinyasr` source commit built into
`Dictate/Vendor/TinyASR.xcframework`; tests prevent those values from drifting.

The model installer verifies cached assets before avoiding the network. Downloads
use the immutable revision, bounded retries, and a temporary directory. Every
`.gz` archive is verified by size and SHA-256, decompressed, and re-verified
against its uncompressed size and digest before installation. A corrupt existing
cache is retained under an `.invalid.<uuid>` directory after a verified
replacement is ready; failed downloads leave the prior cache untouched.

Setup, bundle assembly, and bundle verification use the same verifier:

```sh
./scripts/dependency-tool.sh verify-model ./models/tinyasr-en-ru-uk
```

Production setup and release reject alternate model manifests. Developer ID
bundling also rejects manifest overrides. CI uses a small deterministic fixture
to verify packaging, plus real TinyASR inference on both `arm64` and `x86_64`
(under Rosetta).

To update the dependency, review the `dkaraush/tinyasr` source revision, the
immutable Hugging Face model revision, every file size and digest, the resolver
contract, and native inference checks together. Run the Swift, model-installer,
lint, and bundle gates before publishing.

[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)
and [`dkaraush/tinyasr`](https://github.com/dkaraush/tinyasr) are licensed under
Apache License 2.0.

## Homebrew Tap

Once the tap is published, install with:

```sh
brew tap joeblau/tap
brew install --cask dictate
```
