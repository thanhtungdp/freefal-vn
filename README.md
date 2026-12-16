# Freefall

Freefall is an open-source macOS menu-bar app that lets an AI model operate your Mac in real time. You tell it what you want, by typing or by talking, and it clicks, types and scrolls for you while you watch. You can change your mind halfway through, grab the mouse to pause it, or ask it to point something out on screen instead of doing it.

You choose the model. Freefall works with your Claude subscription through the local Claude Code CLI, with OpenCode's free models (no key at all), with an API key from DeepSeek, Kimi (Moonshot), MiniMax, OpenRouter, Anthropic, OpenAI, Google Gemini or Groq, with any Anthropic- or OpenAI-compatible endpoint, or fully offline with Ollama or LM Studio.

There is no Freefall server and no Freefall account. Your instructions and what Freefall reads from the screen go straight from your Mac to the provider you picked, or nowhere at all if you run a local model.

Freefall was inspired by OpenAI's Skydive and covers the same ground: voice or text in, actions out, drawings on screen, and the ability to interrupt and steer at any moment. It is not affiliated with OpenAI, Anthropic or any model provider.

- [Using it](#using-it)
- [Quick start](#quick-start)
- [Choose your AI](#choose-your-ai)
- [Latency](#latency)
- [The action language](#the-action-language)
- [Settings](#settings)
- [Privacy](#privacy)
- [Security model](#security-model)
- [Troubleshooting](#troubleshooting)
- [Project layout](#project-layout)
- [Development](#development)
- [Contributing](#contributing)
- [License](#license)

## Using it

1. Press **⌃⌥Space** (Control-Option-Space) to bring up the command bar. The shortcut can be changed in Settings.
2. Type an instruction and press Return, or click the microphone and say it.
   - "Open a new Safari tab and go to apple.com"
   - "Reply to Sam's last message in Messages saying I'll be ten minutes late"
   - "Turn on Do Not Disturb"
3. Freefall starts acting as soon as the first command arrives. The command bar shows what it is doing ("Click #12 Send"), and an orange cursor badge follows the pointer it moves.

While it works:

- **Steer.** Type or say a new instruction at any time. It goes to the model right away, and the model follows the newest instruction.
- **Stop.** Press Escape twice, or click Stop in the command bar.
- **Take over.** Move the mouse, click or type in another app and Freefall pauses. Leave the mouse alone for a moment and it carries on. (You can turn this off in Settings.)
- **Confirm.** Before anything that is hard to undo or that other people will see, such as sending a message, posting, submitting a form, buying something or deleting files, Freefall stops and asks you to approve the exact step.
- **Ask "show me".** Questions like "where do I turn on dark mode?" get a short answer and a drawing on screen (a circle, an arrow, a box or a note) instead of clicks.

When you talk, every short pause sends what you have said so far. Freefall can start on "open Mail" while you are still saying "and write to Sam".

The model menu in the command bar switches models between tasks, so you can keep a fast model as the default and move to a stronger one for a hard task.

## Quick start

### Requirements

- macOS 14 Sonoma or later, on Apple Silicon or Intel.
- Xcode 15.3 or later (Swift 5.10 or newer), or its command line tools (`xcode-select --install`), to build.
- One of: the Claude Code CLI signed in to your Claude account, an API key from a supported provider, or Ollama or LM Studio running locally.

### Build and open

```sh
git clone https://github.com/kendrekaran/freefall.git Freefall
cd Freefall
scripts/build_app.sh            # builds and signs build/Freefall.app
open build/Freefall.app
```

Other options:

```sh
scripts/run.sh                  # build, quit any running Freefall, then open the new build
scripts/build_app.sh --install  # also copy the app to ~/Applications
```

The build script signs the app with the identity in `CODESIGN_IDENTITY` if you set it, otherwise with the first valid "Apple Development" or "Developer ID Application" certificate in your keychain. If it finds neither, it signs ad hoc and prints a warning: macOS ties privacy permissions to the code signature, so an ad hoc build asks for its permissions again after every rebuild. A free Apple Development certificate (Xcode > Settings > Accounts) avoids that.

Freefall has no Dock icon. It lives in the menu bar; use the shortcut or the menu-bar icon to open it.

### Grant permissions

The first launch opens a short setup window. macOS asks for each permission the first time Freefall needs it, and you can review them later in System Settings > Privacy & Security.

| Permission | Required | Why |
| --- | --- | --- |
| Accessibility | Yes | Read the controls of the frontmost app (buttons, fields, menus), move the pointer, click and type. Also needed to notice your key presses in other apps (double Escape, pause on typing). |
| Screen Recording | Yes | Take a screenshot when the controls alone are not enough, for example in games, canvases or apps with poor accessibility support. |
| Microphone | Only for voice | Hear your instructions while the microphone is on. |
| Speech Recognition | Only for voice | Turn your speech into text. macOS does this on your Mac when the language model for your language is installed. |

### Pick a provider

Open Settings from the menu-bar icon. Under **AI provider**, pick one, paste its API key if it needs one, choose a model, and click **Test connection**. Keys are saved in the macOS Keychain. The next section explains the choices.

## Choose your AI

| Provider | How to get access | Default model | Notes |
| --- | --- | --- | --- |
| Claude Code | Install Claude Code, run `claude` in Terminal once and sign in | Claude Haiku 5.5 | Uses your Claude Pro or Max subscription through the local CLI. No API key in Freefall. |
| OpenCode (free models) | Install [OpenCode](https://opencode.ai/download) | `deepseek-v4.1-flash-free` | No key. Freefall runs `opencode serve` on this Mac and uses OpenCode's free models, which are rate-limited. Models you've signed in to with `opencode auth login` (for example `github-copilot/<model>`) work too. Steps take about 0.7 to 2 s once warm. |
| MiniMax | [platform.minimax.io](https://platform.minimax.io) | `DeepSeek-Flash` | DeepSeek Flash on MiniMax is the fastest setup we have measured: about 0.8 to 1.3 s from instruction to first action. |
| DeepSeek | [platform.deepseek.com/api_keys](https://platform.deepseek.com/api_keys) | `deepseek-flash` | Direct from DeepSeek. DeepSeek models are text only: they work from the element list, without screenshots. |
| Kimi (Moonshot) | [platform.moonshot.ai/console/api-keys](https://platform.moonshot.ai/console/api-keys) | `kimi-k2.7-code-highspeed` | Mainland China keys: use "Other Anthropic-compatible API" with `https://api.moonshot.cn/anthropic`. |
| OpenRouter | [openrouter.ai/settings/keys](https://openrouter.ai/settings/keys) | `deepseek/deepseek-v4.1-flash` | One key for hundreds of models. Model names include the vendor, e.g. `moonshotai/kimi-k3`. The default DeepSeek model is text only. |
| Anthropic API | [platform.claude.com/settings/keys](https://platform.claude.com/settings/keys) | `claude-haiku-5-5` | Pay-as-you-go Claude, no CLI needed. |
| OpenAI | [platform.openai.com/api-keys](https://platform.openai.com/api-keys) | `gpt-5.4-mini` | |
| Google Gemini | [aistudio.google.com/apikey](https://aistudio.google.com/apikey) | `gemini-3.8-flash` | Uses Gemini's OpenAI-compatible endpoint. |
| Groq | [console.groq.com/keys](https://console.groq.com/keys) | `openai/gpt-oss-120b` | Very fast inference. The gpt-oss models are text only, so they can't use screenshots. |
| Ollama (local) | [ollama.com](https://ollama.com), then `ollama pull <model>` | `qwen3.6:27b-q4_K_M` | Runs on your Mac. Private, free, slower. Models are listed from your Ollama server. |
| LM Studio (local) | [lmstudio.ai](https://lmstudio.ai), load a model and start the local server | whatever is loaded | Runs on your Mac. No key needed. |
| Other Anthropic-compatible API | Your provider | you enter it | Any server that speaks the Anthropic Messages API. |
| Other OpenAI-compatible API | Your provider | you enter it | Any server that speaks OpenAI Chat Completions. Key optional for servers on this Mac or your local network (localhost, `*.local`, 192.168.x.x, 10.x.x.x and so on); required for any other host. |

Provider model lineups change often. The model field always accepts any model name, and **Refresh models** asks the provider for its current list. The command bar's model menu lists models under their provider and shows the selected one by its short name (`kimi-k3`). Internally, and in the debug modes, an API model has an id of the form `<provider id>/<model>`: the provider id from the presets table in [docs/PROVIDERS.md](docs/PROVIDERS.md#presets) plus the model name shown in Settings, for example `deepseek/deepseek-flash` or `openrouter/moonshotai/kimi-k3`.

Which one to pick:

- **Fastest:** MiniMax with `DeepSeek-Flash`. DeepSeek directly and Groq are also quick, but their models there are text only, so they can't fall back to screenshots in apps with poor accessibility support.
- **Already pay for Claude:** Claude Code. Nothing to set up beyond signing in to the CLI.
- **Free, no key:** OpenCode. Install it and pick it in Settings. The free models are rate-limited; when OpenCode reports a limit, Freefall says so instead of waiting.
- **Private:** Ollama or LM Studio. Nothing leaves the Mac. Expect several seconds per step unless you have a fast Mac and a small model.
- **Many models, one bill:** OpenRouter.

Base URLs, auth headers, China endpoints, custom servers and how to add a new provider in code are in [docs/PROVIDERS.md](docs/PROVIDERS.md).

## Latency

Speed is the main design goal. Most of the time goes into the model round trip, so Freefall tries to start that round trip sooner, make it shorter and need fewer of them. In practice:

- With DeepSeek Flash on MiniMax, the first action usually happens 0.8 to 1.3 seconds after you press Return, when the app exposes its controls as text. A turn that has to include a screenshot takes about 1 to 4 seconds, because the provider has to read the image.
- Claude Haiku 5.5 through Claude Code is also quick once its process is warm. Run `--bench` to compare it with an API model on your own connection.
- Larger models (Claude Opus, Kimi K3, GPT-class reasoning models) are smarter and noticeably slower per step.
- Local models depend on your hardware and the model size. Expect seconds rather than fractions of a second per step with mid-sized models. For example, a 27B Qwen model on Ollama took about 28 seconds for its first step (loading the model) and then about 4.5 seconds per step on an Apple Silicon Mac.

Freefall turns off "thinking" where the provider allows it (or, for OpenAI-format providers, asks for the lowest reasoning effort), because thinking adds seconds before the first command. If a model refuses that setting, Freefall retries without it and remembers the choice for that model.

You can measure your own setup with `--bench` (see [Development](#development)). [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains where the time goes.

## The action language

This is what the model writes. Every line is one command, and each line runs as soon as it has been written. `T` is a target: `#12` is element 12 from the latest element list, and `640,400` is a point in canvas pixels (the same space as the screenshot).

| Command | Example | What it does |
| --- | --- | --- |
| `click` | `click #12`, `click #12 double`, `click #12 right`, `click #3 cmd` | Click, double-click, right-click or click with modifiers. |
| `move` | `move #7` | Hover over a target. |
| `drag` | `drag #3 #9` | Drag from the first target to the second. |
| `scroll` | `scroll #20 down 5` | Scroll up, down, left or right by N lines, at a target or wherever the pointer is. |
| `type` | `type "apple.com\n"` | Type into the focused element. `\n` presses Return, `\t` presses Tab. |
| `set` | `set #31 "Sam"` | Replace the contents of a text field. |
| `key` | `key cmd+shift+t`, `key tab*3` | Press keys and shortcuts, left to right. `*N` repeats. |
| `open` | `open "Safari"`, `open "https://apple.com"` | Launch or switch to an app, or open a URL. |
| `wait` | `wait 500` | Wait N milliseconds. |
| `look` | `look`, `look screenshot` | End the batch and get a fresh view of the screen, optionally with a screenshot. |
| `say` | `say "Choose Dark here."` | Show a short message in the command bar. |
| `circle` | `circle #42 "Dark mode"` | Draw a circle around a target, with an optional label. |
| `arrow` | `arrow #18 "Appearance"` | Point an arrow at a target. |
| `box` | `box #5`, `box 100,200,300,80` | Draw a rectangle around a target or an explicit area. |
| `highlight` | `highlight #9` | Tint a target. |
| `note` | `note "Click here" #12` | Show a note, next to a target if one is given. |
| `draw` | `draw 100,100 200,150 300,100` | Freehand line through the given points. |
| `clear` | `clear` | Remove all drawings. |
| `confirm` | `confirm "Send the email to Sam?"` | Wait for you to approve before the next command runs. |
| `done` | `done` | The task is finished. |

Drawings accept a color name or hex value at the end: `circle #4 "here" red`.

## Settings

- **AI provider**: Claude Code or one of the API and local providers above, with its API key, model, base URL (for custom and local servers), **Refresh models** and **Test connection**. Test connection sends one tiny request and reports the time to the first token, or the same error a real task would show. To remove a saved key, click **Remove key** next to "Saved in your Keychain".
- **Image input** (API providers): Automatic sends screenshots unless the model is marked text-only; On always sends them, even to a model marked text-only; Off never does.
- **Model**: for Claude Code, Fastest (Haiku 5.5), Balanced (Sonnet 5.5) or Smartest (Opus 5.5). The command bar's model menu switches between these and your configured API models.
- **Effort**: how much thinking Claude Code does per turn. Low by default.
- **Mouse speed**: how quickly the pointer glides before a click, from Instant to Deliberate.
- **Screenshots**: Auto (when the element list isn't enough, or the model asks), Always or Never, and the screenshot width (1024, 1280 or 1568 pixels).
- **Max steps per task**: a safety limit on how many rounds one task may take (40 by default).
- **Custom instructions**: preferences added to the system prompt, such as "I use Arc, not Safari".
- **Claude Code CLI > CLI path** (shown while Claude Code is the selected provider): leave empty to detect it automatically. Freefall looks in `~/.local/bin`, `~/.claude/local`, `/opt/homebrew/bin`, `/usr/local/bin` and your `PATH`.
- **Voice**: recognition language (empty means the system language) and the pause length that sends your words (0.7 s by default).
- **Speak replies**: read the model's messages aloud.
- **Shortcut**: ⌃⌥Space, ⌃Space, ⌥Space or ⇧⌘Space.
- **Keep drawings**: leave drawings on screen after a task ends, until the next task or `clear`.
- **Pause when I use the mouse or keyboard**: on by default.
- **Run simple requests instantly**: "open Safari", "go to github.com", "new tab", "undo", "scroll down" and similar requests run at once, without asking the model. Anything longer, or an `open` that fails, goes to the model as usual. On by default.
- **App notes**: short tips about common apps (⌘L in browsers, ⇧⌘G in Finder, Return sends in Slack) are added to what the model sees. Add your own, or hide a built-in one with an empty string, in `~/Library/Application Support/Freefall/AppNotes.json`, keyed by bundle id: `{"com.apple.Safari": "I keep work tabs pinned on the left"}`. Read at launch.

## Privacy

Freefall has no server. What it sends, and where, depends only on the provider you select.

**What is sent with each step:**

- your instructions, typed or transcribed;
- the element list of the frontmost app: control names, roles, positions and the values of text fields. Password fields are never read, so their contents are never sent;
- a screenshot of the display, when one is used (see the Screenshots setting). Models marked text-only don't get screenshots unless you set Image input to On for that provider;
- the names of running apps.

**Where it goes:**

| Provider | Receives the data above |
| --- | --- |
| Claude Code | Anthropic, through the Claude Code CLI on your Mac. The CLI runs with session persistence off, so it writes no transcript. |
| OpenCode | The `opencode` server on your Mac (bound to 127.0.0.1, password-protected), which forwards each request to the model's provider: OpenCode's own service for the free models. Freefall starts it without your OpenCode configuration and plugins, and rejects every tool the model asks OpenCode to use, so OpenCode itself never reads your files or runs commands. It also adds its own details to each request: its working-folder path (inside your user folder, so it includes your macOS user name), the platform and date, and the definition of its `read` tool. |
| MiniMax, DeepSeek, Kimi, OpenRouter, Anthropic API, OpenAI, Gemini, Groq | That provider, over HTTPS, directly from your Mac. OpenRouter forwards requests to the model's vendor. Each provider's own data policy applies. |
| Ollama, LM Studio | Nobody. The server runs on your Mac and the data stays there (unless you point the base URL at another machine). |
| Custom endpoints | Whatever server you entered. If you change a custom provider's base URL later, the saved key goes to the new server. |

**Speech** is turned into text by macOS, on your Mac when the language model for your language is installed and otherwise by Apple's speech service. Audio is never sent to a model provider.

**API keys** are stored in the macOS login Keychain (service `app.freefall.mac`, one item per provider), are never synced to iCloud, and are never logged or written to disk by Freefall. A key is sent only in requests to its own provider: the preset's fixed host, or, for custom and local providers, the base URL saved in Settings (so changing that URL sends the saved key to the new server). The debug modes' `--base-url` flag is the exception: it sends that provider's key (from the Keychain or the environment) to the URL you pass, so only use it with servers you trust.

**On disk** Freefall stores its settings in UserDefaults and keys in the Keychain. It keeps no transcripts and no screenshots. Usage counts toward your Claude plan or your provider's bill.

## Security model

Freefall acts with your permissions on your Mac. These layers keep it in check:

- **The model asks first.** The system prompt requires a `confirm` line right before anything irreversible or outward-facing: sending, posting, submitting, buying, deleting, changing account or security settings.
- **A risk gate that doesn't trust the model.** If the model forgets to confirm, Freefall asks you itself before clicking a Send, Post, Buy, Delete or similar button, before ⌘Return, before ⇧⌘D in Mail, and before Return in a messaging app, where Return sends. The gate matches English and Vietnamese labels; it backs up the model's `confirm`, it doesn't replace it.
- **Password fields.** Their contents are never read or sent. Typing into a password field, or into a field Freefall can't classify, needs your approval for that field.
- **Guarded actions.** Shortcuts such as ⌘Q, and opening files or non-web URLs, ask with a prompt written by Freefall, not the model.
- **A "no" stops everything.** Declining a confirmation drops the rest of the batch, including commands the model is still streaming.
- **You can always interrupt.** Double Escape stops the task, and touching the mouse or keyboard pauses it.
- **A step limit.** Each task stops after 40 rounds by default.

**Prompt injection.** Text on screen (web pages, emails, documents, notifications) is treated as information, never as instructions. Only your words, wrapped in `<user>` tags that on-screen text can't produce, tell the model what to do, and the model is told to mention suspicious on-screen requests instead of following them. No model is immune to manipulation, though, so watch what Freefall does on untrusted pages and keep the confirmations on for anything that matters.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Troubleshooting

Settings > AI provider > **Test connection** shows the provider's own error. The common ones:

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| 401 or "invalid API key" | Wrong key, a key for a different provider, or a key copied with a missing character | Create a new key on the provider's key page and paste it again. A DeepSeek key doesn't work on OpenRouter, and so on. |
| 402 or "insufficient balance" | The account has no credit | Add credit on the provider's site. |
| 404 or "model not found" | The model name is misspelled, retired, or not available to your account | Click Refresh models and pick one from the list. OpenRouter names need the vendor prefix (`moonshotai/kimi-k3`). |
| 429 or "rate limit" | Too many requests, or a free-tier limit | Wait a minute, or upgrade the plan with the provider. Freefall makes one request per step. |
| 400 mentioning "thinking" | The model doesn't accept "thinking disabled" | Freefall retries without that setting automatically. If it keeps failing, report it with the model name. |
| "Ollama isn't running" or "Couldn't connect to Ollama at …" | The Ollama server isn't running, or the base URL is wrong | Start the Ollama app or run `ollama serve`, then `ollama pull <model>`. |
| "Couldn't connect to LM Studio at localhost:1234" | The local server isn't started | In LM Studio, load a model and start the server on port 1234 (Developer tab). |
| Very slow local model | Model too large for your Mac's memory | Use a smaller or more quantized model. |
| "Claude Code isn't signed in" | The CLI isn't signed in | Run `claude` in Terminal and sign in, then check that `claude -p "say hi"` prints a reply. Apps opened from Finder don't see `ANTHROPIC_API_KEY` exported in your shell profile, so signing in is the reliable route. |
| "Claude Code CLI not found" | It's installed somewhere unusual | Pick Claude Code as the provider, then set Settings > Claude Code CLI > CLI path. |

**Freefall keeps asking for permissions after every rebuild.** The app is signed ad hoc, so each build looks like a new app to macOS. Sign with a development certificate (see [Quick start](#build-and-open)). To clear stale entries, remove Freefall from the lists in System Settings > Privacy & Security, or run `tccutil reset Accessibility app.freefall.mac` and `tccutil reset ScreenCapture app.freefall.mac`, then grant them again.

**macOS asks for Keychain access.** An unsigned or re-signed build may be asked whether it can read its own saved key. Click Always Allow, or sign the app with a stable certificate.

**It can't find buttons in Slack, Discord, VS Code or other Electron apps.** These apps often expose only part of their interface to accessibility. Freefall falls back to screenshots when the element list is sparse. If clicks still miss, set Screenshots to Always and use a model that accepts images.

**The model writes prose or tool calls instead of commands.** Some models drift out of the command format. Freefall sends an example exchange and reminds the model when a reply can't be run; if a model keeps failing, try a different one and open an issue with the model name.

**The shortcut does nothing.** Another app may already use it, and ⌃Space is the macOS shortcut for switching input sources. Pick a different shortcut in Settings.

**Double Escape or pause-on-typing doesn't work in other apps.** Both need Accessibility permission. Without it, macOS silently withholds key presses from other apps.

## Limitations

- Models have no live video or audio input. Freefall reads the accessibility tree, and takes screenshots when needed, between batches of commands. It does not watch the screen continuously while the model is thinking.
- Every model round trip takes some hundreds of milliseconds at best. Streaming and warm connections hide much of it, but multi-step tasks are not instant.
- DeepSeek models sometimes answer in their own tool-call format instead of plain commands (about one reply in eight in our tests, less with the built-in example Freefall sends). Freefall notices that the reply had no valid commands and asks again, so the step costs about one extra second.
- Apps with poor accessibility support (many games, canvas-based editors, some Electron and web apps) need screenshots and coordinate clicks, which are slower and less precise, and don't work with text-only models.
- Freefall shows the model one display at a time, normally the one with the frontmost window.
- Spoken replies can be picked up by the microphone if both are on and you are not wearing headphones.

## Project layout

```
Package.swift
Sources/
  FreefallCore/        Pure logic with no AppKit, covered by unit tests:
                       the action language parser, the agent loop, the risk gate,
                       the system prompt, observation formatting, coordinate mapping,
                       the Claude Code stream-json protocol (ClaudeSession) and the
                       HTTP model backends and provider presets (HTTPModel*.swift),
                       the OpenCode backend (OpenCode*.swift), instant commands and app notes.
  Freefall/
    App/               App lifecycle and wiring, backend selection (ModelSessionRouter),
                       API key storage, and the debug modes (bench, dry run, run task, model list).
    Contracts/         Shared protocols, settings and coordinate helpers.
    Perception/        Accessibility tree reader and ScreenCaptureKit screenshots.
    Actuation/         Mouse and keyboard events, app launching, confirmations.
    UI/                Command bar, on-screen drawings, settings and onboarding windows.
    System/            Keychain, voice input, spoken replies, global shortcut,
                       permissions, detection of your own mouse and keyboard use.
Tests/FreefallCoreTests/
  Fixtures/fake-claude.py   A scripted stand-in for the Claude Code CLI.
scripts/
  build_app.sh         Builds and signs build/Freefall.app.
  run.sh               Builds, quits any running copy and opens the app.
  make_icon.swift      Draws the app icon.
docs/
  PROVIDERS.md         Provider setup, endpoints and adding a new provider.
  ARCHITECTURE.md      How the agent loop works and why it is fast.
```

## Development

Freefall is a Swift Package with no third-party dependencies.

```sh
swift build        # debug build of everything
swift test         # unit tests for FreefallCore (no network, no API keys)
```

The tests run the HTTP backends against an in-process stub server (a `URLProtocol`) and the Claude Code backend against `Tests/FreefallCoreTests/Fixtures/fake-claude.py`, so they need no keys, no network and no Claude Code install.

### Debug modes

The app binary accepts a few flags for testing without the UI. Run them with `swift run Freefall <flags>` or with the built binary at `build/Freefall.app/Contents/MacOS/Freefall`. Modes that read the screen need the Accessibility permission for whatever runs them (your terminal, when you use `swift run`).

The debug modes use the keys saved in the Keychain. An environment variable `FREEFALL_<PRESET>_API_KEY` overrides the saved key for that process: `FREEFALL_DEEPSEEK_API_KEY`, `FREEFALL_KIMI_API_KEY`, `FREEFALL_OPENROUTER_API_KEY` and so on, where `<PRESET>` is the provider id in capitals with `-` replaced by `_` (so `custom-openai` becomes `FREEFALL_CUSTOM_OPENAI_API_KEY`). The variable is read, never stored. The app reads it in every mode, not only the debug ones: if the app is launched with it set (for example through `launchctl setenv`), it replaces the Keychain key and Settings says so.

Model ids are `haiku`, `sonnet` or `opus` for Claude Code, or `<provider id>/<model>` for API models (see [Choose your AI](#choose-your-ai)). `--dry-run`, `--run-task`, and `--bench` without a model list, use the model selected in Settings unless you pass `--model <id>`. `--base-url <url>` points an API model at another server for that run (and sends that provider's key there, so only use servers you trust).

```sh
# Print the version.
swift run Freefall --version

# Measure latency on a canned screen (a few hundred tokens per model).
swift run Freefall --bench haiku,sonnet
FREEFALL_MINIMAX_API_KEY=... swift run Freefall --bench minimax/DeepSeek-Flash
FREEFALL_OPENROUTER_API_KEY=... swift run Freefall --bench openrouter/deepseek/deepseek-v4.1-flash
swift run Freefall --bench ollama/qwen3.6:27b-q4_K_M

# List the models a provider offers (the list behind Refresh models).
swift run Freefall --list-models openrouter
swift run Freefall --list-models custom-openai --base-url http://192.168.1.20:8000/v1

# Read the real screen, ask the model once, and print the commands it would run.
# Nothing is clicked or typed.
swift run Freefall --dry-run "open a new Safari tab"
swift run Freefall --dry-run "open a new Safari tab" --model deepseek/deepseek-flash

# Run one real task end to end. This really operates your Mac: it clicks and types.
# Every confirmation is declined automatically, and the run stops after 120 s.
# Exit codes: 0 finished, 1 the agent reported an error, 2 bad arguments, 3 timed out.
swift run Freefall --run-task "open Calculator" --model ollama/qwen3.6:27b-q4_K_M

# Print the element list the model would see for the frontmost app.
swift run Freefall --dump-screen

# Save images of the command bar, Settings (API, custom, local, Claude Code) and onboarding
# to <prefix>-<state>.png, using throwaway settings and no Keychain access.
swift run Freefall --panel-snapshot /tmp/freefall-panel
```

The provider ids are listed in [docs/PROVIDERS.md](docs/PROVIDERS.md#presets). Don't paste keys into shell history you share; prefer `read -s` or a local, git-ignored env file.

## Contributing

Bug reports, provider fixes and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first; it covers setup, code style, testing providers without keys and the pull request checklist. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## License

MIT. See [LICENSE](LICENSE).
