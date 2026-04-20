# LocalDictate

Hold **Right Option**, speak, release → transcript pastes at the cursor.
Menu-bar macOS app, ~140 KB binary, zero runtime dependencies, **100% on-device**.

No API keys. No network. No cloud. Your audio never leaves your Mac.

## How it works

| Stage | Implementation |
|-------|----------------|
| Global hotkey | `CGEventTap` on `kCGEventFlagsChanged` for keycode 61 (right_option) |
| Recording | `AVAudioEngine.inputNode.installTap` → `AVAudioFile` (PCM16 WAV) |
| Transcription | `SFSpeechRecognizer` + `SFSpeechURLRecognitionRequest` with `requiresOnDeviceRecognition = true` |
| App-aware formatting | Detects frontmost app, applies terminal / code / chat / prose rules |
| Paste | Save pasteboard → set transcript → synthetic ⌘V → restore pasteboard |
| Logging | SQLite at `~/Library/Logs/LocalDictate/events.db` |

Speech recognition runs on Apple's **on-device** Speech model — the same model
that powers system Dictation. On Apple Silicon it executes on the Neural Engine.
The first time a locale is used, macOS downloads the on-device asset in the
background; subsequent dictations are fully offline.

## Build

Requires macOS 13+ and the Xcode command-line tools (`xcode-select --install`).

```sh
make build           # produces build/LocalDictate.app
make install         # optional: copies to /Applications
open build/LocalDictate.app
```

By default the build is **ad-hoc signed** (`SIGN_ID=-`). To keep macOS TCC
grants (Accessibility, Input Monitoring) stable across rebuilds, sign with a
stable identity:

```sh
make build SIGN_ID="Apple Development: Your Name (TEAMID)"
```

## First run

1. A `🎙` icon appears in the menu bar.
2. Hold Right Option. macOS will prompt for:
   - **Accessibility** (to observe the keypress and post synthetic ⌘V) — grant, relaunch.
   - **Input Monitoring** (required for `CGEventTap`) — grant, relaunch.
   - **Microphone** (to record) — grant.
   - **Speech Recognition** (to transcribe on-device) — grant.
3. Release Right Option → transcript pastes where your cursor is.

Recordings under ~0.2 s are discarded (prevents accidental taps).

## Privacy

- Audio is written to a temp WAV, fed to `SFSpeechRecognizer` on-device, and
  then deleted. Nothing is uploaded.
- Transcripts (raw + formatted) are logged to a local SQLite DB at
  `~/Library/Logs/LocalDictate/events.db` so you can review / export / clear.
  Delete the DB any time — the app will recreate it.
- To verify nothing leaves the Mac while dictating:
  ```sh
  sudo lsof -i -nP | grep LocalDictate
  ```

## Change the hotkey

Edit `Sources/main.swift`:

```swift
let HOTKEY_KEYCODE: CGKeyCode = 61     // right_option
```

Alternatives from `<HIToolbox/Events.h>`:

| Key | Code |
|-----|------|
| right_option | 61 |
| right_command | 54 |
| caps_lock | 57 |
| F13 | 105 |
| F14 | 107 |
| F19 | 80 |

For modifier keys the tap reads `.flagsChanged` (current code). For regular
keys switch the event mask to `.keyDown | .keyUp`.

## Change the locale

Runs as `en-US` by default. To switch, set the user default:

```sh
defaults write app.localdictate settings.locale "en-GB"
```

Only locales with `supportsOnDeviceRecognition == true` are accepted — the app
refuses to fall back to network recognition.

## Recent dictations

Menu bar → **Show Recent Dictations…** shows raw / final text, target app,
latency, and audio stats for the last 50.

Raw SQL access:

```sh
sqlite3 ~/Library/Logs/LocalDictate/events.db \
  "SELECT datetime(ts,'unixepoch','localtime'), app_name, stt_ms, final_text
   FROM recordings ORDER BY id DESC LIMIT 20"
```

## Troubleshooting

- **Hotkey does nothing** — check Accessibility + Input Monitoring are both on.
  Re-toggle after any rebuild if signing identity changed.
- **"On-device recognition unavailable"** — the selected locale hasn't
  downloaded its on-device asset yet, or your macOS version doesn't support
  it. Try `en-US`, wait a minute, try again.
- **"Speech Recognition permission denied"** — System Settings → Privacy &
  Security → Speech Recognition → enable LocalDictate.
- **Rebuild wipes Accessibility / Input Monitoring grants** — ad-hoc
  signatures change every rebuild. Either re-toggle after each build or pass
  `SIGN_ID=` with a stable identity.

## Files

- `Sources/main.swift` — all logic, ~600 lines
- `Info.plist` — `LSUIElement`, microphone + speech usage strings
- `Makefile` — `swiftc` → bundle → codesign

## License

MIT. See [LICENSE](LICENSE).
