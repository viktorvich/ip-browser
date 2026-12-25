#!/bin/bash
# Builds Vendor/LibXray.xcframework (iOS device + simulator) from XTLS/libXray v26.11.9 (the checksummed Go module,
# commit 5a0f7d8d1c28b34afb5727b04b26a10f6dbac7e3), with Kit (Kit/) bound beside it: the Go part IPSurf for iPhone,
# Mac and Android share (subscriptions and pasted text as servers, SSH keys in every common format).
# The same method as IPSurf for Android (ipsurf-android tools/build-core.sh): a binding module requires libXray by
# version, so the library records modules and hashes only. Binding a checkout (upstream's builder) makes gomobile
# record «libxray => <the checkout's path>» in the library, which -trimpath does not remove.
# Needs macOS with Xcode, zip and Go on PATH (it fetches the pinned toolchain itself).
set -euo pipefail
export GOTOOLCHAIN=go1.27.4 GOWORK=off
module=github.com/xtls/libxray
version=v1.261109.0
# Pinned like the tag's own go.mod: the same gomobile/gobind every time.
mobile=v0.0.0-20261011034528-197770444867
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ipsurf-libxray.XXXXXXXX")
cd "$WORK"
export PATH="$WORK/bin:$PATH" GOBIN="$WORK/bin"
go install golang.org/x/mobile/cmd/gomobile@$mobile golang.org/x/mobile/cmd/gobind@$mobile
gomobile init
go mod init ipsurf.invalid/binding
go mod edit -require="$module@$version" -require=golang.org/x/mobile@$mobile
go mod download all
# The modules linked are exactly these: a build that resolved anything else stops here.
echo 'de914ad93a979289e03609cff3c1a55845927187417cb295f732d4ea4519ec5d  go.sum' | shasum -a 256 -c -
# Kit is served to the Go command as the module ipsurf.invalid/ipsurfkit from a local file proxy, so the library
# records it as a versioned dependency with its content hash. Its version names its content: the first 12 hex
# digits of the sha256 over its source files.
KITHASH=$(cd "$ROOT/Kit" && for f in *.go; do if [ "${f%_test.go}" = "$f" ]; then shasum -a 256 "$f"; fi; done | shasum -a 256 | cut -c1-12)
# Packaging revision 1 omits ZIP folder entries so Go verifies the extracted tree.
# Keep a distinct module version for caches containing the original archive.
KIT=v0.0.0-00010101000001-$KITHASH
cp go.sum checked.sum
YAML=$(go list -m -f '{{.Version}}' go.yaml.in/yaml/v3)
PROXY="$WORK/kitproxy/ipsurf.invalid/ipsurfkit/@v"
TREE="$WORK/kitzip/ipsurf.invalid/ipsurfkit@$KIT"
mkdir -p "$PROXY" "$TREE"
printf 'module ipsurf.invalid/ipsurfkit\n\ngo 1.24\n\nrequire (\n\t%s %s\n\tgo.yaml.in/yaml/v3 %s\n)\n' "$module" "$version" "$YAML" > "$PROXY/$KIT.mod"
cp "$PROXY/$KIT.mod" "$TREE/go.mod"
for f in "$ROOT"/Kit/*.go; do case "$f" in *_test.go) ;; *) cp "$f" "$TREE/" ;; esac; done
(cd "$WORK/kitzip" && TZ=UTC zip -X -D -q -r "$PROXY/$KIT.zip" "ipsurf.invalid/ipsurfkit@$KIT")
printf '{"Version":"%s","Time":"0001-01-01T00:00:01Z"}\n' "$KIT" > "$PROXY/$KIT.info"
echo "$KIT" > "$PROXY/list"
base_proxy=$(go env GOPROXY)
export GOPROXY="file://$WORK/kitproxy,$base_proxy" GONOSUMDB=ipsurf.invalid
go get "ipsurf.invalid/ipsurfkit@$KIT"
# iPhone and iPad only (device + simulator), iOS 17 minimum, libXray and Kit in one framework. -trimpath: Go records
# source paths in runtime diagnostics otherwise.
GOFLAGS=-mod=mod gomobile bind -target=ios,iossimulator -iosversion 17.0 -trimpath -o LibXray.xcframework \
  "$module" ipsurf.invalid/ipsurfkit
# -mod=mod records go.mod hashes of the whole graph; the code of every module but Kit was already checked.
added=$(comm -13 <(grep -v -e '/go.mod ' -e '^ipsurf.invalid/' checked.sum | sort) <(grep -v -e '/go.mod ' -e '^ipsurf.invalid/' go.sum | sort))
[ -z "$added" ] || { echo "modules beyond the checked go.sum: $added" >&2; exit 1; }
KITSUM=$(grep "^ipsurf.invalid/ipsurfkit $KIT h1:" go.sum | cut -d' ' -f3)
[ -n "$KITSUM" ] || { echo "Kit $KIT: no content hash recorded" >&2; exit 1; }
# The library names its modules by version and hash, and no path of this build machine.
# (grep -a on the file itself: strings(1) on macOS splits the module lines at their tabs)
for lib in LibXray.xcframework/*/LibXray.framework/LibXray; do
  if LC_ALL=C grep -aqE -e "$WORK" -e "$HOME/" -e "=>[[:space:]]+/" "$lib"; then
    echo "$lib: a build path is in the library" >&2
    exit 1
  fi
  LC_ALL=C grep -aqF "dep	ipsurf.invalid/ipsurfkit	$KIT	$KITSUM" "$lib" || { echo "$lib: Kit $KIT is not recorded" >&2; exit 1; }
done
mkdir -p "$ROOT/Vendor"
rm -rf "$ROOT/Vendor/LibXray.xcframework"
cp -R LibXray.xcframework "$ROOT/Vendor/"
echo "Vendor/LibXray.xcframework from libXray $version (Xray-core v26.11.9) with Kit $KIT ($KITSUM), gomobile $mobile, $(go version)"
echo "Binding module kept for tools/licenses.sh: $WORK"
