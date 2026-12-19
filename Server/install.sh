#!/usr/bin/env bash
# IP Browser server installer. The app copies it to the server and runs it as root (directly
# or through sudo):
#   bash install.sh install --device <name> --pubkey '<ssh-ed25519 ...>' [--endpoint <address>]
# and keeps a root-owned copy for later management through ONE command, which is all the
# app's own SSH key may run (a forced command; a sudo user gets a sudoers rule for it alone):
#   /usr/local/sbin/ip-browser-manage add-device --device <name> | list-devices | revoke-device --device <name> | status | uninstall
# DNS uses the host's resolver by default (the provider's, as the server's own programs do).
# install --dns local runs the server's own recursive resolver instead (Unbound on 127.0.0.1 only,
# asking the root and authoritative servers itself from the exit address); install --dns doh opts
# into Cloudflare DoH; install --dns system restores the default. Device management and later
# installs keep the saved choice.
# A reinstall from the same phone names the device it replaces: --retire-device <its old name>.
# By hand from a console: curl -fsSL <url>/install.sh | sudo bash -s -- install
# Debian 11+ / Ubuntu 20.04+, x86_64 or aarch64, systemd. Idempotent: running install
# again keeps the server's keys and only adds the device.
#
# What it builds (one server = one exit IPv4):
#   HOP   = Hysteria 2 (apernet, MIT) + Salamander obfuscation on UDP 443, UDP 20000-29999
#           hop to it; self-signed certificate, pinned by the client.
#   XHTTP = VLESS Encryption (ML-KEM-768) over XHTTP (Xray-core, MPL-2.0) behind a real
#           website on TCP 443 (Caddy, Apache-2.0, Let's Encrypt IP certificate); the owner's own
#           sites with domain names may sit beside it (/etc/ip-browser/sites/*.caddy). Optional:
#           if the certificate cannot be issued, the server offers HOP only.
# Both exit through IPv4 only; private, reserved and local destinations and SMTP are refused.
# Protection, with logins left as the administrator set them: fail2ban keeps an address that failed to log in
# 5 times in 10 minutes away from SSH alone (10 minutes, twice as long for each repeat, up to a day), and
# security fixes install themselves (unattended-upgrades, which never restarts the server). What the host
# already has is kept; uninstall takes away exactly what was added.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C

VERB=${1:-install}; [ $# -gt 0 ] && shift
DEVICE=""; PUBKEY=""; ENDPOINT=""; RETIRE_DEVICES=(); INSTALL_DNS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dns)
      case "$VERB:${2:-}" in
        install:system|install:local|install:doh) INSTALL_DNS=$2; shift 2 ;;
        *) echo '@@error resolver install --dns requires system, local or doh' >&2; exit 2 ;;
      esac ;;
    --device) DEVICE=${2:-}; shift 2 ;;
    --pubkey) PUBKEY=${2:-}; shift 2 ;;
    --endpoint) ENDPOINT=${2:-}; shift 2 ;;
    --retire-device) RETIRE_DEVICES+=("${2:-}"); shift 2 ;;
    --retire-key) shift 2 ;;   # the replaced key goes with its device (reconcile_keys)
    *) shift ;;
  esac
done

ETC=/etc/ip-browser; LIB=/usr/local/lib/ip-browser; SITE=/var/lib/ip-browser/site
MANAGE=/usr/local/sbin/ip-browser-manage; SUDOERS=/etc/sudoers.d/ip-browser
LOCK=/run/ip-browser-manage.lock
HY_VER=v2.14.0; XRAY_VER=v26.11.9; CADDY_VER=2.11.9
HOP_RANGE=20000-29999
# The server's own resolver (DNS mode «local»): the distribution's Unbound run as its own unit.
# Its paths are the ones the package's AppArmor profile lets /usr/sbin/unbound read and write.
DNS_PORT=5335; DNS_UNIT="ip-browser-dns.service"
DNS_CONF=/etc/unbound/ip-browser.conf; DNS_DIR=/var/lib/unbound/ip-browser
DNS_ADDED=$ETC/added.resolver
# The server's protection (protect_server): fail2ban's SSH jail and the system's own security updates,
# each written down in its own record as the resolver is.
GUARD_JAIL=/etc/fail2ban/jail.d/ip-browser.local; GUARD_ADDED=$ETC/added.guard
UPDATES_CONF=/etc/apt/apt.conf.d/21ip-browser-security-updates; UPDATES_ADDED=$ETC/added.updates
TOTAL=10
WEB_PORTS_BUSY=0
IS_FRESH=0
step()   { echo "@@step $1 $TOTAL $2"; [ -t 1 ] || true; }
# fail <code> <detail>: the app shows its own words for <code>; a person at a console reads the detail.
# A private apt configuration for a release whose mirrors no longer serve it (release_archive).
APT_ARCHIVE=""
fail()   { local code=$1; shift; echo "@@error $code $*"; echo "ERROR [$code]: $*" >&2; [ -z "$APT_ARCHIVE" ] || rm -rf -- "$APT_ARCHIVE"; exit 1; }
warn()   { echo "@@warn $*"; }
result() { echo "@@result $1"; }
rand()   { head -c 64 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-"$1"; }
jstr()   { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }
valid_name() { printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9-]{0,31}$'; }
unit_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null | grep -E '^[1-9][0-9]*$' || true; }
# The saved resolver mode. No file is the default, the host's resolver (system): servers installed
# before DNS modes existed and servers never given a choice.
saved_dns_mode() { local m=system; if [ -f "$ETC/dns-mode" ]; then read -r m < "$ETC/dns-mode" || return 1; fi; echo "$m"; }
# The mode an install sets: the one asked for, else the saved choice, else the default (system).
install_dns_mode() {
  if [ -n "$INSTALL_DNS" ]; then echo "$INSTALL_DNS"
  else saved_dns_mode; fi
}

[ "$(id -u)" = 0 ] || fail not_root "run as root or through sudo"

acquire_lock() {
  mkdir -p /run
  exec 9>"$LOCK"
  flock "$1" -w 60 9 || fail busy "another ip-browser operation is already running"
}

arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo amd64 ;;
    aarch64|arm64) echo arm64 ;;
    *) fail cpu "unsupported CPU $(uname -m) (x86_64 or aarch64 needed)" ;;
  esac
}

fetch() { # component url sha256 destination
  local component=$1 url=$2 hash=$3 dest=$4 tmp rc
  step 2 "Downloading $component"
  tmp=$(mktemp)
  if curl -fsSL --retry 2 --retry-max-time 60 --connect-timeout 15 --max-time 120 -o "$tmp" "$url"; then
    echo "$hash  $tmp" | sha256sum -c --quiet - || { rm -f "$tmp"; fail checksum "$component · $url"; }
    mv "$tmp" "$dest"
  else
    rc=$?
    rm -f "$tmp"
    fail download "$component · curl $rc · $url"
  fi
}

public_ip() {
  local ip
  for u in https://checkip.amazonaws.com https://api.ipify.org https://ipv4.icanhazip.com; do
    ip=$(curl -4 -fsS --max-time 8 "$u" 2>/dev/null | tr -d ' \r\n') || true
    if printf '%s' "$ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then echo "$ip"; return 0; fi
  done
  fail no_ipv4 "no public IPv4 address answered (checkip.amazonaws.com, api.ipify.org, icanhazip.com)"
}

local_address() { ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$1"; }

# Pin the local egress source. When the expected public exit is local, it wins even over a
# wrong pin inherited from an earlier installer. Otherwise keep a saved pin, even while the
# local source is missing. Only initial setup can derive a source from the current route.
decide_source() {
  local src="" exit bound="" tmp
  exit=$(cat "$ETC/ip") || return 1
  [ -n "$exit" ] || return 1
  if local_address "$exit"; then
    src=$exit
    if [ -s "$ETC/src" ] && [ "$(cat "$ETC/src")" = "$src" ]; then return 0; fi
  elif [ -s "$ETC/src" ]; then
    return 0
  else
    if [ -f "$ETC/hysteria.yaml" ]; then
      bound=$(sed -n 's/^ *bindIPv4: *\([0-9.]*\) *$/\1/p' "$ETC/hysteria.yaml" | head -1) || bound=""
    fi
    if [ -n "$bound" ] && local_address "$bound"; then src=$bound
    else src=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1) || src=""; fi
  fi
  printf '%s' "$src" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  tmp=$(mktemp "$ETC/.src.XXXXXX") || return 1
  if ! printf '%s\n' "$src" > "$tmp" || ! mv -f "$tmp" "$ETC/src"; then
    rm -f "$tmp"
    return 1
  fi
}

