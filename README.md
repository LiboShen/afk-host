<p align="center">
  <img src="https://afkdev.app/hero-image.webp" alt="AFK - Vibe coding from your couch" width="600">
</p>

<h1 align="center">
  <img src="assets/app_icon.png" alt="" width="40" style="vertical-align: middle;">
  AFK Host
</h1>

<p align="center">
  <strong>Remote desktop host for <a href="https://afkdev.app">AFK</a></strong><br>
  Stream your Mac, Windows, or Linux screen to your phone and control it with touch and voice.
</p>

<p align="center">
  <a href="https://afkdev.app">Website</a> •
  <a href="https://apps.apple.com/app/afk-remote/id6756719961">App Store</a> •
  <a href="https://play.google.com/store/apps/details?id=app.afkdev.afk">Google Play</a> •
  <a href="https://afkdev.app/download">Download</a>
</p>

---

## What is AFK?

AFK is a remote desktop app designed for **vibe coding** — directing AI agents like Claude Code from your phone using voice commands while lounging on your couch.

This repo contains the **host application** that runs on your computer and streams your screen to the AFK mobile app.

## Features

- 🖥️ **Low-latency Streaming** — WebRTC-powered screen sharing with adaptive quality
- ⌨️ **Persistent Terminals** — Long-lived shells you can reach from the desk or the phone
- 🎤 **Voice Control** — Speak commands to control your computer
- 🖱️ **Touch Input** — Full mouse and keyboard control from your phone
- 🪟 **Window Switcher** — Quickly switch between windows with touch
- 🔒 **End-to-End Encryption** — Secure connection between devices

## Supported Platforms

| Platform | Status |
|----------|--------|
| macOS | ✅ Stable; prebuilt download available |
| Windows | 🧪 Experimental source build |
| Linux | 🧪 Experimental source build and headless container |

macOS is currently the only prebuilt desktop download. Windows and Linux are available for development and source builds; Linux also powers the standalone AFK Computer container. Linux window management is most complete on X11, while Wayland support uses `xdg-desktop-portal` and remains experimental.

## Quick Start

1. **Install** AFK Host: [download the macOS app](https://afkdev.app/download), or build an experimental Windows/Linux target from source below
2. **Launch** the host and grant the requested screen capture and input permissions
3. **Get the mobile app** on [iOS](https://apps.apple.com/app/afk-remote/id6756719961) or [Android](https://play.google.com/store/apps/details?id=app.afkdev.afk)
4. **Pair** by entering the 6-digit code shown on your computer

For detailed setup instructions, visit [afkdev.app](https://afkdev.app).

## Terminal Sessions

AFK Host runs terminal sessions that outlive whatever is viewing them. The same
shells are available at your desk and from a paired phone, with one surface
holding input at a time — click or tap anywhere in a session another device is
using to take control.

Open the terminal from the AFK menu bar item, which also reports how many
sessions are running while the window is closed. The sidebar lists every
session by the title and working directory its shell reports, and Settings sits
in the same window as a destination beside them, so reaching it never costs you
sight of your sessions.

| Action | macOS | Windows / Linux |
|---|---|---|
| New Terminal | ⌘T | Ctrl+Shift+T |
| Show/hide sidebar | ⌘B | Ctrl+Shift+B |
| Next / previous session | ⌘⇧] / ⌘⇧[ | Ctrl+Shift+] / Ctrl+Shift+[ |
| Settings | ⌘, | Ctrl+, |

Copy, paste, select all, and scrollback remain the terminal's own shortcuts.
The desktop window itself is macOS-first; Windows and Linux run the same
sessions but have not had the window work.

Three actions have deliberately different consequences:

- **Close the window** detaches the viewer. Sessions keep running and stay
  reachable from the menu bar and your paired devices.
- **End Session** stops one shell and any commands or agents running under it.
- **Quit AFK** ends every session as part of shutting the host down.

Closing with sessions running explains this once. Dismiss the reminder with
“Don't show this again”, and bring it back from Settings › Terminal › Remind Me
When Closing.

## Build from Source

On macOS install [Flutter](https://docs.flutter.dev/install) **3.44.8**, Xcode
and CocoaPods. Use the tag from the release notes (replace the example below).
The shared protocol and terminal packages are included under `packages/`.

```bash
git clone --branch v1.7.1 https://github.com/LiboShen/afk-host.git
cd afk-host
git rev-parse HEAD
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
flutter build macos --release --no-pub
```

The local app is at `build/macos/Build/Products/Release/AFK Host.app`.
It is not the notarized download. It uses the same bundle ID and update
feed as the official app; avoid replacing an existing install for testing.

Local development needs no shared credentials. For a stable development
signature, copy `macos/Runner/Configs/Local.xcconfig.example` to
`Local.xcconfig` beside it and set your own Apple team. For runtime overrides,
copy `.env.example` to `.env` and export the values in your shell before
launching the app. Both local files are ignored by Git.

For experimental Windows or Linux builds, install the corresponding Flutter
desktop toolchain and use `flutter build windows` or `flutter build linux`.

## Host Identity Storage

The Ed25519 private seed is a long-lived pairing trust anchor. AFK Host stores
it through the platform backend provided by `flutter_secure_storage`:

| Platform | Default backend |
|----------|-----------------|
| macOS | Keychain (device-local) |
| Windows | OS-protected storage |
| Interactive Linux | libsecret / the desktop Secret Service |
| Headless AFK Computer | Owner-only (`0600`) file on the persisted home volume |

Linux desktop builds require `libsecret-1-dev` at build time and
`libsecret-1-0` at runtime, plus an available, unlocked Secret Service. The
standalone container has no interactive keyring, so it explicitly sets the
absolute `AFK_IDENTITY_KEY_FILE` path instead; this file backend is supported
only on Linux and does not claim OS-level protection.

On the first upgraded launch, AFK verifies and copies the exact legacy
`private_key` preference into the new backend, reads it back, checks its public
key, and only then deletes the private preference. This cleanup makes a later
downgrade to a pre-migration Host incompatible: the old version cannot read the
new backend and will require restoring a pre-upgrade profile backup or
explicitly resetting the Host profile and re-pairing. If an existing profile's
new private-key value is missing or unavailable, startup fails instead of
silently rotating the identity. Back up the application profile before
upgrading if rollback is required.

## License

MIT License — see [LICENSE](LICENSE) for details.

---

<p align="center">
  <a href="https://afkdev.app">afkdev.app</a>
</p>
