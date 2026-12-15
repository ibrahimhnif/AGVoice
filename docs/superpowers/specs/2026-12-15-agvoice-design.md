# AGVoice — Native macOS Voice Dictation Powered by Antigravity (`agy acp`)

**Date:** 2026-12-15  
**Target Platform:** macOS 14+ (Apple Silicon & Intel)

## 1. Overview & Goals

**AGVoice** is a lightweight, native macOS menu bar application for system-wide voice-to-text dictation (similar to Superwhisper / Wispr Flow) that runs exclusively on the user's existing **Google Antigravity Ultra** subscription via the official **`agy acp`** (Agent Client Protocol) stdio server — requiring no separate Gemini API key or billing.

### Core User Workflow
1. User is typing in any macOS app (Slack, WhatsApp, Browser, Notes, IDE, etc.).
2. User triggers the global shortcut (default **`Option + Space`**):
   - **Hold ≥ 300ms** → *Push-to-Talk* (release stops recording and transcribes).
   - **Tap < 300ms** → *Toggle* (starts recording; tap again stops and transcribes).
   - **`Esc` while recording** → cancels cleanly without calling Gemini.
3. A non-activating floating HUD pill appears near the bottom-center of the active screen showing live mic waveform, timer, and active mode without stealing focus.
4. On stop, audio (`.m4a`, AAC 16 kHz mono) is sent inline via JSON-RPC to the persistent `agy acp` daemon (`session/new` → `session/prompt` with `type: "audio"` → `session/close`), taking ~2–3 seconds on `gemini-4-hydrogen-low`.
5. The cleaned transcript is automatically pasted at the active cursor (`Cmd+V`), and the user's previous clipboard contents are restored after ~150ms.

---

## 2. Architecture & Module Boundaries

The project uses **Swift Package Manager (`Package.swift`)** with a clean library/executable split so all core logic is unit-testable via `swift test`, plus a packaging script (`scripts/build-app.sh`) that builds a standalone `AGVoice.app` bundle.

```
AGVoice/
├── Package.swift
├── Sources/
│   ├── AGVoiceCore/                 # Pure, testable core logic & services
│   │   ├── Models/
│   │   │   ├── TranscriptionMode.swift
│   │   │   ├── AppSettings.swift
│   │   │   ├── HistoryItem.swift
│   │   │   └── HotkeyShortcut.swift
│   │   ├── Hotkey/
│   │   │   ├── HotkeyStateMachine.swift   # Pure hybrid tap/hold/Esc state machine
│   │   │   └── HotkeyMonitor.swift        # CGEventTap global listener
│   │   ├── Audio/
│   │   │   └── AudioRecorder.swift        # AVAudioRecorder (.m4a 16kHz mono) + metering
│   │   ├── ACP/
│   │   │   ├── ACPProtocol.swift          # JSON-RPC codable types & parser
│   │   │   ├── PromptBuilder.swift        # Mode prompts + custom vocabulary
│   │   │   └── AgyACPClient.swift         # Persistent agy acp process & session lifecycle
│   │   ├── Injection/
│   │   │   └── TextInjector.swift         # NSPasteboard backup/restore + CGEvent Cmd+V
│   │   └── System/
│   │       ├── PermissionsManager.swift   # Mic + Accessibility + agy binary/auth check
│   │       └── SoundFeedback.swift        # Subtle NSSound cues
│   └── AGVoiceApp/                  # macOS Menu Bar + Floating HUD + Settings UI
│       ├── main.swift
│       ├── AppDelegate.swift
│       ├── DictationCoordinator.swift     # Wires hotkey -> recorder -> ACP -> injector -> HUD
│       ├── MenuBarController.swift        # NSStatusItem + dynamic icon + menu
│       ├── FloatingHUDWindow.swift        # Non-activating NSPanel + SwiftUI pill view
│       └── SettingsWindow.swift           # SwiftUI settings, shortcut recorder, permissions
├── Tests/
│   └── AGVoiceCoreTests/
│       ├── HotkeyStateMachineTests.swift
│       ├── ACPProtocolTests.swift
│       ├── PromptBuilderTests.swift
│       └── AgyACPIntegrationTests.swift   # Opt-in live agy acp audio test
├── Resources/
│   └── Info.plist
└── scripts/
    └── build-app.sh                       # Builds release binary & packages AGVoice.app
```