# A hard reset during the image's own first updates leaves dpkg «interrupted», sometimes with
# truncated journal files in /var/lib/dpkg/updates that dpkg cannot parse. Both are repaired
# the standard way, so a person with a fresh server never has to type dpkg commands.
repair_dpkg() {
  local out
  out=$(dpkg --configure -a 2>&1) && return 0
  if printf '%s' "$out" | grep -q "/var/lib/dpkg/updates/"; then
    echo "@@warn dpkg_repaired truncated dpkg journal removed"
    rm -f /var/lib/dpkg/updates/*
    dpkg --configure -a >/dev/null 2>&1 || true
  fi
}

# Compare the backing device and inode of apt/dpkg's actual lock files with held record locks.
# Open-file-description locks also conflict with dpkg's POSIX locks. BSD flock does not.
# The device number comes from %d and is split into major:minor here, as /proc/locks prints it:
# stat's own %Hd/%Ld exist only from coreutils 9, and Ubuntu 22.04 (8.32) prints «?d» for them.
dpkg_locked() {
  local f dev inode lock_id
  for f in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
    [ -e "$f" ] || continue
    read -r dev inode < <(stat -Lc '%d %i' "$f" 2>/dev/null) || continue
    [[ "$dev" =~ ^[0-9]+$ && "$inode" =~ ^[0-9]+$ ]] || continue
    printf -v lock_id '%02x:%02x:%s' "$(( ((dev >> 8) & 0xfff) | ((dev >> 32) & ~0xfff) ))" \
      "$(( (dev & 0xff) | ((dev >> 12) & ~0xff) ))" "$inode"
    awk -v lock_id="$lock_id" '
      ($2 == "POSIX" || $2 == "OFDLCK") && $6 == lock_id { found = 1; exit }
      END { exit !found }
    ' /proc/locks && return 0
  done
  return 1
}

apt_get() {
  if [ -n "$APT_ARCHIVE" ]; then
    apt-get -o Dir::Etc::SourceList="$APT_ARCHIVE/sources.list" -o Dir::Etc::SourceParts="$APT_ARCHIVE/parts" \
      -o Dir::State::Lists="$APT_ARCHIVE/lists" -o Acquire::Check-Valid-Until=false \
      -o DPkg::Lock::Timeout=300 "$@"
  else
    apt-get -o DPkg::Lock::Timeout=300 "$@"
  fi
}

# A release whose support has ended keeps its packages, the last security fixes included, in its
# distribution's archive (archive.debian.org, old-releases.ubuntu.com), while the hoster's sources
# still point at mirrors that answer 404: Debian 11 after its LTS ended on 31.08.2026 lists
# bullseye-security updates that security.debian.org no longer has. apt then reads a source list
# of the archive and keeps its lists in /run for this run only: the host's own sources and lists
# stay as they are, and nobody has to pick or upgrade the server's system.
release_archive() {
  local codename=${VERSION_CODENAME:-} dir
  [[ "$codename" =~ ^[a-z]+$ ]] || return 1
  case "${ID:-}" in debian|ubuntu) ;; *) return 1 ;; esac
  dir=$(mktemp -d /run/ip-browser-apt.XXXXXX) || return 1
  chmod 755 "$dir"
  mkdir -p "$dir/parts" "$dir/lists/partial"
  if [ "$ID" = debian ]; then
    printf '%s\n' "deb http://archive.debian.org/debian $codename main" \
      "deb http://archive.debian.org/debian $codename-updates main" \
      "deb http://archive.debian.org/debian-security $codename-security main"
  else
    printf '%s\n' "deb http://old-releases.ubuntu.com/ubuntu $codename main universe" \
      "deb http://old-releases.ubuntu.com/ubuntu $codename-updates main universe" \
      "deb http://old-releases.ubuntu.com/ubuntu $codename-security main universe"
  fi > "$dir/sources.list"
  APT_ARCHIVE=$dir
}

# Every package this installer needs comes through here: lists first, then the packages; a second
# attempt after repairing dpkg, and when the host's mirrors no longer serve the release that attempt reads the
# release's archive (release_archive). It runs in this shell, never in $( ), so the warning reaches
# the app and the archive found here serves every later install; on failure APT_ERR holds apt's last
# E:/W: lines.
APT_ERR=""
# What apt says (LC_ALL=C) when a mirror no longer serves the release: 404 for a package, and with
# -qq, which hides the «Err: 404» line, only that the repository has no Release file any more.
APT_GONE='[[:space:]]404[[:space:]]|(does not have|no longer has) a Release file'
apt_install() {
  local out="" attempt
  for attempt in 1 2; do
    if [ "$attempt" = 2 ]; then
      if [ -z "$APT_ARCHIVE" ] && printf '%s' "$out" | grep -Eq "$APT_GONE" && release_archive; then
        warn "release_archive ${PRETTY_NAME:-$VERSION_CODENAME}: its mirrors no longer serve it, packages come from the distribution's archive"
      fi
      repair_dpkg
      apt_get -f install -y -qq >/dev/null 2>&1 || true
      sleep 5
    fi
    if out=$(apt_get update -qq 2>&1) && out=$(apt_get install -y -qq "$@" 2>&1); then APT_ERR=""; return 0; fi
  done
  APT_ERR=$(printf '%s' "$out" | grep -E '^(E|W):' | tail -2 | tr '\n' ' ')
  return 1
}

install_packages() {
  # shellcheck source=/dev/null
  . /etc/os-release
  case "${ID:-}:${ID_LIKE:-}" in
    debian:*|ubuntu:*|*:*debian*) ;;
    *) fail os "${PRETTY_NAME:-unknown}" ;;
  esac
  command -v systemctl >/dev/null || fail os "no systemd"
  [ "$(df -Pm / | awk 'NR==2{print $4}')" -ge 300 ] || fail disk "$(df -Ph / | awk 'NR==2{print $4}') free on /"
  # A fresh VPS often runs unattended-upgrades for the first minutes: wait for dpkg instead of failing.
  local waited=0
  while dpkg_locked; do
    [ $waited -eq 0 ] && echo "@@step 1 $TOTAL Waiting for the system's own updates to finish"
    [ $waited -ge 600 ] && fail apt_busy "dpkg is locked for 10 minutes by another installer"
    sleep 5; waited=$((waited + 5))
  done
  repair_dpkg
  apt_install curl ca-certificates openssl nftables unzip psmisc iproute2 qrencode || fail apt "$APT_ERR"
  # Upgrading libraries can make the system restart services (needrestart on Ubuntu), the name
  # resolver among them, just as apt returns: a fresh server gets a few seconds before «no internet».
  local tries=0
  until curl -fsS --max-time 15 -o /dev/null https://github.com 2>/dev/null; do
    tries=$((tries + 1))
    [ $tries -lt 5 ] || fail no_internet "the server cannot open https://github.com"
    sleep 3
  done
  # UDP 443 must belong to our own ip-browser-hop unit (if already running) or be free.
  local hop_pid udp
  hop_pid=$(unit_pid ip-browser-hop.service)
  if [ -n "$hop_pid" ]; then
    udp=$(ss -Hulnp 'sport = :443' 2>/dev/null | grep -v "pid=${hop_pid}," | head -1 || true)
  else
    udp=$(ss -Hulnp 'sport = :443' 2>/dev/null | head -1 || true)
  fi
  [ -z "$udp" ] || fail port_busy "UDP 443 is used by: $(printf '%s' "$udp" | grep -o 'users:(("[^"]*' | cut -d'"' -f2)"
  # TCP 80/443 must belong to our own ip-browser-web unit (if already running) or be free.
  local web_pid tcp
  web_pid=$(unit_pid ip-browser-web.service)
  if [ -n "$web_pid" ]; then
    tcp=$(ss -Htlnp '( sport = :443 or sport = :80 )' 2>/dev/null | grep -v "pid=${web_pid}," | head -1 || true)
  else
    tcp=$(ss -Htlnp '( sport = :443 or sport = :80 )' 2>/dev/null | head -1 || true)
  fi
  if [ -n "$tcp" ]; then
    local port process
    port=$(awk '{sub(/.*:/, "", $4); print $4}' <<< "$tcp")
    process=$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<< "$tcp")
    warn web_ports_busy "TCP ${port:-80/443}${process:+ · $process}"
    WEB_PORTS_BUSY=1
  else
    WEB_PORTS_BUSY=0
  fi
  # The local resolver's port on 127.0.0.1 must belong to our own ip-browser-dns unit or be free.
  if [ "$(install_dns_mode 2>/dev/null)" = local ]; then
    local dns_pid dns
    dns_pid=$(unit_pid "$DNS_UNIT")
    dns=$(ss -Htulnp "sport = :$DNS_PORT" 2>/dev/null | grep -v "pid=${dns_pid:-none}," | head -1 || true)
    [ -z "$dns" ] || fail resolver_port_busy "port $DNS_PORT for the local resolver is used by: $(printf '%s' "$dns" | grep -o 'users:(("[^"]*' | cut -d'"' -f2)"
  fi
}

install_binaries() {
  local a; a=$(arch)
  mkdir -p "$LIB"
  if [ "$a" = amd64 ]; then
    HY_SHA=fc25edff9948708cb00a4ff01f3bccde677660aca050133bb1ad46c6860362d2
    XR_ZIP=Xray-linux-64.zip; XR_SHA=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82
    CA_SHA=5b8cb7faf8726a2028ad96a66e54e6e81e8f361bc6175e5d22bbd997cc5177fb
  else
    HY_SHA=e7c52241299fe85aba11e9d36e85d8d88ddbb5799ac0e33d272219d20e313bab
    XR_ZIP=Xray-linux-arm64-v8a.zip; XR_SHA=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be
    CA_SHA=5e377cff994fc9362a6fcf695c53f226cfca3a3ef85bd3a3687cf252d6310165
  fi
  if [ "$(cat "$LIB/versions" 2>/dev/null)" != "$HY_VER $XRAY_VER $CADDY_VER" ]; then
    fetch Hysteria "https://github.com/apernet/hysteria/releases/download/app/$HY_VER/hysteria-linux-$a" "$HY_SHA" "$LIB/hysteria"
    fetch Xray "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VER/$XR_ZIP" "$XR_SHA" "$LIB/xray.zip"
    unzip -o -q "$LIB/xray.zip" xray -d "$LIB" || fail extract Xray
    rm -f "$LIB/xray.zip"
    fetch Caddy "https://github.com/caddyserver/caddy/releases/download/v$CADDY_VER/caddy_${CADDY_VER}_linux_$a.tar.gz" "$CA_SHA" "$LIB/caddy.tgz"
    tar -xzf "$LIB/caddy.tgz" -C "$LIB" caddy || fail extract Caddy
    rm -f "$LIB/caddy.tgz"
    chmod 755 "$LIB/hysteria" "$LIB/xray" "$LIB/caddy"
    echo "$HY_VER $XRAY_VER $CADDY_VER" > "$LIB/versions"
  fi
}

ensure_secrets() {
  mkdir -p "$ETC/devices" "$SITE" /var/lib/ip-browser/caddy
  getent passwd ipbrowser >/dev/null || useradd --system --home /var/lib/ip-browser --shell /usr/sbin/nologin ipbrowser
  # Record schema=2 immediately on fresh installs so legacy migration can never misclassify pre-existing firewall rules.
  if [ "$IS_FRESH" = 1 ]; then echo 2 > "$ETC/schema"; fi
  [ -s "$ETC/ip" ] || public_ip > "$ETC/ip"
  # The address clients dial (what the app reached over SSH) can differ from the exit
  # address websites see (NAT, a provider's floating IP). Default: the exit address.
  if [ -n "$ENDPOINT" ]; then
    printf '%s' "$ENDPOINT" | grep -Eq '^[A-Za-z0-9.-]{1,253}$' || fail endpoint "$ENDPOINT"
    echo "$ENDPOINT" > "$ETC/endpoint"
  fi
  [ -s "$ETC/endpoint" ] || cp "$ETC/ip" "$ETC/endpoint"
  [ -s "$ETC/obfs" ] || rand 32 > "$ETC/obfs"
  [ -s "$ETC/path" ] || echo "/$(rand 16)" > "$ETC/path"
  [ -s "$ETC/sni" ] || echo "edge-$(rand 8).net" > "$ETC/sni"
  if [ ! -s "$ETC/hy.crt" ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
      -subj "/CN=$(cat "$ETC/sni")" -addext "subjectAltName=DNS:$(cat "$ETC/sni")" \
      -keyout "$ETC/hy.key" -out "$ETC/hy.crt" >/dev/null 2>&1
  fi
  if [ ! -s "$ETC/vlessenc" ]; then
    # ML-KEM-768 pair (post-quantum authentication); the server keeps "decryption".
    "$LIB/xray" vlessenc | awk '/ML-KEM-768/{pq=1} pq && /"decryption"/{gsub(/"/,"",$2); d=$2} pq && /"encryption"/{gsub(/"/,"",$2); e=$2} END{print d; print e}' > "$ETC/vlessenc"
    [ "$(wc -l < "$ETC/vlessenc")" = 2 ] || fail core "xray vlessenc gave no keys"
  fi
  fix_permissions
}

# Everything root reads or runs (the nftables rules, the device secrets, this script) belongs to
# root; the services' user only READS its own configuration and writes only Caddy's storage.
fix_permissions() {
  chown root:ipbrowser "$ETC"; chmod 750 "$ETC"
  chown -R root:root "$ETC/devices"; chmod 700 "$ETC/devices"
  find "$ETC" -maxdepth 1 -type f -exec chown root:root {} + -exec chmod 600 {} +
  for f in hysteria.yaml hy.crt hy.key xray.json Caddyfile; do
    [ -e "$ETC/$f" ] && { chown root:ipbrowser "$ETC/$f"; chmod 640 "$ETC/$f"; }
  done
  [ -e "$ETC/hop.nft" ] && chmod 644 "$ETC/hop.nft"
  mkdir -p "$ETC/sites"; chown -R root:ipbrowser "$ETC/sites"; chmod 750 "$ETC/sites"
  find "$ETC/sites" -type f -exec chmod 640 {} +
  chown root:root /var/lib/ip-browser "$SITE"; chmod 755 /var/lib/ip-browser "$SITE"
  find "$SITE" -type f -exec chown root:root {} + -exec chmod 644 {} +
  chown -R ipbrowser:ipbrowser /var/lib/ip-browser/caddy; chmod 700 /var/lib/ip-browser/caddy
  if [ -d "$DNS_DIR" ]; then chown -R ipbrowser:ipbrowser "$DNS_DIR"; chmod 750 "$DNS_DIR"; fi
  if [ -f "$DNS_CONF" ]; then chown root:root "$DNS_CONF"; chmod 644 "$DNS_CONF"; fi
}

pin() { openssl x509 -in "$ETC/hy.crt" -outform der | sha256sum | cut -c1-64; }

add_device_files() { # name
  local d=$1
  valid_name "$d" || fail device "$DEVICE"
  [ -s "$ETC/devices/$d.hy" ] || rand 32 > "$ETC/devices/$d.hy"
  [ -s "$ETC/devices/$d.id" ] || cat /proc/sys/kernel/random/uuid > "$ETC/devices/$d.id"
  chown root:root "$ETC/devices/$d".*; chmod 600 "$ETC/devices/$d".*
}

PRIVATE='"0.0.0.0/8","10.0.0.0/8","100.64.0.0/10","127.0.0.0/8","169.254.0.0/16","172.16.0.0/12","192.0.0.0/24","192.0.2.0/24","192.168.0.0/16","198.18.0.0/15","198.51.100.0/24","203.0.113.0/24","224.0.0.0/4","240.0.0.0/4"'

# Stage and validate configs before atomically replacing live files.
write_configs() {
  local users="" clients="" d f hy_tmp xr_tmp ca_tmp src
  local dns_mode xray_dns='{"servers": ["localhost"], "queryStrategy": "UseIPv4"}' xray_dns_out="" xray_dns_rule=""
  # With UseIPv4 an unanswered lookup makes Xray dial the name itself, through the host's resolver:
  # in the modes that name their own resolver it is ForceIPv4, so a failed lookup fails the connection.
  local xray_strategy=UseIPv4
  dns_mode=$(saved_dns_mode) || return 1
  case "$dns_mode" in
    system) ;;
    # Xray sends its own DNS queries through its routing, where 127.0.0.0/8 is refused to clients:
    # the queries carry their own tag and reach the local resolver by their own outbound.
    local) xray_strategy=ForceIPv4
           xray_dns="{\"servers\": [{\"address\": \"127.0.0.1\", \"port\": $DNS_PORT, \"timeoutMs\": 10000}], \"queryStrategy\": \"UseIPv4\", \"tag\": \"resolver-query\"}"
           xray_dns_out=$'\n                {"tag": "resolver", "protocol": "freedom"},'
           xray_dns_rule=$'\n    {"type": "field", "inboundTag": ["resolver-query"], "outboundTag": "resolver"},' ;;
    doh) xray_strategy=ForceIPv4
         xray_dns='{"servers": ["https+local://1.1.1.1/dns-query"], "queryStrategy": "UseIPv4"}' ;;
    *) warn resolver "invalid mode in $ETC/dns-mode"; return 1 ;;
  esac
  src=$(cat "$ETC/src" 2>/dev/null)
  [ -n "$src" ] || return 1
  local_address "$src" || warn exit_address_missing "$src is not on this server now: nothing leaves until it is back"
  for f in "$ETC"/devices/*.hy; do
    [ -e "$f" ] || continue
    d=$(basename "$f" .hy)
    users="$users    $d: $(cat "$f")"$'\n'
    clients="$clients{\"id\":\"$(cat "$ETC/devices/$d.id")\",\"email\":\"$d\"},"
  done
  clients=${clients%,}
  hy_tmp=$(mktemp "$ETC/.hysteria.yaml.XXXXXX")
  xr_tmp=$(mktemp --suffix=.json "$ETC/.xray.XXXXXX")
  ca_tmp=$(mktemp "$ETC/.Caddyfile.XXXXXX")
  cat > "$hy_tmp" <<EOF
listen: $src:443
tls:
  cert: $ETC/hy.crt
  key: $ETC/hy.key
auth:
  type: userpass
  userpass:
$users
obfs:
  type: salamander
  salamander:
    password: $(cat "$ETC/obfs")
EOF
  if [ "$dns_mode" = doh ]; then
    cat >> "$hy_tmp" <<'EOF'
resolver:
  type: https
  https:
    addr: 1.1.1.1:443
    sni: cloudflare-dns.com
    timeout: 6s
EOF
  elif [ "$dns_mode" = local ]; then
    cat >> "$hy_tmp" <<EOF
resolver:
  type: udp
  udp:
    addr: 127.0.0.1:$DNS_PORT
    timeout: 10s
EOF
  fi
  cat >> "$hy_tmp" <<EOF
outbounds:
  - name: v4
    type: direct
    direct:
      mode: 4
      bindIPv4: $src
acl:
  inline:
$(printf '%s' "$PRIVATE" | tr -d '"' | tr ',' '\n' | sed 's/^/    - reject(/; s/$/)/')
    - reject(all, tcp/25)
    - v4(all)
EOF
  local dec; dec=$(sed -n 1p "$ETC/vlessenc")
  cat > "$xr_tmp" <<EOF
{
  "log": {"loglevel": "warning", "access": "none"},
  "inbounds": [{
    "listen": "127.0.0.1", "port": 10443, "protocol": "vless",
    "settings": {"clients": [$clients], "decryption": "$dec"},
    "streamSettings": {"network": "xhttp", "xhttpSettings": {"path": "$(cat "$ETC/path")", "mode": "auto"}}
  }],
  "outbounds": [{"tag": "v4", "protocol": "freedom", "sendThrough": "$src", "settings": {"domainStrategy": "$xray_strategy"}},$xray_dns_out
                {"tag": "block", "protocol": "blackhole"}],
  "dns": $xray_dns,
  "routing": {"domainStrategy": "IPIfNonMatch", "rules": [$xray_dns_rule
    {"type": "field", "ip": [$PRIVATE], "outboundTag": "block"},
    {"type": "field", "port": "25", "outboundTag": "block"}]}
}
EOF
  local ip ep sites plain
  ip=$(cat "$ETC/ip"); ep=$(cat "$ETC/endpoint" 2>/dev/null || echo "$ip")
  if [ "$ep" = "$ip" ]; then sites="https://$ip"; plain="http://$ip"
  else sites="https://$ep, https://$ip"; plain="http://$ep, http://$ip"; fi
  cat > "$ca_tmp" <<EOF
{
	admin off
	default_sni $ep
	storage file_system /var/lib/ip-browser/caddy
	servers {
		protocols h1 h2
	}
}
$sites {
	tls {
		issuer acme {
			profile shortlived
		}
	}
	handle $(cat "$ETC/path")* {
		reverse_proxy 127.0.0.1:10443 {
			flush_interval -1
			transport http {
				versions h2c
			}
		}
	}
	handle {
		root * $SITE
		file_server
	}
}
$plain {
	redir https://{host}{uri} 308
}
import $ETC/sites/*.caddy
EOF
  if [ -x "$LIB/xray" ] && ! "$LIB/xray" run -test -c "$xr_tmp" >/dev/null 2>&1; then
    rm -f "$hy_tmp" "$xr_tmp" "$ca_tmp"
    return 1
  fi
  if [ "$dns_mode" = local ] && ! write_resolver_conf "$src"; then
    rm -f "$hy_tmp" "$xr_tmp" "$ca_tmp"
    return 1
  fi
  [ -s "$SITE/index.html" ] || cat > "$SITE/index.html" <<'EOF'
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Field notes</title>
<style>body{font:17px/1.6 Georgia,serif;max-width:640px;margin:48px auto;padding:0 20px;color:#222}h1{font-weight:normal}</style></head>
<body><h1>Field notes</h1><p>Short notes on gardening, small repairs and long walks. New entries appear when the weather allows.</p>
<h2>Tomatoes in a cold spring</h2><p>Start indoors, harden off for a week, and do not rush the soil.</p></body></html>
EOF
  mv -f "$hy_tmp" "$ETC/hysteria.yaml"
  mv -f "$xr_tmp" "$ETC/xray.json"
  mv -f "$ca_tmp" "$ETC/Caddyfile"
  fix_permissions
}

# DNS mode «local»: the server's own recursive resolver. Unbound listens on 127.0.0.1 only and asks
# the root and authoritative servers itself, from the exit address, over IPv4, validating DNSSEC.
# It forwards nothing and sends no client subnet, so a website's name servers and any DNS test see
# the exit address and its country, and no third party (a public resolver, the provider's resolver)
# sees the stream of names. The configuration is replaced only when it differs.
write_resolver_conf() { # exit source
  local src=$1 tmp hints=""
  if ! command -v unbound-checkconf >/dev/null || [ ! -d /etc/unbound ] || [ ! -d "$DNS_DIR" ]; then
    warn resolver "the local resolver (Unbound) is not installed: run install --dns local"
    return 1
  fi
  if [ -s /usr/share/dns/root.hints ]; then hints='  root-hints: "/usr/share/dns/root.hints"'; fi
  tmp=$(mktemp /etc/unbound/.ip-browser.conf.XXXXXX) || return 1
  cat > "$tmp" <<EOF
# IP Browser: the server's own recursive resolver (DNS mode «local»), written by install.sh.
server:
  verbosity: 0
  use-syslog: no
  logfile: ""
  username: ""
  chroot: ""
  pidfile: ""
  directory: "$DNS_DIR"
  interface: 127.0.0.1@$DNS_PORT
  access-control: 0.0.0.0/0 refuse
  access-control: 127.0.0.0/8 allow
  do-ip4: yes
  do-ip6: no
  do-udp: yes
  do-tcp: yes
  outgoing-interface: $src
  num-threads: 1
  msg-cache-size: 16m
  rrset-cache-size: 32m
  edns-buffer-size: 1232
  module-config: "validator iterator"
  auto-trust-anchor-file: "$DNS_DIR/root.key"
$hints
  qname-minimisation: yes
  # Answer the local cores however long a recursion takes. Unbound 1.19+ drops a client's reply after 1.9 s and
  # counts on the client asking again; Hysteria and Xray do not, and from a far server (Tashkent) a first lookup
  # with QNAME minimisation takes 2-4 s. Only the cores on 127.0.0.1 can ask, so the flood guard is not needed.
  discard-timeout: 0
  hide-identity: yes
  hide-version: yes
  hide-trustanchor: yes
  harden-glue: yes
  harden-dnssec-stripped: yes
  harden-below-nxdomain: yes
  aggressive-nsec: yes
  prefetch: yes
  minimal-responses: yes
remote-control:
  control-enable: no
EOF
  # an Unbound older than the option does not drop slow replies: it runs without it
  if ! unbound-checkconf "$tmp" >/dev/null 2>&1; then sed -i '/^  discard-timeout: /d' "$tmp"; fi
  if ! unbound-checkconf "$tmp" >/dev/null 2>&1; then
    warn resolver "Unbound refused the resolver configuration"
    rm -f "$tmp"
    return 1
  fi
  chmod 644 "$tmp"
  if cmp -s "$tmp" "$DNS_CONF"; then rm -f "$tmp"
  else mv -f "$tmp" "$DNS_CONF"; RESOLVER_CHANGED=1; fi
}

dpkg_has() { [ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" = "install ok installed" ]; }
installed_pkgs() { dpkg-query -W -f='${Status} ${Package}\n' 2>/dev/null | awk '$1 == "install" && $3 == "installed" {print $4}' | sort; }

# Unbound for DNS mode «local», from the distribution. What this installer adds is written down -
# the packages, the distribution's own units it keeps masked, the unbound account - in $DNS_ADDED
# and in this attempt's own record, so that uninstall, a return to another mode and a failed
# attempt take away exactly that and nothing an administrator had before.
ensure_resolver() { # attempt record
  local rec=$1 before out u had_user=0 had_group=0
  if ! dpkg_has unbound || ! dpkg_has dns-root-data; then
    before=$(installed_pkgs)
    if getent passwd unbound >/dev/null; then had_user=1; fi
    if getent group unbound >/dev/null; then had_group=1; fi
    if ! dpkg_has unbound; then
      # The package's own service would start a second resolver on port 53 and offer it to the
      # host's resolv.conf: the host keeps its resolver, ours is a separate unit.
      for u in unbound.service unbound-resolvconf.service; do
        if [ ! -e "/etc/systemd/system/$u" ] && [ ! -L "/etc/systemd/system/$u" ]; then
          systemctl mask "$u" >/dev/null 2>&1 && record_resolver "$rec" "mask $u"
        fi
      done
    fi
    # a new package: no reason for needrestart to restart the host's other services now
    out=""
    NEEDRESTART_SUSPEND=1 apt_install --no-install-recommends unbound dns-root-data || out="failed: $APT_ERR"
    while read -r u; do
      if [ -n "$u" ]; then record_resolver "$rec" "pkg $u"; fi
    done < <(comm -13 <(printf '%s\n' "$before") <(installed_pkgs))
    if [ "$had_user" = 0 ] && getent passwd unbound >/dev/null; then record_resolver "$rec" "user unbound"; fi
    if [ "$had_group" = 0 ] && getent group unbound >/dev/null; then record_resolver "$rec" "group unbound"; fi
    case "$out" in failed:*) fail apt "${out#failed: }" ;; esac
  fi
  [ -s /usr/share/dns/root.key ] || fail resolver "no DNSSEC root key in /usr/share/dns (dns-root-data)"
  mkdir -p "$DNS_DIR"
  chown ipbrowser:ipbrowser "$DNS_DIR"; chmod 750 "$DNS_DIR"
  # The starting trust anchor; Unbound keeps it current itself (RFC 5011).
  if [ ! -s "$DNS_DIR/root.key" ]; then
    install -o ipbrowser -g ipbrowser -m 0644 /usr/share/dns/root.key "$DNS_DIR/root.key"
  fi
}
record_resolver() { record "$DNS_ADDED" "$2"; record "$1" "$2"; }

# Take away what a record says this installer added: its files, the units it turned on, its packages
# (each only while nothing else needs it), the masks on the distribution's units, the unbound account.
undo_added() { # record
  local f=$1 p pkgs changed=1 failed=0 u
  [ -s "$f" ] || return 0
  while read -r p; do
    if [ -n "$p" ]; then rm -f -- "$p" || failed=1; fi
  done < <(sed -n 's/^file //p' "$f")
  while read -r u; do
    if [ -n "$u" ]; then systemctl disable --now "$u" >/dev/null 2>&1 || failed=1; fi
  done < <(sed -n 's/^enable //p' "$f")
  pkgs=$(sed -n 's/^pkg //p' "$f")
  # Unbound goes first (nothing needs it), then what it brought, each when apt would purge it alone.
  while [ "$changed" = 1 ]; do
    changed=0
    for p in $pkgs; do
      dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -qv 'not-installed' || continue
      if [ "$(apt-get -s purge "$p" 2>/dev/null | grep -c '^Purg ')" = 1 ] \
        && NEEDRESTART_SUSPEND=1 apt-get -o DPkg::Lock::Timeout=300 purge -y -qq "$p" >/dev/null 2>&1; then changed=1; fi
    done
  done
  # a configuration directory made before its package came, once empty
  while read -r p; do
    if [ -n "$p" ] && [ -d "$p" ]; then find "$p" -depth -type d -empty -delete 2>/dev/null || true; fi
  done < <(sed -n 's/^dir //p' "$f")
  while read -r u; do
    if [ "$(readlink "/etc/systemd/system/$u" 2>/dev/null)" = /dev/null ]; then systemctl unmask "$u" >/dev/null 2>&1 || failed=1; fi
  done < <(sed -n 's/^mask //p' "$f")
  if grep -qx 'user unbound' "$f" && getent passwd unbound >/dev/null; then userdel unbound >/dev/null 2>&1 || failed=1; fi
  if grep -qx 'group unbound' "$f" && getent group unbound >/dev/null; then groupdel unbound >/dev/null 2>&1 || failed=1; fi
  systemctl daemon-reload || failed=1
  # an administrator's own fail2ban goes on without our jail
  if grep -qxF "file $GUARD_JAIL" "$f" && systemctl is-active --quiet fail2ban.service 2>/dev/null; then
    systemctl reload-or-restart fail2ban.service >/dev/null 2>&1 || failed=1
  fi
  return "$failed"
}

# Leaving DNS mode «local» (for another mode): the unit, its files, what was added for it.
remove_resolver() {
  systemctl disable --now "$DNS_UNIT" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$DNS_UNIT" "$DNS_CONF"
  rm -rf "$DNS_DIR"
  systemctl daemon-reload
  if undo_added "$DNS_ADDED"; then rm -f "$DNS_ADDED"
  else warn resolver_cleanup "some of what was added for the local resolver stays: $(tr '\n' ' ' < "$DNS_ADDED")"; fi
}

# The resolver listens on its port from its own unit's process.
resolver_ready() {
  local pid
  for _ in $(seq 1 20); do
    pid=$(unit_pid "$DNS_UNIT")
    if [ -n "$pid" ] && ss -Hulnp "sport = :$DNS_PORT" 2>/dev/null | grep -q "pid=${pid},"; then return 0; fi
    sleep 0.5
  done
  return 1
}

# The server's protection (the owner, 17.12.2026: «выключить вход по root и pass мы не имеем права, но вот
# поставить защиту и блок от перебора и бан»). How one logs in to the server is never changed. Two parts, each
# kept as it is when the host already has it, and each written down as the resolver is:
# - SSH against password guessing: fail2ban's sshd jail. An address that fails to log in 5 times within
#   10 minutes may not reach SSH for 10 minutes - SSH alone, its tunnels go on; each new ban within a day
#   lasts twice as long, up to a day.
# - security fixes install themselves (unattended-upgrades from the distribution's security archive, with
#   its own default of never restarting the server).
# Neither may cost the person the tunnel: a part that fails takes back what it added, and the install goes
# on with a warning.

# What already guards SSH here and is not ours: fail2ban with a live sshd jail, sshguard, CrowdSec with
# its firewall bouncer.
ssh_guard_present() {
  if [ ! -f "$GUARD_JAIL" ] && systemctl is-active --quiet fail2ban.service 2>/dev/null \
    && fail2ban-client status sshd >/dev/null 2>&1; then echo fail2ban; return 0; fi
  if systemctl is-active --quiet sshguard.service 2>/dev/null; then echo sshguard; return 0; fi
  if systemctl is-active --quiet crowdsec.service 2>/dev/null \
    && systemctl is-active --quiet crowdsec-firewall-bouncer.service 2>/dev/null; then echo crowdsec; return 0; fi
  return 1
}

# The ports sshd listens on: a hoster may have moved SSH off 22.
ssh_ports() {
  local p
  p=$(/usr/sbin/sshd -T 2>/dev/null | awk '$1 == "port" && $2 ~ /^[0-9]+$/ {print $2}' | sort -un | paste -sd, -) || p=""
  echo "${p:-22}"
}

# The jail reads the journal: Debian 12 and later keep no /var/log/auth.log. OpenSSH 9.8 and later log the
# login attempts from sshd-session.
write_guard_jail() { # ports
  local tmp dir=${GUARD_JAIL%/*}
  mkdir -p "$dir" || return 1
  tmp=$(mktemp "$dir/.ip-browser.XXXXXX") || return 1
  if ! cat > "$tmp" <<EOF
# IP Browser: SSH against password guessing (written by its installer, removed by its uninstall).
# An address that fails to log in 5 times within 10 minutes may not reach SSH for 10 minutes (SSH alone:
# its tunnels go on); each new ban within a day lasts twice as long, up to a day.
[sshd]
enabled = true
port = $1
backend = systemd
journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service + _COMM=sshd + _COMM=sshd-session
maxretry = 5
findtime = 10m
bantime = 10m
bantime.increment = true
bantime.factor = 1
bantime.maxtime = 1d
banaction = nftables-multiport
EOF
  then rm -f "$tmp"; return 1; fi
  chmod 644 "$tmp" && mv -f "$tmp" "$GUARD_JAIL"
}
record_guard() { record "$GUARD_ADDED" "$2"; record "$1" "$2"; }

ensure_ssh_guard() { # attempt record
  local rec=$1 kept before u failed=0 need=()
  if kept=$(ssh_guard_present); then echo "kept $kept" > "$ETC/guard"; return 0; fi
  if [ ! -d /etc/fail2ban ]; then record_guard "$rec" "dir /etc/fail2ban"; fi
  if [ ! -e "$GUARD_JAIL" ]; then record_guard "$rec" "file $GUARD_JAIL"; fi
  # the jail comes before the package: its first start already reads the journal (a distribution's own
  # default may read /var/log/auth.log, which Debian 12 and later do not have, and fail)
  write_guard_jail "$(ssh_ports)" || { GUARD_ERR="could not write $GUARD_JAIL"; return 1; }
  dpkg_has fail2ban || need+=(fail2ban)
  dpkg_has python3-systemd || need+=(python3-systemd)
  if [ ${#need[@]} -gt 0 ]; then
    before=$(installed_pkgs)
    NEEDRESTART_SUSPEND=1 apt_install --no-install-recommends "${need[@]}" || failed=1
    while read -r u; do
      if [ -n "$u" ]; then record_guard "$rec" "pkg $u"; fi
    done < <(comm -13 <(printf '%s\n' "$before") <(installed_pkgs))
    if [ "$failed" = 1 ]; then GUARD_ERR="apt: $APT_ERR"; return 1; fi
  fi
  if ! systemctl is-enabled --quiet fail2ban.service 2>/dev/null; then
    systemctl enable fail2ban.service >/dev/null 2>&1 || { GUARD_ERR="fail2ban could not be enabled"; return 1; }
    record_guard "$rec" "enable fail2ban.service"
  fi
  systemctl reload-or-restart fail2ban.service >/dev/null 2>&1 || { GUARD_ERR="fail2ban did not start"; return 1; }
  for _ in $(seq 1 30); do
    if fail2ban-client status sshd >/dev/null 2>&1; then echo fail2ban > "$ETC/guard"; return 0; fi
    sleep 1
  done
  GUARD_ERR="fail2ban started without its sshd jail"
  return 1
}

# Unattended security fixes are on: the package, its switch, and apt's daily timer that runs it.
updates_on() {
  local v=""
  dpkg_has unattended-upgrades || return 1
  eval "$(apt-config shell v APT::Periodic::Unattended-Upgrade 2>/dev/null)" || return 1
  [ -n "$v" ] && [ "$v" != 0 ] || return 1
  systemctl is-enabled --quiet apt-daily.timer 2>/dev/null && systemctl is-enabled --quiet apt-daily-upgrade.timer 2>/dev/null
}
record_updates() { record "$UPDATES_ADDED" "$2"; record "$1" "$2"; }

ensure_security_updates() { # attempt record
  local rec=$1 before u v="" t failed=0 tmp
  # a release whose mirrors are gone (release_archive) gets no security fixes any more: nothing to turn on
  if [ -n "$APT_ARCHIVE" ]; then echo ended > "$ETC/updates"; return 0; fi
  if updates_on; then echo kept > "$ETC/updates"; return 0; fi
  if ! dpkg_has unattended-upgrades; then
    before=$(installed_pkgs)
    NEEDRESTART_SUSPEND=1 apt_install --no-install-recommends unattended-upgrades || failed=1
    while read -r u; do
      if [ -n "$u" ]; then record_updates "$rec" "pkg $u"; fi
    done < <(comm -13 <(printf '%s\n' "$before") <(installed_pkgs))
    if [ "$failed" = 1 ]; then UPDATES_ERR="apt: $APT_ERR"; return 1; fi
  fi
  eval "$(apt-config shell v APT::Periodic::Unattended-Upgrade 2>/dev/null)" || v=""
  if [ -z "$v" ] || [ "$v" = 0 ]; then
    if [ ! -e "$UPDATES_CONF" ]; then record_updates "$rec" "file $UPDATES_CONF"; fi
    # after 20auto-upgrades, the switch Debian's and Ubuntu's own setup writes
    tmp=$(mktemp "${UPDATES_CONF%/*}/.ip-browser.XXXXXX") || return 1
    if ! {
      printf '%s\n' '// IP Browser: security fixes install themselves (written by its installer, removed by its uninstall).' \
        "// Which fixes, and that the server never restarts for them, stay unattended-upgrades' own settings." \
        'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' > "$tmp" \
        && chmod 644 "$tmp" && mv -f "$tmp" "$UPDATES_CONF"
    }; then
      rm -f "$tmp"
      UPDATES_ERR="could not write $UPDATES_CONF"
      return 1
    fi
  fi
  for t in apt-daily.timer apt-daily-upgrade.timer; do
    if ! systemctl is-enabled --quiet "$t" 2>/dev/null; then
      systemctl enable --now "$t" >/dev/null 2>&1 || { UPDATES_ERR="$t could not be enabled"; return 1; }
      record_updates "$rec" "enable $t"
    fi
  done
  updates_on || { UPDATES_ERR="unattended-upgrades is still off"; return 1; }
  echo on > "$ETC/updates"
}

# A part that failed: take back what this attempt added for it, and its lines from the server's record.
forget_added() { # attempt record, server record
  [ -s "$1" ] || return 0
  undo_added "$1" || true
  if [ -f "$2" ]; then grep -vxF -f "$1" "$2" > "$2.tmp" || true; mv -f "$2.tmp" "$2"; fi
  : > "$1"
}

protect_server() { # attempt directory
  GUARD_ERR=""; UPDATES_ERR=""
  if ! ensure_ssh_guard "$1/guard-added"; then
    forget_added "$1/guard-added" "$GUARD_ADDED"
    echo failed > "$ETC/guard"
    warn ssh_guard_failed "SSH protection against password guessing (fail2ban) is not set up: $GUARD_ERR"
  fi
  if ! ensure_security_updates "$1/updates-added"; then
    forget_added "$1/updates-added" "$UPDATES_ADDED"
    echo failed > "$ETC/updates"
    warn security_updates_failed "automatic security updates are not turned on: $UPDATES_ERR"
  elif [ "$(cat "$ETC/updates")" = ended ]; then
    warn security_updates_ended "${PRETTY_NAME:-this release} gets no security fixes any more: its support has ended"
  fi
}

tx_snapshot() {
  local bk f
  bk=$(mktemp -d /run/ip-browser-tx.XXXXXX) || return 1
  if ! cp -a "$ETC/devices" "$bk/devices"; then rm -rf "$bk"; return 1; fi
  for f in hysteria.yaml xray.json Caddyfile hop.nft src; do
    if [ -f "$ETC/$f" ] && ! cp -a "$ETC/$f" "$bk/$f"; then rm -rf "$bk"; return 1; fi
  done
  if [ -f "$DNS_CONF" ] && ! cp -a "$DNS_CONF" "$bk/resolver.conf"; then rm -rf "$bk"; return 1; fi
  echo "$bk"
}

tx_rollback() { # backup_dir
  local bk=$1 f
  [ -d "$bk" ] || return 0
  systemctl stop ip-browser-hop.service ip-browser-xray.service || return 1
  if [ -f "$ETC/xhttp-ok" ]; then systemctl stop ip-browser-web.service || return 1; fi
  rm -rf "$ETC/devices" || return 1
  cp -a "$bk/devices" "$ETC/devices" || return 1
  for f in hysteria.yaml xray.json Caddyfile hop.nft src; do
    if [ -f "$bk/$f" ]; then cp -a "$bk/$f" "$ETC/$f" || return 1
    else rm -f "$ETC/$f" || return 1; fi
  done
  if [ -f "$bk/resolver.conf" ]; then cp -a "$bk/resolver.conf" "$DNS_CONF" || return 1; RESOLVER_CHANGED=1; fi
  fix_permissions || return 1
  restart_all_tx || return 1
  rm -rf "$bk"
}

write_units() {
  # the cores start after the local resolver only when it is in use; otherwise the units stay as they were
  local after_dns=""; if [ "$(saved_dns_mode)" = local ]; then after_dns=" $DNS_UNIT"; fi
  cat > /etc/systemd/system/ip-browser-hop.service <<EOF
[Unit]
Description=IP Browser HOP (Hysteria 2 + Salamander)
After=network-online.target ip-browser-hop-ports.service$after_dns
Wants=network-online.target
Requires=ip-browser-hop-ports.service
[Service]
User=ipbrowser
ExecStart=$LIB/hysteria server --disable-update-check -c $ETC/hysteria.yaml
Restart=always
RestartSec=3
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/ip-browser-xray.service <<EOF
[Unit]
Description=IP Browser XHTTP core (Xray)
After=network-online.target ip-browser-hop-ports.service$after_dns
Requires=ip-browser-hop-ports.service
[Service]
User=ipbrowser
ExecStart=$LIB/xray run -c $ETC/xray.json
Restart=always
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
  cat > /etc/systemd/system/ip-browser-web.service <<EOF
[Unit]
Description=IP Browser website front (Caddy)
After=network-online.target ip-browser-xray.service ip-browser-hop-ports.service
Requires=ip-browser-hop-ports.service
[Service]
User=ipbrowser
Environment=XDG_DATA_HOME=/var/lib/ip-browser XDG_CONFIG_HOME=/var/lib/ip-browser
ExecStart=$LIB/caddy run --config $ETC/Caddyfile --adapter caddyfile
Restart=always
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/ip-browser/caddy
ProtectHome=yes
PrivateTmp=yes
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
  if [ "$(saved_dns_mode)" = local ]; then
    cat > "/etc/systemd/system/$DNS_UNIT" <<EOF
[Unit]
Description=IP Browser resolver (Unbound, recursive from the exit address, 127.0.0.1 only)
After=network-online.target ip-browser-hop-ports.service
Wants=network-online.target
[Service]
Type=notify
User=ipbrowser
ExecStart=/usr/sbin/unbound -d -p -c $DNS_CONF
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=3
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ReadWritePaths=$DNS_DIR
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
[Install]
WantedBy=multi-user.target
EOF
  fi
  systemctl daemon-reload
}

# The server's address policy, one nftables table, replaced in one transaction (the file creates
# the table, deletes it and defines it again: no moment without the rules):
# - prerouting: UDP 443 and the hop range on any address of the server reach Hysteria, which is
#   bound to the exit source. Its obfuscated socket cannot choose an answer's source per packet;
#   bound, it answers from the exit source, and conntrack turns each answer back into the address
#   and port the client called, whatever the default route says and however many addresses the
#   server has (a REDIRECT would take the interface's primary address instead);
# - egress: a new connection the server parts open themselves (their DNS over HTTPS too, which
#   neither binds) that does not start from the exit source is rewritten to it. This keeps the
#   pinned source even when it is no longer assigned locally. Any upstream NAT remains external.
# Checked by nftables before it replaces the live file.
write_nft() {
  local tmp uid src
  uid=$(id -u ipbrowser) || return 1
  src=$(cat "$ETC/src" 2>/dev/null)
  [ -n "$src" ] || return 1
  tmp=$(mktemp "$ETC/.hop.nft.XXXXXX")
  cat > "$tmp" <<EOF
table inet ip_browser
delete table inet ip_browser
table inet ip_browser {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		fib daddr type local udp dport { 443, $HOP_RANGE } dnat ip to $src:443
	}
	chain egress {
		type nat hook postrouting priority srcnat; policy accept;
		meta skuid $uid oifname != "lo" ip saddr != $src counter snat ip to $src
	}
}
EOF
  if ! nft -c -f "$tmp" >/dev/null 2>&1; then rm -f "$tmp"; return 1; fi
  mv -f "$tmp" "$ETC/hop.nft"
  chmod 644 "$ETC/hop.nft"
}

write_firewall() {
  write_nft || fail firewall "nftables refused the hop range and exit rules"
  cat > /etc/systemd/system/ip-browser-hop-ports.service <<EOF
[Unit]
Description=IP Browser HOP port range
After=nftables.service network-pre.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $ETC/hop.nft
ExecReload=/usr/sbin/nft -f $ETC/hop.nft
ExecStop=/bin/sh -c 'nft delete table inet ip_browser 2>/dev/null || true'
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now ip-browser-hop-ports.service >/dev/null 2>&1 || fail firewall "nftables rule for the hop range was refused"
  systemctl reload-or-restart ip-browser-hop-ports.service
  fix_permissions
  open_port 443/udp; open_port 20000:29999/udp
  if [ "$WEB_PORTS_BUSY" = 0 ]; then open_port 443/tcp; open_port 80/tcp; fi
}

# Firewall openings are recorded only if THIS installer added them (a rule that was already
# there is the administrator's): uninstall and HOP-only remove exactly what was added.
open_port() { # 443/udp | 20000:29999/udp | 443/tcp | 80/tcp
  local r=$1
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ! ufw show added 2>/dev/null | grep -qx "ufw allow $r"; then
      ufw allow "$r" >/dev/null && record "$ETC/added.ufw" "$r"
    fi
  fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    local f; f=$(printf '%s' "$r" | tr ':' '-')
    if ! firewall-cmd -q --permanent --query-port="$f"; then
      firewall-cmd -q --permanent --add-port="$f" && firewall-cmd -q --reload && record "$ETC/added.firewalld" "$f"
    fi
  fi
}
close_port() { # remove one opening this installer added
  local r=$1 f; f=$(printf '%s' "$r" | tr ':' '-')
  if grep -qx "$r" "$ETC/added.ufw" 2>/dev/null; then
    if command -v ufw >/dev/null; then ufw --force delete allow "$r" >/dev/null 2>&1 || true; fi
    sed -i "\\#^$r\$#d" "$ETC/added.ufw"
  fi
  if grep -qx "$f" "$ETC/added.firewalld" 2>/dev/null; then
    if command -v firewall-cmd >/dev/null && firewall-cmd -q --permanent --remove-port="$f" 2>/dev/null; then
      firewall-cmd -q --reload 2>/dev/null || true
    fi
    sed -i "\\#^$f\$#d" "$ETC/added.firewalld"
  fi
}
record() { touch "$1"; chmod 600 "$1"; grep -qxF "$2" "$1" || echo "$2" >> "$1"; }

# The accounts whose authorized_keys may hold the app's keys: root, the user who ran sudo, and
# the administrator recorded at install.
admin_users() {
  local u
  for u in root "${SUDO_USER:-root}" "$(cat "$ETC/admin" 2>/dev/null || echo root)"; do
    if [ -n "$u" ] && getent passwd "$u" >/dev/null 2>&1; then echo "$u"; fi
  done | sort -u
}

# Atomically write a user's authorized_keys without creating root-owned files inside an
# unprivileged user's ~/.ssh directory or following symlinks across privilege boundaries.
write_user_authorized_keys() { # user content_file
  local u=$1 src=$2 home
  home=$(getent passwd "$u" | cut -d: -f6)
  if [ -z "$home" ] || [ ! -d "$home" ] || [ -L "$home" ]; then fail key "unsafe home for $u"; fi
  [ ! -L "$home/.ssh" ] || fail key "refusing symlinked .ssh for $u"
  [ ! -L "$home/.ssh/authorized_keys" ] || fail key "refusing symlinked authorized_keys for $u"
  if [ "$u" = root ]; then
    mkdir -p "$home/.ssh"; chmod 700 "$home/.ssh"
    local tmp
    tmp=$(umask 077 && mktemp "$home/.ssh/.ak.XXXXXX")
    cat "$src" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$home/.ssh/authorized_keys"
  else
    # shellcheck disable=SC2016 # these variables are expanded by the target user's shell
    runuser -u "$u" -- sh -euc '
      umask 077
      mkdir -p "$1/.ssh"
      chmod 700 "$1/.ssh"
      [ ! -L "$1/.ssh" ] && [ ! -L "$1/.ssh/authorized_keys" ]
      tmp=$(mktemp "$1/.ssh/.ak.XXXXXX")
      cat > "$tmp"
      chmod 600 "$tmp"
      mv -f "$tmp" "$1/.ssh/authorized_keys"
    ' _ "$home" < "$src"
  fi
}

# The app's management keys follow ONE rule, whichever version of this installer added them: a key
# stays only while the device it was given with exists on this server, and it runs only the management
# command. A key is the app's by its comment: «ip-browser:<device>», or «ip-browser» (versions before
# 21.11.2026 named no device - such a key belongs to no device and goes: its phone keeps the tunnel and
# installs again to manage the server). Run after every change of devices and keys; $ETC/added.keys
# is what it leaves (<authorized_keys file> <blob> <device>).
reconcile_keys() {
  [ -d "$ETC/devices" ] && [ -x "$MANAGE" ] && [ -O "$MANAGE" ] && [ ! -L "$MANAGE" ] || return 0
  local u h f line dev blob gone=0 list_tmp ak_tmp
  list_tmp=$(umask 077 && mktemp "$ETC/.added.keys.XXXXXX")
  for u in $(admin_users); do
    h=$(getent passwd "$u" | cut -d: -f6)
    f=$h/.ssh/authorized_keys
    if [ ! -f "$f" ] || [ -L "$h/.ssh" ] || [ -L "$f" ]; then continue; fi
    ak_tmp=$(umask 077 && mktemp "$ETC/.ak.XXXXXX")
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        *" ip-browser"|*" ip-browser:"*)
          dev=${line##* ip-browser}; dev=${dev#:}
          blob=$(printf '%s\n' "$line" | grep -o 'ssh-ed25519 [A-Za-z0-9+/=]*' | head -1 | cut -d' ' -f2 || true)
          if [ -n "$dev" ] && valid_name "$dev" && [ -f "$ETC/devices/$dev.hy" ] && [ -n "$blob" ]; then
            echo "restrict,command=\"$MANAGE --ssh\" ssh-ed25519 $blob ip-browser:$dev" >> "$ak_tmp"
            echo "$f $blob $dev" >> "$list_tmp"
          else
            # The key of a device this install replaced (--retire-device) goes with it, as asked: not a stray key.
            case " ${RETIRE_DEVICES[*]-} " in *" $dev "*) ;; *) gone=$((gone + 1)) ;; esac
          fi ;;
        *) printf '%s\n' "$line" >> "$ak_tmp" ;;
      esac
    done < "$f"
    if ! cmp -s "$f" "$ak_tmp"; then write_user_authorized_keys "$u" "$ak_tmp"; fi
    rm -f "$ak_tmp"
  done
  mv -f "$list_tmp" "$ETC/added.keys"; chmod 600 "$ETC/added.keys"
  if [ "$gone" -gt 0 ]; then warn legacy_keys "$gone management key(s) of no device on this server were removed"; fi
}

# Servers installed before 21.11.2026 did not write their firewall openings down. Once: the openings
# certainly made by the old installer are recorded as its own; an opening that may be the
# administrator's is kept and named at uninstall. Never runs on a fresh schema=2 install.
migrate_legacy() {
  [ -f "$ETC/ip" ] || return 0
  [ "$(cat "$ETC/schema" 2>/dev/null || echo 1)" -ge 2 ] && return 0
  local f
  if [ ! -f "$ETC/added.ufw" ] && command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    local rules first n r
    rules=$(ufw show added 2>/dev/null | sed -n 's/^ufw allow //p')
    first=$(printf '%s\n' "$rules" | grep -nx -e 443/udp -e 20000:29999/udp | head -1 | cut -d: -f1 || true)
    for r in 443/udp 20000:29999/udp 443/tcp 80/tcp; do
      n=$(printf '%s\n' "$rules" | grep -nx "$r" | head -1 | cut -d: -f1 || true)
      [ -n "$n" ] || continue
      if [ "${r#*/}" = udp ] || { [ -n "$first" ] && [ "$n" -gt "$first" ]; }; then record "$ETC/added.ufw" "$r"
      else record "$ETC/kept.ufw" "$r"; fi
    done
  fi
  if [ ! -f "$ETC/added.firewalld" ] && command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    for f in 443/udp 20000-29999/udp; do
      if firewall-cmd -q --permanent --query-port="$f"; then record "$ETC/added.firewalld" "$f"; fi
    done
    for f in 443/tcp 80/tcp; do
      if firewall-cmd -q --permanent --query-port="$f"; then record "$ETC/kept.firewalld" "$f"; fi
    done
  fi
  echo 2 > "$ETC/schema"
}

