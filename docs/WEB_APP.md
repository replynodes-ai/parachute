# Phone web app

A way to use Parachute from a phone without the native iPhone app (and without an Apple Developer account). The Mac app serves a small web page; the phone opens it in Safari over Tailscale.

Plan and reasoning: the "Parachute phone web app plan" doc. This file describes what is built.

## How it works

```
Phone (Safari) ──HTTPS / WSS──▶ tailscale serve (:8443 on the Mac's *.ts.net name)
                                       │ plain HTTP, loopback only
                                       ▼
                       Parachute WebServer 127.0.0.1:52526
                       ├─ GET /, /app.js, /style.css …  (bundled page)
                       └─ GET /ws → WebSocket → WebSession (capture, encode, input)
```

- **Reachability and TLS:** `tailscale serve --bg --https=8443 http://127.0.0.1:52526` gives the page a real certificate for `https://<mac>.<tailnet>.ts.net:8443`. Only devices on the user's own tailnet can reach it. The Mac app runs that command from **Set up with Tailscale** in the menu; it can also be run by hand.
- **Server:** `WebServer` listens on 127.0.0.1 only and drops any connection that isn't from loopback. HTTP and WebSocket parsing live in `ParachuteProtocol/Web` (pure Swift, unit-tested). Client messages are capped at 64 KB, unauthenticated sockets are closed after 10 s, and the WebSocket `Origin` must match the request's host or the Mac's tailnet name.
- **Pairing:** **Add phone…** shows a QR code for `https://<mac>.ts.net:8443/#pair=<secret>`. The secret is the same kind as the app's (128-bit, one use, 5 minutes, closed after 5 wrong tries) and sits in the URL fragment, which the browser never sends in a request. The page sends it over the WebSocket (`webPair`), and the Mac answers with a random 256-bit device key (`webPaired`). The page keeps the key in `localStorage` and sends it on every visit (`webHello`). The Mac stores only the key's SHA-256, in `web-devices.json` next to `devices.json`. Removing the phone in the menu revokes it.
- **Video:** the same H.264 stream as the app. Each frame goes as one binary WebSocket message: a big-endian `u32` sequence number followed by the existing `VideoFrame` bytes. The page decodes with WebCodecs `VideoDecoder` (Safari on iOS 16.4+) and draws to a canvas. It acks each frame (`frameAck`); the Mac skips encoding while 3 frames are unacked, so a slow link drops frames instead of building delay. The web stream starts at 1600 px wide, 30 fps, 5 Mbps.
- **Input:** the page sends the existing `ControlMessage` JSON (`pointer`, `scroll`, `key`, `text`), validated and rate-limited exactly like the app's.
  - Tap = click, hold = right click, one-finger drag = drag (pans when zoomed in), two-finger move = scroll, pinch = zoom the view on the phone.
  - **Keyboard** opens the phone's keyboard; text is typed on the Mac as Unicode. The key row has ⌘ ⌥ ⌃ ⇧ (apply to the next key or letter), esc, tab, arrows, delete and return.
- **Voice:** Safari's speech recognition turns speech into text on the phone, then the text is typed on the Mac (for example into an AI agent's prompt box), optionally followed by Return. Where it isn't available, the keyboard's own dictation key does the same. Apple may process the speech on its servers.
- **One phone at a time:** a web session and an app session end each other.

## Messages

Client → Mac (text):

| type | body |
|---|---|
| `webPair` | `{ secret, deviceName }` |
| `webHello` | `{ token, deviceName }` |
| `frameAck` | `{ seq }` |
| any `ControlMessage` | e.g. `{ "type": "pointer", "body": { x, y, phase, button } }` |

Mac → client: text `webPaired { token }`, `webError { code, reason }` (codes `pairing`, `unpaired`, `busy`, `invalid`), and `ControlMessage` `welcome`, `state`, `pong`, `bye`; binary video as above.

## Setup for a user

1. Install Tailscale on the Mac and the phone, signed in to the same account. MagicDNS and HTTPS certificates must be on for the tailnet (Tailscale's admin console; `tailscale serve` explains this the first time if they're off).
2. In Parachute's menu, **Set up with Tailscale**.
3. **Add phone…**, scan the QR code with the phone's Camera, open the link.
4. Optional: in Safari, Share › Add to Home Screen.

## Limits

- Needs Tailscale on both devices. There's no LAN-only mode, because browsers only allow WebCodecs on HTTPS pages.
- Safari pauses the page when it's in the background or the phone locks; it reconnects when you come back.
- No audio from the Mac yet.

## Checklist on a real Mac and phone

- [ ] `swift test` passes, the app builds (CI does both).
- [ ] **Set up with Tailscale** works, and the menu shows the `https://…ts.net:8443` address.
- [ ] The QR code opens the page on the phone, pairs once, and a second scan of the same code is refused.
- [ ] Video shows on iPhone Safari (iOS 16.4+), and stays smooth on cellular over Tailscale.
- [ ] Tap, drag, right click, scroll and pinch-zoom behave as described.
- [ ] Typing (including Vietnamese) and the ⌘ key row work; voice text lands on the Mac.
- [ ] Removing the phone in the menu ends its session and a reload shows "not paired".
