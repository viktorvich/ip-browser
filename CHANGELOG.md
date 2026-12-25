# IPSurf for iPhone

## 1.0.6 · build 59

- If a profile loses its saved server, sites stay blocked until you choose a server. Direct remains available in its own profile.

## 1.0.5 · build 58

- Server profiles check each connection against the accepted exit. An unrelated endpoint in a key can be left out without losing the verified paths to the selected server.
- Servers, subscriptions and browser profiles now have separate lifetimes. Switch a profile’s server without discarding its tabs or sign-ins. Direct uses the device’s connection.
- Import HTTPS subscriptions and supported server lists. Automatic refresh uses a verified server. The country display includes a separate Google result when it differs.
- Connect to an IPv4 server on IPv6-only networks with DNS64 and NAT64. Build 58 handles the case where the system resolver returns the IPv4 literal.
- Server setup accepts supported SSH keys and a key generated on this iPhone. The leak test distinguishes Direct from a server profile.

## 1.0.4 · server setup

- Added SSH sign-in rate limiting and automatic security updates to the installer. Improved messages for login failures, ports and certificates.
- These changes are included in 1.0.5.

## 1.0.3

- Updated server setup and removal. The console command checks the installer’s SHA-256 before running it.
- Improved handling of network changes, connection checks and recovery.

## 1.0.2 — 2026-11-29

- New **Liquid Horizon** app icon.
- Fixed webpage alerts while a sheet is open, kept the system page search clear of the dock,
  scaled the dock for accessibility text sizes, and cleaned up download files after sharing.
- Check three exit witnesses concurrently. Two matching answers complete the check, and a disagreement pauses browsing
  and starts another check. When a connection stops responding, browsing switches quickly to an available, verified
  connection. The connection screen distinguishes an incomplete check from a transport fault. The local WebKit proxy
  checks its local listener on return from the background and recovers if the listener stops. An error from a previous
  page can no longer replace a newer navigation.
- Reinstall over HOP when the TCP front stops working. An interrupted install restores the prior app files, keys,
  services and firewall rules. The console command checks the SHA-256 of the installer before running it.
- Fixed Dark Mode in Servers and Leak Test, added a visible countdown to Leak Test,
  and made tab closing and address cancellation easier to reach.

- Renamed the app to **IPSurf** (subtitle: *Browse via your own IP* / *Браузер с вашего IP*) for unambiguous discovery in the App Store while keeping Bundle ID (`app.ipbrowser.pos2`), Keychain storage (`app.ipbrowser.profiles`), and `ipbrowser://` access keys unchanged so existing installations update in place without losing servers, profiles, tabs, bookmarks, or website data.
- One bottom dock shows the address and active routing profile. It compacts when scrolling content
  and reappears on a reverse scroll, a status-bar scroll-to-top, or a tap on the capsule.
  Fixed web controls stay reachable with the keyboard and the page uses the available width in landscape.
- Client integrity & isolation hardening:
  - Bound file upload pickers and `WKDownload` tasks to `(profileSession, webView, requestID)` with unique per-download temp directories and automatic cancellation on tab/profile close.
  - Scoped async `clearData()` completion to the initiating profile session so switching profiles mid-clear never resets another profile's tabs.
  - Enforced single-recipient forwarding in `LocalGate` once non-handshake application data arrives, with bounded pre-commit buffering and write backpressure.
  - Bound `TunnelController` verification rounds and async timezone lookups to `(generation, verifyRound, activeCore.id)` and required concurrent dual-witness consensus (`checkip` + `api.ipify.org`, fallback `ipv4.icanhazip.com`) so split-egress servers fail closed.
  - Hardened `AccessKey.Link` query parsing against empty pairs (`?=`) and enforced `ipbrowser://add` host and IPv4 exit validation.
  - Hardened `ProfileStore`: endpoint-aware matching (never overwriting a different server behind shared NAT or carrying stale SSH management to another host), explicit Update vs Add-as-New prompt on import, fail-closed Keychain error handling, post-commit migration flag, and retryable `WKWebsiteDataStore.remove`.
  - Fixed DST-dependent parsing of zone-less ISO/slash datetimes in `zone.js` and updated `selftest.html` to clearly separate local measurements, enabled rules, and unmeasured external checks.