# A reinstall from the same phone replaces its own earlier device (the app names it), so the server
# does not keep a second, forgotten access for that phone; its key goes with it (reconcile_keys).
retire_previous() {
  local d changed=""
  for d in ${RETIRE_DEVICES[@]+"${RETIRE_DEVICES[@]}"}; do
    if valid_name "$d" && [ "$d" != "$DEVICE" ] && [ -f "$ETC/devices/$d.hy" ]; then
      rm -f "$ETC/devices/$d".*; changed=1
    fi
  done
  if [ -n "$changed" ]; then write_configs || fail core "invalid config"; write_nft || fail firewall "nftables refused the exit rule"; restart_all; fi
}

restart_all_tx() {
  # The exit rule first: the server parts start only behind it.
  if [ -f /etc/systemd/system/ip-browser-hop-ports.service ]; then
    systemctl reload-or-restart ip-browser-hop-ports.service || return 1
  fi
  # Then the local resolver; it keeps its cache unless its configuration changed.
  if [ "$(saved_dns_mode 2>/dev/null)" = local ]; then
    systemctl enable "$DNS_UNIT" >/dev/null 2>&1 || return 4
    if [ "${RESOLVER_CHANGED:-0}" = 1 ] || ! systemctl is-active --quiet "$DNS_UNIT"; then
      systemctl restart "$DNS_UNIT" || return 4
    fi
    RESOLVER_CHANGED=0
    resolver_ready || return 4
  fi
  systemctl enable ip-browser-hop.service ip-browser-xray.service >/dev/null 2>&1
  systemctl restart ip-browser-hop.service ip-browser-xray.service || return 1
  if [ -f "$ETC/xhttp-ok" ] || { [ "$VERB" = install ] && [ -z "${WEB_DECIDED:-}" ] && [ "$WEB_PORTS_BUSY" = 0 ]; }; then
    systemctl enable ip-browser-web.service >/dev/null 2>&1 || true
    systemctl restart ip-browser-web.service || true
  fi
  sleep 2
  # Hysteria is bound to the exit source: while the server does not hold it, Hysteria cannot start
  # and systemd tries again every few seconds. The new configuration stays (a revoked device stays
  # revoked); the installer has warned that nothing leaves until the address is back.
  if local_address "$(cat "$ETC/src" 2>/dev/null)"; then
    systemctl is-active --quiet ip-browser-hop.service || return 2
  fi
  systemctl is-active --quiet ip-browser-xray.service || return 3
  return 0
}

