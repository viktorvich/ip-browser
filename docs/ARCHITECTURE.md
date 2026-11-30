# Architecture

## One route
```
WKWebView ──(WKWebsiteDataStore.proxyConfigurations: HTTP CONNECT, allowFailover = false)──▶ LocalGate 127.0.0.1:<port>
   LocalGate: one credential per profile's website store, open only for the active profile after its exit was verified,
              and the exit witness's (IP-echo and time-zone hosts only)
──▶ Xray core inside the app (libXray): HTTP inbound with a session credential; outbounds = only the profile's server;
    NO freedom/direct outbound; private, reserved and local destinations and UDP are blackholed
──▶ HOP (Hysteria 2 + Salamander, UDP 443 + hopping, pinned certificate)  and/or  XHTTP (VLESS Encryption over XHTTP, TLS)
──▶ the server: IPv4 only, local destinations refused, website DNS resolved there ──▶ the internet from one address
```

- **Kill switch by construction.** There is no direct path in the core and no failover in WebKit's proxy setting. If the server is unreachable, requests fail.
- **Exit proof, per channel.** Each door belongs to one core and channel. IPSurf asks
  `checkip.amazonaws.com`, `api.ipify.org` and `ipv4.icanhazip.com` through each one in parallel. Two matching replies
  confirm a door. When the first is confirmed, unanswered doors get a short additional interval. Browsing can start
  through the confirmed doors. An observed conflict closes browsing. A new agreed address requires the person's confirmation.
  An inconclusive recheck preserves the last proof for the same core. A new core starts closed.
- **Active connections.** LocalGate can try another verified door for a TLS handshake that has received no answer.
  It never forwards application data to multiple doors. If an established connection stalls and that door carries no
  website replies, a short HEAD test checks it and its verified alternatives. Recent website bytes also count as a reply.
  When an alternative responds and the stalled door remains silent, the gate suspends that door so WebKit can reconnect
  through the verified alternative. Successful exit proof restores a suspended door. This check runs independently of
  verification retries, including when an earlier page resource failed. A door that lost a connection stays behind
  responding doors until fresh proof or website traffic from that door. A partial exit check cannot reset that order.
