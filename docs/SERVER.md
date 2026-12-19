# The server — what IPSurf installs and how to read every message

`Server/install.sh` is the whole server side. The app copies it to the server over SSH (a private temporary file of the login user) and runs it as root — directly, or through sudo with the password you typed; you can also run it yourself in your hosting provider's web console. It is idempotent: running `install` again keeps the server's keys and only adds a device.

```sh
# from the app (over SSH):           [sudo] bash /tmp/ip-browser-install.XXXXXX install --device <name> --pubkey '<ssh-ed25519 …>' --endpoint <address you typed>
# published console installer:          curl --proto '=https' -fsSLo ipb.sh https://raw.githubusercontent.com/viktorvich/ip-browser/installer-522a9064d822/Server/install.sh && echo "522a9064d822e2c653435331e0258f2c64e4531cbb874d3b3b6c18a437f69a8e  ipb.sh" | sha256sum -c - && $(command -v sudo) bash ipb.sh install
# installer copied from this checkout: echo "522a9064d822e2c653435331e0258f2c64e4531cbb874d3b3b6c18a437f69a8e  install.sh" | sha256sum -c - && sudo bash install.sh install
# management (the app does these):   /usr/local/sbin/ip-browser-manage add-device --device <name> | list-devices | revoke-device --device <name> | status | uninstall
```

**Management is one command, not a shell.** The app's own SSH key is added with `restrict,command="/usr/local/sbin/ip-browser-manage --ssh"`: it can run the five verbs above and nothing else (no shell, no forwarding). If you installed as a sudo user, `/etc/sudoers.d/ip-browser` lets that user run exactly this command as root without a password — so adding and revoking devices works with an ordinary sudo policy, and the phone never gets a general root shell. The command runs a root-owned copy of the installer (`/usr/local/lib/ip-browser/install.sh`).

## What it puts on the server

| Part | What | Where |
|---|---|---|
| HOP | Hysteria 2.14.0 (official release, sha256 pinned), Salamander obfuscation, UDP 443, UDP 443 and 20000–29999 on any address of the server forwarded to Hysteria (port hopping), which is bound to the exit address; answers return from the address and port the client called whatever the default route says, self-signed certificate pinned by the app | `/usr/local/lib/ip-browser/hysteria`, `/etc/ip-browser/hysteria.yaml`, unit `ip-browser-hop` |
| XHTTP | Xray-core 26.11.9 (sha256 pinned): VLESS Encryption (ML-KEM-768) over XHTTP on 127.0.0.1 | `/usr/local/lib/ip-browser/xray`, `/etc/ip-browser/xray.json`, unit `ip-browser-xray` |
| Website front | Caddy 2.11.9 (sha256 pinned): a small static site on TCP 443 with a Let's Encrypt certificate for the server's IP (short-lived profile), proxying one secret path to XHTTP. The server's owner may add sites of his own with real domain names: a file `/etc/ip-browser/sites/<name>.caddy` with an ordinary Caddy site block (its files under `/var/lib/ip-browser/sites/<name>/`); Caddy gets their certificates itself, the installer keeps them on update and validates nothing in them, uninstall removes them | `/etc/ip-browser/Caddyfile`, unit `ip-browser-web` |
| Port hopping | one nftables table `inet ip_browser` | unit `ip-browser-hop-ports` |
| Resolver (only in DNS mode `local`) | Unbound from the distribution's packages, run by `ipbrowser` in its own sandboxed unit, listening on 127.0.0.1:5335 only (nothing from the network); the distribution's own `unbound` services stay masked when the installer added the package, so the host's resolver and port 53 do not change | `/etc/unbound/ip-browser.conf`, `/var/lib/unbound/ip-browser` (DNSSEC root key), unit `ip-browser-dns` |
| Account | system user `ipbrowser`, no shell; services run with only `CAP_NET_BIND_SERVICE`. Everything root reads or runs (the nftables rules, the device secrets, the installer copy) belongs to root; `ipbrowser` only reads its own configuration and writes only Caddy's storage | `/etc/ip-browser` (root:ipbrowser 750), `/var/lib/ip-browser/caddy` |
| Management | the app's ed25519 key, restricted to the management command and tied to the device it was given with (comment `ip-browser:<device>`); `/usr/local/sbin/ip-browser-manage`; for a sudo user `/etc/sudoers.d/ip-browser` (that one command only) | `~/.ssh/authorized_keys` of the user who installed |
| SSH protection | fail2ban's `sshd` jail (from the distribution): an address that fails to log in 5 times within 10 minutes may not reach the SSH port for 10 minutes (a rule in fail2ban's own nftables table that names the SSH port alone — that address's tunnels and websites keep working); each new ban within a day lasts twice as long, up to a day. Logins with a key and successful logins never count. Read from the system journal (Debian 12 and later keep no `/var/log/auth.log`; OpenSSH 9.8 and later log from `sshd-session`). Kept as it is when the host already guards SSH (fail2ban with an `sshd` jail, sshguard, CrowdSec with its firewall bouncer). How one logs in is never changed: root and password logins stay as the provider set them | `/etc/fail2ban/jail.d/ip-browser.local`, unit `fail2ban`; what was added in `/etc/ip-browser/added.guard` |
| Security updates | the distribution's `unattended-upgrades`, from its security archive only, daily, never restarting the server (the package's own defaults, which the installer does not change). Kept as they are when the host already installs updates by itself; a release whose support has ended gets none any more and the app says so | `/etc/apt/apt.conf.d/21ip-browser-security-updates` when the installer had to switch them on; what was added in `/etc/ip-browser/added.updates` |
| Firewall | if ufw or firewalld is active: UDP 443, UDP 20000–29999 and, for XHTTP, TCP 443 and 80 — each opening recorded only if the installer added it (`/etc/ip-browser/added.*`); a HOP-only server closes the TCP openings it added | ufw / firewalld |