- Server installer (`Server/install.sh`) hardening:
  - Fresh installs record `schema=2` before any firewall step and never run legacy firewall migration or steal pre-existing UFW/firewalld rules on `uninstall`.
  - Serialized management writes under `flock`. Status and device listing use a shared lock. Failed installations restore the previous app files, services, management keys, and firewall openings.
  - Verified socket ownership by systemd unit `MainPID` (`ip-browser-hop`/`ip-browser-web`/`ip-browser-xray`) and required an end-to-end XHTTP client exit probe before enabling XHTTP links.
  - Removed the unrestricted SSH key fallback and switched `authorized_keys` updates to privilege-separated atomic writes rejecting symlinks.
- Cleaned up App Store search keywords in English and Russian (removed duplicates; no VPN terminology) and added CI checks for metadata lengths.

## 1.0.1 — 2026-11-23 (App Store build 30)

- Copy a profile from its context menu to create an independent browser on the same server. Cookies, website storage,
  tabs, favorites and history stay separate, including after restart. Copies do not inherit server administration keys.
- Block WebKit DNS-prefetch/preconnect through native content rules before a resolver request is sent. This also blocks
  link auditing and sendBeacon. Regular page loads, fetch and XHR remain available.
- Require the protection rules before opening a page. Describe the embedded test as a local check and link to an external
  DNS test instead of treating JavaScript checks as proof of the network path.
- Physical iPhone Air acceptance covers both regional exits over Wi-Fi and cellular, with Stash connected and disconnected.
  Packet capture confirms the DNS-prefetch bypass is absent in those tests; the old iPhone Tashkent app reproduced it.

## 1.0.0 — App Store build 29

The first public version.

- **License**: dual: open source under the GNU AGPL v3.0 or later, plus a commercial license on request. The name and icon
  are not licensed. The source published before 21.11.2026 was under MIT.

- **Browser**: start page with favorites and recent sites, tabs with previews, bookmarks and history on the phone, find on
  page, share, downloads; Russian and English.
- **One exit**: an in-app Xray core with no direct outbound behind a loopback gate WebKit cannot go around; every connection's
  exit is verified before it carries a page, again after each network change and every 10 minutes.
- **Your own server from the phone**: SSH install of Hysteria 2 (UDP) and VLESS Encryption over XHTTP next to a
  small website with a Let's Encrypt certificate (TCP) on Ubuntu 22.04/24.04 and Debian 12/13; plain-word errors for every failure; a web-console
  fallback that prints a key and a QR code.
- **Failover while browsing**: a kind that goes silent hands new connections to the other kind; only bytes that cannot have
  had an effect at the site are repeated.
- **Profiles**: one separate browser per server (cookies, storage, tabs, favorites, history, clock), switched at the top.
- **Looks local**: the server's time zone in windows, frames and Blob workers (not in a site's service worker or workers
  loaded from a script file); Safari's user agent; location denied.
- **Leak protection and test**: WebRTC, WebTransport and passkey lookups removed before page scripts; Lockdown on
  iOS 26.4–26.x; *Settings → Leak test*.
- **IPv6-only networks**: the core and the installer dial the address iOS synthesizes on NAT64 networks (proven through a lab
  NAT64, not yet on a physical iPhone).
- **Server management**: devices added and revoked from the app through a single restricted command; a management key lives
  only as long as its device; `uninstall` removes exactly what was added.
- **Privacy at rest**: history, favorites, tabs, the connection log and websites' data are excluded from iCloud and computer
  backups; the connection log a person shares hides addresses; a changed SSH key is accepted only as the exact key confirmed.
