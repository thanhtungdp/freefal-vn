# Security policy

Freefall controls the mouse and keyboard of the Mac it runs on and sends what it reads from the screen to the model provider the user selects. We take problems in that path seriously.

## Reporting a vulnerability

Please report vulnerabilities privately, not in a public issue or pull request.

- Use GitHub's private vulnerability reporting: the repository's **Security** tab, then **Report a vulnerability**.
- If that isn't available, open a public issue that only asks a maintainer to contact you, without any details.

Include what you found, how to reproduce it, the Freefall version or commit, your macOS version, and the provider and model involved. Never include a real API key; redact keys and personal data from logs and screenshots.

We aim to acknowledge reports within a week and to agree on a disclosure date with you once a fix is ready. Freefall is maintained by volunteers, so please be patient.

## Supported versions

Only the latest release and the `main` branch receive security fixes.

## Scope

In scope:

- API keys leaking: written to disk outside the Keychain, logged, printed, included in error messages, sent to a host other than the provider they belong to, or exposed to other processes.
- Screen contents, screenshots or password-field values sent somewhere other than the selected provider, or password-field values being read at all.
- Ways for on-screen content (a web page, email, document or notification) to make Freefall act without the user's instruction, or to forge the user's `<user>` input.
- Ways to bypass confirmations: the model's `confirm`, the risk gate, password-field approval, guarded shortcuts or risky `open`s.
- Ways for a declined confirmation, Stop or a user takeover to be ignored.
- Problems in the build or CI scripts that could compromise contributors.

Out of scope:

- A model choosing a bad but harmless action, or following on-screen text in a way the existing safeguards then catch. Prompt injection that leads to an unconfirmed outward-facing or destructive action is in scope.
- Security of the model providers themselves, or of Claude Code, Ollama or LM Studio.
- Attacks that need an attacker who already controls your user account or has physical access to an unlocked Mac.
- The risk gate missing labels in languages other than English and Vietnamese (a known limitation; improvements are welcome as normal pull requests).

## How Freefall handles keys

- API keys are stored in the macOS login Keychain (service `app.freefall.mac`, one item per provider), readable after first unlock and never synced to iCloud.
- Keys are cached in memory and sent only in the auth header of requests to their own provider: the preset's fixed host, or, for custom and local presets, the base URL saved in Settings. Changing a custom provider's base URL sends the saved key to the new server. The debug modes' `--base-url` flag sends the provider's key (from the Keychain or the environment) to the URL passed on the command line. Anthropic's API receives the key only as `x-api-key`.
- Keys are never logged or printed. `HTTPModelConfig` redacts the key in its descriptions, and error messages are tested not to contain it.
- If `FREEFALL_<PRESET>_API_KEY` is set in the process environment, it overrides the Keychain key. This applies to the normal app as well as the debug modes, so a variable inherited at launch (for example one set with `launchctl setenv`) silently replaces the saved key; Settings then shows "Using the key from … in the environment" instead of the key field. Freefall never writes that variable anywhere.
- There is no Freefall server, account or telemetry.

## Using Freefall safely

- Keep the confirmation prompts. Read what you approve.
- Be careful when Freefall works on untrusted pages or messages; no model is immune to manipulation.
- Prefer a local model (Ollama, LM Studio) when the screen contains information that must not leave your Mac.
- Revoke a key at the provider if you think it leaked, then save a new one in Settings.