restart_all() {
  local rc=0
  restart_all_tx || rc=$?
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 2 ] && fail hop_start "$(journalctl -u ip-browser-hop -n 3 --no-pager -o cat | tr '\n' ' ')"
  [ "$rc" -eq 4 ] && fail dns_start "$(journalctl -u "$DNS_UNIT" -n 3 --no-pager -o cat | tr '\n' ' ')"
  fail core "$(journalctl -u ip-browser-xray -n 3 --no-pager -o cat | tr '\n' ' ')"
}

# End-to-end probe of the issued XHTTP credentials against our own Caddy+Xray stack:
# verifies TCP 443 belongs to ip-browser-web, 127.0.0.1:10443 belongs to ip-browser-xray,
# a publicly trusted TLS certificate serves our cover site on $ep, and a real Xray XHTTP
# connection using this device's credentials exits with this server's public IPv4.
xhttp_probe_exit() { # device deadline
  local d=$1 deadline=$2 ep ip id enc path pdir p pport="" xpid seen="" u remaining
  ep=$(cat "$ETC/endpoint" 2>/dev/null || cat "$ETC/ip")
  ip=$(cat "$ETC/ip")
  id=$(cat "$ETC/devices/$d.id")
  enc=$(sed -n 2p "$ETC/vlessenc")
  path=$(cat "$ETC/path")
  for p in $(seq 18443 18499); do
    if ! ss -Htln "sport = :$p" 2>/dev/null | grep -q .; then pport=$p; break; fi
  done
  [ -n "$pport" ] || return 1
  pdir=$(mktemp -d /run/ip-browser-probe.XXXXXX)
  chmod 700 "$pdir"
  cat > "$pdir/client.json" <<EOF
{
  "log": {"loglevel": "none"},
  "inbounds": [{"listen": "127.0.0.1", "port": $pport, "protocol": "http"}],
  "outbounds": [{
    "protocol": "vless",
    "settings": {
      "vnext": [{
        "address": "$ep",
        "port": 443,
        "users": [{"id": "$id", "encryption": "$enc"}]
      }]
    },
    "streamSettings": {
      "network": "xhttp",
      "security": "tls",
      "tlsSettings": {"serverName": "$ep", "alpn": ["h2"]},
      "xhttpSettings": {"path": "$path", "mode": "auto"}
    }
  }]
}
EOF
  "$LIB/xray" run -c "$pdir/client.json" >/dev/null 2>&1 9>&- &
  xpid=$!
  for _ in $(seq 1 20); do
    ss -Htln "sport = :$pport" 2>/dev/null | grep -q . && break
    sleep 0.2
  done
  for u in https://checkip.amazonaws.com https://api.ipify.org; do
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    if [ "$remaining" -gt 8 ]; then remaining=8; fi
    seen=$(curl -4 -fsS --max-time "$remaining" -x "http://127.0.0.1:$pport" "$u" 2>/dev/null | tr -d ' \r\n') || true
    [ -n "$seen" ] && break
  done
  kill "$xpid" 2>/dev/null || true
  wait "$xpid" 2>/dev/null || true
  rm -rf "$pdir"
  [ -n "$seen" ] && [ "$seen" = "$ip" ]
}

