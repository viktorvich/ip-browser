// Package ipsurfkit is the part of IPSurf that is the same on iPhone, Mac and Android: it turns whatever a person
// pastes or a subscription serves into share links, and reads an SSH key in any of the formats people have.
// It is bound by gomobile into the same framework as libXray (LibXray.xcframework, libXray.aar), so the three apps
// call one implementation. Every link it returns has already been built into an Xray outbound by libXray's own
// parser and passed IPSurf's rule: encrypted to the server (TLS, REALITY, VLESS Encryption, Hysteria 2, Shadowsocks
// AEAD), never an insecure certificate check, never a plain proxy.
package ipsurfkit

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"github.com/xtls/libxray/share"
	"go.yaml.in/yaml/v3"
)

var yamlProxies = regexp.MustCompile(`(?m)^proxies\s*:`)

const (
	maxText    = 4 << 20
	maxServers = 500
)

// Server is one way out a profile may take: one link (door) of a server.
type Server struct {
	Name     string `json:"name"`
	Link     string `json:"link"`
	Kind     string `json:"kind"`     // UDP (Hysteria 2) or TCP
	Door     string `json:"door"`     // what the person sees: HOP, XHTTP, REALITY, TLS, gRPC, WS, SS
	Protocol string `json:"protocol"` // vless, hysteria, trojan, shadowsocks, vmess
	Host     string `json:"host"`
	Port     int    `json:"port"`
}

// Choice is one server as a person chooses it: the links of one host, at most one UDP door and one TCP door, so
// a network without UDP still has a way (as an IPSurf server's own HOP + XHTTP).
type Choice struct {
	Name  string   `json:"name"`
	Host  string   `json:"host"`
	Links []string `json:"links"`
	Doors []string `json:"doors"`
}

type result struct {
	Format  string   `json:"format"` // links, base64, mihomo, xray, key
	Servers []Server `json:"-"`
	Choices []Choice `json:"servers"`
	Skipped int      `json:"skipped"`
}

// Servers reads a pasted text or a subscription document and answers JSON {format, servers, skipped}.
// An error says only that nothing usable was found; it never repeats the text (it holds credentials).
func Servers(text string) (string, error) {
	if len(text) > maxText {
		return "", errors.New("too large")
	}
	r, err := servers(text, 0)
	if err != nil {
		return "", err
	}
	if len(r.Servers) == 0 {
		return "", fmt.Errorf("no usable server (%d skipped)", r.Skipped)
	}
	r.Choices = choices(r.Servers)
	out, err := json.Marshal(r)
	return string(out), err
}

func servers(text string, depth int) (*result, error) {
	text = strings.TrimSpace(strings.TrimPrefix(text, "\ufeff"))
	// A Stash profile starts with its own «#SUBSCRIBED <url>» line; YAML comments say nothing about the format.
	for strings.HasPrefix(text, "#") {
		_, rest, _ := strings.Cut(text, "\n")
		text = strings.TrimSpace(rest)
	}
	switch {
	case text == "":
		return nil, errors.New("empty")
	case strings.HasPrefix(text, "{") && jsonHas(text, "proxies"):
		return fromMihomo(text) // a mihomo profile written as JSON (JSON is YAML too)
	case strings.HasPrefix(text, "{"):
		return fromXrayJSON(text)
	case yamlProxies.MatchString(text):
		return fromMihomo(text)
	case strings.Contains(text, "://"):
		return fromLinks(text)
	case depth == 0:
		if plain, ok := decodeBase64(text); ok {
			r, err := servers(plain, 1)
			if err == nil {
				r.Format = "base64"
			}
			return r, err
		}
	}
	return nil, errors.New("unknown format")
}

// jsonHas: a JSON document with this top-level key (a mihomo profile may be written as JSON, which is YAML too).
// choices: the links of one host become one server with one UDP and one TCP door, in the order they came; a
// second link of the same kind to the same host stays a server of its own.
func choices(list []Server) []Choice {
	var out []Choice
	open := map[string]int{} // host -> index of a choice still missing the other kind
	for _, s := range list {
		if i, ok := open[s.Host]; ok && len(out[i].Links) == 1 && kindOf(list, out[i].Links[0]) != s.Kind {
			out[i].Links = append(out[i].Links, s.Link)
			out[i].Doors = append(out[i].Doors, s.Door)
			out[i].Name = common(out[i].Name, s.Name)
			delete(open, s.Host)
			continue
		}
		open[s.Host] = len(out)
		out = append(out, Choice{Name: s.Name, Host: s.Host, Links: []string{s.Link}, Doors: []string{s.Door}})
	}
	return out
}

