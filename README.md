# Parachute

Control your Mac from your iPhone, at home or away over Tailscale, with one-tap voice control of ChatGPT Skydive. Working name.

Product spec and plan: [docs/PLAN.md](docs/PLAN.md).

This repo holds the **Mac host core** (week 1 of the plan) plus a command-line test client, `parachute-probe`, that stands in for the iPhone app until it exists.

> **Status:** first draft, written without a Mac. It has **not been compiled yet**. Expect a round of compiler fixes on the first build; paste the errors back and they get fixed.

## What's here

```
Core/                         Swift package (ParachuteCore)
  Sources/ParachuteProtocol/  Wire format, control messages, video frames, pairing link + proof (pure Swift)
  Sources/ParachuteKit/       TLS identity in the Keychain, QUIC setup, framed streams (macOS + iOS)
  Sources/ParachuteHost/      macOS host: server, session, screen capture, encoder, input, Away mode, phone web app (Web/, Resources/Web/)
  Sources/parachute-probe/    CLI test client (pairs, records video, sends a click)
  Tests/                      Unit tests for the protocol
Apps/Mac/                     Menu bar app (SwiftUI)
project.yml                   XcodeGen spec for the Xcode project
```

How it fits together:

- **Transport:** one QUIC connection (Network.framework), TLS 1.3. Stream 1 is control (JSON messages), stream 2 is video (H.264 frames). Port 52525 by default, Bonjour type `_parachute._udp`.
- **Trust:** each side has a self-signed certificate in the Keychain. Peers pin each other's SHA-256 fingerprint. No certificate authority.
- **Pairing:** the Mac shows a QR code with its fingerprint, a 128-bit one-time secret, its addresses and port. The phone proves it saw the code with `HMAC-SHA256(secret, context ‖ phone fp ‖ Mac fp)`. Unknown phones can only connect while the "Add iPhone" window is open, and can only send a pairing request. The secret expires after 5 minutes, works once, and the window closes after 5 wrong proofs.
- **Video:** ScreenCaptureKit captures the main display at up to 1920 px wide, VideoToolbox encodes H.264 (low-latency rate control, no B-frames). If 2 frames are still in flight, the next captured frame is skipped before encoding, so the stream stays decodable on slow links.
- **Input:** CGEvent mouse, scroll and keys; text is typed as Unicode so Vietnamese and emoji work regardless of keyboard layout. All input is validated and rate-limited, and nothing is injected while the screen is locked.
- **Away mode:** holds a display-sleep power assertion and covers every display with a black curtain that our capture excludes. Physical input at the Mac turns it off, ends the session and sleeps the display.

## Phone web app

Use Parachute from any phone's browser, with no app install, over Tailscale: the Mac app serves the page locally and `tailscale serve` publishes it to your own tailnet over HTTPS. In the menu, **Set up with Tailscale**, then **Add phone…** and scan the code. Details: [docs/WEB_APP.md](docs/WEB_APP.md).

## Runs on

macOS 13 (Ventura) or later, Intel and Apple silicon. The CI build is a universal app.

## Build

Requirements to build: Xcode 16 or later on macOS 14.5+, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and `ffmpeg` for viewing recordings (`brew install ffmpeg`).

```sh
# 1. Unit tests for the protocol
cd Core && swift test && cd ..

# 2. Generate and open the Xcode project
xcodegen generate
open Parachute.xcodeproj
```

In Xcode, choose your team under **Signing & Capabilities** for the `ParachuteMac` target, then Run. A phone icon appears in the menu bar.

> Keep the same signing team between builds. macOS ties Screen Recording and Accessibility grants to the app's signature; an unsigned or re-signed build loses them.

## Test with the probe

1. From the menu bar icon, grant **Screen & System Audio Recording** and **Accessibility**. The app relaunches itself after the Screen Recording grant.
2. Click **Add iPhone…**. In a Debug build, click **Copy link (debug only)**.
3. Pair and watch:

```sh
cd Core
swift run parachute-probe pair "<paste the link>"
swift run parachute-probe watch --seconds 10 --click --type "Xin chào"
ffplay capture.h264
```

Over Tailscale, pass the Mac's Tailscale IP: `parachute-probe pair "<link>" --address 100.x.y.z`.

The first time, macOS asks to allow local network access for Parachute; allow it. The probe uses its own Keychain identity, so macOS may ask once for Keychain access.

## Week 1 checklist: things only a real Mac can tell us

- [ ] Everything compiles (`swift build` in `Core`, then the app in Xcode).
- [ ] `swift test` passes.
- [ ] The QUIC listener delivers each incoming stream through `newConnectionHandler` (both control and video streams arrive).
- [ ] Pairing works; a second `pair` with the same link is refused; a wrong link is refused.
- [ ] `watch` records a playable `capture.h264`; a click and typed text land on the Mac.
- [ ] Latency feels instant on LAN (move a window, watch the recording).
- [ ] **Away mode:** with "Require password after screen saver begins or display is turned off" on, the Mac does **not** lock while Away mode is on (leave it 30+ minutes).
- [ ] **Curtain vs Skydive:** with Away mode on, Skydive still sees the real screen (the curtain uses `sharingType = .none`). If Skydive sees black, the curtain design must change.
- [ ] Injected input does not trip Away mode (our events carry a source user-data marker); touching the real mouse does.
- [ ] The login keychain identity survives app relaunches without prompts once the build is signed.

## Not built yet

iPhone app (week 2), audio and the virtual microphone, Skydive control, Tailscale setup checks, data saver, uninstaller, crash reports. See the spec for the plan.

## Security notes

- Never ship the debug "Copy link" button: the link contains the pairing secret. It is compiled only in Debug builds.
- Paired devices live in `~/Library/Application Support/Parachute/devices.json` (owner-only permissions). Removing a device in the menu ends its session immediately.
- The Mac identity is in the login keychain under `com.replynodes.parachute.host-identity`.
