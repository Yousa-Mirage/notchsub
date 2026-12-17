<p align="center"><img src="docs/assets/icon.png" width="128" alt="NotchSub icon"></p>

<h1 align="center">NotchSub</h1>

<p align="center"><b>Live subtitles and translations for any audio on your Mac, shown in a panel that drops down from the notch.</b><br>
Free, open source and fully on-device.</p>

<p align="center">
  <a href="https://github.com/wutlu/notchsub/releases/latest/download/NotchSub.dmg"><b>Download for Mac</b></a> ·
  <a href="https://wutlu.github.io/notchsub/">Website</a>
</p>

---

Click the notch and NotchSub starts listening to whatever your Mac plays (YouTube, Zoom, podcasts, streams). It shows the translation in large text with the original line underneath.

- **Private.** Speech recognition ([WhisperKit](https://github.com/argmaxinc/WhisperKit)) and translation ([Apple Translation](https://developer.apple.com/documentation/translation)) run on your Mac. No account, no cloud.
- **System audio by default.** Uses a Core Audio process tap. The microphone is used only if you turn on **Transcribe my microphone** in Settings: your own speech is then transcribed separately, saved in the meeting records as “Me” and, optionally, shown in the notch.
- **99 spoken languages**, translated into ~20 languages on-device. The interface is in English, Simplified Chinese and Traditional Chinese and follows your system language.
- **Native and lightweight.** Swift, SwiftUI and AppKit, accelerated by the Neural Engine.

## Install

**One line (recommended):**

```bash
curl -fsSL https://wutlu.github.io/notchsub/install.sh | bash
```

**Or** download [`NotchSub.dmg`](https://github.com/wutlu/notchsub/releases/latest/download/NotchSub.dmg) and drag the app into Applications. The app isn't notarized yet, so the first time you open it, go to System Settings → Privacy & Security and click **Open Anyway**.

Requirements: Apple Silicon Mac (M1 or newer), macOS 26 or later.

On first launch a welcome window walks you through the languages, the speech recognition engine and the System Audio Recording permission. Nothing is downloaded until you click: Apple Speech needs a small system download for your language; Whisper (any language, automatic detection) needs a ~630 MB model, which macOS compiles for the Neural Engine the first time it is used (this can take several minutes; later starts take a few seconds). The model loads when you start subtitles and is unloaded again after 15 idle minutes. To get translations, download the offline translation languages in the welcome window or in Settings → General → Offline translation languages → Download. You can reopen the welcome window from the menu bar (Getting Started…).

Click the notch to start. **Pause** keeps the same meeting open and **Resume** continues it; **End Meeting** saves it to Meeting Records (and runs the automatic summary if it is on). Hiding the panel doesn't stop the subtitles: a red dot beside the notch shows that NotchSub is listening.

## Build from source

```bash
git clone https://github.com/wutlu/notchsub && cd notchsub
./scripts/build-app.sh --run          # builds build/NotchSub.app and opens it
```

Requires the full Xcode (27.x, Swift 6.2 or newer), not just the Command Line Tools: the SwiftUI macro plugins ship only with Xcode.

With [just](https://github.com/casey/just) installed, the `justfile` wraps the common commands (`just` lists them):

```bash
just run --settings   # build and open the development build (arguments go to the app)
just install          # build, replace /Applications/NotchSub.app and open it
just test             # unit tests
just selftest /tmp/t.aiff --engine speech
just try history      # open a window on scratch data (also llm, welcome, open, settings, settings-speech …)
```

The script signs the app with the first valid "Apple Development" certificate in your keychain (override with `CODESIGN_IDENTITY`), and falls back to ad-hoc signing. A stable certificate keeps the System Audio Recording permission across rebuilds. After packaging it checks the SDK version recorded in the binary. SwiftPM and Xcode would otherwise record the deployment target there, so `Package.swift` passes the real version to the linker (`linkedSDKVersion`); update it when the script reports a mismatch after an Xcode upgrade.

| Path | What's inside |
|---|---|
| `Sources/NotchSub/Notch` | Notch panel (NSPanel), shape, click handling, subtitle UI |
| `Sources/NotchSub/Audio` | System audio capture (process tap), 16 kHz resampling, VAD |
| `Sources/NotchSub/Transcription` | Transcription engines (WhisperKit with streaming partial/confirmed segmentation, Apple SpeechTranscriber) and the engine factory |
| `Sources/NotchSub/Translation` | Apple Translation session |
| `Sources/NotchSub/Pipeline` | Audio → text → translation → UI |
| `Resources/Localizable.xcstrings` | All UI strings and their translations (String Catalog) |
| `Resources/InfoPlist.xcstrings` | Localized Info.plist text (the audio and microphone permission prompts) |
| `scripts/check-localizations.swift` | Build-time check that every string is translated |
| `design/make-icon.swift` | The app icon, drawn in code (`scripts/make-icns.sh`) |
| `docs/` | Website (GitHub Pages) and `install.sh` |

Test the speech pipeline without using the speakers:

```bash
say -o /tmp/t.aiff "Hello, this is a test."
build/NotchSub.app/Contents/MacOS/NotchSub --selftest /tmp/t.aiff --out /tmp/t.tsv
```

The file is fed in real time. At the end it prints per-sentence confirmation latency (median, P90), inference time and real-time factor. Options: `--engine whisper|speech` (default `whisper`; `speech` is Apple's SpeechTranscriber, which falls back to Whisper for `--lang auto` or an unsupported language), `--model <variant>`, `--lang <code|auto>` (default `en`), `--speed <factor>`, `--out <file.tsv>`.

```bash
build/NotchSub.app/Contents/MacOS/NotchSub --selftest meeting.m4a --lang auto --out baseline.tsv
```

Add `--db <file.sqlite>` to also save the run as a meeting record (audio goes to `sessions/` next to the database).

`--llm`, `--settings`, `--history` and `--welcome` open the AI Services, Settings, Meeting Records and welcome windows at launch.

To try the meeting-records window against test data instead of your real records, point the data folder elsewhere (models are not affected):

```bash
open -n --env NOTCHSUB_DATA_DIR=/tmp/notchsub-data build/NotchSub.app --args --history
```

To try a first launch without touching your real settings, also point the settings at a scratch defaults domain (delete it afterwards with `defaults delete notchsub-scratch`):

```bash
open -n --env NOTCHSUB_DATA_DIR="$(mktemp -d)" --env NOTCHSUB_DEFAULTS_SUITE=notchsub-scratch build/NotchSub.app --args --welcome
```

### Releasing

```bash
./scripts/release.sh 0.2.0 --publish   # builds the DMG and zip, then creates a GitHub release
```

## Contributing

Issues and PRs are welcome.

### Localization

UI text is written in English in the code with `String(localized:)`, `LocalizedStringResource` or a SwiftUI string literal (`Text("…")`, `Button("…")`, …). Translations live in String Catalogs: `Resources/Localizable.xcstrings` and `Resources/InfoPlist.xcstrings`. Open them in Xcode or edit the JSON.

`./scripts/build-app.sh` works like Xcode: the compiler records every localizable string (`-emit-localized-strings`, set in `Package.swift`), `xcstringstool sync` adds new strings to the catalog and marks unused ones stale, and the build fails if a string is missing its Simplified or Traditional Chinese translation, is stale, or has mismatched placeholders. Then `xcstringstool compile` writes the `.lproj` files into the app.

To add a string, use it in code, run the build once so it appears in the catalog, and add the `zh-Hans` and `zh-Hant` values.

## License

[MIT](LICENSE)