---

## 3. Detailed Component Design

### 3.1 `HotkeyStateMachine` & `HotkeyMonitor`
- **Pure State Machine (`HotkeyStateMachine`)**:
  - States: `.idle`, `.pressing(startedAt: Date)`, `.recordingToggle`.
  - Input events: `.shortcutDown(now)`, `.shortcutUp(now)`, `.escapePressed`, `.forceStop`.
  - Actions returned: `.startRecording`, `.stopAndTranscribe`, `.cancelRecording`, `.none`.
  - Threshold: configurable (default `0.30` seconds).
    - If `.idle` + `shortcutDown` → transition to `.pressing(now)`, emit `.startRecording` immediately (zero perceived recording lag!).
    - If `.pressing` + `shortcutDown` (OS key auto-repeat while holding) → stay in `.pressing`, emit `.none`.
    - If `.pressing(t0)` + `shortcutUp(t1)`:
      - If `t1 - t0 >= holdThreshold` → transition to `.idle`, emit `.stopAndTranscribe` (Push-to-Talk).
      - Else (`< holdThreshold`) → transition to `.recordingToggle`, emit `.none` (keep recording in Toggle mode).
    - If `.recordingToggle` + `shortcutDown` → transition to `.idle`, emit `.stopAndTranscribe`.
    - If `.recordingToggle` + `shortcutUp` → stay in `.recordingToggle`, emit `.none`.
    - If recording (`.pressing` or `.recordingToggle`) + `escapePressed` → transition to `.idle`, emit `.cancelRecording`.
- **Global Tap (`HotkeyMonitor`)**:
  - Uses `CGEvent.tapCreate` (`cgSessionEventTap`, `headInsertEventTap`, listening to `keyDown`, `keyUp`, `flagsChanged`).
  - Suppresses the matched shortcut event (and `Esc` only while actively recording) so stray spaces or escapes are not typed into the target app.
  - Supports customizable modifier+key shortcuts (default `Option + Space`, keyCode `49`, modifier `.maskAlternate`), stored in `UserDefaults`.
  - Automatically re-enables the tap on `.tapDisabledByTimeout` / `.tapDisabledByUserInput`.

### 3.2 `AudioRecorder`
- Records to a unique temp file in `FileManager.default.temporaryDirectory/agvoice-<uuid>.m4a`.
- Settings: `kAudioFormatMPEG4AAC`, sample rate `16_000` Hz, `1` channel (mono), bit rate `32_000` bps (~4 KB/sec, ~240 KB/min).
- Polls `averagePower(forChannel: 0)` and `peakPower(forChannel: 0)` every 33ms (~30 fps), normalizing dB (`-55...0 dB`) into `0.0...1.0` for the HUD waveform, and tracking the maximum peak dB across the recording.
- **Silence / Short-clip guard**:
  - If duration `< 0.35s` OR max peak `< -48 dB`, returns `.tooShortOrSilent` and deletes the temp file without calling `agy acp`.
- On completion, reads the `.m4a` into `Data` and immediately removes the temporary `.m4a` file from disk.

### 3.3 `AgyACPClient` (Persistent `agy acp` Daemon)
- **Executable Discovery**: checks custom path setting (if set) → `PATH` → `~/.local/bin/agy` → `/opt/homebrew/bin/agy` → `/usr/local/bin/agy`.
- **Launch Arguments**:
  `agy acp --include-default-customizations=false`
  Running with `cwd` set to `~/Library/Caches/AGVoice` (created on demand) so no user project files are exposed.
