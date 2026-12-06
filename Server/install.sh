#!/usr/bin/env bash
# IP Browser server installer. The app copies it to the server and runs it as root (directly
# or through sudo):
#   bash install.sh install --device <name> --pubkey '<ssh-ed25519 ...>' [--endpoint <address>]
# and keeps a root-owned copy for later management through ONE command, which is all the
# app's own SSH key may run (a forced command; a sudo user gets a sudoers rule for it alone):
#   /usr/local/sbin/ip-browser-manage add-device --device <name> | list-devices | revoke-device --device <name> | status | uninstall
# A reinstall from the same phone names the device it replaces: --retire-device <its old name>.
# By hand from a console: curl -fsSL <url>/install.sh | sudo bash -s -- install
# Debian 11+ / Ubuntu 20.04+, x86_64 or aarch64, systemd. Idempotent: running install
# again keeps the server's keys and only adds the device.
#
# What it builds (one server = one exit IPv4):
#   HOP   = Hysteria 2 (apernet, MIT) + Salamander obfuscation on UDP 443, UDP 20000-29999
#           hop to it; self-signed certificate, pinned by the client.
#   XHTTP = VLESS Encryption (ML-KEM-768) over XHTTP (Xray-core, MPL-2.0) behind a real
#           website on TCP 443 (Caddy, Apache-2.0, Let's Encrypt IP certificate). Optional:
#           if the certificate cannot be issued, the server offers HOP only.
# Both exit through IPv4 only; private, reserved and local destinations and SMTP are refused.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C

