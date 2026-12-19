#!/bin/bash
# Runs Server/test/lifecycle.sh in a throwaway local guest (KVM on Linux, Hypervisor.framework on an
# Apple silicon Mac) and prints its CHECK lines.
#   tools/vm-test.sh <cloud-image.qcow2> fresh
#   tools/vm-test.sh <cloud-image.qcow2> upgrade <older install.sh>
# The image is a Debian or Ubuntu cloud image of the host's architecture (e.g. debian-13-genericcloud-amd64.qcow2,
# or -arm64 on a Mac, from cloud.debian.org; check its SHA512). The image itself is never written: the guest runs on
# a throwaway overlay of VM_DISK (8G). qemu-img (QEMU_IMG) makes it. Needs python3 and qemu-system-x86_64 (with KVM, else emulated: VM_TIMEOUT=5400 s), or on a Mac
# qemu-system-aarch64 (Homebrew). A host that answers the guest's DNS itself (a fake-IP proxy, as on a Mac with a DNS
# filter) breaks the server's own resolver: run there only what does not need DNS mode «local».
# QEMU=<binary> and QEMU_ARGS=<extra options, e.g. -L firmware directories> override the defaults; IPB_GUEST_TEST=<script> runs another guest test (the
# runner's own checks: a failing script must make this exit non-zero). Exit status: the guest test's; 1 if the
# guest did not finish. The guest reaches the internet through QEMU's user network (it downloads Hysteria,
# Xray and Caddy from GitHub, checksums pinned). GUEST_PROXY=http://10.0.2.2:<port> sends the guest's web traffic
# (apt, curl, the installer's downloads) through an HTTP proxy on the host's loopback instead: for a host whose own
# VPN drops a guest's direct connections (seen 17.12 on a Mac whose TUN rejects programs it cannot name).
set -euo pipefail
IMAGE=$1; MODE=$2; OLD=${3:-}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
case "$(uname -s)/$(uname -m)" in
  Darwin/arm64)
    QEMU=${QEMU:-qemu-system-aarch64}
    FIRMWARE=$(dirname "$(command -v "$QEMU")")/../share/qemu/edk2-aarch64-code.fd
    MACHINE=(-machine virt -accel hvf -cpu host -smp 2 -bios "$FIRMWARE") ;;
  *) QEMU=${QEMU:-qemu-system-x86_64}
     if [ -w /dev/kvm ]; then MACHINE=(-enable-kvm -cpu host -smp 2)
     # no KVM (a cloud VM without nested virtualisation): emulated, several times slower
     else MACHINE=(-accel 'tcg,thread=multi' -cpu max -smp 4); VM_TIMEOUT=${VM_TIMEOUT:-5400}; fi ;;
esac
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ipb-vm.XXXXXX")
trap 'kill "${HTTPD:-}" 2>/dev/null || true; rm -rf "$WORK"' EXIT
[ "$MODE" = fresh ] || [ -f "$OLD" ] || { echo "upgrade needs the older install.sh" >&2; exit 2; }

file_entry() { # <guest path> <local file>
  printf '  - path: %s\n    permissions: "0755"\n    encoding: b64\n    content: %s\n' "$1" "$(base64 -w0 < "$2")"
}
mkdir -p "$WORK/seed"
cat > "$WORK/run.sh" <<'EOF'
#!/bin/bash
# results go to the kernel log: the serial console shows them even after a login prompt took it
# (every level: Ubuntu prints only errors on the console by default)
dmesg -n 8 2>/dev/null || true
if [ -s /opt/proxy ]; then # GUEST_PROXY: apt, curl and commands under sudo (as the app runs the installer) all take it
  p=$(cat /opt/proxy); n=127.0.0.1,localhost,::1,10.0.2.2,192.0.2.0/24
  printf 'Acquire::http::Proxy "%s";\nAcquire::https::Proxy "%s";\n' "$p" "$p" > /etc/apt/apt.conf.d/00ipb-test-proxy
  printf 'http_proxy=%s\nhttps_proxy=%s\nno_proxy=%s\n' "$p" "$p" "$n" >> /etc/environment
  echo 'Defaults env_keep += "http_proxy https_proxy no_proxy"' > /etc/sudoers.d/00-ipb-test-proxy
  export http_proxy=$p https_proxy=$p no_proxy=$n
