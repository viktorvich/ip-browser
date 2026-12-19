#!/bin/bash
# The installer's whole life on a clean, disposable Debian/Ubuntu machine (run as root, it changes
# the machine: use a throwaway VM; tools/vm-test.sh runs it in a local KVM guest):
#   lifecycle.sh fresh   <install.sh>              installed by root, then managed with the app's key
#   lifecycle.sh upgrade <install.sh> <old.sh>     two phones installed with an older installer, then one
#                                                  phone installs again with this one, as an ordinary sudo
#                                                  user with a password
# DNS: an install without --dns keeps the host's resolver (mode system: no mode file, no resolver, the units
# and the host as before). install --dns local adds the server's own resolver: names leave only from the
# exit address and never through the host's resolver, also when it is slow or stopped, and device changes
# keep it; install --dns system takes it away without a trace, install --dns doh asks Cloudflare only, and
# uninstall from mode local leaves the host as it was.
# After every step it checks the rule for the app's management keys: each one belongs to a device that
# exists on the server and runs only the management command. Prints CHECK lines; no secret is printed.
# shellcheck disable=SC2012,SC2015,SC2016  # a test: single quotes are for the guest shell
set -u
MODE=$1; NEW=$2; OLD=${3:-}
say() { echo "CHECK $*"; }
# expect <what> <command...>: a condition the server must meet; every failed one fails the run.
FAILS=0
expect() { local what=$1; shift; if "$@"; then say "ok: $what"; else say "FAIL: $what"; FAILS=$((FAILS + 1)); fi; }
is() { [ "$1" = "$2" ]; }
export DEBIAN_FRONTEND=noninteractive
. /etc/os-release; say "OS $PRETTY_NAME, scenario $MODE"
# test_apt <package...>: the test's own packages. On a release whose mirrors answer 404 (Debian 11 after
# its LTS) they come from the distribution's archive, as install.sh takes its own (release_archive).
# A fresh image installs its own updates at first boot: apt waits for dpkg instead of failing at once.
test_apt() {
  local try out
  for try in 1 2 3; do
    out=$(apt-get -qq -o DPkg::Lock::Timeout=900 install -y "$@" 2>&1) && return 0
    say "test packages, try $try: $(printf '%s' "$out" | grep -E '^(E|W):' | tail -2 | tr '\n' ' ')"
    sleep 20; apt_update
  done
  local d=/run/ipb-test-apt
  mkdir -p "$d/parts" "$d/lists/partial"
  case "$ID" in
    debian) printf '%s\n' "deb http://archive.debian.org/debian $VERSION_CODENAME main" \
              "deb http://archive.debian.org/debian-security $VERSION_CODENAME-security main" ;;
    ubuntu) printf '%s\n' "deb http://old-releases.ubuntu.com/ubuntu $VERSION_CODENAME main universe" \
              "deb http://old-releases.ubuntu.com/ubuntu $VERSION_CODENAME-security main universe" ;;
  esac > "$d/sources.list"
  local o=(-o Dir::Etc::SourceList="$d/sources.list" -o Dir::Etc::SourceParts="$d/parts"
           -o Dir::State::Lists="$d/lists" -o Acquire::Check-Valid-Until=false -o DPkg::Lock::Timeout=900)
  apt-get -qq "${o[@]}" update >/dev/null 2>&1; apt-get -qq "${o[@]}" install -y "$@" >/dev/null 2>&1
  local rc=$?; rm -rf "$d"; say "test packages from the distribution's archive: rc=$rc"; return $rc
}
# the image refreshes its own package lists at first boot (apt-daily): lists come once apt may write them
apt_update() {
  local try out
  for try in $(seq 1 60); do
    # apt-get update ends with 0 even when every fetch failed (W: lines): the lists themselves must be there
    out=$(apt-get -qq -o DPkg::Lock::Timeout=900 update 2>&1) && ! grep -q '^W: Failed to fetch' <<< "$out" \
      && ls /var/lib/apt/lists/*_Packages* >/dev/null 2>&1 && return 0
    [ $((try % 6)) != 1 ] || say "package lists not yet (try $try): $(printf '%s' "$out" | grep -E '^(E|W):' | tail -1 | cut -c1-200)"
    sleep 10
  done
  return 1
}
apt_update; test_apt ufw sudo curl openssh-server
# the test's own tools, and the installer's own base packages (it leaves those in place on uninstall)
test_apt bind9-dnsutils tcpdump ca-certificates openssl nftables unzip psmisc iproute2 qrencode sshpass
# a hoster's usual SSH: root logs in with a password (the installer never changes how one logs in)
printf 'PasswordAuthentication yes\nPermitRootLogin yes\n' > /etc/ssh/sshd_config.d/00-ipb-test.conf
echo "root:$(openssl rand -hex 12)" | chpasswd
systemctl enable --now ssh >/dev/null 2>&1
# the administrator's own rules before IP Browser: SSH, and a website on 443/tcp
ufw allow 22/tcp >/dev/null; ufw allow 443/tcp >/dev/null; ufw --force enable >/dev/null
BEFORE=$(ufw show added | sort)
# TCP 80 taken by another program: the server offers HOP only (no certificate)
python3 -m http.server 80 --bind 127.0.0.1 >/dev/null 2>&1 &
sleep 1

for k in old other new; do ssh-keygen -q -t ed25519 -N '' -f "/root/$k" -C ip-browser; done
blob() { cut -d' ' -f2 "/root/$1.pub"; }

# What the server's own resolver may change on a host, recorded before IP Browser and compared after
# (what the server's protection added while installed is compared by guard_state).
host_state() {
  echo "packages: $(dpkg-query -W -f='${Status} ${Package}\n' | awk '$3 == "installed" {print $4}' | grep -vxF -f <(sed -n 's/^pkg //p' /etc/ip-browser/added.guard /etc/ip-browser/added.updates 2>/dev/null) | sort | tr '\n' ' ')"
  # ipbrowser is the server's own account; admin1 is this test's sudo user of the upgrade scenario, made after the first snapshot
  echo "accounts: $(getent passwd | cut -d: -f1 | grep -vx -e ipbrowser -e admin1 | sort | tr '\n' ' ')"
  echo "groups: $(getent group | cut -d: -f1 | grep -vx -e ipbrowser -e admin1 | sort | tr '\n' ' ')"
  echo "units: $(find /etc/systemd/system -name 'unbound*' -o -name 'ip-browser-dns*' | sort | tr '\n' ' ')"
  echo "unbound files: $(ls -A /etc/unbound /var/lib/unbound 2>/dev/null | tr '\n' ' ')"
  echo "resolv.conf: $(readlink -f /etc/resolv.conf) $(sha256sum < /etc/resolv.conf | cut -c1-16)"
  echo "port 53 and the resolver port: $(ss -Htuln '( sport = :53 or sport = :5335 )' | awk '{print $1, $5}' | sort -u | tr '\n' ' ')"
}
same_host() { # <label>: the host state equals the one before IP Browser
  local now; now=$(host_state)
  if [ "$now" = "$HOST_BEFORE" ]; then return 0; fi
  say "$1 differs: $(diff <(echo "$HOST_BEFORE" | tr ' ' '\n') <(echo "$now" | tr ' ' '\n') | grep '^[<>]' | tr '\n' ' ')"
  return 1
}
HOST_BEFORE=$(host_state)
# What the server's protection may change on a host.
guard_state() {
  echo "packages: $(dpkg-query -W -f='${Status} ${Package}\n' | awk '$3 == "installed" {print $4}' | sort | tr '\n' ' ')"
  echo "fail2ban: $(systemctl is-enabled fail2ban 2>/dev/null || echo none)/$(systemctl is-active fail2ban 2>/dev/null) dir: $(test -d /etc/fail2ban && echo yes || echo no) jail.d: $(ls -A /etc/fail2ban/jail.d 2>/dev/null | tr '\n' ' ')"
  echo "apt.conf.d: $(ls -A /etc/apt/apt.conf.d | tr '\n' ' ')"
  echo "periodic: $(apt-config dump | grep -E '^APT::Periodic::(Unattended-Upgrade|Update-Package-Lists) ' | tr '\n' ' ')"
  echo "timers: $(systemctl is-enabled apt-daily.timer apt-daily-upgrade.timer 2>/dev/null | tr '\n' ' ')"
  echo "ban tables: $(nft list tables | grep -c f2b)"
}
same_guard() { # <label>: what the protection may change equals the state before IP Browser
  local now; now=$(guard_state)
  if [ "$now" = "$GUARD_BEFORE" ]; then return 0; fi
  say "$1 differs: $(diff <(echo "$GUARD_BEFORE" | tr ' ' '\n') <(echo "$now" | tr ' ' '\n') | grep '^[<>]' | tr '\n' ' ')"
  return 1
}
GUARD_BEFORE=$(guard_state)
say "before IP Browser: fail2ban $(systemctl is-active fail2ban 2>/dev/null), unattended-upgrades $(dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | awk '{print $3}'), $(apt-config dump | grep -E '^APT::Periodic::Unattended-Upgrade ' || echo 'APT::Periodic::Unattended-Upgrade unset')"
EXT_IF=$(ip -4 route show default | awk '{print $5; exit}')
# the host's own resolvers, which DNS mode «local» never asks
HOST_DNS=$( { awk '/^nameserver/ {print $2}' /etc/resolv.conf; awk '/^nameserver/ {print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null; } | sort -u | tr '\n' ' ')
rand() { head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
# dns_capture <label> <name> <command...>: the queries for one new name on the outside interface while
# «<command...> <name>» runs. Prints «<queries> from-exit:<n> to-host-resolver:<n>».
dns_capture() {
  local f=/root/dns-$1.txt name=$2 tp q from_exit host_q d; shift 2
  tcpdump -n -l -i "$EXT_IF" 'dst port 53' > "$f" 2>/dev/null &
  tp=$!; sleep 1
  "$@" "$name" >/dev/null 2>&1; sleep 2
  kill "$tp" 2>/dev/null; wait "$tp" 2>/dev/null
  grep -F "? $name. " "$f" > "$f.name"
  q=$(wc -l < "$f.name")
  from_exit=$(awk '$2 == "IP" {print $3}' "$f.name" | sed 's/\.[0-9]*$//' | grep -cxF "$(cat /etc/ip-browser/src)")
  host_q=0; for d in $HOST_DNS; do host_q=$((host_q + $(awk '$2 == "IP" {print $5}' "$f.name" | grep -c "^${d//./\\.}\.53:"))); done
  echo "$q from-exit:$from_exit to-host-resolver:$host_q"
}
local_ok() { # <capture result>: queries left, all from the exit address, none to the host's resolver
  local q=${1%% *}; [ "$q" -gt 0 ] && [ "$1" = "$q from-exit:$q to-host-resolver:0" ]
}
# A name through a device's HOP tunnel: the server resolves it.
via_hop() { # <device> <name>
  cat > /root/hy-dns.yaml <<HY
server: $(cat /etc/ip-browser/src):443
auth: $1:$(cat "/etc/ip-browser/devices/$1.hy")
tls:
  sni: $(cat /etc/ip-browser/sni)
  ca: /etc/ip-browser/hy.crt
obfs:
  type: salamander
  salamander:
    password: $(cat /etc/ip-browser/obfs)
socks5:
  listen: 127.0.0.1:10992
HY
  /usr/local/lib/ip-browser/hysteria client --disable-update-check -c /root/hy-dns.yaml >/dev/null 2>&1 &
  local hp=$!; sleep 2
  curl -s --max-time 20 --proxy "socks5h://127.0.0.1:10992" "http://$2/" >/dev/null 2>&1
  kill $hp 2>/dev/null; wait $hp 2>/dev/null; rm -f /root/hy-dns.yaml
}
# The same through the XHTTP core: a device's VLESS Encryption client straight to its local inbound.
via_xhttp() { # <device> <name or URL> -> prints what the URL returned
  cat > /root/xr-dns.json <<XR
{"log": {"loglevel": "none"},
 "inbounds": [{"listen": "127.0.0.1", "port": 10993, "protocol": "socks"}],
 "outbounds": [{"protocol": "vless",
   "settings": {"vnext": [{"address": "127.0.0.1", "port": 10443,
     "users": [{"id": "$(cat "/etc/ip-browser/devices/$1.id")", "encryption": "$(sed -n 2p /etc/ip-browser/vlessenc)"}]}]},
   "streamSettings": {"network": "xhttp", "xhttpSettings": {"path": "$(cat /etc/ip-browser/path)", "mode": "auto"}}}]}
XR
  /usr/local/lib/ip-browser/xray run -c /root/xr-dns.json >/dev/null 2>&1 &
  local xp=$!; sleep 2
  case "$2" in http*) curl -fsS --max-time 20 --proxy "socks5h://127.0.0.1:10993" "$2" 2>/dev/null | tr -d '\n' ;;
    *) curl -s --max-time 20 --proxy "socks5h://127.0.0.1:10993" "http://$2/" >/dev/null 2>&1 ;; esac
  kill $xp 2>/dev/null; wait $xp 2>/dev/null; rm -f /root/xr-dns.json
}
dns_pid() { systemctl show -p MainPID --value ip-browser-dns 2>/dev/null; }
r() { grep -E '^@@(result|error)' | head -1 | cut -c3-; }
ADMIN=root; HOME_A=/root
K=$HOME_A/.ssh/authorized_keys
# The rule, checked on the server's own files: app keys without their device, app keys that may run any command.
rule() {
  local f=$1 orphans=0 open=0 line dev
  while IFS= read -r line; do
    case "$line" in *" ip-browser"|*" ip-browser:"*) ;; *) continue ;; esac
    dev=${line##* ip-browser}; dev=${dev#:}
    if [ -z "$dev" ] || [ ! -f "/etc/ip-browser/devices/$dev.hy" ]; then orphans=$((orphans + 1)); fi
    case "$line" in 'restrict,command="/usr/local/sbin/ip-browser-manage --ssh" '*) ;; *) open=$((open + 1)) ;; esac
  done < "$f"
  echo "keys of no device: $orphans, keys that may run any command: $open"
}
# A device's tunnel: its own HOP credentials through the server to an HTTPS echo = the server's exit.
# Hysteria is bound to the exit source; a client on the server itself dials that address (phones dial
# any address of the server: the DNAT to it is in prerouting, which packets sent locally never pass).
tunnel() {
  local d=$1 seen=""
  cat > /root/hy.yaml <<HY
server: $(cat /etc/ip-browser/src):443
auth: $d:$(cat "/etc/ip-browser/devices/$d.hy")
tls:
  sni: $(cat /etc/ip-browser/sni)
  ca: /etc/ip-browser/hy.crt
obfs:
  type: salamander
  salamander:
    password: $(cat /etc/ip-browser/obfs)
socks5:
  listen: 127.0.0.1:10990
HY
  /usr/local/lib/ip-browser/hysteria client --disable-update-check -c /root/hy.yaml >/dev/null 2>&1 &
  local hp=$!
  for _ in $(seq 1 20); do
    seen=$(curl -fsS --max-time 6 --proxy socks5h://127.0.0.1:10990 https://checkip.amazonaws.com 2>/dev/null | tr -d '\n') && [ -n "$seen" ] && break
    sleep 1
  done
  kill $hp 2>/dev/null; rm -f /root/hy.yaml
  [ -n "$seen" ] && [ "$seen" = "$(cat /etc/ip-browser/ip)" ] && echo works || echo "does not work (saw: ${seen:-nothing})"
}

if [ "$MODE" = upgrade ]; then
  useradd -m -G sudo -s /bin/bash admin1; PW=$(openssl rand -hex 16); echo "admin1:$PW" | chpasswd
  ADMIN=admin1; HOME_A=/home/admin1; K=$HOME_A/.ssh/authorized_keys
  # what the app does: copy the script as the login user, run it as root from that file
  as_app() { # <script> <args...>
    local f; f=$(runuser -u admin1 -- sh -c 'umask 077; f=$(mktemp /tmp/ip-browser-install.XXXXXX) && cat > "$f" && echo "$f"' < "$1"); shift
    runuser -u admin1 -- sudo -k
    printf '%s\n' "$PW" | runuser -u admin1 -- sudo -S -p '' bash "$f" "$@"; local rc=$?
    rm -f "$f"; return $rc
  }
  as_app "$OLD" install --device phone-old --pubkey "$(cat /root/old.pub)" --endpoint 127.0.0.1 > /root/old1.log 2>&1 || { say "the first legacy install failed: $(grep -E '^@@(error|warn)' /root/old1.log | tail -2 | tr '\n' ' ' | cut -c1-300)"; exit 1; }
  as_app "$OLD" install --device phone-other --pubkey "$(cat /root/other.pub)" --endpoint 127.0.0.1 > /root/old2.log 2>&1 || { say "the second legacy install failed: $(grep -E '^@@(error|warn)' /root/old2.log | tail -2 | tr '\n' ' ' | cut -c1-300)"; exit 1; }
  other_key_expected=0
  if grep -qF "$(blob other) ip-browser:phone-other" "$K"; then other_key_expected=1; fi
  say "older installer: two phones installed, app keys: $(grep -c 'ip-browser' "$K")"
  as_app "$NEW" install --device phone-new --pubkey "$(cat /root/new.pub)" --endpoint 127.0.0.1 \
    --retire-device phone-old --retire-key "$(blob old)" > /root/install.log 2>&1
  RC=$?
else
  # a first install that fails late takes back the resolver it installed, packages and all
  bash "$NEW" install --dns local --device failed-first --pubkey malformed-fixture --endpoint 127.0.0.1 > /root/failed-first.log 2>&1
  say "failed first install (DNS mode local): rc=$?, $(grep -E '^@@(error|warn)' /root/failed-first.log | cut -d' ' -f1-2 | tr '\n' ' ')"
  expect "a failed first install leaves the host as it was" same_host "host after the failed first install"
  expect "a failed first install takes back the server's protection too" same_guard "protection after the failed first install"
  bash "$NEW" install --device phone-new --pubkey "$(cat /root/new.pub)" --endpoint 127.0.0.1 > /root/install.log 2>&1
  RC=$?
fi
say "install rc=$RC, warnings: $(grep '^@@warn' /root/install.log | cut -d' ' -f2 | tr '\n' ' ')"
expect "install succeeded" is "$RC" 0
[ "$RC" -eq 0 ] || exit 1
say "after install: $(rule "$K"); this phone's key: $(grep -cF "$(blob new) ip-browser:phone-new" "$K"); its replaced key: $(grep -cF "$(blob old)" "$K")"
expect "every app key belongs to a device and runs one command" is "$(rule "$K")" "keys of no device: 0, keys that may run any command: 0"
expect "this phone's key is there" is "$(grep -cF "$(blob new) ip-browser:phone-new" "$K")" 1
expect "the replaced key is gone" is "$(grep -cF "$(blob old)" "$K")" 0
# the phones dial 127.0.0.1 here and the server leaves from its public address: the cover site serves both
expect "the cover site serves the address phones dial and the exit" grep -q "^https://127.0.0.1, https://$(cat /etc/ip-browser/ip) {" /etc/ip-browser/Caddyfile

R=/usr/local/lib/ip-browser/install.sh
say "status: $(bash $R status | r)"
say "protection: $(bash $R status | grep -o '"guard":"[^"]*","updates":"[^"]*"'); sshd jail maxretry/findtime/bantime $(fail2ban-client get sshd maxretry 2>&1)/$(fail2ban-client get sshd findtime 2>&1)/$(fail2ban-client get sshd bantime 2>&1); ban action $(fail2ban-client get sshd actions 2>&1 | tail -1 | tr -d ' ')"
expect "SSH is guarded by fail2ban's sshd jail" grep -q '"guard":"fail2ban"' < <(bash $R status)
expect "5 failed logins within 10 minutes ban for 10 minutes" is "$(fail2ban-client get sshd maxretry)/$(fail2ban-client get sshd findtime)/$(fail2ban-client get sshd bantime)" 5/600/600
updates=$(bash $R status | grep -o '"updates":"[a-z]*"' | cut -d'"' -f4)
reboot=""; eval "$(apt-config shell reboot Unattended-Upgrade::Automatic-Reboot)"
say "security updates: $updates; $(apt-config dump | grep -E '^APT::Periodic::(Unattended-Upgrade|Update-Package-Lists) ' | tr '\n' ' ')automatic reboot: ${reboot:-unset}; timers $(systemctl is-enabled apt-daily.timer apt-daily-upgrade.timer | tr '\n' ' ')"
if grep -q '^@@warn release_archive' /root/install.log; then
  expect "a release without support: no updates to turn on, and the person is told" grep -q '^@@warn security_updates_ended' /root/install.log
else
  expect "security fixes install themselves" grep -qE '^(on|kept)$' <<< "$updates"
  expect "unattended-upgrades runs daily" grep -q '^APT::Periodic::Unattended-Upgrade "1";' < <(apt-config dump)
fi
expect "the server never restarts by itself for updates" test "$reboot" != true
expect "how one logs in is unchanged" is "$(sshd -T | grep -E '^(passwordauthentication|permitrootlogin) ' | tr '\n' ' ')" "permitrootlogin yes passwordauthentication yes "
# without --dns a server stays on the host's resolver, fresh or installed before DNS modes existed
units_dns() { cat /etc/systemd/system/ip-browser-hop.service /etc/systemd/system/ip-browser-xray.service | grep -c ip-browser-dns; }
say "default DNS: status $(bash $R status | grep -o '"dns":"[a-z]*","resolver":"[a-z-]*"'), mode file $(cat /etc/ip-browser/dns-mode 2>/dev/null || echo none), units naming the resolver: $(units_dns)"
expect "the install keeps the host's resolver by default" grep -q '"dns":"system","resolver":"none"' < <(bash $R status)
expect "by default no mode file is written and the units do not wait for a resolver" is "$(ls /etc/ip-browser/dns-mode 2>/dev/null | wc -l)/$(units_dns)" 0/0
expect "by default the cores use the host's resolver" is "$(grep -c '^resolver:' /etc/ip-browser/hysteria.yaml)/$(grep -c '"servers": \["localhost"\]' /etc/ip-browser/xray.json)" 0/1
expect "by default nothing of a resolver is added to the host" same_host "host after the default install"
def_dns=$(dns_capture default "ipb-$(rand).example.org" via_hop phone-new)
say "a new name through HOP by default: queries $def_dns"
expect "by default names go through the host's resolver" test "${def_dns##*to-host-resolver:}" -gt 0
if [ "$MODE" = fresh ]; then
  bash "$NEW" install --dns local --device phone-new --pubkey "$(cat /root/new.pub)" --endpoint 127.0.0.1 > /root/local1.log 2>&1
  say "install --dns local: rc=$?, warnings: $(grep '^@@warn' /root/local1.log | cut -d' ' -f2 | tr '\n' ' ')"
  expect "install --dns local sets DNS mode local, with a live resolver" grep -q '"dns":"local","resolver":"active"' < <(bash $R status)
  expect "in mode local the cores start after the resolver" is "$(units_dns)" 2
  say "resolver sockets: $(ss -Htulnp | grep '"unbound"' | awk '{print $1, $5}' | sort -u | tr '\n' ' ')"
  expect "the resolver listens on 127.0.0.1:5335 only" is "$(ss -Htulnp | grep '"unbound"' | awk '{print $5}' | sort -u)" 127.0.0.1:5335
  expect "the distribution's own unbound service stays off" is "$(systemctl is-active unbound 2>/dev/null)" inactive
  expect "the host's resolv.conf is untouched" grep -q "^resolv.conf: $(readlink -f /etc/resolv.conf) $(sha256sum < /etc/resolv.conf | cut -c1-16)$" <<< "$HOST_BEFORE"
  # a new resolver starts with an empty cache: the first answers wait for the root and the TLDs
  started=$SECONDS
  until dig +time=10 +tries=1 @127.0.0.1 -p 5335 . NS 2>/dev/null | grep -q 'status: NOERROR' || [ $((SECONDS - started)) -ge 90 ]; do sleep 1; done
  say "the first answer (root priming) after $((SECONDS - started)) s; from this guest straight to a root server: UDP $(dig +norec +time=3 +tries=1 @198.41.0.4 com. NS | grep -o 'status: [A-Z]*\|timed out' | head -1), TCP $(dig +tcp +norec +time=3 +tries=1 @198.41.0.4 com. NS | grep -o 'status: [A-Z]*\|timed out' | head -1)"
  say "the resolver answers: example.com A $(dig +short +time=5 @127.0.0.1 -p 5335 example.com A | head -1); signed isc.org flags: $(dig +dnssec +time=5 @127.0.0.1 -p 5335 isc.org SOA | grep -o 'flags:[a-z ]*;' | head -1); dnssec-failed.org: $(dig +time=5 @127.0.0.1 -p 5335 dnssec-failed.org A | grep -o 'status: [A-Z]*')"
  expect "the resolver answers" test -n "$(dig +short +time=5 @127.0.0.1 -p 5335 example.com A)"
  expect "the resolver validates DNSSEC (ad on a signed zone)" grep -q 'flags:.* ad' < <(dig +dnssec +time=5 @127.0.0.1 -p 5335 isc.org SOA)
  expect "the resolver refuses a broken signature" grep -q 'status: SERVFAIL' < <(dig +time=5 @127.0.0.1 -p 5335 dnssec-failed.org A)
  # a far server (primary host in Tashkent): a first lookup takes seconds and the cores ask once, so the resolver must
  # answer a slow recursion instead of dropping the reply (Unbound's discard-timeout). 200 ms more per packet gave
  # about 450 ms to a root server on a test machine (Tashkent: up to 500 ms): there www.bbc.co.uk got no answer in 40 s with
  # the default discard-timeout and one after 5.4 s without it.
  if tc qdisc add dev "$EXT_IF" root netem delay 200ms 2>/dev/null; then
    slow_t=$SECONDS; slow=$(dig +short +time=15 +tries=1 @127.0.0.1 -p 5335 www.bbc.co.uk A | grep -v '^;' | tail -1)
    slow_t=$((SECONDS - slow_t)); tc qdisc del dev "$EXT_IF" root
    say "a cold unsigned name behind 200 ms per packet: ${slow:-no answer} after ${slow_t} s, asked once"
    expect "a slow recursion still answers the first question" test -n "$slow"
  else
    expect "the guest can delay packets (tc netem) for the slow recursion check" false
  fi
  hop_dns=$(dns_capture hop "ipb-$(rand).example.com" via_hop phone-new)
  say "a new name through HOP: queries $hop_dns (exit $(cat /etc/ip-browser/src), host resolver $HOST_DNS)"
  expect "HOP names leave from the exit address, never through the host's resolver" local_ok "$hop_dns"
  xr_dns=$(dns_capture xhttp "ipb-$(rand).example.net" via_xhttp phone-new)
  say "a new name through the XHTTP core: queries $xr_dns; its exit: $(via_xhttp phone-new https://checkip.amazonaws.com)"
  expect "XHTTP names leave from the exit address, never through the host's resolver" local_ok "$xr_dns"
  expect "the XHTTP core still reaches websites" is "$(via_xhttp phone-new https://checkip.amazonaws.com)" "$(cat /etc/ip-browser/ip)"
  expect "a tunnel cannot reach the resolver itself" is "$(via_xhttp phone-new http://127.0.0.1:5335/ || true)" ""
  # the resolver down (stopped, not restarted): names fail, and none goes to the host's resolver instead
  systemctl stop ip-browser-dns
  down_hop=$(dns_capture down-hop "ipb-$(rand).example.com" via_hop phone-new)
  down_xr=$(dns_capture down-xhttp "ipb-$(rand).example.net" via_xhttp phone-new)
  say "with the resolver stopped: HOP queries $down_hop; XHTTP queries $down_xr"
  expect "with the resolver down no name goes through the host's resolver (HOP)" is "${down_hop##*to-host-resolver:}" 0
  expect "with the resolver down no name goes through the host's resolver (XHTTP)" is "${down_xr##*to-host-resolver:}" 0
  systemctl start ip-browser-dns
  DNS_PID=$(dns_pid)
fi

systemctl restart ssh; sleep 1
manage() { ssh -o LogLevel=ERROR -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/root/kh -i /root/new "$ADMIN@127.0.0.1" /usr/local/sbin/ip-browser-manage "$@"; }
say "devices: $(manage list-devices | r)"
expect "this phone manages the server" grep -q '^@@result {"devices"' < <(manage list-devices)
keys_stamp=$(stat -c '%i:%y' /etc/ip-browser/added.keys)
manage status >/dev/null
manage list-devices >/dev/null
expect "status and list leave device and key state untouched" is "$(stat -c '%i:%y' /etc/ip-browser/added.keys)" "$keys_stamp"

config_digest=$(sha256sum /etc/ip-browser/hysteria.yaml /etc/ip-browser/xray.json /etc/ip-browser/Caddyfile "$K")
ports_before_failure=$(ufw show added | sort)
# Invalid management input fails after the services have started and before new access is returned.
if [ "$MODE" = upgrade ]; then
  as_app "$NEW" install --device failed-setup --pubkey malformed-fixture --endpoint 127.0.0.1 > /root/rollback.log 2>&1
else
  bash "$NEW" install --device failed-setup --pubkey malformed-fixture --endpoint 127.0.0.1 > /root/rollback.log 2>&1
fi
rollback_rc=$?
expect "failed reinstall is refused" is "$rollback_rc" 1
expect "late install failure restores the preimage" grep -q '^@@warn install_restored' /root/rollback.log
expect "rollback restores active configs and management keys" is "$(sha256sum /etc/ip-browser/hysteria.yaml /etc/ip-browser/xray.json /etc/ip-browser/Caddyfile "$K")" "$config_digest"
expect "rollback restores firewall rules" is "$(ufw show added | sort)" "$ports_before_failure"
expect "failed device does not exist" test ! -e /etc/ip-browser/devices/failed-setup.hy
expect "working phone still has its tunnel after rollback" is "$(tunnel phone-new)" works
if [ "$MODE" = fresh ]; then
  expect "the resolver survives a refused reinstall" grep -q '"dns":"local","resolver":"active"' < <(bash $R status)
  DNS_PID=$(dns_pid)
fi

say "add a guest: $(manage add-device --device guest | r | cut -c1-40)…; revoke it: $(manage revoke-device --device guest | r)"
say "web front after add/revoke on a HOP-only server: $(systemctl is-active ip-browser-web)/$(systemctl is-enabled ip-browser-web 2>/dev/null)"
if [ "$MODE" = fresh ]; then
  say "after add/revoke: mode $(cat /etc/ip-browser/dns-mode), HOP resolver $(grep -A3 '^resolver:' /etc/ip-browser/hysteria.yaml | grep -o '127.0.0.1:[0-9]*'), resolver pid kept: $([ "$(dns_pid)" = "$DNS_PID" ] && echo yes || echo no)"
  expect "device changes keep DNS mode local" is "$(cat /etc/ip-browser/dns-mode)" local
  expect "device changes keep both cores on the local resolver" is "$(grep -c '127.0.0.1:5335' /etc/ip-browser/hysteria.yaml)/$(grep -c '"port": 5335' /etc/ip-browser/xray.json)" 1/1
  expect "device changes keep the resolver and its cache" is "$(dns_pid)" "$DNS_PID"
fi
say "the app key asks for a shell: $(ssh -o LogLevel=ERROR -o BatchMode=yes -o UserKnownHostsFile=/root/kh -i /root/new "$ADMIN@127.0.0.1" id 2>&1 | head -1)"
expect "the app key gets no shell" is "$(ssh -o LogLevel=ERROR -o BatchMode=yes -o UserKnownHostsFile=/root/kh -i /root/new "$ADMIN@127.0.0.1" id 2>&1 | grep -c 'uid=')" 0

# Password guessing from outside: a network namespace behind a veth pair, so the server sees 192.0.2.x.
# .10 guesses root's password, .11 is a phone managing the server with its key, .12 offers a key the server
# does not know.
ip netns add ipbatk; ip link add ipbv0 type veth peer name ipbv1; ip link set ipbv1 netns ipbatk
ip addr add 192.0.2.1/24 dev ipbv0; ip link set ipbv0 up
for a in 10 11 12; do ip -n ipbatk addr add "192.0.2.$a/24" dev ipbv1; done
ip -n ipbatk link set ipbv1 up; ip -n ipbatk link set lo up
DEV_LEFT=phone-new; ssh-keygen -q -t ed25519 -N '' -f /root/stranger -C stranger
guess() { ip netns exec ipbatk sshpass -p "wrong-$(rand)" ssh -b 192.0.2.10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o PubkeyAuthentication=no -o PreferredAuthentications=password -o NumberOfPasswordPrompts=1 -o ConnectTimeout=5 -o LogLevel=QUIET root@192.0.2.1 true; }
ssh_from() { # <source>: what SSH answers that address
  ip netns exec ipbatk python3 -c 'import socket,sys
s=socket.socket(); s.settimeout(5); s.bind((sys.argv[1], 0))
try:
    s.connect(("192.0.2.1", 22)); print("open" if s.recv(8).startswith(b"SSH-") else "no banner")
except Exception as e: print(type(e).__name__)' "$1"; }
banned() { fail2ban-client status sshd | grep -q "Banned IP list:.*$1\b"; }
ban_of() { python3 -c 'import sqlite3,sys
c=sqlite3.connect("/var/lib/fail2ban/fail2ban.sqlite3")
print(" ".join("%s s, ban %s" % r for r in c.execute("select bantime, bancount from bips where jail=? and ip=?", ("sshd", sys.argv[1]))))' "$1"; }
tunnel_from() { # <source>: a device's HOP tunnel dialled from that address
  local seen="" hp
  sed "s/^server: .*/server: 192.0.2.1:443/; s/127.0.0.1:10990/127.0.0.1:10991/" > /root/hy-atk.yaml <<HY
server: x
auth: $2:$(cat "/etc/ip-browser/devices/$2.hy")
tls:
  sni: $(cat /etc/ip-browser/sni)
  ca: /etc/ip-browser/hy.crt
obfs:
  type: salamander
  salamander:
    password: $(cat /etc/ip-browser/obfs)
socks5:
  listen: 127.0.0.1:10990
HY
  ip netns exec ipbatk /usr/local/lib/ip-browser/hysteria client --disable-update-check -c /root/hy-atk.yaml >/dev/null 2>&1 &
  hp=$!
  for _ in $(seq 1 15); do
    seen=$(ip netns exec ipbatk curl -fsS --max-time 6 --proxy socks5h://127.0.0.1:10991 https://checkip.amazonaws.com 2>/dev/null | tr -d '\n') && [ -n "$seen" ] && break
    sleep 1
  done
  kill $hp 2>/dev/null; rm -f /root/hy-atk.yaml
  [ -n "$seen" ] && [ "$seen" = "$(cat /etc/ip-browser/ip)" ] && echo works || echo "does not work (saw: ${seen:-nothing})"
}
key_ok=0
for _ in $(seq 1 8); do
  ip netns exec ipbatk ssh -b 192.0.2.11 -o LogLevel=ERROR -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -i /root/new "$ADMIN@192.0.2.1" /usr/local/sbin/ip-browser-manage list-devices 2>/dev/null | grep -q '^@@result' && key_ok=$((key_ok + 1))
done
for _ in $(seq 1 6); do
  ip netns exec ipbatk ssh -b 192.0.2.12 -o LogLevel=QUIET -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o IdentitiesOnly=yes -i /root/stranger "$ADMIN@192.0.2.1" true 2>/dev/null
done
for _ in 1 2 3 4; do guess; done
sleep 3
say "after 8 key logins from .11, 6 unknown keys from .12 and 4 wrong passwords from .10: banned $(fail2ban-client status sshd | sed -n 's/.*Banned IP list:\s*//p'); SSH answers .10 $(ssh_from 192.0.2.10), .11 $(ssh_from 192.0.2.11), .12 $(ssh_from 192.0.2.12)"
expect "4 wrong passwords do not ban yet" is "$(ssh_from 192.0.2.10)" open
expect "logins with the app's key never count" is "$key_ok/$(ssh_from 192.0.2.11)" 8/open
guess; for _ in $(seq 1 15); do banned 192.0.2.10 && break; sleep 1; done
say "after the 5th wrong password: SSH answers .10 $(ssh_from 192.0.2.10), .11 $(ssh_from 192.0.2.11); ban $(ban_of 192.0.2.10); the banned address's tunnel: $(tunnel_from 192.0.2.10 "$DEV_LEFT")"
expect "the 5th wrong password bans the address from SSH" is "$(ssh_from 192.0.2.10)" ConnectionRefusedError
expect "the first ban lasts 10 minutes" grep -q '^600 s' <<< "$(ban_of 192.0.2.10)"
expect "another address keeps SSH" is "$(ssh_from 192.0.2.11)" open
expect "the banned address keeps its tunnel" is "$(tunnel_from 192.0.2.10 "$DEV_LEFT")" works
# the ban runs out by itself: a manual unban would also wipe the address's history, and with it the longer repeat
t0=$(date +%s); for _ in $(seq 1 80); do banned 192.0.2.10 || break; sleep 10; done
say "the first ban ended after $(( $(date +%s) - t0 )) s more"
expect "the ban ends by itself and SSH answers again" is "$(ssh_from 192.0.2.10)" open
# an address banned before counts double (fail2ban's observer): the repeat comes sooner than 5 wrong passwords
for _ in 1 2 3 4 5; do banned 192.0.2.10 || guess; done
for _ in $(seq 1 15); do banned 192.0.2.10 && break; sleep 1; done
say "guessing again: SSH answers .10 $(ssh_from 192.0.2.10), ban $(ban_of 192.0.2.10)"
expect "a repeat within a day bans twice as long" grep -q '^1200 s' <<< "$(ban_of 192.0.2.10)"
fail2ban-client unban --all >/dev/null 2>&1 || fail2ban-client set sshd unbanip 192.0.2.10 >/dev/null 2>&1
ip netns del ipbatk; ip link del ipbv0 2>/dev/null

if [ "$MODE" = upgrade ]; then
  say "the other phone (installed with the older version): key $(grep -cF "$(blob other)" "$K"), tunnel $(tunnel phone-other)"
  expect "the other phone's key follows its device binding" is "$(grep -cF "$(blob other)" "$K")" "$other_key_expected"
  expect "the older phone's tunnel still works" is "$(tunnel phone-other)" works
  say "revoke the other phone: $(manage revoke-device --device phone-other | r); its key $(grep -cF "$(blob other)" "$K"), this phone's key $(grep -cF "$(blob new)" "$K"); $(rule "$K")"
  expect "the revoked phone has no key" is "$(grep -cF "$(blob other)" "$K")" 0
  expect "this phone keeps its key" is "$(grep -cF "$(blob new)" "$K")" 1
  say "revoke the last device (this phone): $(manage revoke-device --device phone-new | r | cut -c1-60)"
  say "after the refusal: HOP $(systemctl is-active ip-browser-hop), devices $(manage list-devices | r), this phone's tunnel $(tunnel phone-new)"
  expect "the last device is refused" grep -q 'last_device' < <(manage revoke-device --device phone-new)
  expect "the tunnel still works after the refusal" is "$(tunnel phone-new)" works
else
  manage add-device --device phone-two >/dev/null
  say "this phone revokes itself: $(manage revoke-device --device phone-new | r); its key $(grep -cF "$(blob new)" "$K"); $(rule "$K")"
  expect "a phone that revoked itself has no key" is "$(grep -cF "$(blob new)" "$K")" 0
  say "HOP $(systemctl is-active ip-browser-hop); devices $(bash /usr/local/lib/ip-browser/install.sh list-devices | r); phone-two's tunnel $(tunnel phone-two)"
  expect "the remaining device's tunnel works" is "$(tunnel phone-two)" works
  say "revoke the last device (as root): $(bash /usr/local/lib/ip-browser/install.sh revoke-device --device phone-two | r | cut -c1-60); HOP $(systemctl is-active ip-browser-hop)"
  expect "the last device is refused and HOP stays" is "$(systemctl is-active ip-browser-hop)" active
fi

if [ "$MODE" = fresh ]; then
  bash "$NEW" install --dns system --device phone-two --endpoint 127.0.0.1 > /root/system.log 2>&1
  say "install --dns system: rc=$?, status $(bash $R status | r)"
  sys_dns=$(dns_capture system "ipb-$(rand).example.org" via_hop phone-two)
  say "a new name through HOP in mode system: queries $sys_dns"
  expect "mode system: the resolver unit and its files are gone" is "$(ls /etc/systemd/system/ip-browser-dns.service /etc/unbound/ip-browser.conf /var/lib/unbound/ip-browser 2>/dev/null | wc -l)" 0
  expect "mode system: the cores use the host resolver" is "$(grep -c '^resolver:' /etc/ip-browser/hysteria.yaml)/$(grep -c '"servers": \["localhost"\]' /etc/ip-browser/xray.json)" 0/1
  expect "mode system: names go through the host's resolver again" test "${sys_dns##*to-host-resolver:}" -gt 0
  expect "mode system: what was added for the resolver is gone" same_host "host in mode system"
  expect "mode system: the units do not wait for a resolver" is "$(units_dns)" 0
  expect "mode system: the tunnel works" is "$(tunnel phone-two)" works
  bash "$NEW" install --dns doh --device phone-two --endpoint 127.0.0.1 > /root/doh.log 2>&1; doh_rc=$?
  doh_dns=$(dns_capture doh "ipb-$(rand).example.org" via_hop phone-two)
  say "install --dns doh: rc=$doh_rc, status $(bash $R status | grep -o '"dns":"[a-z]*","resolver":"[a-z-]*"'); a new name through HOP: port-53 queries $doh_dns"
  expect "mode doh: both cores ask Cloudflare over HTTPS" is "$(grep -c 'addr: 1.1.1.1:443' /etc/ip-browser/hysteria.yaml)/$(grep -c 'https+local://1.1.1.1/dns-query' /etc/ip-browser/xray.json)" 1/1
  expect "mode doh: no name goes through the host's resolver" is "${doh_dns##*to-host-resolver:}" 0
  expect "mode doh: the tunnel works" is "$(tunnel phone-two)" works
  bash "$NEW" install --dns local --device phone-two --endpoint 127.0.0.1 > /root/local2.log 2>&1
  say "install --dns local again: rc=$?, status $(bash $R status | r)"
  expect "back to mode local" grep -q '"dns":"local","resolver":"active"' < <(bash $R status)
fi

bash /usr/local/lib/ip-browser/install.sh uninstall > /root/un.log 2>&1
say "uninstall: $(r < /root/un.log)"
if [ "$MODE" = fresh ]; then expect "uninstall from mode local leaves the host as it was" same_host "host after uninstall"; fi
expect "uninstall takes away exactly what protected the server" same_guard "protection after uninstall"
AFTER=$(ufw show added | sort)
say "firewall after uninstall identical to before: $([ "$BEFORE" = "$AFTER" ] && echo yes || { echo no:; diff <(echo "$BEFORE") <(echo "$AFTER") | grep '^[<>]' | tr '\n' ' '; })"
expect "the firewall is as before" is "$BEFORE" "$AFTER"
expect "no app key is left" is "$(grep -c 'ip-browser' "$K" 2>/dev/null || true)" 0
expect "nothing of IP Browser is left" is "$(ls -d /etc/ip-browser /usr/local/lib/ip-browser /var/lib/ip-browser /usr/local/sbin/ip-browser-manage /etc/sudoers.d/ip-browser /etc/systemd/system/ip-browser-* 2>/dev/null | wc -l)" 0
say "app keys left: $(grep -c 'ip-browser' "$K" 2>/dev/null || echo 0)"
say "left: sudoers=$(test -e /etc/sudoers.d/ip-browser && echo yes || echo no) manage=$(test -e /usr/local/sbin/ip-browser-manage && echo yes || echo no) etc=$(test -e /etc/ip-browser && echo yes || echo no) lib=$(test -e /usr/local/lib/ip-browser && echo yes || echo no) user=$(getent passwd ipbrowser >/dev/null && echo yes || echo no) units=$(ls /etc/systemd/system/ip-browser-* 2>/dev/null | wc -l) nft=$(nft list table inet ip_browser >/dev/null 2>&1 && echo yes || echo no)"
say "RESULT failed conditions: $FAILS"
[ "$FAILS" -eq 0 ]
