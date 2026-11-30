#!/bin/bash
# What CI runs, and what to run before a pull request (macOS with Xcode, XcodeGen, Go; shellcheck if present):
# the server scripts' lint, then the app's build and unit tests on an iOS simulator.
#   tools/ci.sh [simulator name or id]      (DERIVED=<dir> puts Xcode's build products there)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
for script in Server/install.sh Server/test/lifecycle.sh tools/*.sh; do bash -n "$script"; done
if command -v shellcheck >/dev/null; then shellcheck -x Server/install.sh Server/test/lifecycle.sh tools/*.sh; fi
# The documentation and app must agree on the installer shipped by this
# revision. Draft apps may fall back to the last published revision on a 404.
PUBLIC_SUM=$(cat App/Resources/console-installer.txt)
[[ "$PUBLIC_SUM" =~ ^[a-f0-9]{64}$ ]]
SUM=$(shasum -a 256 Server/install.sh 2>/dev/null || sha256sum Server/install.sh)
source_sum=${SUM%% *}
for doc in README.md README.ru.md docs/SERVER.md; do
  if ! grep -q "installer-${source_sum:0:12}/Server/install.sh" "$doc" || ! grep -q "$source_sum  ipb.sh" "$doc"; then
    echo "$doc: the console command must pin this revision's installer ($source_sum)" >&2
    exit 1
  fi
done
echo "Installer source sha256: $source_sum"
if [ "${VERIFY_PUBLIC_INSTALLER:-0}" = 1 ]; then
  installer_url="https://raw.githubusercontent.com/viktorvich/ip-browser/installer-${source_sum:0:12}/Server/install.sh"
  published_sum=$(curl -fsSL --max-time 30 "$installer_url" | shasum -a 256)
  [ "${published_sum%% *}" = "$source_sum" ] || { echo "Published installer content mismatch" >&2; exit 1; }
fi
# App Store Connect metadata length checks (name <= 30, subtitle <= 30, keywords <= 100 characters).
python3 - <<'PY'
from pathlib import Path
import sys
for loc in sorted(Path("AppStore/metadata").iterdir()):
    if not loc.is_dir(): continue
    for field, limit in [("name.txt", 30), ("subtitle.txt", 30), ("keywords.txt", 100)]:
        p = loc / field
        if p.exists():
            text = p.read_text(encoding="utf-8").strip()
            if len(text) > limit:
                print(f"{p}: {len(text)} chars exceeds {limit}", file=sys.stderr)
                sys.exit(1)
PY
[ -d Vendor/LibXray.xcframework ] || tools/build-libxray.sh
xcodegen generate --quiet
tools/pin-packages.sh
DEST=${1:-}
if [ -z "$DEST" ]; then   # the first available iPhone simulator
  DEST=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if "iOS" in runtime:
        for d in devices:
            if d["name"].startswith("iPhone"):
                print(d["udid"]); sys.exit()')
fi
case "$DEST" in *-*-*-*-*) DEST="id=$DEST" ;; *) DEST="platform=iOS Simulator,name=$DEST" ;; esac
xcodebuild test -project IPBrowser.xcodeproj -scheme IPBrowser -configuration Debug -destination "$DEST" \
  ${DERIVED:+-derivedDataPath "$DERIVED"} -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= -parallel-testing-enabled NO
