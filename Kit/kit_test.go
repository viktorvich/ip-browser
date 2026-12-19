package ipsurfkit

import (
	"github.com/xtls/libxray/share"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// Made-up servers (documentation addresses, invented credentials): the shapes of the family's own profiles
// (ops/family_network: Hysteria 2 with Salamander, port hopping and a pinned certificate; VLESS Vision TLS; VLESS
// Encryption over XHTTP; VLESS REALITY) and what a person must never get (an insecure check, a plain proxy).
const mihomoProfile = `
mixed-port: 7890
proxies:
  - {name: FI1-HY, type: hysteria2, server: 203.0.113.11, port: 443, ports: 20000-30000, password: "m5:{{HY}}",
     sni: www.example.com, obfs: salamander, obfs-password: {{OBFS}}, fingerprint: "AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89"}
  - {name: FI1-TCP, type: vless, server: 203.0.113.11, port: 443, uuid: 11111111-2222-3333-4444-555555555555,
     flow: xtls-rprx-vision, tls: true, servername: www.example.com, client-fingerprint: firefox, skip-cert-verify: false}
  - name: LV-XHTTP
    type: vless
    server: 203.0.113.20
    port: 443
    uuid: 66666666-7777-8888-9999-000000000000
    encryption: none
    tls: true
    servername: cdn.example.net
    network: xhttp
    xhttp-opts: {path: /abc, mode: auto}
  - name: DE-REALITY
    type: vless
    server: 203.0.113.30
    port: 443
    uuid: 66666666-7777-8888-9999-000000000001
    network: tcp
    flow: xtls-rprx-vision
    servername: www.microsoft.com
    client-fingerprint: chrome
    reality-opts: {public-key: "jNXHt1yRo0vDuchQlIP6Z0ZvjT3KtzVI-T4E7RoLJS0", short-id: "0123abcd"}
  - {name: BAD-INSECURE, type: trojan, server: 203.0.113.40, port: 443, password: {{TJ}}, skip-cert-verify: true}
  - {name: KZ-SSH, type: socks5, server: 127.0.0.1, port: 1080}
proxy-groups:
  - {name: AI, type: fallback, proxies: [FI1-HY, FI1-TCP]}
`

// The made-up credentials are drawn at test time.
func profile() string {
	return strings.NewReplacer("{{HY}}", randomWord(), "{{OBFS}}", randomWord(), "{{TJ}}", randomWord()).Replace(mihomoProfile)
}

func randomWord() string {
	b := make([]byte, 12)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func encodeStd(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

func decodeResult(t *testing.T, text string) result {
	t.Helper()
	out, err := Servers(text)
	if err != nil {
		t.Fatalf("Servers: %v", err)
	}
	var r result
	if err := json.Unmarshal([]byte(out), &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func TestMihomoProfile(t *testing.T) {
	r := decodeResult(t, profile())
	if r.Format != "mihomo" || r.Skipped != 2 || len(r.Choices) != 3 {
		t.Fatalf("format %s, %d servers, %d skipped: %+v", r.Format, len(r.Choices), r.Skipped, r.Choices)
	}
	want := map[string]string{"FI1": "HOP TLS", "LV-XHTTP": "XHTTP", "DE-REALITY": "REALITY"}
	for _, c := range r.Choices {
		if want[c.Name] != strings.Join(c.Doors, " ") {
			t.Errorf("%s: doors %v", c.Name, c.Doors)
		}
	}
	hy := r.Choices[0].Links[0]
	for _, part := range []string{"hy2://", "203.0.113.11:20000-30000", "obfs=salamander", "pcs=abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"} {
		if !strings.Contains(hy, part) {
			t.Errorf("HOP link lacks %q", part)
		}
	}
	// The links themselves are what the apps keep: libXray must read them again into the same server.
	for _, c := range r.Choices {
		again := decodeResult(t, strings.Join(c.Links, "\n"))
		if len(again.Choices) != 1 || again.Choices[0].Host != c.Host || again.Choices[0].Name != c.Name || len(again.Choices[0].Links) != len(c.Links) {
			t.Errorf("%s does not read back: %+v", c.Name, again.Choices)
		}
	}
}

func TestBase64AndLinks(t *testing.T) {
	r := decodeResult(t, profile())
	var links []string
	for _, c := range r.Choices {
		links = append(links, c.Links...)
	}
	plain := strings.Join(links, "\n")
	if got := decodeResult(t, plain); got.Format != "links" || len(got.Choices) != 3 {
		t.Fatalf("links: %+v", got)
	}
	encoded := strings.TrimRight(encodeStd(plain), "=")
	if got := decodeResult(t, encoded); got.Format != "base64" || len(got.Choices) != 3 {
		t.Fatalf("base64: %+v", got)
	}
}

func TestNames(t *testing.T) {
	for _, c := range [][3]string{{"FI1-HY", "FI1-TCP", "FI1"}, {"Финляндия HOP", "Финляндия TCP", "Финляндия"},
		{"DE1", "DE2", "DE1"}, {"FI1", "FI1-TCP", "FI1"}, {"a-x", "a-y", "a-x"}} {
		if got := common(c[0], c[1]); got != c[2] {
			t.Errorf("%q + %q = %q", c[0], c[1], got)
		}
	}
}

func TestXrayDocument(t *testing.T) {
	doc := `{"outbounds":[
	 {"tag":"UZ-XHTTP","protocol":"vless","settings":{"vnext":[{"address":"203.0.113.50","port":443,"users":[{"id":"66666666-7777-8888-9999-000000000002","encryption":"none"}]}]},
	  "streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"serverName":"cdn.example.org"},"xhttpSettings":{"path":"/p","mode":"auto"}}},
	 {"tag":"direct","protocol":"freedom"},
	 {"tag":"block","protocol":"blackhole"}]}`
	if links, err := share.ConvertXrayJsonToShareLinks([]byte(doc)); err != nil {
		t.Logf("libXray: %v", err)
	} else {
		t.Logf("libXray links: %d", strings.Count(links, "://"))
	}
	r := decodeResult(t, doc)
	if r.Format != "xray" || len(r.Choices) != 1 || r.Choices[0].Name != "UZ-XHTTP" || r.Choices[0].Host != "203.0.113.50" {
		t.Fatalf("%+v", r)
	}
}

func TestNothingUsable(t *testing.T) {
	for _, text := range []string{"", "hello", "proxies:\n  - {name: a, type: socks5, server: 1.2.3.4, port: 1}\n",
		"vless://66666666-7777-8888-9999-000000000003@203.0.113.1:443?security=none&encryption=none&type=tcp#plain"} {
		if out, err := Servers(text); err == nil {
			t.Errorf("accepted %q: %s", text, out)
		}
	}
}

func TestAgent(t *testing.T) {
	for link, want := range map[string]string{
		"https://example.net/s/abc/stash.yaml":  "Stash/",
		"https://example.net/s/abc/mihomo.yaml": "mihomo/1.19.35",
		"https://example.net/s/abc/capsule.json": "v2rayNG/",
		"https://panel.example.com/sub/xyz":      "mihomo/",
	} {
		if got := SubscriptionAgent(link); !strings.HasPrefix(got, want) {
			t.Errorf("%s: %s", link, got)
		}
	}
}

// Keys are made at test time by the real tools (nothing private in Git) and must give ssh-keygen's fingerprint.
func TestSSHKeys(t *testing.T) {
	if _, err := exec.LookPath("ssh-keygen"); err != nil {
		t.Skip("no ssh-keygen")
	}
	dir := t.TempDir()
	const pass = "ipsurf test pass"
	run := func(name string, args ...string) {
		t.Helper()
		if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
			t.Fatalf("%s %v: %v %s", name, args, err, out)
		}
	}
	type sample struct{ file, passphrase, typ string }
	var samples []sample
	gen := func(file, typ, passphrase string, args ...string) {
		path := filepath.Join(dir, file)
		run("ssh-keygen", append([]string{"-q", "-f", path, "-N", passphrase, "-C", "test"}, args...)...)
		samples = append(samples, sample{file, passphrase, typ})
	}
	gen("ed", "ssh-ed25519", "", "-t", "ed25519")
	gen("ed-enc", "ssh-ed25519", pass, "-t", "ed25519")
	gen("p256", "ecdsa-sha2-nistp256", "", "-t", "ecdsa", "-b", "256")
	gen("p384-enc", "ecdsa-sha2-nistp384", pass, "-t", "ecdsa", "-b", "384")
	gen("p521", "ecdsa-sha2-nistp521", "", "-t", "ecdsa", "-b", "521")
	gen("rsa-enc", "ssh-rsa", pass, "-t", "rsa", "-b", "3072")
	gen("rsa-pem", "ssh-rsa", "", "-t", "rsa", "-b", "2048", "-m", "PEM")
	gen("rsa-pem-enc", "ssh-rsa", pass, "-t", "rsa", "-b", "2048", "-m", "PEM")
	gen("ec-pem", "ecdsa-sha2-nistp256", "", "-t", "ecdsa", "-b", "256", "-m", "PEM")
	gen("rsa-pkcs8", "ssh-rsa", "", "-t", "rsa", "-b", "2048", "-m", "PKCS8")
	if _, err := exec.LookPath("openssl"); err == nil {
		// Encrypted PKCS#8 (PBES2, PBKDF2-SHA256, AES-256-CBC) from the RSA PEM key.
		run("openssl", "pkcs8", "-topk8", "-v2", "aes-256-cbc", "-v2prf", "hmacWithSHA256", "-in", filepath.Join(dir, "rsa-pem"),
			"-out", filepath.Join(dir, "rsa-pkcs8-enc"), "-passout", "pass:"+pass)
		copyFile(t, filepath.Join(dir, "rsa-pem.pub"), filepath.Join(dir, "rsa-pkcs8-enc.pub"))
		samples = append(samples, sample{"rsa-pkcs8-enc", pass, "ssh-rsa"})
	}
	if _, err := exec.LookPath("puttygen"); err == nil {
		for _, s := range []struct{ file, from, version, passphrase, typ string }{
			{"ed-ppk3-enc", "ed", "3", pass, "ssh-ed25519"},
			{"rsa-ppk2-enc", "rsa-pem", "2", pass, "ssh-rsa"},
			{"p256-ppk3", "p256", "3", "", "ecdsa-sha2-nistp256"},
		} {
			passFile := filepath.Join(dir, s.file+".pass")
			if err := os.WriteFile(passFile, []byte(s.passphrase+"\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			args := []string{filepath.Join(dir, s.from), "-o", filepath.Join(dir, s.file), "-O", "private", "--ppk-param", "version=" + s.version}
			if s.passphrase != "" {
				args = append(args, "--new-passphrase", passFile)
			}
			run("puttygen", args...)
			copyFile(t, filepath.Join(dir, s.from+".pub"), filepath.Join(dir, s.file+".pub"))
			samples = append(samples, sample{s.file, s.passphrase, s.typ})
		}
	} else {
		t.Log("puttygen not found: PuTTY formats not checked")
	}
	for _, s := range samples {
		text, err := os.ReadFile(filepath.Join(dir, s.file))
		if err != nil {
			t.Fatal(err)
		}
		fp, err := exec.Command("ssh-keygen", "-lf", filepath.Join(dir, s.file+".pub")).Output()
		if err != nil {
			t.Fatal(err)
		}
		want := strings.Fields(string(fp))[1]
		if s.passphrase != "" {
			if _, err := SSHKey(string(text), ""); err != ErrPassphrase {
				t.Errorf("%s: without passphrase: %v", s.file, err)
			}
			if _, err := SSHKey(string(text), "wrong"); err != ErrPassphrase {
				t.Errorf("%s: wrong passphrase: %v", s.file, err)
			}
		}
		out, err := SSHKey(string(text), s.passphrase)
		if err != nil {
			t.Errorf("%s: %v", s.file, err)
			continue
		}
		var k sshKeyJSON
		_ = json.Unmarshal([]byte(out), &k)
		if k.Fingerprint != want || k.Type != s.typ || k.Private == "" {
			t.Errorf("%s: %s %s, want %s %s", s.file, k.Type, k.Fingerprint, s.typ, want)
		}
	}
	t.Logf("%d key files read", len(samples))
}

func copyFile(t *testing.T, from, to string) {
	b, err := os.ReadFile(from)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(to, b, 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestStashHeader(t *testing.T) {
	r := decodeResult(t, "#SUBSCRIBED https://example.net/s/abc/stash.yaml\n"+profile())
	if r.Format != "mihomo" || len(r.Choices) != 3 {
		t.Fatalf("%+v", r)
	}
}