xhttp_ready() { # seconds device
  local wait_seconds=${1:-60} d=${2:-$DEVICE} ep web_pid xray_pid remaining
  local deadline=$((SECONDS + wait_seconds))
  ep=$(cat "$ETC/endpoint" 2>/dev/null || cat "$ETC/ip")
  while [ "$SECONDS" -lt "$deadline" ]; do
    systemctl is-active --quiet ip-browser-web.service || { sleep 1; continue; }
    systemctl is-active --quiet ip-browser-xray.service || { sleep 1; continue; }
    web_pid=$(unit_pid ip-browser-web.service)
    xray_pid=$(unit_pid ip-browser-xray.service)
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    if [ "$remaining" -gt 4 ]; then remaining=4; fi
    if [ -n "$web_pid" ] && [ -n "$xray_pid" ] \
      && ss -Htlnp 'sport = :443' 2>/dev/null | grep -q "pid=${web_pid}," \
      && ss -Htlnp 'sport = :10443' 2>/dev/null | grep -q "pid=${xray_pid}," \
      && curl -fsS --max-time "$remaining" "https://$ep/" 2>/dev/null | grep -q "Field notes"; then
      xhttp_probe_exit "$d" "$deadline" && return 0
    fi
    if [ "$SECONDS" -lt "$deadline" ]; then sleep 1; fi
  done
  return 1
}