VERB=${1:-install}; [ $# -gt 0 ] && shift
DEVICE=""; PUBKEY=""; ENDPOINT=""; RETIRE_DEVICES=()
while [ $# -gt 0 ]; do
  case "$1" in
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
TOTAL=9
WEB_PORTS_BUSY=0
IS_FRESH=0
step()   { echo "@@step $1 $TOTAL $2"; [ -t 1 ] || true; }
# fail <code> <detail>: the app shows its own words for <code>; a person at a console reads the detail.
fail()   { local code=$1; shift; echo "@@error $code $*"; echo "ERROR [$code]: $*" >&2; exit 1; }
warn()   { echo "@@warn $*"; }
result() { echo "@@result $1"; }
rand()   { head -c 64 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-"$1"; }
jstr()   { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }
valid_name() { printf '%s' "$1" | grep -Eq '^[a-z0-9][a-z0-9-]{0,31}$'; }
unit_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null | grep -E '^[1-9][0-9]*$' || true; }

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

fetch() { # url sha256 destination
  local tmp; tmp=$(mktemp)
  curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp" "$1" || { rm -f "$tmp"; fail download "$1"; }
  echo "$2  $tmp" | sha256sum -c --quiet - || { rm -f "$tmp"; fail checksum "$1"; }
  mv "$tmp" "$3"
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
  local out
  for _ in 1 2; do
    if out=$(apt-get -o DPkg::Lock::Timeout=300 update -qq 2>&1) && out=$(apt-get -o DPkg::Lock::Timeout=300 install -y -qq curl ca-certificates openssl nftables unzip psmisc iproute2 qrencode 2>&1); then
      out=""; break
    fi
    repair_dpkg
    apt-get -f install -y -qq >/dev/null 2>&1 || true
    sleep 5
  done
  [ -z "$out" ] || fail apt "$(printf '%s' "$out" | grep -E '^(E|W):' | tail -2 | tr '\n' ' ')"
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
    warn web_ports_busy "TCP 80/443 used by: $(printf '%s' "$tcp" | grep -o 'users:(("[^"]*' | cut -d'"' -f2) - XHTTP is skipped"
    WEB_PORTS_BUSY=1
  else
    WEB_PORTS_BUSY=0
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
    fetch "https://github.com/apernet/hysteria/releases/download/app/$HY_VER/hysteria-linux-$a" "$HY_SHA" "$LIB/hysteria"
    fetch "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VER/$XR_ZIP" "$XR_SHA" "$LIB/xray.zip"
    unzip -o -q "$LIB/xray.zip" xray -d "$LIB" && rm -f "$LIB/xray.zip"
    fetch "https://github.com/caddyserver/caddy/releases/download/v$CADDY_VER/caddy_${CADDY_VER}_linux_$a.tar.gz" "$CA_SHA" "$LIB/caddy.tgz"
    tar -xzf "$LIB/caddy.tgz" -C "$LIB" caddy && rm -f "$LIB/caddy.tgz"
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
  chown root:root /var/lib/ip-browser "$SITE"; chmod 755 /var/lib/ip-browser "$SITE"
  find "$SITE" -type f -exec chown root:root {} + -exec chmod 644 {} +
  chown -R ipbrowser:ipbrowser /var/lib/ip-browser/caddy; chmod 700 /var/lib/ip-browser/caddy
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
resolver:
  type: https
  https:
    addr: 1.1.1.1:443
    sni: cloudflare-dns.com
    timeout: 6s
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
  "outbounds": [{"tag": "v4", "protocol": "freedom", "sendThrough": "$src", "settings": {"domainStrategy": "UseIPv4"}},
                {"tag": "block", "protocol": "blackhole"}],
  "dns": {"servers": ["https+local://1.1.1.1/dns-query"], "queryStrategy": "UseIPv4"},
  "routing": {"domainStrategy": "IPIfNonMatch", "rules": [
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
EOF
  if [ -x "$LIB/xray" ] && ! "$LIB/xray" run -test -c "$xr_tmp" >/dev/null 2>&1; then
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

tx_snapshot() {
  local bk f
  bk=$(mktemp -d /run/ip-browser-tx.XXXXXX) || return 1
  if ! cp -a "$ETC/devices" "$bk/devices"; then rm -rf "$bk"; return 1; fi
  for f in hysteria.yaml xray.json Caddyfile hop.nft src; do
    if [ -f "$ETC/$f" ] && ! cp -a "$ETC/$f" "$bk/$f"; then rm -rf "$bk"; return 1; fi
  done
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
  fix_permissions || return 1
  restart_all_tx || return 1
  rm -rf "$bk"
}

write_units() {
  cat > /etc/systemd/system/ip-browser-hop.service <<EOF
[Unit]
Description=IP Browser HOP (Hysteria 2 + Salamander)
After=network-online.target ip-browser-hop-ports.service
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
After=network-online.target ip-browser-hop-ports.service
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
            gone=$((gone + 1))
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
install_units=(ip-browser-hop.service ip-browser-xray.service ip-browser-web.service ip-browser-hop-ports.service)
install_ports=(443/udp 20000:29999/udp 443/tcp 80/tcp)

install_paths() {
  printf '%s\n' "$ETC" "$LIB" /var/lib/ip-browser "$MANAGE" "$SUDOERS"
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
    [ ! -f "$ETC/ip" ] && IS_FRESH=1
    [ -n "$DEVICE" ] || DEVICE="phone-$(rand 4)"
    step 1 "Checking the server"; install_packages
    install_snapshot
    if [ "$IS_FRESH" = 0 ]; then migrate_legacy; fi
    step 2 "Downloading Hysteria $HY_VER, Xray $XRAY_VER, Caddy $CADDY_VER (checksums pinned)"; install_binaries
    step 3 "Creating keys"; ensure_secrets
    decide_source || fail no_ipv4 "could not save the local source for the exit"
    step 4 "Adding this device"; add_device_files "$DEVICE"
    step 5 "Writing the configuration"; write_configs || fail core "invalid server configuration"; write_units
    step 6 "Opening UDP 443 and the hop range"; write_firewall
    step 7 "Starting the tunnel"; restart_all
    step 8 "Getting a certificate for the website front (up to 60 s)"
    if [ "$WEB_PORTS_BUSY" = 0 ] && xhttp_ready 60 "$DEVICE"; then touch "$ETC/xhttp-ok"
    else
      if [ -f "$ETC/xhttp-ok" ]; then
        warn xhttp_unavailable "XHTTP is unavailable, the verified HOP route remains"
      elif [ "$WEB_PORTS_BUSY" = 0 ]; then
        warn no_certificate "Let's Encrypt gave no certificate for $(cat "$ETC/endpoint") (TCP 80 closed by the provider or NAT) - XHTTP is skipped"
      fi
      rm -f "$ETC/xhttp-ok"
      systemctl disable --now ip-browser-web >/dev/null 2>&1 || true
      close_port 443/tcp; close_port 80/tcp
    fi
    WEB_DECIDED=1
    install_manager
    authorize_key
    retire_previous
    reconcile_keys
    step 9 "Done"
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
    result "{\"ip\":$(jstr "$(cat "$ETC/ip" 2>/dev/null)"),\"hop\":\"$(systemctl is-active ip-browser-hop)\",\"xray\":\"$(systemctl is-active ip-browser-xray)\",\"web\":\"$(systemctl is-active ip-browser-web)\",\"versions\":$(jstr "$(cat "$LIB/versions" 2>/dev/null)")}"
    ;;
  uninstall)
    migrate_legacy
    users=$(admin_users)
    kept=""
    while read -r r; do kept="$kept$(jstr "ufw allow $r"),"; done < <(cat "$ETC/kept.ufw" 2>/dev/null)
    while read -r r; do kept="$kept$(jstr "firewall-cmd --add-port=$r"),"; done < <(cat "$ETC/kept.firewalld" 2>/dev/null)
    systemctl disable --now ip-browser-hop ip-browser-xray ip-browser-web ip-browser-hop-ports >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/ip-browser-*.service; systemctl daemon-reload
    nft delete table inet ip_browser 2>/dev/null || true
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
    userdel ipbrowser 2>/dev/null || true
    if [ -n "$kept" ]; then
      echo "Left as they were (they may be yours, remove them if not): $(echo "${kept%,}" | tr -d '"' | sed 's/,/; /g')"
    fi
    result "{\"uninstalled\":true,\"kept\":[${kept%,}]}"
    ;;
  *) fail verb "$VERB" ;;
esac
