<p align="center"><img src="docs/images/icon.png" width="88" alt="IPSurf"></p>

# IPSurf for iPhone

[Русский](README.ru.md) · [ipsurf.org](https://ipsurf.org/en/) · [Mac](https://github.com/viktorvich/ipsurf-mac) · [Android](https://github.com/viktorvich/ipsurf-android) · [v1.0.5](https://github.com/viktorvich/ip-browser/releases/tag/v1.0.5)

A WebKit browser for iPhone. Keep a consistent address for work sites across Wi-Fi and cellular networks, and give personal tabs their own profile.

[Get IPSurf on the App Store](https://apps.apple.com/app/id6837805166) · iOS 18.4+ · [Changelog](CHANGELOG.md)

This repository contains **1.0.5 (58)**. The App Store version depends on Apple’s review status.

## Quick start

1. Choose **I have a key or QR** or set up a Debian or Ubuntu VPS. Setup accepts a password, an Ed25519 or ECDSA SSH key, or the iPhone’s own key.
2. Select the server for a profile and open a page once the exit check succeeds.
3. In **Settings → Leak test**, compare the address a website sees with the one you expect.

<p align="center">
  <img src="docs/images/en/website.png" width="200" alt="Website opened through a demonstration server">
  <img src="docs/images/en/tabs.png" width="200" alt="Open tabs in the same profile">
  <img src="docs/images/en/install.png" width="200" alt="Install on your own server">
  <img src="docs/images/en/import.png" width="200" alt="Add a server by key or QR code">
</p>

## Profiles and servers

A profile keeps its tabs, history and site data. Several profiles can share a server. Switching servers keeps your sign-ins in the profile. IPSurf warns you that sites may see a different IP address and country.

In a server profile, IPSurf checks the exit IP before opening a page. An IPSurf server can offer Hysteria 2 over UDP and XHTTP over TCP. If a connection leads to a different exit, the browser leaves it out. If no verified connection is available, browsing waits for the server to recover.

Choose **Direct** to browse with the device’s usual network address. Other apps keep their own network settings.

## Keys and subscriptions

Scan a QR code, paste an IPSurf key or import an HTTPS subscription. Without a verified server, the app asks before contacting the provider directly. A direct request reveals your network address to that provider. Each document is limited to 500 accepted entries. Connections to one server can appear together.

Treat keys and subscription URLs like passwords. Keep them out of issue reports and screenshots.

## What a website can see

The built-in test shows the IP and time zone a test page can observe. The flag follows the most frequent country among at least three responses, with a unique lead and at least two matching votes. Google’s result is shown separately. If sources return a country without a time zone, the browser may use a default zone for that country. It can differ from the server’s actual location. On iPhone, external workers and service workers may see the device time zone. Build 58 improves connections to IPv4 servers on IPv6-only networks with DNS64 and NAT64.

## Your server

You can also use your VPS console. The command below downloads the installer bundled with 1.0.5 (58), verifies its SHA-256 and runs it. Read [what changes on your server](docs/SERVER.md) first.

```sh
curl --proto '=https' -fsSLo ipb.sh https://raw.githubusercontent.com/viktorvich/ip-browser/installer-522a9064d822/Server/install.sh && echo "522a9064d822e2c653435331e0258f2c64e4531cbb874d3b3b6c18a437f69a8e  ipb.sh" | sha256sum -c - && $(command -v sudo) bash ipb.sh install
```

To check the script in the current `main` checkout, run this from `Server/`. For the release archive, use the [1.0.5 checksum](https://github.com/viktorvich/ip-browser/blob/v1.0.5/README.md#your-server).

```sh
echo "c01f90542059f71e3064b0fa80dba978a08a0c6cc7f3bb1b7727fc0d6c22710a  install.sh" | sha256sum -c -
```

[Architecture](docs/ARCHITECTURE.md) · [Privacy / Конфиденциальность](docs/PRIVACY.md) · [Testing](docs/TESTING.md) · [Connection limits](docs/LEAKS.md)

## Build from source

Requirements: macOS with Xcode 26+, Go 1.27, [XcodeGen](https://github.com/yonaskolb/XcodeGen). First set your own team
(`DEVELOPMENT_TEAM`) and bundle identifier (`PRODUCT_BUNDLE_IDENTIFIER`) in `project.yml` — the project is generated from it.

```sh
tools/build-libxray.sh     # Vendor/LibXray.xcframework from XTLS/libXray (pinned gomobile, Go and go.sum)
xcodegen generate
tools/pin-packages.sh      # Swift packages exactly as in tools/Package.resolved
open IPBrowser.xcodeproj
```

`tools/ci.sh` runs what CI runs: shellcheck of the server scripts, the build and the unit tests on a simulator. The server's whole
life is tested in a throwaway VM (`tools/vm-test.sh`), real runs use the Debug lab hooks — see [docs/TESTING.md](docs/TESTING.md).

<details><summary><b>Project layout</b></summary>

```
App/Sources/Core      the route: LocalGate, TunnelController, XrayEngine, AccessKey, NAT64
App/Sources/Browser   the browser: tabs, profiles, WebKit delegates, uploads, the shield
App/Sources/Setup     SSH client, installer driver, error words
App/Sources/UI        SwiftUI screens
App/Sources/Debug     measurement hooks (Debug builds only)
Server/install.sh     the whole server side; Server/test/ its lifecycle test
Tests/                unit tests
AppStore/             localized App Store descriptions
```
</details>

## Contributing

Issues and pull requests are welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md). Security issues: [SECURITY.md](SECURITY.md).

## Acknowledgments

IPSurf stands on [Xray-core](https://github.com/XTLS/Xray-core) and [libXray](https://github.com/XTLS/libXray),
[Hysteria](https://github.com/apernet/hysteria), [Caddy](https://github.com/caddyserver/caddy), Apple's
[SwiftNIO](https://github.com/apple/swift-nio), [SwiftNIO SSH](https://github.com/apple/swift-nio-ssh) and
[Swift Crypto](https://github.com/apple/swift-crypto). Their licenses: [App/Resources/licenses.txt](App/Resources/licenses.txt).

## License

IPSurf is open source and dual-licensed:

1. **Open source:** the [GNU Affero General Public License v3.0 or later](LICENSE) (AGPL-3.0-or-later). Anyone may use, study,
   change and share it. A modified version you give to others, as an app or as a network service, must come with its complete
   source under the same license.
2. **Commercial:** a separate license is available to anyone who cannot meet the AGPL, for example a closed-source product. Ask
   in [issues](https://github.com/viktorvich/ip-browser/issues).

Copyright © 2026 viktorvich. The name "IPSurf" and its icon are not covered by either license: a modified version must
use its own name and icon. Versions published before 21 November 2026 carry the MIT License. Bundled components keep their own
licenses (MPL-2.0, MIT, Apache-2.0, BSD, LGPL-3.0 with a static-linking exception).