- **IPv6-only networks** (NAT64/DNS64 — some carriers, and App Review's network). The core dials the server's address itself; on such a network an IPv4 literal has no route, so the app gives the core the IPv6 address iOS synthesizes for it (`getaddrinfo`, Apple's documented way), keeping the TLS name and the expected exit; on other networks nothing changes (`NAT64.swift`). The same for the SSH installer.
- **Diagnosis without restarts.** Connection details report replies by channel and the last verified address. A silent check reports a website reply if the gate recently received one. An inconclusive check retries on the current core.
- **The server's clock.** The time zone of the exit address is asked once per address through the server (ipapi.co, then ipwho.is, then api.ip.sb) before the first page and kept on the phone. The page script (`App/Resources/zone.js`) then gives every window, frame and Blob worker that zone: `Date` (fields, setters, parsing, text), `Intl.DateTimeFormat`, `toLocale*String`, `document.lastModified`, `Temporal.Now`. Our functions print the native source text, so a page sees the same `[native code]` as before. Measured in WebKit: patched to the simulator's own zone, a 33-line battery of every Date/Intl entry prints byte-for-byte what the unpatched engine prints. Not covered: service workers and workers loaded from a script URL (WebKit runs no page script there).
- **Safari to websites.** The user agent is Safari's own (`Version/<iOS> Mobile/15E148 Safari/604.1`): Google sign-in and bot checks see Safari, not an unknown embedded browser. Location requests are answered «denied» at once, as Safari does when location is not allowed.
- **One server = one exit.** Every kind of a profile is verified to leave from the same address before it carries a page; the core contacts nothing but the profile's server (no observatory pings).
- **Why LocalGate.** WebKit applies a proxy only to a data store configured before its first load. LocalGate keeps its port and each profile's credential for the whole app session. It retains a healthy listener across backgrounding so recent pages can continue. On foreground entry it checks the accept path with a fresh local marker. Only its own handler can complete that check. An unavailable listener is reopened on the published port. New browsing waits for the listener alongside the exit proof. A network change and a long background resume share one restart of the core.
- **Navigation ownership.** Each tab tracks the current WebKit navigation, including browser requests that are still waiting for their first callbacks. Late errors from superseded navigations leave the current page and its retry address alone.

## Profiles
One server = one profile = a separate browser, like Safari's profiles. Each profile has its own persistent `WKWebsiteDataStore(forIdentifier:)` (cookies, local storage, IndexedDB, caches, service workers, HSTS), its own `WKWebViewConfiguration` (the shield carrying that exit's clock), its own tabs, favorites and history (`Application Support/Library/<profile>`). Switching closes the old profile's pages (their addresses are kept and reopen when you come back), closes the gate, starts the new server's core, verifies its exit and opens the gate **for that profile's credential only**: a leftover connection or a worker of another profile gets 503 from LocalGate and can never ride another profile's server. The profile switcher in the bottom dock names each profile by its exit country (asked once with the time zone) unless the person named it. Removing a profile deletes its website store and library. Builds ≤ 16 had one shared store: on update it stays with the profile that was active, the others start clean. The device's own traits (model, screen, iOS version, fonts) are the same in every profile — as with Safari's profiles.

## The shield
A user script injected at document start into every frame removes `RTCPeerConnection` and the rest of WebRTC, `WebTransport`, and `PublicKeyCredential`, and hardens every way a page can reach a fresh child frame (iframe getters, all DOM insertion methods in every realm, `window.open`, `document.write`). `data:` subframe navigations are refused. On iOS 26.4–26.x — where WebKit sends WebTransport past the proxy even from workers — Lockdown Mode is forced for every page. See [LEAKS.md](LEAKS.md).

## Setup over SSH
`App/Sources/Setup/SSHExec.swift` is a minimal client on Apple's swift-nio-ssh: password or ed25519, host key pinned on first contact (a changed key shows its SHA256 fingerprint and asks), one exec channel with stdin. `ServerInstaller` uploads `Server/install.sh` to a private temporary file of the login user and runs it as root from there (through `sudo -S` only when sudo wants the password), streams `@@step`/`@@warn`/`@@error`/`@@result` lines and turns every failure into words (`InstallErrors.swift`). The app keeps its own ed25519 key for later management (new devices, revocation) — tied on the server to this phone's device and limited to one command — and never stores the password. A reinstall from the same phone names its previous device and key, and the server retires them. See [SERVER.md](SERVER.md).

## Code map
| Path | What it is |
|---|---|
| `App/Sources/Core/LocalGate.swift` | the loopback proxy WebKit uses: roles, admission, per-connection door choice, stalled doors |
| `App/Sources/Core/TunnelController.swift` | the route's state: core start, the exit witness per kind (`ExitVerdict`), network changes, re-checks |
| `App/Sources/Core/XrayEngine.swift` | the core's configuration (one door per kind, no direct outbound) and libXray calls |
| `App/Sources/Core/NAT64.swift` | IPv6-only networks: the synthesized address for an IPv4 server |
| `App/Sources/Core/AccessKey.swift` | `ipbrowser://` keys and share links; only the two supported kinds are accepted |
| `App/Sources/Browser/` | the browser: `BrowserController` (interface, navigation), `+Profiles` (one browser per server), `+WebKit` (WebKit's delegates, downloads), `Uploads` (metadata-free images), `Shield` (the page script), `Library` |
| `App/Sources/Setup/` | the SSH client, the installer driver, error words |
| `App/Sources/UI/` | SwiftUI screens: start page, servers, settings |
| `App/Sources/Debug/LabHooks.swift` | measurement hooks of Debug builds only (`docs/TESTING.md`) |
| `Server/install.sh`, `Server/test/` | the whole server side and its lifecycle test |
| `Tests/IPBrowserTests/` | unit tests |

## Choices
- **In-app core, not a Network Extension**: only the browser's traffic, no conflict with other network apps on the phone.
- **Xray-core through libXray** (MPL-2.0/MIT): one engine for both kinds. No GPL core (such as sing-box): its code would rule out the commercial license.
- **Only public APIs.** No private WebKit selectors, no swizzling.