Exit policy, on both kinds: **IPv4 only**; private, reserved and local destinations refused; SMTP (TCP 25) refused; website names resolved on the server.

**Website names (DNS modes).** By default (`system`) the server resolves names with the host's resolver, the one its provider set up, as every other program on the server does; a DNS leak test then shows whatever resolvers that provider uses. With `install --dns local` the server resolves names itself instead: its own Unbound asks the root and the authoritative name servers directly, from the exit address, over IPv4, with DNSSEC validation and query-name minimisation, and forwards nothing (no public resolver, no client subnet). A website's name servers and any DNS leak test see the exit address as the resolver, in the server's country, and no third party sees the stream of names. A first lookup into a zone the resolver has not seen yet takes longer from a far server (Tashkent: 2–4 s for a new unsigned name, measured 16.12.2026); the cores wait up to 10 s, and the resolver always answers a slow recursion (`discard-timeout: 0`: by default Unbound 1.19+ drops a reply after 1.9 s and expects the client to ask again, which Hysteria and Xray do not). If the resolver stops, names fail; neither core falls back to the host's resolver.

| Mode | Who resolves | What a DNS test shows |
|---|---|---|
| `system` (default) | the resolver configured on the host | the host provider or its upstream DNS provider |
| `local` | the server's own recursive resolver | the exit address only |
| `doh` | Cloudflare DNS over HTTPS (1.1.1.1) | Cloudflare's resolvers, often in another country |

Choose with `install --dns system|local|doh`; the choice is saved in `/etc/ip-browser/dns-mode`, and device changes and later installs keep it. An install without `--dns` writes no file and leaves a server without one on the host's resolver, its units and configuration exactly as before DNS modes existed. What the installer adds for `local` — the Unbound packages, the masks on the distribution's own `unbound` units, the `unbound` account — is recorded in `/etc/ip-browser/added.resolver` and removed again on `uninstall` or a switch to another mode; an Unbound installed before is used as it is and left in place. If Unbound cannot be installed, the installation stops (`apt`) instead of continuing on another resolver. `status` reports the mode and whether the resolver answers (`"dns":"local","resolver":"active"`).

XHTTP needs the provider to let Let's Encrypt reach TCP port 80 for the certificate. If it cannot (NAT, closed port 80, another web server on 80/443), the server offers HOP only and the app says so.

## Messages, reasons and what to do

Every failure is reported as `@@error <code> <detail>`; the app shows the text below.