fi
bash /opt/lifecycle.sh "$(cat /opt/mode)" /opt/install.sh /opt/old.sh 2>/root/lifecycle.err |
  while IFS= read -r line; do echo "<4>$line" > /dev/kmsg; done
echo "<4>CHECK EXIT ${PIPESTATUS[0]}" > /dev/kmsg
echo "<4>CHECK END" > /dev/kmsg
sync; poweroff
EOF
echo "$MODE" > "$WORK/mode"
{
  echo "#cloud-config"
  echo "write_files:"
  file_entry /opt/install.sh "$ROOT/Server/install.sh"
  file_entry /opt/lifecycle.sh "${IPB_GUEST_TEST:-$ROOT/Server/test/lifecycle.sh}"
  file_entry /opt/run.sh "$WORK/run.sh"
  file_entry /opt/mode "$WORK/mode"
  if [ -n "$OLD" ]; then file_entry /opt/old.sh "$OLD"; fi
  if [ -n "${GUEST_PROXY:-}" ]; then printf '%s\n' "$GUEST_PROXY" > "$WORK/proxy"; file_entry /opt/proxy "$WORK/proxy"; fi
  echo "runcmd:"
  echo "  - [bash, /opt/run.sh]"
} > "$WORK/seed/user-data"
printf 'instance-id: ipb-%s\nlocal-hostname: ipb-%s\n' "$MODE" "$MODE" > "$WORK/seed/meta-data"

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
(cd "$WORK/seed" && exec python3 -m http.server "$PORT" --bind 127.0.0.1) >/dev/null 2>&1 &
HTTPD=$!
# The guest writes to a throwaway overlay of VM_DISK (default 8G; cloud-init grows the root partition at boot): a cloud
# image's own size leaves too little room for the server (Ubuntu 22.04's: 165 MB free, the installer refuses).
FORMAT=$(${QEMU_IMG:-qemu-img} info --output=json "$IMAGE" | python3 -c 'import json, sys; print(json.load(sys.stdin)["format"])')
${QEMU_IMG:-qemu-img} create -q -f qcow2 -b "$(cd "$(dirname "$IMAGE")" && pwd)/$(basename "$IMAGE")" -F "$FORMAT" "$WORK/disk.qcow2" "${VM_DISK:-8G}"
# shellcheck disable=SC2086
timeout "${VM_TIMEOUT:-1500}" "$QEMU" ${QEMU_ARGS:-} "${MACHINE[@]}" -m 1536 -nographic -no-reboot \
  -drive "file=$WORK/disk.qcow2,if=virtio" \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -smbios "type=1,serial=ds=nocloud-net;s=http://10.0.2.2:$PORT/" \
  -serial "file:$WORK/serial.log" -monitor none > "$WORK/qemu.out" 2>&1 || true
# The guest's own verdict: its test's exit status, and proof that it ran to the end. A run that stopped early
# (power, timeout, a crashed guest) is a failure, never a quiet success.
RESULTS=$(grep -a -o 'CHECK .*' "$WORK/serial.log" 2>/dev/null | tr -d '\r' || true)
printf '%s\n' "$RESULTS"
STATUS=$(printf '%s\n' "$RESULTS" | sed -n 's/^CHECK EXIT \([0-9]*\)$/\1/p' | tail -1)
if ! printf '%s\n' "$RESULTS" | grep -qx 'CHECK END' || [ -z "$STATUS" ]; then
  echo "vm-test: the guest did not finish its test; QEMU said:" >&2; tail -5 "$WORK/qemu.out" >&2
  echo "vm-test: the guest's console ended with:" >&2; tail -c 3000 "$WORK/serial.log" 2>/dev/null | tr -d '\r' >&2
  exit 1
fi
exit "$STATUS"