links_for() { # device -> JSON array of share links
  local d=$1 ip ep pass id enc path sni pinv
  ip=$(cat "$ETC/ip"); ep=$(cat "$ETC/endpoint" 2>/dev/null || cat "$ETC/ip"); pass=$(cat "$ETC/devices/$d.hy"); id=$(cat "$ETC/devices/$d.id")
  enc=$(sed -n 2p "$ETC/vlessenc"); path=$(cat "$ETC/path"); sni=$(cat "$ETC/sni"); pinv=$(pin)
  local hop xh out
  hop="hy2://$d:$pass@$ep:443,$HOP_RANGE/?sni=$sni&obfs=salamander&obfs-password=$(cat "$ETC/obfs")&pcs=$pinv#HOP"
  out="[$(jstr "$hop")"
  if [ -f "$ETC/xhttp-ok" ]; then
    xh="vless://$id@$ep:443?encryption=$enc&security=tls&type=xhttp&path=$(printf '%s' "$path" | sed 's#/#%2F#g')&mode=auto&alpn=h2&fp=chrome#XHTTP"
    out="$out,$(jstr "$xh")"
  fi
  echo "$out]"
}

# For a person who ran this in the provider's web console (SSH from their network was blocked):
# one ipbrowser:// key to paste into IPSurf, and the same as a QR code to scan.
print_key() {
  local d=$1 links b64 name key
  links=$(links_for "$d" | sed 's/^\[//; s/\]$//; s/","/\n/g; s/^"//; s/"$//')
  b64=$(printf '%s' "$links" | base64 -w0 | tr '+/' '-_' | tr -d '=')
  name=$(hostname | tr -cd 'A-Za-z0-9.-' | cut -c1-30)
  key="ipbrowser://add?n=$name&ip=$(cat "$ETC/ip")&l=$b64"
  echo
  echo "=== IPSurf access key for device '$d' ==="
  echo "In IPSurf: Servers -> Add by key or QR -> paste this line or scan the code."
  echo
  echo "$key"
  echo
  command -v qrencode >/dev/null && qrencode -t ansiutf8 -m 1 "$key"
  echo "Keep it private: anyone with this key uses your server."
}

