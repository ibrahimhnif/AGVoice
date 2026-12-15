# AGVoice

Native macOS menu bar voice-to-text dictation app powered by **Google Antigravity (`agy acp`)** and **Gemini Live API (`gemini-transcribe-live-1`)** — built in pure Swift with zero external dependencies.

## Features

- **Dual Speech Engines** (1-click switch from Menu Bar or Settings):
  - **Antigravity ACP (`agy acp`)**: Uses your existing Google Antigravity subscription with zero extra API keys (`--disable-telemetry` enabled), ~3s turnaround with full native Gemini multimodal audio understanding.
  - **Gemini Live (`gemini-transcribe-live-1`)**: Ultra-low-latency real-time WebSocket streaming (`16 kHz` PCM, Manual VAD `activityStart`/`activityEnd`, native `SMART` cleanup & `customVocabulary` biasing) with live interim transcript preview in the floating HUD. API key is stored securely in **macOS Keychain**.
- **Hybrid Global Hotkey** (default **`Right ⌃`** / Right Control; customizable to any solo modifier like `Right ⌃`, `Right ⌥`, `Fn`, or combo like `⌥Space`):
  - **Hold ≥ 300ms** → Push-to-Talk (release to stop & transcribe)
  - **Tap < 300ms** → Toggle (tap once to start, tap again to stop)
  - **`Esc`** while recording → cancel immediately
  - **Chord guard** → pressing a solo modifier together with another key (e.g. `Ctrl + C`) cancels dictation without interfering with normal shortcuts.
- **Hands-Free Live Chat Mode (Pinned Target + Smart Auto-Enter)**:
  - **Pin any textbox** (Antigravity, ChatGPT, Claude, Slack, etc.) with a **custom Pin shortcut** (e.g. `Right ⌥`, `Fn`, or combo) or **Double-tap `Right ⌃`** (toggleable in Settings).
  - Switch freely to other apps while talking — local **VAD** (`0` network cost while silent, 400ms pre-roll) streams real-time **Gemini Live** preview to the HUD, runs a **0ms local fast-path + 1-token `MINIMAL`-thinking classifier** (`send` / `hold` / `ignore`), respects a **Typing Guard** & 1.0s cancellable countdown, and **Quick-Bounces** `Cmd + V` + `Enter` straight into your pinned textbox before returning focus to your current app.
  - Pressing your normal dictation hotkey (`Right ⌃`) in another app automatically pauses Live Chat, dictates at your current cursor, and resumes Live Chat afterward.
- **0ms Local Indonesian & English Disfluency Scrubber**: Automatically strips lingering verbal fillers (`ee`, `eh`, `anu`, `umm`, `uh`, `hmm`) and accidental word stutters without adding API latency (disabled in Verbatim mode).
- **3 Transcription Modes**:
  - **Smart Clean-up** (default): Removes verbal fillers, fixes punctuation & capitalization, handles self-corrections, preserves natural multilingual / Indonesian-English code-switching.
  - **Verbatim**: Literal word-for-word transcription.
  - **Formal / Email**: Polishes speech into structured professional prose.
- **Wispr Flow-Style Floating Pill HUD**: Compact always-on mini pill (toggleable in Settings) that expands into a live waveform + real-time transcript preview without stealing cursor focus.
- **Clipboard-Safe Auto-Paste**: Pastes directly at your active cursor (`Cmd + V`) and automatically restores your previous clipboard contents.

---

## Install on Another Mac (Prebuilt Release)

1. Go to the **[Releases](https://github.com/ibrahimhnif/AGVoice/releases)** page and download **`AGVoice-vX.Y.Z-macOS-universal.dmg`** (Universal binary for both Apple Silicon & Intel, macOS 14+).
2. Open the `.dmg` and drag **AGVoice.app** into **Applications**.
3. Because release builds are ad-hoc signed (not notarized with a paid Apple Developer ID), clear the quarantine attribute once before opening:
   ```bash
   xattr -cr /Applications/AGVoice.app
   open /Applications/AGVoice.app
   ```
4. In the **Setup & Engine** tab that appears on first launch:
   - Grant **Microphone** and **Accessibility** permissions.
   - For **Antigravity ACP**: ensure `agy` CLI is installed and signed in (`agy login`).
   - For **Gemini Live**: paste your Gemini API key in Settings (stored locally in macOS Keychain, never saved in plain text).

---

## Install on Android (Floating Pill + Voice Keyboard)

AGVoice Android lives in [`android/`](android/) and runs directly against **Gemini Live API (`gemini-transcribe-live-1`)** using your own Gemini API key (stored encrypted in Android Keystore).

- **Two Input Modes Included:**
  - **Floating Pill Overlay**: Draggable pill over any app (`Tap` = toggle, `Hold` = push-to-talk) with live waveform, interim transcript preview, and auto-inject via Accessibility Service (clipboard fallback included).
  - **AGVoice Voice Keyboard (IME)**: Native voice keyboard you can switch to from Gboard anytime — commits text directly into any input box without requiring Overlay or Accessibility permissions.
- **How to get the APK:**
  - Push to `main` (or manually trigger the **Android CI & APK Build** GitHub Actions workflow) and download **`AGVoice-Android-APK`** from the workflow Artifacts, or download `AGVoice-vX.Y.Z-Android.apk` from GitHub Releases.
  - Install the `.apk` on Android 8.0+ (API 26+). On Android 13+, if enabling **Auto-Inject (Accessibility)** for the Floating Pill, open **App Info → ⋮ → Allow restricted settings** once first.

---

## Build From Source

Requirements: macOS 14+ and Xcode / Swift 5.10+.

```bash
# Run unit tests
swift test

# Build Universal AGVoice.app + DMG + ZIP
./scripts/build-app.sh --universal --dmg --zip

# Build and install directly to /Applications/AGVoice.app
./scripts/build-app.sh --install
```

---

## Releasing a New Version (CI/CD)

Push a semver tag (`v*`) to trigger `.github/workflows/release.yml`, which automatically runs `swift test`, builds a Universal macOS `.dmg` & `.zip` with SHA256 checksums, and publishes a GitHub Release:

```bash
git tag v1.0.1
git push origin v1.0.1
```

---

## Privacy & Security

- No API keys, OAuth tokens, or credentials are bundled in this repository.
- Gemini API keys entered in Settings are stored exclusively in **macOS Keychain** (`com.agvoice.app`).
- Temporary `.m4a` recordings (ACP mode) are deleted immediately after reading into memory; Gemini Live streams audio directly from memory.
- Antigravity ACP runs with `--disable-telemetry --include-default-customizations=false`.

## License

[MIT](LICENSE)