- **Lifecycle**:
  1. Spawns daemon once at app launch (lazy-restarted automatically if crashed or exited).
  2. Sends JSON-RPC `initialize` (`protocolVersion: 1`, `clientInfo: { name: "AGVoice", version: "1.0.0" }`).
  3. Runs a lightweight initial `session/new` (and immediately `session/close`) to populate the list of `availableModels` from `agy acp` and warm the backend connection.
- **Per-Transcription Flow** (`transcribe(audioData: Data, mimeType: String, mode: TranscriptionMode, modelId: String, customVocabulary: String) async throws -> String`):
  1. `session/new` (`cwd`: cache dir, `mcpServers: []`) → receives `sessionId` (~20ms).
  2. `session/set_model` (`sessionId`, `modelId`) if different from session's default (~0ms).
  3. `session/prompt` with two content blocks:
     - `{"type": "audio", "data": "<base64>", "mimeType": "audio/mp4"}`
     - `{"type": "text", "text": "<system/mode prompt>"}`
  4. Collects `session/update` notifications where `update.sessionUpdate == "agent_message_chunk"` and `content.type == "text"` until the matching `session/prompt` JSON-RPC response (`stopReason: "end_turn"`) arrives.
  5. Always sends `session/close` in a `defer` block (fire-and-forget cleanup) so every dictation starts fresh with zero context leakage.
  6. Enforces a 35-second timeout; on timeout or unexpected EOF, terminates and restarts the daemon automatically.
- **Default Model**: `gemini-4-hydrogen-low` (falls back to first available `-low` Gemini model, then session default if unavailable).