| Code | The app says | What to do |
|---|---|---|
| `dns` | The address does not exist. | Check the address; an IP address is the most reliable. |
| `timeout` | The server does not answer. | The server is off, the address/port is wrong, or your network does not reach it. Switch Wi-Fi ↔ mobile, or run the command in the provider's web console. |
| `unreachable` | There is no route to the server. | Same as above. |
| `refused` | The server answers, but SSH is closed on this port. | Use the SSH port from the provider's e-mail. |
| `reset` | The connection is cut while SSH starts. | The network closed SSH to this server: another network, or the web console. |
| `banned` (app) | The server does not let your address in right now. | The SSH port refuses this address after this app's own wrong password, or on a server it installed: the server's protection keeps an address away from SSH for 10 minutes after 5 wrong passwords (longer for repeats, up to a day). Wait 10 minutes and try again with the right password; websites through the server keep working. |
| `server_closed` | The server closed the connection after greeting. | The server itself refused: logins limited to some addresses or fail2ban. Wait 10 minutes or check the access settings. |
| `password_off` | The server does not accept password logins. | Reinstall the OS with a root password, or enable `PasswordAuthentication yes`. |
| `auth` | The server did not accept the login. | Check the user and the password. |
| `sudo`, `sudo_none` | sudo did not accept the password / this user may not use sudo. | Use root or an administrator. |
| `os`, `cpu` | This system / processor is not supported. | Ubuntu 20.04/22.04/24.04 or Debian 11/12/13, x86_64 or ARM64. |
| `disk` | No free disk space. | At least 300 MB. |
| `apt_busy` | The server is busy installing its own updates. | Wait a few minutes (the installer already waits up to 10). |
| `apt` | System packages could not be installed. | Mirrors unreachable: try later or reinstall the OS. |
| `no_internet` | The server cannot open github.com. | Ask the provider. |
| `download`, `checksum` | A download failed / did not match its checksum. | Try again; a mismatch means the download is altered on the way — nothing was installed. |
| `no_ipv4` | The server has no public IPv4 address. | A public IPv4 is required. |
| `port_busy` | UDP 443 is used by another program. | Use a clean server or remove that program. |
| `hop_start`, `core`, `firewall` | The connection service did not start. | The detail shows the server's own log line. |
| `resolver`, `resolver_port_busy`, `dns_start` | (shown with the installer's detail) the local resolver could not be set up: its mode could not be saved, no DNSSEC root key, port 5335 on 127.0.0.1 taken by another program, or Unbound did not start | The detail names the cause; `install --dns system` keeps the host's resolver instead. |
| warning `web_ports_busy` | TCP 80/443 are taken: XHTTP is skipped. | Free the ports for the website front, or live with HOP only. |
| warning `no_certificate` | No certificate for the IP: XHTTP is skipped. | The provider closes port 80 or the server is behind NAT. |
| warning `ssh_guard_failed` | SSH protection could not be set up; the connection works. | The detail names the cause (usually apt); a later install tries again. |
| warning `security_updates_failed` | Automatic security updates could not be turned on; the connection works. | The detail names the cause. |
| warning `security_updates_ended` | The server's system no longer receives security fixes; the connection works. | Its support has ended (Debian 11 since 31.08.2026); nothing to turn on. |

After the installation the app checks each connection through its own door of the connection core. If none answers from your current network, it says so — for example *“UDP: no answer — UDP to the server does not get through from this network”* — and nothing goes out another way.

## Remove it

```sh
sudo /usr/local/sbin/ip-browser-manage uninstall     # or: sudo bash install.sh uninstall
# stops and removes the services and the nftables table, exactly the firewall openings and management keys
# the installer added (whoever runs the removal), the sudoers rule, the command, the files and the user;
# and exactly what it added to protect the server (fail2ban and its jail, the switch for security updates);
# a protection the host had before stays
```

**Addresses.** The address you type in the app is the one phones dial; the server may leave to the internet from another
one (a VPS with two addresses, NAT). The website answers on both, each with its own Let's Encrypt certificate, and XHTTP is
offered only once the address phones dial serves it.

**Devices.** Revoking a device removes its connection access and, if that phone installed or reinstalled the server, its management key. The only device cannot be revoked (without a device the server has no user): `uninstall` removes everything instead. A phone that revokes itself loses its profile on that phone too. A reinstall from the same phone retires that phone's previous device and key (`--retire-device`, `--retire-key`), so no forgotten second access stays behind.

**Servers installed before 21.11.2026.** They kept no records. The first run of this installer there (a reinstall, or any management command) brings them up to date once: the app keys of that time, which could run any command and belong to no device, are removed (their phones keep their connection; to manage the server again a phone installs again, and the app says so); the firewall openings the old installer certainly made (UDP 443, the hop range, and TCP 443/80 when listed after them) are recorded as its own; an opening that may be the administrator's is kept, and `uninstall` names it (`"kept": [...]`).

**Tested** on clean Debian 11, 12 and 13 and Ubuntu 24.04 guests by `Server/test/lifecycle.sh` (`tools/vm-test.sh`: KVM, emulation on a Linux host without it, or an Apple silicon Mac whose DNS is not filtered): an upgrade by an ordinary sudo user, and a fresh install by root — keys, revocation rules, the HOP-only web front and a firewall after `uninstall` identical to before; without `--dns` the host's resolver with no mode file, no resolver and nothing added to the host (fresh and upgraded); with `install --dns local` a failed first install takes its packages back, names from both cores leave only from the exit address and never through the host's resolver, DNSSEC is validated, a slow recursion (200 ms more per packet) is still answered to a single question, with the resolver stopped no name reaches the host's resolver, device changes keep the mode and the resolver's cache, `install --dns system` returns the host resolver and leaves nothing of the resolver, `install --dns doh` sends no name to the host's resolver, and `uninstall` from `local` leaves packages, accounts, units and `resolv.conf` as they were.
