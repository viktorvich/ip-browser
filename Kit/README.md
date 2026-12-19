# Kit — the part of IPSurf that is the same on iPhone, Mac and Android

Package `ipsurfkit` (Go). It is not a module of its own: each app's core build copies it into the libXray checkout it binds
with gomobile (`tools/build-libxray.sh` here, ipsurf-mac's `tools/build-libxray.sh`, ipsurf-android's `tools/build-core.sh`),
so the apps call it from the framework they already ship (LibXray.xcframework / libXray.aar). It needs nothing outside
libXray's own go.sum (yaml v3 and x/crypto are already there; only their `// indirect` marks move).

- `Servers(text)` — a pasted text or a subscription document → JSON `{format, servers:[{name, host, links, doors}],
  skipped}` (one server = the links of one host, at most one UDP and one TCP door). Reads share links, Base64 lists, IPSurf keys, mihomo/Clash Meta and Stash profiles (YAML or JSON,
  Stash's `#SUBSCRIBED` line), Xray documents (classic `vnext`/`servers` too). Each link is built by libXray's parser and
  kept only when it is encrypted to its server: TLS, REALITY, VLESS Encryption, Hysteria 2, Shadowsocks AEAD; never
  `skip-cert-verify`, never a plain proxy, no VMess.
- `SubscriptionAgent(url)` — the User-Agent to ask a subscription with (the family's subscription server serves a file to the
  clients of its format only).
- `SSHKey(text, passphrase)` — a person's private key: OpenSSH (encrypted too), PEM PKCS#1/PKCS#8/SEC1 (encrypted too,
  explicit curve parameters too), PuTTY .ppk v2/v3; Ed25519, ECDSA P-256/384/521, RSA ≥ 2048 → JSON {type, private (raw:
  Ed25519 seed, ECDSA scalar, RSA PKCS#1 DER), public (authorized_keys line), fingerprint}. Error `passphrase` = encrypted,
  passphrase missing or wrong.

Tests (`go test ./ipsurfkit` inside a libXray v26.11.9 checkout, on a Mac or Linux build host): made-up
profiles, and keys made at test time by ssh-keygen, openssl and puttygen, each compared with `ssh-keygen -lf`. Checked on
18.12.2026 also against the 13 real profiles the family's VPS31 publishes (counts only): every server read back by libXray.