### 3.4 `PromptBuilder` (3 Modes + Custom Vocabulary)
Strict output-only instructions so Gemini never wraps text in quotes or adds chatter:
- **`Smart Clean-up` (default)**: Transcribe accurately preserving the speaker's natural language (including Indonesian-English code-switching). Remove verbal fillers ("eee", "eh", "anu", "umm", "uh"), false starts, and repetitions. Fix punctuation, capitalization, and natural paragraph breaks. Output ONLY the final text.
- **`Verbatim`**: Transcribe exactly what was spoken word-for-word with proper punctuation, preserving the original wording without rewriting. Output ONLY the transcribed text.
- **`Formal / Email`**: Transcribe the speech and polish it into clear, polite, well-structured professional prose suitable for emails or formal messages (matching the speaker's primary language). Output ONLY the polished text.
- If `customVocabulary` is non-empty, appends: `Pay special attention to the spelling of these domain terms, names, or acronyms if mentioned: <terms>.`
- If the audio contains no intelligible speech, instruct the model to output an empty string `""`.

### 3.5 `TextInjector`
- Checks `AXIsProcessTrusted()`.
- If `autoPasteEnabled` and Accessibility is granted:
  1. Snapshots all items/types currently on `NSPasteboard.general`.
  2. Writes the transcribed string to `NSPasteboard.general`.
  3. Posts a synthetic `Cmd + V` (`keyCode: 9`, `.maskCommand`) keyDown + keyUp via `CGEvent` (`.cgAnnotatedSessionEventTap`).
  4. If `restoreClipboardEnabled` is true, waits `180ms` and restores the previous pasteboard contents (only if the pasteboard `changeCount` hasn't been modified by the user in the meantime).
- If Accessibility is missing or `autoPasteEnabled` is false: copies text to `NSPasteboard.general` and returns `.copiedOnly` so the HUD displays `"Copied to clipboard"` instead of `"Pasted"`.

### 3.6 UI Components (`AGVoiceApp`)
- **Menu Bar (`MenuBarController`)**:
  - `NSStatusItem` with SF Symbols (`mic`, `mic.fill`, `waveform`, `exclamationmark.triangle`) tinted appropriately.
  - Menu items: Engine status + `Restart Engine`, Mode submenu/section (checkmarks), Model submenu (populated from `agy acp`), Recent History (last 5 transcripts, truncated preview, click copies to clipboard), `Settings...` (`Cmd+,`), `Quit` (`Cmd+Q`).
- **Floating HUD (`FloatingHUDWindow`)**:
  - Borderless `NSPanel` with `.nonactivatingPanel`, `.floating` (or `.statusBar`) level, `.canJoinAllSpaces`, `.fullScreenAuxiliary`, transparent background, `ignoresMouseEvents = true` (except optional hover/cancel).
  - Positioned horizontally centered near the bottom of the screen containing the mouse cursor (above the Dock).
  - SwiftUI dark translucent glass capsule (`VisualEffectView` / `.ultraThinMaterial`) showing:
    - **Recording**: pulsing red dot + 14-bar live mic level visualizer + elapsed `m:ss` + mode badge + `Esc`.
    - **Transcribing**: subtle animated progress indicator + `Transcribing…`.
    - **Success / Notice / Error**: checkmark or warning icon + concise label, auto-dismissing after 1.2s (2.5s for errors).
- **Settings & Onboarding (`SettingsWindow`)**:
  - Clean macOS SwiftUI settings window with tabs/sections:
    - **General**: Shortcut recorder button (press keys to set, reset to `Option + Space`), Hold threshold (300ms default), Auto-paste, Restore clipboard, Sound feedback, Launch at Login (`SMAppService.mainApp`).
    - **Transcription**: Default mode, Model selector, Custom Vocabulary multiline field.
    - **Permissions & Engine**: Live status badges + action buttons for Microphone permission, Accessibility permission (opens System Settings deep link), and `agy` CLI path + `agy login --status` check.
  - Automatically opens the Permissions section on first launch if Microphone, Accessibility, or `agy` login is not ready.

---

## 4. Error Handling & Edge Cases

| Scenario | Behavior |
| --- | --- |
| Microphone permission denied | HUD shows `"Mic permission needed"` + opens Settings Permissions view. |
| Accessibility permission denied | Hotkey prompt shown on launch; if triggered via menu bar or paste fails, falls back to clipboard copy so text is never lost. |
| `agy` binary missing or not signed in | Menu bar shows `"agy not ready"`, Settings displays install/login instructions (`agy login`). |
| Audio < 0.35s or silence | Recording discarded silently; HUD briefly shows `"No speech detected"`; zero ACP calls. |
| `agy acp` crashes mid-session | Auto-restarts daemon in background; HUD shows concise error; next dictation succeeds. |
| Prompt timeout (> 35s) | Cancels request, restarts daemon, shows `"Transcription timed out"` in HUD. |
| Rapid double-trigger while transcribing | Ignored cleanly while `.transcribing` is active (prevents overlapping pastes). |

---

## 5. Testing & Packaging Plan

1. **Unit Tests (`swift test`)**:
   - `HotkeyStateMachineTests`: Push-to-talk (hold ≥ 300ms), Toggle (tap < 300ms, second tap stops), Escape cancellation, edge cases around exact threshold & repeated keyDown auto-repeat events.
   - `ACPProtocolTests`: Decoding `initialize`, `session/new` (models), streaming `agent_message_chunk`, `end_turn`, and JSON-RPC error responses.
   - `PromptBuilderTests`: Mode prompt generation for Clean-up / Verbatim / Formal, custom vocabulary inclusion/trimming.
2. **Live Integration Test**:
   - Opt-in test (`AGVOICE_LIVE_TEST=1 swift test`) verifying real `AgyACPClient` transcription of a generated `.m4a` file via `agy acp`.
3. **Standalone App Packaging (`scripts/build-app.sh`)**:
   - Builds `swift build -c release`.
   - Assembles `build/AGVoice.app` with `Contents/MacOS/AGVoice`, `Contents/Info.plist` (including `LSUIElement = true`, `NSMicrophoneUsageDescription`, stable bundle ID `com.agvoice.app`), and ad-hoc `codesign --force --deep --sign - --identifier com.agvoice.app` so macOS permissions remain stable across runs.
