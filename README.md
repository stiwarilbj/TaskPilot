# TaskPilot

## Open it

To use TaskPilot, double-click `TaskPilot.app` beside this README. It is right here at the first level, so you do not have to dig through the project files.

To work on the code in Xcode, open `ProjectFiles/Package.swift`. To rebuild and
launch the complete app with its Python bridge and OpenClaw setup files, run
this command from the same folder as this README.

```sh
ProjectFiles/Scripts/build-and-run.sh --verify
```

## How it works

TaskPilot gives an AI its own Mac screen. You type a task, it looks at that screen, and then it uses normal apps one careful action at a time. You can watch the work, pause it, or take over if something feels weird. It is like giving a robot its own desk instead of letting it grab your whole computer.

![TaskPilot home screen](ProjectFiles/Documentation/Images/taskpilot-home.jpg)

*The main screen is simple: write what you want, then let TaskPilot work where you can see it.*

## Why it is different

Most AI computer tools feel like a chat box that disappears in the background. TaskPilot makes the computer work visible. It checks actions before they happen; you can see what changed and stop the task whenever you want. That separate screen is the part I keep coming back to because it makes the whole idea feel much less mysterious.

## What it is made with

- Swift and SwiftUI handle the app window, controls, settings, queue, and history.
- macOS Accessibility and process-targeted events let it click, type, scroll, and move windows.
- ScreenCaptureKit captures only the screen assigned to the task.
- A small Python bridge talks to OpenClaw, which handles the AI reasoning.
- BetterDisplay can create a virtual second screen, but a real monitor works too.

These are all learnable tools. A college intern could build a small version; the hard part is adding enough safety checks so the agent stays in the right window and does not do something random.

## Where everything lives

The first folder level has the ready-to-open `TaskPilot.app`, this README, and the `ProjectFiles` folder. Everything used to build the app lives inside that folder.

- `ProjectFiles/Sources/OrbitAgent` contains the Swift app.
- `ProjectFiles/AgentRuntime` contains the small Python reasoning bridge.
- `ProjectFiles/Resources` and `ProjectFiles/Scripts` contain setup and build helpers.
- `ProjectFiles/Tests` checks the Swift app, Python bridge, and OpenClaw setup.
- `ProjectFiles/Documentation` contains the deeper project map and pictures.

There is a slightly deeper, still readable map in [ProjectFiles/Documentation/Architecture.md](ProjectFiles/Documentation/Architecture.md).

## Setup

Open Settings, add a Gemini API key from a Free Tier project in Google AI Studio, install OpenClaw, connect an agent screen, and allow the macOS permissions.

Tasks start with Gemini 3.5 Flash-Lite, then 3.1 Flash-Lite if needed, and
keep the successful model for subsequent decisions. Recovery tries 3.8 Flash
and 3.6 Flash in that order. All four support image input and text output at
no charge on the Gemini API Free Tier, within Google's project limits. The
project associated with the key determines what Google charges.
[Gemini API pricing](https://aistudio.google.com/docs/pricing) · [Free Tier and billing](https://aistudio.google.com/docs/billing)

At most two additional recoverable Lite retries are shared across each decision.
Credential errors stop for repair; capacity errors respect provider cooldowns.
OpenClaw’s exhausted internal recovery is not repeated in another full cycle.
Recovery preserves reported provider codes, HTTP status, quota scope, and reset
timing through ACP and transcript recovery. Confirmed account/project limits
block sibling models using the same credential; model-specific limits allow
fallback. A generic quota message does not prove that every model is blocked.
Models already exhausted in structured OpenClaw attempts are skipped. Cached
shared limits also suppress premature readiness checks; when no reset was
reported, an explicit Check may probe one model to detect repaired quota.
These decisions follow [OpenClaw’s failover distinctions](https://docs.openclaw.ai/concepts/model-failover)
and [Gemini’s project and model quota scopes](https://ai.google.dev/gemini-api/docs/rate-limits).
Private diagnostics store normalized codes and policy facts, never raw error
payloads. Fields omitted by the installed OpenClaw bridge remain unknown.

Settings distinguishes configured models from models verified through TaskPilot.
Check uses the same ACP client, image input, and JSON output as real tasks,
stops at the first success, and caches verification for ten minutes. Ordinary
readiness refreshes make no generation requests. Runtime failures invalidate
verification. Task history records planning, verification, retry, and switch
counts; upstream provider retries are shown separately when available.

Model prompts wait for a completed response or an explicit provider/transport
error. TaskPilot does not abandon a pending prompt because of silence or its
former 75-second deadline. User cancellation still stops the task.

![TaskPilot Settings](ProjectFiles/Documentation/Images/taskpilot-settings.jpg)

*The key is hidden here. Settings also shows the screen, OpenClaw, notifications, and permission status.*

You need macOS 14 or newer, Xcode Command Line Tools, and Python 3.11.

## Gatekeeper and packaging

The bundled app in a source ZIP is signed ad hoc for local development. That
signature is valid on disk, but it is not a publisher identity that macOS can
trust after a browser download, so Gatekeeper may show “TaskPilot Not Opened.”
This is separate from the Accessibility and Screen Recording permissions that
TaskPilot requests after it launches.

For a source copy you trust, try opening `TaskPilot.app`. If macOS blocks
it, open **System Settings → Privacy & Security** and choose **Open Anyway**.
Enable Accessibility and Screen Recording separately when TaskPilot asks.
[Apple’s guide to opening apps on macOS](https://support.apple.com/en-us/102445)

For a package that opens normally after download, run
`ProjectFiles/Scripts/package-release.sh` on a Mac with a **Developer ID
Application** certificate and an `xcrun notarytool` keychain profile:

```sh
CODE_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
NOTARYTOOL_PROFILE='your-notary-profile' \
ProjectFiles/Scripts/package-release.sh
```

The script builds the app, enables the hardened runtime, signs nested code,
submits the ZIP for notarization, staples the ticket, validates Gatekeeper,
and writes the final ZIP to `dist/`. It intentionally refuses ad-hoc or
self-signed certificates. Do not remove quarantine metadata or disable
Gatekeeper as a substitute for signing and notarization.