func kindOf(list []Server, link string) string {
	for _, s := range list {
		if s.Link == link {
			return s.Kind
		}
	}
	return ""
}

// common: the shared start of two names cut at its last separator («FI1-HY» and «FI1-TCP» → «FI1»), else the first.
func common(a, b string) string {
	ra, rb := []rune(a), []rune(b)
	n := 0
	for n < len(ra) && n < len(rb) && ra[n] == rb[n] {
		n++
	}
	if n == len(ra) {
		return a
	}
	cut := strings.LastIndexAny(string(ra[:n]), " -_·|/:(")
	if cut < 0 {
		return a
	}
	prefix := strings.TrimRight(string(ra[:n])[:cut], " -_·|/:(")
	if len([]rune(prefix)) < 2 {
		return a
	}
	return prefix
}

func jsonHas(text, key string) bool {
	var top map[string]json.RawMessage
	if json.Unmarshal([]byte(text), &top) != nil {
		return false
	}
	_, ok := top[key]
	return ok
}

func decodeBase64(text string) (string, bool) {
	compact := strings.Join(strings.Fields(text), "")
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if b, err := enc.DecodeString(compact); err == nil && len(b) > 0 {
			return string(b), true
		}
	}
	return "", false
}

func fromLinks(text string) (*result, error) {
	r := &result{Format: "links"}
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "ipbrowser://") {
			r.Format = "key"
			links, name := expandKey(line)
			if links == nil {
				r.Skipped++
			}
			for _, l := range links {
				r.add(l, name)
			}
			continue
		}
		r.add(line, "")
	}
	return r, nil
}

// expandKey: an IPSurf key `ipbrowser://add?n=<name>&ip=…&l=<base64url of the share links>` (Server/install.sh).
func expandKey(key string) ([]string, string) {
	u, err := url.Parse(key)
	if err != nil {
		return nil, ""
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(u.Query().Get("l"), "="))
	if err != nil {
		return nil, ""
	}
	var links []string
	if json.Unmarshal(raw, &links) != nil {
		links = strings.Fields(string(raw))
	}
	return links, u.Query().Get("n")
}

// add checks one link with libXray and keeps it when IPSurf may use it.
func (r *result) add(link, name string) {
	if len(r.Servers) >= maxServers {
		r.Skipped++
		return
	}
	s, ok := check(link)
	if !ok {
		r.Skipped++
		return
	}
	if s.Name == "" {
		s.Name = name
	}
	if s.Name == "" {
		s.Name = s.Host
	}
	for _, have := range r.Servers {
		if have.Link == s.Link {
			return
		}
	}
	r.Servers = append(r.Servers, s)
}

type outboundJSON struct {
	Protocol       string          `json:"protocol"`
	Tag            string          `json:"tag"`
	Settings       json.RawMessage `json:"settings"`
	StreamSettings struct {
		Network  string `json:"network"`
		Security string `json:"security"`
	} `json:"streamSettings"`
}

var shadowsocksAEAD = map[string]bool{
	"aes-128-gcm": true, "aes-256-gcm": true, "chacha20-poly1305": true, "chacha20-ietf-poly1305": true,
	"xchacha20-poly1305": true, "xchacha20-ietf-poly1305": true,
	"2022-blake3-aes-128-gcm": true, "2022-blake3-aes-256-gcm": true, "2022-blake3-chacha20-poly1305": true,
}

