# Submitting IPSurf to the App Store

Everything App Store Connect asks for, in the order it asks. The texts are in `metadata/<locale>/`, the review notes
in `review_notes.txt`, the screenshots are made by `tools/screenshots.sh`.

## 1. The app record (App Store Connect → Apps → +, by the account holder)
| Field | Value |
|---|---|
| Platforms | iOS, iPhone (1.0 is an iPhone app; on an iPad it runs as one) |
| Name | IPSurf (`metadata/*/name.txt`) |
| Primary language | English (U.S.); Russian as a second localization |
| Bundle ID | `app.ipbrowser.pos2` — the identifier the app already has; it cannot change later |
| SKU | `ipbrowser-ios` (record created 21.11.2026, Apple ID 6837805166) |
| Category | Utilities (secondary: Productivity) |

## 2. App information
- **Subtitle, description, keywords, promotional text, release notes**: `metadata/en-US/`, `metadata/ru/` (name ≤ 30 chars, subtitle ≤ 30 chars, keywords ≤ 100 characters per locale; checked by `tools/ci.sh`).
- **Support URL / Privacy Policy URL**: `metadata/*/support_url.txt`, `privacy_url.txt` — they point at this repository on
  GitHub and work once it is public.
- **Age rating**: no objectionable content of its own; **Unrestricted Web Access: Yes** (it is a web browser). App Store
  Connect computes the rating from these answers.
- **Content rights**: no third-party content of its own (`DOES_NOT_USE_THIRD_PARTY_CONTENT`): pages are what the person opens.
- **Store texts** avoid the word «VPN» (guideline 5.4 is about device-wide VPN services; the app is a browser).

## 3. App Privacy («nutrition label»)
**Data Not Collected.** The app has no accounts, analytics, advertising or server of its own; history, favorites and
website data stay on the phone; the exit checks and time-zone lookups go through the person's own server to public
services and carry nothing about the person. `App/PrivacyInfo.xcprivacy` declares no collected data and no tracking.

## 4. Encryption (export compliance)
The connection to the person's server uses standard algorithms only (TLS 1.3, QUIC, X25519/ML-KEM-768 in VLESS Encryption,
the Salamander obfuscation over them), implemented in the app (Xray-core, Hysteria) in addition to Apple's; nothing
proprietary. Apple treats that as exempt from export documentation **unless the app is sold in France**: App Store Connect
refuses an encryption declaration «unless either containsProprietaryCryptography is True or containsThirdPartyCryptography
and availableOnFrenchStore are both True» (its API answer, 21.11.2026), and Apple's guidance is to set
`ITSAppUsesNonExemptEncryption` to NO when the encryption is exempt from documentation. Hence:
- **Without France** (version 1.0.0, build 26 on): `ITSAppUsesNonExemptEncryption = NO`; France (FRA) is off in
  Pricing and Availability. A build that says YES without `ITSEncryptionExportComplianceCode` is refused at processing
  (error 90592, build 25).
- **With France**: the seller files a declaration of a cryptology means with ANSSI (France), uploads it in App Store Connect
  as the app's encryption documentation (third-party cryptography, French store), and once Apple approves it puts the
  code it gives into `ITSEncryptionExportComplianceCode` with `ITSAppUsesNonExemptEncryption = YES`; then France goes on.

Apple: [Overview of export compliance](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/),
[Complying with encryption export regulations](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations).

## 5. Review information
- **Notes**: `review_notes.txt`, with an access key of a test server in place of `<REVIEW KEY>` — pasted **only** in App
  Store Connect, never committed. The test server is a separate VPS whose address may be seen by reviewers; its key is
  revoked after review (`ip-browser-manage revoke-device`).
- **IPv6-only networks** (App Review's): the app dials an IPv4 server through the address iOS synthesizes on a NAT64
  network (`App/Sources/Core/NAT64.swift`); see `docs/TESTING.md`.

## 6. Screenshots
`tools/screenshots.sh <Debug IPBrowser.app> <the review server's key> <dir>` makes iPhone 6.9" (1320×2868)
screenshots in Russian and English: home, a website, the leak test, servers, «install on my
server», settings. Use a demonstration profile (for example, «My server») with an address suitable for public display.
For a local screenshot fixture, set `IPB_SCREENSHOT_CA` to its root certificate and pass the fixture URL as the fourth argument.

## 7. The build
An App Store build is archived from a clean tagged/recorded commit with explicit `CURRENT_PROJECT_VERSION` (App Store build number), signed for App Store distribution, and uploaded via App Store Connect (`xcrun altool --upload-app`, Transporter, or the team API uploader). Record a build receipt tying the git commit SHA, `CFBundleShortVersionString`/`CFBundleVersion`, code-signature identity, IPA SHA-256, and ASC build ID before selecting the build for submission.

## 8. Public installer and submission
Publish the exported source and its installer tag before submitting. `VERIFY_PUBLIC_INSTALLER=1 tools/ci.sh`
checks that the public tag serves the exact byte sequence bundled in the app. Attach the matching processed build
and current screenshots. Verify a fresh dedicated test key from a clean app, substitute it in the English review notes
and submit. Keep the key in App Store Connect, then revoke it after review.
