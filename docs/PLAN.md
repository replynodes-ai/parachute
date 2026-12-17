# Phone remote for Mac + Skydive: spec and architecture

Jack Dang · last updated Dec 17, 2026

> Living spec. Code for the Mac host core (milestone 1) is in [`Core/`](../Core) and [`Apps/Mac/`](../Apps/Mac); see the [README](../README.md) to build it.

## Summary

We build a free Mac host app and an iPhone app that let you see and control your Mac from anywhere over Tailscale, with one-tap voice control of OpenAI’s Skydive. Working name: **Parachute** (placeholder). Target: TestFlight beta by 2027-01-18, App Store launch by 2027-02-08. Android is not planned for now.

**Why now.** OpenAI launched [Skydive](https://openai.com/index/meet-skydive/) on 2026-12-14. It lets ChatGPT operate a Mac by voice or text, is macOS-only, and is rolling out to Pro users outside the EEA, UK and Switzerland and to Business Premium users. Nothing from OpenAI lets you drive a Skydive session from your phone yet.

**Competition.** [Skywire](https://skywireremote.com/) shipped the same idea two days after launch: a 3.3 MB Mac app (macOS 15+, Apple silicon) and an iPhone app still in TestFlight beta. Remote access is left to the user: “install Tailscale on both devices and sign in to the same account”, with no detection or guidance.

**How we win.**

- **Remote-first:** guided Tailscale setup that detects and checks it, so remote access works after one QR scan.
- **Smoother setup:** the app relaunches itself after permissions (no black screen), and voice is tested before pairing.
- **Trust:** App Store release (not TestFlight), a named developer, Face ID lock, documented security.
- **Beyond Skydive:** a good generic Mac remote keeps users if OpenAI ships its own phone remote.
- **Free, no account with us, no servers of our own. Remote access needs the user’s free Tailscale account, and the landing page says so up front.** Monetization is decided once there are users.

## Users and core jobs

The first users are Skydive owners with an iPhone who want to command their Mac when they are away from the desk.

| User | Job to be done | Must have |
| --- | --- | --- |
| Skydive user, away from home | Start a Skydive task by voice from anywhere and watch it work | Remote access, phone mic as Mac mic, start/stop button |
| Skydive user, on the couch | Same job in another room | Fast LAN connection, no setup beyond pairing |
| Mac owner running long tasks | Check on and step into a long job from outside | Reliable reconnect, Face ID lock |
| Mac owner, generic remote | Click, type and scroll on the Mac from the iPhone | Low latency, good touch mapping, ⌘ shortcuts |

## MVP scope

v0.1 is remote-first on iPhone; everything else waits for user feedback.

| Feature | v0.1 | Later |
| --- | --- | --- |
| Remote access through the user’s Tailscale, with guided setup checks | Yes |  |
| Tailscale built into our apps (no Tailscale app needed) |  | v0.2 |
| LAN connection with Bonjour discovery (fallback, and fastest at home) | Yes |  |
| QR pairing with the iPhone Camera, no account | Yes |  |
| Away mode (keeps Mac awake and out of the lock screen, curtain on), “Mac is asleep” status | Yes |  |
| Curtain mode: Mac’s own display goes black during a remote session | Yes |  |
| Live screen, H.264, 30–60 fps | Yes | HEVC, 120 fps on ProMotion |
| Touch: tap, two-finger right-click, drag, scroll, pinch zoom | Yes | Trackpad mode |
| Keyboard with ⌘ ⌥ ⌃ shortcuts; text sent as Unicode (Vietnamese, emoji) | Yes | Custom shortcut bar |
| Mac system audio on the iPhone | Yes |  |
| iPhone mic as the Mac’s mic, with echo cancellation and push-to-talk | Yes |  |
| Skydive start/stop (always-visible stop), auto-resume, “Skydive is acting” state | Yes |  |
| Clear connection errors: Tailscale off, Mac asleep, Mac locked, Mac app not running | Yes |  |
| Data saver mode and MB-per-minute display on mobile data | Yes |  |
| Face ID lock, device revoke, idle timeout | Yes |  |
| Uninstaller for the app and audio driver | Yes |  |
| Opt-in crash reports | Yes |  |
| Fit-to-phone layout (virtual display) |  | Yes |
| iPad client, multiple Macs |  | Yes |
| Android client, Windows host |  | Not planned |

## Onboarding

Setup is five steps on the Mac and one scan on the iPhone, with a “Step N of 5” bar; only permissions and pairing are required, and voice and remote access can be finished later from the menu bar.

1. **Install the Mac app.** Signed, notarized DMG; it lives in the menu bar.
2. **Grant permissions (required).** Screen & System Audio Recording, then Accessibility. The app relaunches itself after the grant, so the user never hits Skywire’s black-screen “quit and reopen” fix.
3. **Remote access (skippable).** The app detects whether Tailscale is installed, running and signed in on the Mac, and shows the Mac’s Tailscale name. It tells the user to install Tailscale on the iPhone with the same account, and offers “Keep Mac awake for remote” with a reminder to stay on power.
4. **Voice (skippable).** One click installs the virtual mic. Before the admin password prompt, one sentence explains why (“so Skydive can hear your iPhone”) with a link to the security page. Skydive then plays a test sound; without Skydive, a local mic level test runs instead.
5. **Pair (required).** The Mac shows a QR code. The iPhone Camera opens it as a universal link: the app if installed, else the App Store page. The QR carries the Mac’s certificate fingerprint, a one-time secret, its LAN addresses and its Tailscale name.
6. **On the iPhone.** Turn on Face ID lock (default on), then run a connection test that shows LAN or Tailscale, and Direct or Relayed.

After setup, the iPhone tries LAN and Tailscale at the same time and uses whichever connects first. When it can’t connect, it says why and what to do: “Turn on Tailscale” (with a button that opens Tailscale), “Mac is asleep”, “Mac is locked” or “Mac app not running”. The pairing secret sits after `#` in the link, so it never reaches our web server’s logs.

## Remote use: sleep, lock and privacy

Remote control only works if the Mac is awake and unlocked, and an unlocked Mac at home must not show its screen to whoever walks by.

- **Sleep.** With “Keep Mac awake for remote” on, the host holds a power assertion that prevents idle sleep. A MacBook with its lid closed still sleeps unless it is on power with an external display, so setup tells users to leave the lid open or use a desktop Mac.
- **Curtain mode.** During a remote session the Mac’s own display shows a black screen with “In use remotely”. ScreenCaptureKit leaves that window out of the capture, so the iPhone still sees the real desktop. Moving the physical mouse or pressing a key at the Mac ends curtain mode and the session.
- **Lock.** The app never types at the login window. If the Mac locks, the iPhone shows “Mac is locked”. Decision: a locked Mac cannot be accessed remotely, ever; the user unlocks it at the Mac. To keep remote use possible, the user turns on Away mode from the menu bar before leaving: it holds a display-sleep assertion so the Mac doesn’t idle into the lock screen, and turns curtain mode on for every session. Away mode is opt-in, shows a warning that the Mac stays unlocked, and switches off when the user is back at the Mac.

## System architecture

Both apps use only Apple frameworks: no WebRTC, no third-party media stack. That keeps the Mac app small (Skywire’s is 3.3 MB) and latency low.

**The iPhone talks straight to the Mac, at home or over Tailscale.**

```mermaid
flowchart LR
  subgraph Phone["iPhone app (Swift)"]
    P1["Bonjour + Tailscale address<br/>QUIC client (Network.framework)<br/>VideoToolbox decode, Metal view<br/>Voice-processing mic (no echo)<br/>Face ID lock, touch and keys"]
  end
  subgraph Mac["Mac host app (Swift, outside the App Store)"]
    T["Session and transport<br/>QUIC streams + datagrams, Bonjour, pinned TLS"]
    E["Encoder<br/>VideoToolbox H.264, low latency, Opus"]
    C["Screen capture<br/>ScreenCaptureKit, scaled to phone"]
    I["Input injector<br/>CGEvent mouse, keys (Accessibility)"]
    V["Virtual mic<br/>AudioServerPlugIn: phone mic to Mac mic"]
    S["Skydive control<br/>start, stop, resume via Accessibility"]
    C --> E --> T
    T --> I
    T --> V
    T --> S
  end
  P1 <-->|"QUIC + TLS 1.3<br/>LAN or Tailscale"| T
```

Mac video and audio flow up from capture to the transport and out to the iPhone; touch, keys, voice and Skydive commands flow back to the injector, virtual mic and Skydive control.

- **Video:** ScreenCaptureKit captures at the phone’s target size, not full Retina resolution. VideoToolbox encodes H.264 with low-latency rate control and no B-frames.
- **Echo:** the iPhone records with Apple’s voice processing (echo cancellation) on, so Mac audio playing on the phone speaker doesn’t reach Skydive. Push-to-talk mutes Mac audio while you speak.
- **Virtual mic:** while a session is live, the host makes it the default input. The previous input is saved to disk and restored on disconnect, or on next launch after a crash.
- **Skydive control:** clicks the Skydive icon in the Dock or ChatGPT app (or sends its shortcut) to start, and presses Escape twice to stop, which OpenAI documents. It resumes Skydive if it pauses. While Skydive is acting, the iPhone shows it and holds manual taps.
- **Background:** iOS suspends background apps. The session stays alive on an audio session while voice is on; otherwise it reconnects on return (target: under 2 seconds).
- **Requirements:** macOS 13 (Ventura) or later, Intel or Apple silicon (Skywire needs macOS 15 on Apple silicon); iOS 18+. Older Intel Macs without the low-latency H.264 encoder fall back to the standard hardware encoder.

## Protocol

The iPhone and Mac talk over one QUIC connection (Network.framework) secured with TLS 1.3 and pinned certificates; no server sits in between.

1. **Finding the Mac.** At home, Bonjour finds it on the LAN. Away, the iPhone uses the Mac’s Tailscale name saved at pairing. It tries both at once and keeps whichever connects first.
2. **Pairing.** The QR holds the Mac’s certificate fingerprint and a 128-bit random secret, valid once for 5 minutes. The iPhone proves it holds the secret and sends its own certificate; both sides pin each other. A typed short code, if ever added, must use a PAKE (SPAKE2).
3. **Streams and datagrams.** Input and control use reliable QUIC streams. Video and audio use QUIC datagrams; on loss the iPhone asks for a keyframe instead of waiting for retransmits.
4. **Link quality.** The Mac reads Tailscale’s local status to tell whether the iPhone is direct or relayed (DERP). On a relayed link it lowers resolution and bitrate, and the iPhone shows it.
5. **Input messages.** Coordinates are normalized 0–1 so they survive resolution changes.

| Message | Fields | Mac action |
| --- | --- | --- |
| `pointer` | `x`, `y`, `phase` (down, move, up), `button` | Move and click via CGEvent |
| `scroll` | `dx`, `dy` | Scroll-wheel event |
| `key` | `code`, `modifiers`, `down` | Key event with ⌘ ⌥ ⌃ ⇧ |
| `text` | `string` (max 1,000 characters) | Unicode text typed as one event, so Telex and emoji work |
| `skydive` | `action` (start, stop) | Drive Skydive |
| `state` | `skydive` (idle, acting, paused), `link` | Mac to iPhone status |
| `hello` / `bye` | `version`, `capabilities` | Session setup and teardown |

## Build vs reuse

Write both apps on Apple’s own frameworks, rely on the user’s Tailscale in v0.1, and embed Tailscale in v0.2.

| Option | What you get | Catch | Verdict |
| --- | --- | --- | --- |
| Apple-native (Network.framework QUIC, VideoToolbox, AVAudioEngine, ScreenCaptureKit) | Small apps, lowest latency, no dependencies | Apple-only; we tune loss handling ourselves | **Use** |
| User’s Tailscale app on Mac and iPhone | Remote access with no code from us | User installs Tailscale twice; iOS allows one VPN at a time | **Use in v0.1** |
| Embedded Tailscale ([libtailscale](https://github.com/tailscale/libtailscale)) | Tailscale inside our apps, from userspace, no Tailscale app or VPN slot needed | Go library in both apps; user still needs a Tailscale account; works only while our app is open | **v0.2** |
| WebRTC | Cross-platform media | Large; not needed without Android | Skip |
| Fork [Sunshine](https://github.com/LizardByte/Sunshine) + [Moonlight](https://moonlight-stream.org/) | Proven game streaming | GPLv3 forces our code open; weak macOS host | Skip |

## Security and privacy

A paired iPhone has full control of the Mac and its ChatGPT agent, so the design assumes the phone can be lost and the network can be hostile.

| Threat | Control |
| --- | --- |
| Stolen or borrowed iPhone | Face ID or passcode to open the app (default on); revoke any phone from the Mac’s menu bar; session ends after 15 minutes idle |
| Attacker on the same Wi-Fi or tailnet | Only pinned certificates connect; unpaired connections accepted only while the Mac’s “Add phone” window is open; connection rate limit |
| QR photographed or leaked | 128-bit secret, single use, 5-minute expiry; secret after `#` so it never hits a server log |
| Device name leaking on public Wi-Fi | Bonjour advertises a random service name, not “Jack’s MacBook”; listens only on LAN and Tailscale interfaces |
| Malformed or flooded input | Every message validated and clamped; text capped at 1,000 characters; per-second event limit |
| Locked Mac | Curtain mode blacks out the Mac’s own display during remote sessions; no typing at the login window; the iPhone shows “Mac is locked” |
| Tampered update or driver | Hardened runtime; Developer ID signing and notarization; Sparkle updates signed with EdDSA; signed audio driver |

**Privacy promises, stated precisely.** Screen, audio and keystrokes go device to device and are never stored or logged. macOS permissions stay granted after a session ends; the app only uses them during a session (Skywire’s wording blurs this). No analytics in v0.1; crash reports only if the user opts in.

**Tailscale.** Traffic is encrypted by Tailscale and again by our TLS. We never see the user’s Tailscale account; the Mac only reads local Tailscale status.

## Distribution

The Mac app ships as a signed DMG from our site; the iPhone app goes through TestFlight, then the App Store.

| Piece | Channel | Why / constraint |
| --- | --- | --- |
| Mac host | Signed DMG (Developer ID), notarized, auto-update with Sparkle | The App Store sandbox blocks Accessibility input and installing an audio driver |
| Virtual mic driver | AudioServerPlugIn in `/Library/Audio/Plug-Ins/HAL`, installed from the app with the admin password | Same model Skywire uses; write our own (BlackHole is GPLv3) |
| iPhone app | TestFlight beta, then App Store | Must pass guideline 4.2.7 (below) |

**App Store guideline 4.2.7.** Apple restricts a remote desktop app that [mirrors specific software or services rather than the whole host](https://developer.apple.com/app-store/review/guidelines/) to LAN-only connections. Because we are remote-first, the iPhone app must be a generic Mac remote: the full desktop, with Skydive as one feature.

**Naming.** Don’t use “Skydive”, “ChatGPT” or “OpenAI” in the app name or icon. “Works with ChatGPT Skydive” in the description is fine, plus a not-affiliated line.

**Accounts needed.** Apple Developer Program only.

## Milestones

A solo developer working with Claude Code ships a TestFlight beta in four weeks and the App Store release in seven.

```mermaid
gantt
  title App Store launch lands seven weeks after kickoff
  dateFormat YYYY-MM-DD
  axisFormat %b %d
  section Build
  Mac host core           :2026-12-21, 2027-01-04
  iPhone client, pairing  :2026-12-28, 2027-01-11
  Tailscale remote        :2027-01-04, 2027-01-11
  Audio, mic, Skydive     :2027-01-04, 2027-01-18
  section Ship
  TestFlight beta         :milestone, 2027-01-18, 0d
  Fixes, security pass    :2027-01-18, 2027-02-01
  App Store review        :2027-02-01, 2027-02-08
  App Store launch        :milestone, 2027-02-08, 0d
```

Each phase ends in something testable:

1. **Mac host core:** Mac screen on an iPhone over LAN; taps and typing work.
2. **iPhone client, pairing:** QR pairing, Face ID lock, reconnect, keyboard bar.
3. **Tailscale remote:** setup checks on the Mac; connects from mobile data; direct vs relayed shown.
4. **Audio, mic, Skydive:** Mac audio on the phone, echo-free mic into Skydive, one-tap start/stop.
5. **TestFlight beta:** public link on the landing page.
6. **Fixes, security pass:** beta feedback, a fresh-eyes review of pairing and input handling.
7. **App Store review:** submission with a 4.2.7-ready description and demo video.
8. **App Store launch:** launch posts go out.

## Launch and growth

Launch free on the App Store, aimed at Skydive users who want to use it away from their desk.

- **Landing page:** a 30-second demo: on mobile data, talk to the iPhone and watch Skydive work on the Mac at home. Clear setup guide for Tailscale.
- **Launch posts:** Show HN, Product Hunt, r/ChatGPT, r/OpenAI, r/macapps, r/tailscale. Replies under Skydive launch posts on X.
- **Video:** short demos on YouTube Shorts and TikTok.
- **Measure:** App Store installs, Mac downloads, weekly active Macs (opt-in ping from v0.2), day-7 retention, share of users who finish Tailscale setup.

**Monetization, later.** Keep the core free. Options once users exist: our own relay so remote works without a Tailscale account, multiple Macs, iPad, or a tip jar. Decide from usage data.

## Risks and open questions

The biggest risks are OpenAI shipping its own phone remote and users giving up during Tailscale setup.

| Risk | Likelihood | Mitigation |
| --- | --- | --- |
| OpenAI ships its own phone remote for Skydive | High | Be a good Mac remote without Skydive |
| Users drop off at Tailscale setup | High | Guided checks on the Mac; measure completion; embedded Tailscale in v0.2 |
| Skywire adds guided setup and leaves TestFlight | Medium | Ship fast; win on polish and trust |
| Skydive UI change breaks start/stop | Medium | Dock icon, ChatGPT button and shortcut as fallbacks; Escape twice to stop is documented |
| Small Skydive audience (Pro and Business Premium, not EEA/UK/CH) | Certain at launch | Market the generic remote too |
| Apple rejects under 4.2.7 | Low | Generic full-desktop mirror, clearly described |
| Laggy relayed Tailscale links | Medium | Show link type; lower quality on relay |
| Virtual audio driver breaks on a macOS update | Medium | Minimal driver; test on macOS betas |

**Open questions**

- Final app name and domain.
- **Locked Mac (decided, to verify):** no remote access when locked; Away mode prevents the lock. Test on macOS 15 that the display-sleep assertion also stops the screen-saver lock and the “require password” timer.
- Does Skydive listen on the system default input, or its own mic setting? Decides how we route the virtual mic.
- Which shortcut starts Skydive? OpenAI’s page doesn’t name it.
- Can Skydive’s confirmation prompts be answered by voice from the iPhone, or do they need a tap?
- Is requiring a Tailscale account acceptable to our target users, or is v0.2 embedding urgent?

## Sources

- [Skywire home page](https://skywireremote.com/), [Mac page](https://skywireremote.com/mac/), [iPhone page](https://skywireremote.com/iphone), [support](https://skywireremote.com/support) and [privacy policy](https://skywireremote.com/privacy)
- [OpenAI: Meet Skydive](https://openai.com/index/meet-skydive/)
- [Apple App Store Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) (4.2.7)
- [libtailscale](https://github.com/tailscale/libtailscale)
- [Sunshine](https://github.com/LizardByte/Sunshine), [Moonlight](https://moonlight-stream.org/)