func check(link string) (Server, bool) {
	raw, err := share.ConvertShareLinksToXrayJson(link, "")
	if err != nil {
		return Server{}, false
	}
	var doc struct {
		Outbounds []outboundJSON `json:"outbounds"`
	}
	if json.Unmarshal(raw, &doc) != nil || len(doc.Outbounds) != 1 {
		return Server{}, false
	}
	o := doc.Outbounds[0]
	var settings struct {
		Address    string `json:"address"`
		Port       int    `json:"port"`
		Encryption string `json:"encryption"`
		Method     string `json:"method"`
		Vnext      []struct {
			Address string `json:"address"`
			Port    int    `json:"port"`
			Users   []struct {
				Encryption string `json:"encryption"`
			} `json:"users"`
		} `json:"vnext"`
		Servers []struct {
			Address string `json:"address"`
			Port    int    `json:"port"`
			Method  string `json:"method"`
		} `json:"servers"`
	}
	_ = json.Unmarshal(o.Settings, &settings)
	host, port, method, enc := settings.Address, settings.Port, settings.Method, settings.Encryption
	if len(settings.Vnext) == 1 {
		host, port = settings.Vnext[0].Address, settings.Vnext[0].Port
		if len(settings.Vnext[0].Users) == 1 && settings.Vnext[0].Users[0].Encryption != "" {
			enc = settings.Vnext[0].Users[0].Encryption
		}
	}
	if len(settings.Servers) == 1 {
		host, port, method = settings.Servers[0].Address, settings.Servers[0].Port, settings.Servers[0].Method
	}
	secure := o.StreamSettings.Security == "tls" || o.StreamSettings.Security == "reality"
	switch o.Protocol {
	case "hysteria":
	case "vless":
		if !secure && (enc == "" || enc == "none") {
			return Server{}, false
		}
	case "trojan", "vmess":
		if !secure {
			return Server{}, false
		}
	case "shadowsocks":
		if !shadowsocksAEAD[strings.ToLower(method)] {
			return Server{}, false
		}
	default:
		return Server{}, false
	}
	if host == "" || port <= 0 {
		return Server{}, false
	}
	kind, door := "TCP", "TLS"
	switch {
	case o.Protocol == "hysteria":
		kind, door = "UDP", "HOP"
	case o.Protocol == "shadowsocks":
		door = "SS"
	case o.StreamSettings.Network == "xhttp" || o.StreamSettings.Network == "splithttp":
		door = "XHTTP"
	case o.StreamSettings.Network == "grpc":
		door = "gRPC"
	case o.StreamSettings.Network == "ws" || o.StreamSettings.Network == "httpupgrade":
		door = "WS"
	case o.StreamSettings.Security == "reality":
		door = "REALITY"
	}
	name := ""
	if i := strings.LastIndexByte(link, '#'); i >= 0 {
		if n, err := url.PathUnescape(link[i+1:]); err == nil {
			name = strings.TrimSpace(n)
		}
	}
	return Server{Name: name, Link: link, Kind: kind, Door: door, Protocol: o.Protocol, Host: host, Port: port}, true
}

// fromXrayJSON: an Xray document (a v2rayNG/Xray subscription): every proxy outbound becomes a link through
// libXray, named by its tag.
func fromXrayJSON(text string) (*result, error) {
	var doc struct {
		Outbounds []json.RawMessage `json:"outbounds"`
	}
	if err := json.Unmarshal([]byte(text), &doc); err != nil || len(doc.Outbounds) == 0 {
		return nil, errors.New("not an Xray document")
	}
	r := &result{Format: "xray"}
	for _, o := range doc.Outbounds {
		var head outboundJSON
		if json.Unmarshal(o, &head) != nil {
			r.Skipped++
			continue
		}
		switch head.Protocol {
		case "freedom", "blackhole", "dns", "loopback":
			continue
		}
		one, _ := json.Marshal(map[string]any{"outbounds": []json.RawMessage{flatten(o)}})
		links, err := share.ConvertXrayJsonToShareLinks(one)
		if err != nil || strings.TrimSpace(links) == "" || strings.Contains(links, "<nil>") {
			r.Skipped++
			continue
		}
		link := strings.TrimSpace(strings.SplitN(links, "\n", 2)[0])
		r.add(withName(link, head.Tag), head.Tag)
	}
	return r, nil
}

