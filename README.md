# TimeBox Gatekeeper

Native macOS menu-bar app that force-opens the TimeBox readiness gate (`timeboxinglife.com/gate`)
full-screen — on every display — until you've set your top 3 priorities and sorted your brain dumps
(optionally: journaled today). The "forced to look at my timebox" machine.

## How it works

- Menu bar 🚪 polls `GET /api/public/agent/readiness` every 5 minutes (from 5am; mornings before that are free).
- **Not ready** → full-screen takeover above everything (screen-saver window level) showing `/gate`
  in a webview. Secondary displays get a black curtain. Re-checks every 15s and releases the moment
  the API says ready.
- **Ready** → menu bar shows 🚪✅ and stays out of the way.
- **Fail-open**: if wifi/API/auth is down, it never locks the screen.
- Escape hatch: hold **⌥ + Esc for 3 seconds** → dismisses and snoozes 10 minutes. Menu also has
  "Snooze 1 hour" and "Gate me now".

## Setup (one time)

1. Open `~/Applications/TimeBox Gatekeeper.app` (right-click → Open the first time; it's ad-hoc signed).
2. Menu bar 🚪 → **Set agent key…** → paste your TimeBox Agent API key (needs `me:read` scope).
3. The first takeover shows the TimeBox login — log in once inside the webview; the session persists.
4. Optional: 🚪 → **Require journal entry too** to add journaling to the release conditions.
5. Optional: System Settings → General → Login Items → add TimeBox Gatekeeper so it starts at login.

Config lives at `~/Library/Application Support/TimeBoxGatekeeper/config.json`
(`pollInterval`, `gatePollInterval`, `enforceFromHour`, `requireJournal`, `baseURL`).

## Build

```sh
./make-app.sh   # builds with SwiftPM and installs ~/Applications/TimeBox Gatekeeper.app
```

Requires Xcode command line tools (Swift 5.9+). No dependencies.