# The app's management: a root-owned copy of this script behind ONE command. The app's SSH key
# may run only that command (forced command), and a sudo user may run only that command as
# root without a password - never a general root shell.
install_manager() {
  [ -f "$0" ] && grep -q 'IP Browser server installer' "$0" 2>/dev/null || return 0
  local tmp_inst tmp_mgr tmp_sudo
  tmp_inst=$(umask 022 && mktemp "$LIB/.install.sh.XXXXXX")
  install -o root -g root -m 0755 "$0" "$tmp_inst" && mv -f "$tmp_inst" "$LIB/install.sh"
  tmp_mgr=$(umask 022 && mktemp "$(dirname "$MANAGE")/.ip-browser-manage.XXXXXX")
  cat > "$tmp_mgr" <<'MANAGER'
#!/bin/sh
# IP Browser: the only commands the app's management key runs (installed by install.sh).
set -eu
set -f
if [ "${1:-}" = "--ssh" ]; then
  # forced command: the requested line is in SSH_ORIGINAL_COMMAND (split on spaces, checked below)
  # shellcheck disable=SC2086
  set -- $(printf '%s' "${SSH_ORIGINAL_COMMAND:-}" | tr -d "'\"")
  case "${1:-}" in ip-browser-manage|/usr/local/sbin/ip-browser-manage) shift ;; true) exit 0 ;; esac
fi
case "${1:-}" in
  list-devices|status|uninstall) [ $# -eq 1 ] || { echo "@@error verb arguments"; exit 2; } ;;
  add-device|revoke-device)
    [ $# -eq 3 ] && [ "$2" = "--device" ] && printf '%s' "$3" | grep -Eq '^[a-z0-9][a-z0-9-]{0,31}$' || { echo "@@error device $*"; exit 2; } ;;
  *) echo "@@error verb ${1:-none}"; exit 2 ;;
esac
[ "$(id -u)" = 0 ] || exec sudo -n /usr/local/sbin/ip-browser-manage "$@"
exec /bin/bash /usr/local/lib/ip-browser/install.sh "$@"
MANAGER
  chown root:root "$tmp_mgr"; chmod 755 "$tmp_mgr"; mv -f "$tmp_mgr" "$MANAGE"
  local admin=${SUDO_USER:-root}
  echo "$admin" > "$ETC/admin"; chmod 600 "$ETC/admin"
  if [ "$admin" != root ] && printf '%s' "$admin" | grep -Eq '^[a-z_][a-z0-9_.-]{0,31}$' && [ -d /etc/sudoers.d ]; then
    tmp_sudo=$(umask 077 && mktemp /etc/sudoers.d/.ip-browser.XXXXXX)
    printf '# IP Browser: the app manages this server through one command only\n%s ALL=(root) NOPASSWD: %s\n' "$admin" "$MANAGE" > "$tmp_sudo"
    chmod 440 "$tmp_sudo"
    if visudo -cf "$tmp_sudo" >/dev/null 2>&1; then mv -f "$tmp_sudo" "$SUDOERS"
    else rm -f "$tmp_sudo"; warn sudoers "visudo refused the rule - devices are managed by password only"; fi
  fi
}

authorize_key() {
  [ -n "$PUBKEY" ] || return 0
  printf '%s' "$PUBKEY" | grep -Eq '^ssh-ed25519 [A-Za-z0-9+/=]+( .*)?$' || fail key "management key is not ssh-ed25519"
  # Never install an unrestricted SSH key: the forced-command wrapper MUST exist and be root-owned.
  if [ ! -x "$MANAGE" ] || [ ! -O "$MANAGE" ] || [ -L "$MANAGE" ]; then fail manager "management command $MANAGE is missing or unsafe"; fi
  local admin=${SUDO_USER:-root} home blob f ak_tmp
  home=$(getent passwd "$admin" | cut -d: -f6); [ -n "$home" ] || home=/root
  blob=$(printf '%s' "$PUBKEY" | cut -d' ' -f2)
  f=$home/.ssh/authorized_keys
  if [ -L "$home/.ssh" ] || [ -L "$f" ]; then fail key "refusing symlinked ssh files for $admin"; fi
  ak_tmp=$(umask 077 && mktemp "$ETC/.ak.XXXXXX")
  if [ -f "$f" ]; then grep -vF " $blob" "$f" > "$ak_tmp" || true; fi
  echo "restrict,command=\"$MANAGE --ssh\" ssh-ed25519 $blob ip-browser:$DEVICE" >> "$ak_tmp"
  write_user_authorized_keys "$admin" "$ak_tmp"
  rm -f "$ak_tmp"
}

# Application-owned files whose contents may change during an installation.
# Package installation is a preflight step. OS package state belongs to apt.
install_units=(ip-browser-hop.service ip-browser-xray.service ip-browser-web.service ip-browser-hop-ports.service "$DNS_UNIT")
install_ports=(443/udp 20000:29999/udp 443/tcp 80/tcp)

install_paths() {
  printf '%s\n' "$ETC" "$LIB" /var/lib/ip-browser "$MANAGE" "$SUDOERS" "$DNS_CONF" "$DNS_DIR" "$GUARD_JAIL" "$UPDATES_CONF"
  printf '/etc/systemd/system/%s\n' "${install_units[@]}"
}

install_key_lines() { # managed|other
  local blob
  blob=$(printf '%s' "$PUBKEY" | cut -d' ' -f2)
  awk -v mode="$1" -v blob="$blob" '
    { managed = ($0 ~ / ip-browser($|:)/ || (blob != "" && index($0, " " blob)))
      if ((mode == "managed") == managed) print }
  '
}

install_snapshot() {
  local f u home unit port rule tables
  install_backup=$(mktemp -d /var/lib/.ip-browser-install.XXXXXX)
  trap 'finish_install "$?"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 141' PIPE
  trap 'exit 143' TERM
  mkdir "$install_backup/files" "$install_backup/keys"
  while IFS= read -r f; do
    if [ -e "$f" ] || [ -L "$f" ]; then cp -a --parents -- "$f" "$install_backup/files"; fi
  done < <(install_paths)
  for unit in "${install_units[@]}"; do
    systemctl is-enabled "$unit" > "$install_backup/$unit.enabled" 2>/dev/null || true
    if systemctl is-active --quiet "$unit"; then touch "$install_backup/$unit.active"; fi
  done
  tables=$(nft list tables) || fail firewall "could not read the previous exit rules"
  if grep -qxF 'table inet ip_browser' <<< "$tables"; then
    nft list table inet ip_browser > "$install_backup/nft" || fail firewall "could not save the previous exit rules"
  else
    : > "$install_backup/nft"
  fi
  if getent passwd ipbrowser >/dev/null; then touch "$install_backup/user"; fi
  for u in $(admin_users); do
    home=$(getent passwd "$u" | cut -d: -f6)
    f=$home/.ssh/authorized_keys
    if [ -z "$home" ] || [ ! -d "$home" ] || [ -L "$home" ] || [ -L "$home/.ssh" ] || [ -L "$f" ]; then continue; fi
    if [ -f "$f" ]; then
      runuser -u "$u" -- cat -- "$f" | install_key_lines managed > "$install_backup/keys/$u"
    else
      touch "$install_backup/keys/$u"
    fi
  done
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw show added > "$install_backup/ufw"
  fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    touch "$install_backup/firewalld"
    for port in "${install_ports[@]}"; do
      rule=${port//:/-}
      if firewall-cmd -q --permanent --query-port="$rule"; then printf '%s\n' "$rule" >> "$install_backup/firewalld"; fi
    done
  fi
  install_snapshot_ready=1
}

restore_install_firewall() {
  local bk=$1 port rule current failed=0 reload=0
  if [ -f "$bk/ufw" ]; then
    current=$(ufw show added) || return 1
    for port in "${install_ports[@]}"; do
      if grep -qxF "ufw allow $port" "$bk/ufw"; then
        if ! grep -qxF "ufw allow $port" <<< "$current"; then ufw allow "$port" || failed=1; fi
      elif grep -qxF "ufw allow $port" <<< "$current"; then
        ufw --force delete allow "$port" || failed=1
      fi
    done
  fi
  if [ -f "$bk/firewalld" ]; then
    for port in "${install_ports[@]}"; do
      rule=${port//:/-}
      if grep -qxF "$rule" "$bk/firewalld"; then
        if ! firewall-cmd -q --permanent --query-port="$rule"; then
          firewall-cmd -q --permanent --add-port="$rule" || failed=1
          reload=1
        fi
      elif firewall-cmd -q --permanent --query-port="$rule"; then
        firewall-cmd -q --permanent --remove-port="$rule" || failed=1
        reload=1
      fi
    done
    if [ "$reload" = 1 ]; then firewall-cmd -q --reload || failed=1; fi
  fi
  return "$failed"
}

restore_exit_rules() {
  local rules
  rules=$(cat "$1") || return 1
  printf 'table inet ip_browser\ndelete table inet ip_browser\n%s\n' "$rules" | nft -f -
}

rollback_install() {
  local bk=$1 f unit u home state failed=0
  # Stop the attempted services so they cannot write while their preimage is restored.
  for unit in "${install_units[@]}"; do
    state=$(systemctl show -p ActiveState --value "$unit") || return 1
    case "$state" in
      active|activating|reloading|deactivating|refreshing) systemctl stop "$unit" || return 1 ;;
    esac
    case "$(systemctl is-enabled "$unit" 2>/dev/null || true)" in
      enabled|enabled-runtime) systemctl disable "$unit" || failed=1 ;;
    esac
  done
  while IFS= read -r f; do
    rm -rf -- "$f" || failed=1
    if [ -e "$bk/files$f" ] || [ -L "$bk/files$f" ]; then cp -a -- "$bk/files$f" "$f" || failed=1; fi
  done < <(install_paths)
  for f in "$bk"/keys/*; do
    [ -f "$f" ] || continue
    u=${f##*/}
    home=$(getent passwd "$u" | cut -d: -f6)
    if [ -z "$home" ] || [ ! -d "$home" ] || [ -L "$home" ] || [ -L "$home/.ssh" ] || [ -L "$home/.ssh/authorized_keys" ]; then
      failed=1
      continue
    fi
    : > "$bk/authorized_keys"
    if [ -f "$home/.ssh/authorized_keys" ]; then
      runuser -u "$u" -- cat -- "$home/.ssh/authorized_keys" | install_key_lines other > "$bk/authorized_keys" || { failed=1; continue; }
    fi
    cat "$f" >> "$bk/authorized_keys" || { failed=1; continue; }
    if [ -s "$bk/authorized_keys" ] || [ -f "$home/.ssh/authorized_keys" ]; then
      (write_user_authorized_keys "$u" "$bk/authorized_keys") || failed=1
    fi
  done
  systemctl daemon-reload || failed=1
  # the packages this attempt added for the local resolver
  undo_added "$bk/resolver-added" || failed=1
  # and what it added to protect the server
  undo_added "$bk/guard-added" || failed=1
  undo_added "$bk/updates-added" || failed=1
  restore_install_firewall "$bk" || failed=1
  for unit in "${install_units[@]}"; do
    case "$(cat "$bk/$unit.enabled")" in
      enabled) systemctl enable "$unit" || failed=1 ;;
      enabled-runtime) systemctl enable --runtime "$unit" || failed=1 ;;
    esac
  done
  [ "$failed" -eq 0 ] || return 1

  # A legacy firewall unit may load rules on start. Start it with the tunnels stopped, then
  # restore the exact kernel preimage in one transaction before starting any traffic service.
  if [ -f "$bk/ip-browser-hop-ports.service.active" ]; then
    systemctl start ip-browser-hop-ports.service || return 1
  fi
  restore_exit_rules "$bk/nft" || return 1
  for unit in "${install_units[@]}"; do
    if [ "$unit" = ip-browser-hop-ports.service ] || [ ! -f "$bk/$unit.active" ]; then
      continue
    fi
    [ -s "$bk/nft" ] || return 1
    systemctl start "$unit" || failed=1
  done
  if [ ! -f "$bk/user" ] && getent passwd ipbrowser >/dev/null; then userdel ipbrowser || failed=1; fi
  return "$failed"
}