// flatten: libXray writes links from Xray's flat outbound settings ({address, port, id|password, …}); documents in
// the classic layout keep one server under `vnext` (VLESS, VMess) or `servers` (Trojan, Shadowsocks).
func flatten(raw json.RawMessage) json.RawMessage {
	var o map[string]any
	if json.Unmarshal(raw, &o) != nil {
		return raw
	}
	settings, _ := o["settings"].(map[string]any)
	if settings == nil {
		return raw
	}
	flat := map[string]any{}
	if vnext, ok := settings["vnext"].([]any); ok && len(vnext) == 1 {
		node, _ := vnext[0].(map[string]any)
		users, _ := node["users"].([]any)
		if node == nil || len(users) != 1 {
			return raw
		}
		user, _ := users[0].(map[string]any)
		for k, v := range user {
			flat[k] = v
		}
		flat["address"], flat["port"] = node["address"], node["port"]
	} else if servers, ok := settings["servers"].([]any); ok && len(servers) == 1 {
		node, _ := servers[0].(map[string]any)
		for k, v := range node {
			flat[k] = v
		}
	} else {
		return raw
	}
	o["settings"] = flat
	out, err := json.Marshal(o)
	if err != nil {
		return raw
	}
	return out
}

func withName(link, name string) string {
	if name == "" {
		return link
	}
	if i := strings.LastIndexByte(link, '#'); i >= 0 {
		link = link[:i]
	}
	return link + "#" + url.PathEscape(name)
}

// fromMihomo: a Clash Meta (mihomo) or Stash YAML profile. Only `proxies` matter: IPSurf takes one server for a
// profile, never a group or a rule.
func fromMihomo(text string) (*result, error) {
	var doc struct {
		Proxies []map[string]any `yaml:"proxies"`
	}
	if err := yaml.Unmarshal([]byte(text), &doc); err != nil {
		return nil, errors.New("not a YAML profile")
	}
	r := &result{Format: "mihomo"}
	for _, p := range doc.Proxies {
		link, ok := mihomoLink(p)
		if !ok {
			r.Skipped++
			continue
		}
		r.add(link, str(p, "name"))
	}
	return r, nil
}

func str(m map[string]any, key string) string {
	switch v := m[key].(type) {
	case string:
		return strings.TrimSpace(v)
	case int:
		return strconv.Itoa(v)
	case float64:
		return strconv.FormatFloat(v, 'f', -1, 64)
	case bool:
		return strconv.FormatBool(v)
	}
	return ""
}

func boolean(m map[string]any, key string) bool {
	v, ok := m[key].(bool)
	return ok && v
}

func sub(m map[string]any, key string) map[string]any {
	if v, ok := m[key].(map[string]any); ok {
		return v
	}
	return map[string]any{}
}

func list(m map[string]any, key string) []string {
	var out []string
	switch v := m[key].(type) {
	case []any:
		for _, x := range v {
			if s, ok := x.(string); ok && s != "" {
				out = append(out, s)
			}
		}
	case string:
		if v != "" {
			out = append(out, v)
		}
	}
	return out
}

func hostPort(host, port string) string {
	if ip := net.ParseIP(host); ip != nil && ip.To4() == nil {
		host = "[" + host + "]"
	}
	return host + ":" + port
}

// pin: mihomo's `fingerprint` (SHA-256 of the server certificate, hex, colons allowed) as Xray's `pcs`.
func pin(fp string) string {
	return strings.ToLower(strings.ReplaceAll(fp, ":", ""))
}

func mihomoLink(p map[string]any) (string, bool) {
	server, port := str(p, "server"), str(p, "port")
	if server == "" || boolean(p, "skip-cert-verify") {
		return "", false
	}
	name := str(p, "name")
	q := url.Values{}
	sni := str(p, "sni")
	if sni == "" {
		sni = str(p, "servername")
	}
	if fp := str(p, "fingerprint"); fp != "" {
		q.Set("pcs", pin(fp))
	}
	if alpn := list(p, "alpn"); len(alpn) > 0 {
		q.Set("alpn", strings.Join(alpn, ","))
	}
	if cfp := str(p, "client-fingerprint"); cfp != "" {
		q.Set("fp", cfp)
	}
	switch str(p, "type") {
	case "hysteria2":
		password := str(p, "password")
		if password == "" {
			password = str(p, "auth")
		}
		ports := port
		if hop := str(p, "ports"); hop != "" {
			ports = strings.ReplaceAll(strings.ReplaceAll(hop, " ", ""), "/", ",")
		}
		if ports == "" || password == "" {
			return "", false
		}
		if sni != "" {
			q.Set("sni", sni)
		}
		if obfs := str(p, "obfs"); obfs != "" && obfs != "none" {
			q.Set("obfs", obfs)
			q.Set("obfs-password", str(p, "obfs-password"))
		}
		if iv := str(p, "hop-interval"); iv != "" {
			q.Set("hop-interval", iv)
		}
		u := url.URL{Scheme: "hy2", User: url.User(password), Host: hostPort(server, ports), Path: "/", RawQuery: q.Encode(), Fragment: name}
		return unescapeHostCommas(u.String()), true
	case "vless", "trojan", "vmess":
		if port == "" {
			return "", false
		}
		kind := str(p, "type")
		var user string
		switch kind {
		case "vless":
			user = str(p, "uuid")
			enc := str(p, "encryption")
			if enc == "" {
				enc = "none"
			}
			q.Set("encryption", enc)
			if flow := str(p, "flow"); flow != "" {
				q.Set("flow", flow)
			}
		case "trojan":
			user = str(p, "password")
		case "vmess":
			return "", false // legacy; not taken
		}
		if user == "" {
			return "", false
		}
		reality := sub(p, "reality-opts")
		switch {
		case str(reality, "public-key") != "":
			q.Set("security", "reality")
			q.Set("pbk", str(reality, "public-key"))
			if sid := str(reality, "short-id"); sid != "" {
				q.Set("sid", sid)
			}
		case kind == "trojan" || boolean(p, "tls"):
			q.Set("security", "tls")
		default:
			q.Set("security", "none")
		}
		if sni != "" {
			q.Set("sni", sni)
		}
		network := str(p, "network")
		if network == "" {
			network = "tcp"
		}
		switch network {
		case "tcp":
			q.Set("type", "tcp")
		case "ws":
			o := sub(p, "ws-opts")
			q.Set("type", "ws")
			if path := str(o, "path"); path != "" {
				q.Set("path", path)
			}
			if h := str(sub(o, "headers"), "Host"); h != "" {
				q.Set("host", h)
			}
		case "grpc":
			q.Set("type", "grpc")
			if s := str(sub(p, "grpc-opts"), "grpc-service-name"); s != "" {
				q.Set("serviceName", s)
			}
		case "xhttp":
			o := sub(p, "xhttp-opts")
			q.Set("type", "xhttp")
			if path := str(o, "path"); path != "" {
				q.Set("path", path)
			}
			if h := str(o, "host"); h != "" {
				q.Set("host", h)
			}
			if m := str(o, "mode"); m != "" {
				q.Set("mode", m)
			}
		default:
			return "", false
		}
		u := url.URL{Scheme: kind, User: url.User(user), Host: hostPort(server, port), RawQuery: q.Encode(), Fragment: name}
		return u.String(), true
	case "ss":
		cipher, password := str(p, "cipher"), str(p, "password")
		if cipher == "" || password == "" || port == "" || str(p, "plugin") != "" {
			return "", false
		}
		userinfo := base64.RawURLEncoding.EncodeToString([]byte(cipher + ":" + password))
		return "ss://" + userinfo + "@" + hostPort(server, port) + "#" + url.PathEscape(name), true
	}
	return "", false
}

// url.URL escapes nothing in a host except what it must; a Hysteria 2 port list keeps its commas.
func unescapeHostCommas(link string) string {
	return strings.Replace(link, "%2C", ",", -1)
}

// SubscriptionAgent is the User-Agent IPSurf asks a subscription with. The family's own subscription server serves a
// file to the clients of its format only (ops/family_network/subscription_capabilities.py), and its full variant (HOP and
// XHTTP) only from a version on: Stash 4.3.0 (without an Apple OS in the agent), v2rayNG 2.3.15, mihomo 1.19.23. IPSurf
// reads all of the full documents, so it names those versions. A provider's panel answers with its usual document.
func SubscriptionAgent(link string) string {
	u, err := url.Parse(link)
	path := ""
	if err == nil {
		path = strings.ToLower(u.Path)
	}
	switch {
	case strings.HasSuffix(path, "stash.yaml"):
		return "Stash/4.3.0 (IPSurf)"
	case strings.HasSuffix(path, ".json"):
		return "v2rayNG/2.3.15 (IPSurf)"
	default:
		return "mihomo/1.19.35 (IPSurf)"
	}
}