finish_install() {
  local code=$1 restored=0
  trap - EXIT
  [ -z "$APT_ARCHIVE" ] || rm -rf -- "$APT_ARCHIVE"
  trap '' HUP INT TERM PIPE
  if [ "${install_snapshot_ready:-0}" = 1 ] && [ "${install_committed:-0}" != 1 ]; then
    if [ "$code" -eq 0 ]; then code=1; fi
    # SSH may have closed both streams. Restore against a private local log.
    if rollback_install "$install_backup" > "$install_backup/rollback.log" 2>&1; then
      restored=1
    else
      warn install_rollback_failed "previous state is in $install_backup" || true
      exit "$code"
    fi
  fi
  rm -rf -- "$install_backup"
  if [ "$restored" = 1 ]; then warn install_restored "previous IP Browser state restored" || true; fi
  exit "$code"
}

# Readers take the same lock in shared mode and never migrate live state.
case "$VERB" in
  install|add-device|revoke-device|uninstall) acquire_lock -x ;;
  status|list-devices) acquire_lock -s ;;
esac

case "$VERB" in
  install)
    # Schema is the on-disk compatibility contract. Never overwrite a newer layout.
    current_schema=$(cat "$ETC/schema" 2>/dev/null || echo 1)
    case "$current_schema" in 1|2) ;; *) fail schema "unsupported server schema" ;; esac
    [ ! -f "$ETC/ip" ] && IS_FRESH=1
    [ -n "$DEVICE" ] || DEVICE="phone-$(rand 4)"
    step 1 "Checking the server"; install_packages
    install_snapshot
    if [ "$IS_FRESH" = 0 ]; then migrate_legacy; fi
    step 2 "Preparing downloads"; install_binaries
    step 3 "Creating keys"; ensure_secrets
    # only a choice is saved: a server left on the default has no file, as before DNS modes existed
    if [ -n "$INSTALL_DNS" ]; then
      printf '%s\n' "$INSTALL_DNS" > "$ETC/dns-mode" || fail resolver "could not save the resolver mode"
    fi
    if [ "$(saved_dns_mode)" = local ]; then
      step 3 "Installing the server's own resolver (Unbound)"; ensure_resolver "$install_backup/resolver-added"
    fi
    decide_source || fail no_ipv4 "could not save the local source for the exit"
    step 4 "Adding this device"; add_device_files "$DEVICE"
    step 5 "Writing the configuration"; write_configs || fail core "invalid server configuration"; write_units
    step 6 "Opening UDP 443 and the hop range"; write_firewall
    step 7 "Starting the tunnel"; restart_all
    if [ "$WEB_PORTS_BUSY" = 0 ]; then step 8 "Getting a certificate"; fi
    if [ "$WEB_PORTS_BUSY" = 0 ] && xhttp_ready 60 "$DEVICE"; then touch "$ETC/xhttp-ok"
    else
      # Keep existing clients online. Roll back this installation
      # through finish_install if an existing XHTTP endpoint cannot be verified.
      if [ -f "$ETC/xhttp-ok" ]; then
        fail xhttp_unavailable "XHTTP check failed, restoring the previous installation"
      elif [ "$WEB_PORTS_BUSY" = 0 ]; then
        warn no_certificate "Could not verify the TCP connection or obtain its certificate"
      fi
      rm -f "$ETC/xhttp-ok"
      systemctl disable --now ip-browser-web >/dev/null 2>&1 || true
      close_port 443/tcp; close_port 80/tcp
    fi
    WEB_DECIDED=1
    step 9 "Protecting SSH against password guessing, turning on security updates"; protect_server "$install_backup"
    install_manager
    authorize_key
    retire_previous
    reconcile_keys
    # Leaving DNS mode «local»: the resolver goes only now, when nothing uses it any more.
    if [ "$(saved_dns_mode)" != local ] && { [ -e "/etc/systemd/system/$DNS_UNIT" ] || [ -e "$DNS_CONF" ] || [ -e "$DNS_ADDED" ]; }; then
      remove_resolver
    fi
    step 10 "Done"
    result "{\"ip\":$(jstr "$(cat "$ETC/ip")"),\"device\":$(jstr "$DEVICE"),\"xhttp\":$([ -f "$ETC/xhttp-ok" ] && echo true || echo false),\"links\":$(links_for "$DEVICE")}"
    if [ -z "$PUBKEY" ]; then print_key "$DEVICE"; fi
    install_committed=1
    ;;
  add-device)
    [ -n "$DEVICE" ] || fail device "--device required"
    valid_name "$DEVICE" || fail device "$DEVICE"
    for existing in "$ETC/devices/$DEVICE.hy" "$ETC/devices/$DEVICE.id"; do
      if [ -e "$existing" ] || [ -L "$existing" ]; then fail device_exists "$DEVICE"; fi
    done
    migrate_legacy
    bk=$(tx_snapshot) || fail core "could not save the previous configuration"
    if ! decide_source; then rm -rf "$bk"; fail no_ipv4 "could not save the local source for the exit"; fi
    add_device_files "$DEVICE"
    if ! write_configs || ! write_nft || ! restart_all_tx; then
      tx_rollback "$bk" || fail core "rollback failed; previous state is in $bk"
      fail core "failed to apply configuration for device $DEVICE; previous configuration restored"
    fi
    rm -rf "$bk"
    reconcile_keys
    result "{\"ip\":$(jstr "$(cat "$ETC/ip")"),\"device\":$(jstr "$DEVICE"),\"links\":$(links_for "$DEVICE")}"
    ;;
  list-devices)
    list=""; for f in "$ETC"/devices/*.hy; do [ -e "$f" ] && list="$list$(jstr "$(basename "$f" .hy)"),"; done
    result "{\"devices\":[${list%,}]}"
    ;;
  revoke-device)
    valid_name "$DEVICE" || fail device "$DEVICE"
    [ -f "$ETC/devices/$DEVICE.hy" ] || fail no_device "$DEVICE"
    count=0; for f in "$ETC"/devices/*.hy; do if [ -e "$f" ]; then count=$((count + 1)); fi; done
    # Without any device the tunnel has no user and cannot run: removing the last one is uninstall.
    [ "$count" -gt 1 ] || fail last_device "$DEVICE is the only device; to remove everything run: sudo $MANAGE uninstall"
    migrate_legacy
    bk=$(tx_snapshot) || fail core "could not save the previous configuration"
    if ! decide_source; then rm -rf "$bk"; fail no_ipv4 "could not save the local source for the exit"; fi
    rm -f "$ETC/devices/$DEVICE".*
    if ! write_configs || ! write_nft || ! restart_all_tx; then
      tx_rollback "$bk" || fail core "rollback failed; previous state is in $bk"
      fail core "failed to apply configuration after revoking $DEVICE; previous configuration restored"
    fi
    rm -rf "$bk"
    reconcile_keys
    result "{\"revoked\":$(jstr "$DEVICE")}"
    ;;
  status)
    dns=$(saved_dns_mode 2>/dev/null || echo invalid); resolver=none
    if [ "$dns" = local ]; then
      resolver=$(systemctl is-active "$DNS_UNIT" 2>/dev/null || true)
      if [ "$resolver" = active ] && ! resolver_ready; then resolver=not-listening; fi
    fi
    guard=$(cat "$ETC/guard" 2>/dev/null || echo none)
    if [ "$guard" = fail2ban ] && ! systemctl is-active --quiet fail2ban.service; then guard=fail2ban-inactive; fi
    result "{\"ip\":$(jstr "$(cat "$ETC/ip" 2>/dev/null)"),\"guard\":$(jstr "$guard"),\"updates\":$(jstr "$(cat "$ETC/updates" 2>/dev/null || echo none)"),\"hop\":\"$(systemctl is-active ip-browser-hop)\",\"xray\":\"$(systemctl is-active ip-browser-xray)\",\"web\":\"$(systemctl is-active ip-browser-web)\",\"dns\":$(jstr "$dns"),\"resolver\":$(jstr "$resolver"),\"versions\":$(jstr "$(cat "$LIB/versions" 2>/dev/null)")}"
    ;;
  uninstall)
    migrate_legacy
    users=$(admin_users)
    kept=""
    while read -r r; do kept="$kept$(jstr "ufw allow $r"),"; done < <(cat "$ETC/kept.ufw" 2>/dev/null)
    while read -r r; do kept="$kept$(jstr "firewall-cmd --add-port=$r"),"; done < <(cat "$ETC/kept.firewalld" 2>/dev/null)
    # On Ubuntu a missing optional DNS unit can abort the entire disable --now
    # operation. Keep the files until every installed service is actually stopped.
    for unit in "${install_units[@]}"; do
      state=$(systemctl show -p ActiveState --value "$unit") || fail uninstall "cannot inspect $unit"
      case "$state" in
        inactive|failed) ;;
        *) systemctl stop "$unit" || fail uninstall "cannot stop $unit" ;;
      esac
      if [ -f "/etc/systemd/system/$unit" ]; then
        systemctl disable "$unit" >/dev/null 2>&1 || fail uninstall "cannot disable $unit"
      fi
      state=$(systemctl show -p ActiveState --value "$unit") || fail uninstall "cannot verify $unit"
      case "$state" in inactive|failed) ;; *) fail uninstall "$unit is still running" ;; esac
    done
    for unit in "${install_units[@]}"; do rm -f -- "/etc/systemd/system/$unit"; done
    systemctl daemon-reload
    # the local resolver: its files and exactly what was added for it
    rm -f "$DNS_CONF"; rm -rf "$DNS_DIR"
    undo_added "$DNS_ADDED" || warn resolver_cleanup "some of what was added for the local resolver stays: $(tr '\n' ' ' < "$DNS_ADDED")"
    nft delete table inet ip_browser 2>/dev/null || true
    # the server's protection: exactly what was added for it (an administrator's own stays)
    undo_added "$GUARD_ADDED" || warn guard_cleanup "some of what was added to protect SSH stays: $(tr '\n' ' ' < "$GUARD_ADDED")"
    undo_added "$UPDATES_ADDED" || warn updates_cleanup "some of what was added for security updates stays: $(tr '\n' ' ' < "$UPDATES_ADDED")"
    # exactly the firewall openings and management keys this installer added
    while read -r r; do close_port "$r"; done < <(cat "$ETC/added.ufw" 2>/dev/null)
    while read -r r; do close_port "$(printf '%s' "$r" | tr '-' ':')"; done < <(cat "$ETC/added.firewalld" 2>/dev/null)
    # every key of the app carries the comment «ip-browser[:<device>]»
    for u in $users; do
      h=$(getent passwd "$u" | cut -d: -f6)
      f=$h/.ssh/authorized_keys
      if [ -f "$f" ] && [ ! -L "$h/.ssh" ] && [ ! -L "$f" ]; then
        ak_tmp=$(umask 077 && mktemp /run/.ipb-ak.XXXXXX)
        sed -e '/ ip-browser$/d' -e '/ ip-browser:[a-z0-9-]*$/d' "$f" > "$ak_tmp"
        if ! cmp -s "$f" "$ak_tmp"; then write_user_authorized_keys "$u" "$ak_tmp"; fi
        rm -f "$ak_tmp"
      fi
    done
    rm -f "$SUDOERS" "$MANAGE"
    rm -rf "$ETC" "$LIB" /var/lib/ip-browser
    if getent passwd ipbrowser >/dev/null; then userdel ipbrowser || fail uninstall "cannot remove service account"; fi
    if [ -n "$kept" ]; then
      echo "Left as they were (they may be yours, remove them if not): $(echo "${kept%,}" | tr -d '"' | sed 's/,/; /g')"
    fi
    result "{\"uninstalled\":true,\"kept\":[${kept%,}]}"
    ;;
  *) fail verb "$VERB" ;;
esac
