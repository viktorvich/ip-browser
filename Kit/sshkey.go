package ipsurfkit

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/x509"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"hash"
	"math/big"
	"strconv"
	"strings"

	"golang.org/x/crypto/argon2"
	"golang.org/x/crypto/pbkdf2"
	"golang.org/x/crypto/ssh"
)

// ErrPassphrase: the key is encrypted and the passphrase is missing or wrong.
var ErrPassphrase = errors.New("passphrase")

type sshKeyJSON struct {
	Type        string `json:"type"`    // ssh-ed25519, ecdsa-sha2-nistp256/384/521, ssh-rsa
	Private     string `json:"private"` // base64: Ed25519 seed (32), ECDSA scalar (curve size), RSA PKCS#1 DER
	Public      string `json:"public"`  // authorized_keys line
	Fingerprint string `json:"fingerprint"`
	Bits        int    `json:"bits,omitempty"`
}

// SSHKey reads a private key a person has: OpenSSH (encrypted too), PEM PKCS#1/PKCS#8/SEC1 (encrypted too), PuTTY
// .ppk v2/v3. Ed25519, ECDSA P-256/384/521 and RSA (2048 bits or more). It answers JSON with the raw private key for
// the app's own SSH client, never logs it. An encrypted key without its passphrase answers the error "passphrase".
func SSHKey(text, passphrase string) (string, error) {
	key, err := parseKey(strings.TrimSpace(strings.ReplaceAll(text, "\r\n", "\n")), passphrase)
	if err != nil {
		return "", err
	}
	out, err := describe(key)
	if err != nil {
		return "", err
	}
	b, err := json.Marshal(out)
	return string(b), err
}

func parseKey(text, passphrase string) (any, error) {
	if text == "" {
		return nil, errors.New("empty")
	}
	if strings.HasPrefix(text, "PuTTY-User-Key-File-") {
		return parsePutty(text, passphrase)
	}
	block, _ := pem.Decode([]byte(text))
	if block == nil {
		return nil, errors.New("not a private key")
	}
	if block.Type == "ENCRYPTED PRIVATE KEY" {
		if passphrase == "" {
			return nil, ErrPassphrase
		}
		der, err := decryptPKCS8(block.Bytes, []byte(passphrase))
		if err != nil {
			return nil, err
		}
		return x509.ParsePKCS8PrivateKey(der)
	}
	key, err := ssh.ParseRawPrivateKey([]byte(text))
	if err != nil && block.Type == "EC PRIVATE KEY" && !strings.Contains(text, "ENCRYPTED") {
		// LibreSSL (macOS ssh-keygen -m PEM) writes the curve as explicit parameters, which Go refuses.
		if k, e := parseSEC1Explicit(block.Bytes); e == nil {
			return k, nil
		}
	}
	var missing *ssh.PassphraseMissingError
	if errors.As(err, &missing) {
		if passphrase == "" {
			return nil, ErrPassphrase
		}
		key, err = ssh.ParseRawPrivateKeyWithPassphrase([]byte(text), []byte(passphrase))
		if err != nil {
			if errors.Is(err, x509.IncorrectPasswordError) || strings.Contains(err.Error(), "decryption password incorrect") {
				return nil, ErrPassphrase
			}
			return nil, ErrPassphrase
		}
	}
	return key, err
}

func describe(key any) (*sshKeyJSON, error) {
	var signer ssh.Signer
	var out sshKeyJSON
	var err error
	switch k := key.(type) {
	case *ed25519.PrivateKey:
		return describe(*k)
	case ed25519.PrivateKey:
		signer, err = ssh.NewSignerFromKey(k)
		out.Private = base64.StdEncoding.EncodeToString(k.Seed())
	case *ecdsa.PrivateKey:
		signer, err = ssh.NewSignerFromKey(k)
		size := (k.Curve.Params().BitSize + 7) / 8
		out.Private = base64.StdEncoding.EncodeToString(k.D.FillBytes(make([]byte, size)))
	case *rsa.PrivateKey:
		if k.N.BitLen() < 2048 {
			return nil, errors.New("RSA key shorter than 2048 bits")
		}
		k.Precompute()
		signer, err = ssh.NewSignerFromKey(k)
		out.Private = base64.StdEncoding.EncodeToString(x509.MarshalPKCS1PrivateKey(k))
		out.Bits = k.N.BitLen()
	default:
		return nil, errors.New("unsupported key type")
	}
	if err != nil {
		return nil, err
	}
	pub := signer.PublicKey()
	out.Type = pub.Type()
	out.Public = strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))
	out.Fingerprint = ssh.FingerprintSHA256(pub)
	return &out, nil
}

// decryptPKCS8: RFC 8018 PBES2 with PBKDF2 (HMAC-SHA1/224/256/384/512) and AES-CBC, what `openssl pkcs8 -topk8`
// and `ssh-keygen -m PKCS8` write.
func decryptPKCS8(der, password []byte) ([]byte, error) {
	var info struct {
		Algo struct {
			OID    asn1.ObjectIdentifier
			Params asn1.RawValue
		}
		Data []byte
	}
	if _, err := asn1.Unmarshal(der, &info); err != nil {
		return nil, errors.New("not a PKCS#8 key")
	}
	if !info.Algo.OID.Equal(asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 5, 13}) {
		return nil, errors.New("unsupported PKCS#8 encryption")
	}
	var params struct {
		KDF struct {
			OID    asn1.ObjectIdentifier
			Params asn1.RawValue
		}
		Cipher struct {
			OID asn1.ObjectIdentifier
			IV  []byte
		}
	}
	if _, err := asn1.Unmarshal(info.Algo.Params.FullBytes, &params); err != nil {
		return nil, errors.New("bad PBES2 parameters")
	}
	if !params.KDF.OID.Equal(asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 5, 12}) {
		return nil, errors.New("unsupported KDF")
	}
	var kdf struct {
		Salt       []byte
		Iterations int
		KeyLength  int `asn1:"optional"`
		PRF        struct {
			OID asn1.ObjectIdentifier
		} `asn1:"optional"`
	}
	if _, err := asn1.Unmarshal(params.KDF.Params.FullBytes, &kdf); err != nil {
		return nil, errors.New("bad PBKDF2 parameters")
	}
	var h func() hash.Hash = sha1.New
	switch {
	case kdf.PRF.OID == nil, kdf.PRF.OID.Equal(asn1.ObjectIdentifier{1, 2, 840, 113549, 2, 7}):
	case kdf.PRF.OID.Equal(asn1.ObjectIdentifier{1, 2, 840, 113549, 2, 9}):
		h = sha256.New
	default:
		return nil, errors.New("unsupported PRF")
	}
	keyLen := map[string]int{"2.16.840.1.101.3.4.1.2": 16, "2.16.840.1.101.3.4.1.22": 24, "2.16.840.1.101.3.4.1.42": 32}[params.Cipher.OID.String()]
	if keyLen == 0 || len(params.Cipher.IV) != aes.BlockSize || kdf.Iterations <= 0 || kdf.Iterations > 10_000_000 {
		return nil, errors.New("unsupported cipher")
	}
	key := pbkdf2.Key(password, kdf.Salt, kdf.Iterations, keyLen, h)
	plain, err := cbcDecrypt(key, params.Cipher.IV, info.Data)
	if err != nil {
		return nil, ErrPassphrase
	}
	return plain, nil
}

func cbcDecrypt(key, iv, data []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil || len(data) == 0 || len(data)%aes.BlockSize != 0 {
		return nil, errors.New("bad ciphertext")
	}
	out := make([]byte, len(data))
	cipher.NewCBCDecrypter(block, iv).CryptBlocks(out, data)
	pad := int(out[len(out)-1])
	if pad == 0 || pad > aes.BlockSize || pad > len(out) || !bytes.Equal(out[len(out)-pad:], bytes.Repeat([]byte{byte(pad)}, pad)) {
		return nil, errors.New("bad padding")
	}
	return out[:len(out)-pad], nil
}

// parsePutty reads PuTTY-User-Key-File-2 and -3 (PuTTY's own format, puttygen "Save private key").
func parsePutty(text, passphrase string) (any, error) {
	lines := strings.Split(text, "\n")
	head := map[string]string{}
	var public, private []byte
	for i := 0; i < len(lines); i++ {
		name, value, ok := strings.Cut(lines[i], ":")
		if !ok {
			return nil, errors.New("bad PuTTY key")
		}
		value = strings.TrimSpace(value)
		if name == "Public-Lines" || name == "Private-Lines" {
			n, err := strconv.Atoi(value)
			if err != nil || n < 0 || i+n >= len(lines)+1 || n > 1000 {
				return nil, errors.New("bad PuTTY key")
			}
			b, err := base64.StdEncoding.DecodeString(strings.Join(lines[i+1:i+1+n], ""))
			if err != nil {
				return nil, errors.New("bad PuTTY key")
			}
			if name == "Public-Lines" {
				public = b
			} else {
				private = b
			}
			i += n
			continue
		}
		head[name] = value
	}
	version, algo := "", ""
	for _, v := range []string{"2", "3"} {
		if a, ok := head["PuTTY-User-Key-File-"+v]; ok {
			version, algo = v, a
		}
	}
	mac, err := hex.DecodeString(head["Private-MAC"])
	if version == "" || public == nil || private == nil || err != nil {
		return nil, errors.New("bad PuTTY key")
	}
	encryption, comment := head["Encryption"], head["Comment"]
	var cipherKey, iv, macKey []byte
	var newMAC func() hash.Hash
	switch encryption {
	case "none":
	case "aes256-cbc":
		if passphrase == "" {
			return nil, ErrPassphrase
		}
	default:
		return nil, errors.New("unsupported PuTTY encryption")
	}
	if version == "2" {
		newMAC = sha1.New
		m := sha1.Sum([]byte("putty-private-key-file-mac-key" + passphraseIf(encryption, passphrase)))
		macKey = m[:]
		if encryption != "none" {
			a := sha1.Sum(append([]byte{0, 0, 0, 0}, passphrase...))
			b := sha1.Sum(append([]byte{0, 0, 0, 1}, passphrase...))
			cipherKey, iv = append(a[:], b[:12]...), make([]byte, 16)
		}
	} else {
		newMAC = sha256.New
		if encryption != "none" {
			salt, err := hex.DecodeString(head["Argon2-Salt"])
			mem, e1 := strconv.ParseUint(head["Argon2-Memory"], 10, 32)
			passes, e2 := strconv.ParseUint(head["Argon2-Passes"], 10, 32)
			par, e3 := strconv.ParseUint(head["Argon2-Parallelism"], 10, 8)
			if err != nil || e1 != nil || e2 != nil || e3 != nil || mem > 1<<21 || passes > 1000 || par == 0 {
				return nil, errors.New("bad PuTTY key derivation")
			}
			var k []byte
			switch head["Key-Derivation"] {
			case "Argon2id":
				k = argon2.IDKey([]byte(passphrase), salt, uint32(passes), uint32(mem), uint8(par), 80)
			case "Argon2i":
				k = argon2.Key([]byte(passphrase), salt, uint32(passes), uint32(mem), uint8(par), 80)
			default:
				return nil, errors.New("unsupported PuTTY key derivation")
			}
			cipherKey, iv, macKey = k[:32], k[32:48], k[48:80]
		}
	}
	if encryption != "none" {
		block, err := aes.NewCipher(cipherKey)
		if err != nil || len(private)%aes.BlockSize != 0 {
			return nil, errors.New("bad PuTTY key")
		}
		plain := make([]byte, len(private))
		cipher.NewCBCDecrypter(block, iv).CryptBlocks(plain, private)
		private = plain
	}
	var data bytes.Buffer
	for _, field := range [][]byte{[]byte(algo), []byte(encryption), []byte(comment), public, private} {
		_ = binary.Write(&data, binary.BigEndian, uint32(len(field)))
		data.Write(field)
	}
	h := hmac.New(newMAC, macKey)
	h.Write(data.Bytes())
	if !hmac.Equal(h.Sum(nil), mac) {
		if encryption != "none" {
			return nil, ErrPassphrase
		}
		return nil, errors.New("PuTTY key is damaged")
	}
	pub, priv := &reader{b: public}, &reader{b: private}
	if pub.str() != algo {
		return nil, errors.New("bad PuTTY key")
	}
	switch algo {
	case "ssh-ed25519":
		pk, seed := pub.bytes(), priv.bytes()
		if len(pk) != ed25519.PublicKeySize || len(seed) != ed25519.SeedSize || pub.bad || priv.bad {
			return nil, errors.New("bad PuTTY key")
		}
		k := ed25519.NewKeyFromSeed(seed)
		if !bytes.Equal(k.Public().(ed25519.PublicKey), pk) {
			return nil, errors.New("bad PuTTY key")
		}
		return k, nil
	case "ssh-rsa":
		e, n := pub.mpint(), pub.mpint()
		d, p, q, _ := priv.mpint(), priv.mpint(), priv.mpint(), priv.mpint()
		if pub.bad || priv.bad || !e.IsInt64() {
			return nil, errors.New("bad PuTTY key")
		}
		k := &rsa.PrivateKey{PublicKey: rsa.PublicKey{N: n, E: int(e.Int64())}, D: d, Primes: []*big.Int{p, q}}
		if err := k.Validate(); err != nil {
			return nil, errors.New("bad PuTTY key")
		}
		return k, nil
	case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
		curve := map[string]elliptic.Curve{"nistp256": elliptic.P256(), "nistp384": elliptic.P384(), "nistp521": elliptic.P521()}[pub.str()]
		point, d := pub.bytes(), priv.mpint()
		if curve == nil || pub.bad || priv.bad {
			return nil, errors.New("bad PuTTY key")
		}
		x, y := elliptic.Unmarshal(curve, point)
		if x == nil {
			return nil, errors.New("bad PuTTY key")
		}
		k := &ecdsa.PrivateKey{PublicKey: ecdsa.PublicKey{Curve: curve, X: x, Y: y}, D: d}
		if cx, cy := curve.ScalarBaseMult(d.Bytes()); cx.Cmp(x) != 0 || cy.Cmp(y) != 0 {
			return nil, errors.New("bad PuTTY key")
		}
		return k, nil
	}
	return nil, errors.New("unsupported key type")
}

// parseSEC1Explicit: an RFC 5915 ECPrivateKey whose curve is given by its parameters instead of a name. The curve is
// the one of P-256/384/521 whose base point times the private scalar gives the stored public point.
func parseSEC1Explicit(der []byte) (*ecdsa.PrivateKey, error) {
	var k struct {
		Version    int
		PrivateKey []byte
		Params     asn1.RawValue  `asn1:"optional,explicit,tag:0"`
		PublicKey  asn1.BitString `asn1:"optional,explicit,tag:1"`
	}
	if _, err := asn1.Unmarshal(der, &k); err != nil || k.Version != 1 || len(k.PublicKey.Bytes) == 0 {
		return nil, errors.New("bad EC key")
	}
	for _, curve := range []elliptic.Curve{elliptic.P256(), elliptic.P384(), elliptic.P521()} {
		if len(k.PrivateKey) != (curve.Params().BitSize+7)/8 {
			continue
		}
		x, y := elliptic.Unmarshal(curve, k.PublicKey.Bytes)
		if x == nil {
			continue
		}
		d := new(big.Int).SetBytes(k.PrivateKey)
		if cx, cy := curve.ScalarBaseMult(k.PrivateKey); cx.Cmp(x) == 0 && cy.Cmp(y) == 0 {
			return &ecdsa.PrivateKey{PublicKey: ecdsa.PublicKey{Curve: curve, X: x, Y: y}, D: d}, nil
		}
	}
	return nil, errors.New("unknown elliptic curve")
}

func passphraseIf(encryption, passphrase string) string {
	if encryption == "none" {
		return ""
	}
	return passphrase
}

type reader struct {
	b   []byte
	bad bool
}

func (r *reader) bytes() []byte {
	if r.bad || len(r.b) < 4 {
		r.bad = true
		return nil
	}
	n := binary.BigEndian.Uint32(r.b)
	if uint64(n) > uint64(len(r.b)-4) {
		r.bad = true
		return nil
	}
	out := r.b[4 : 4+n]
	r.b = r.b[4+n:]
	return out
}

func (r *reader) str() string { return string(r.bytes()) }

func (r *reader) mpint() *big.Int { return new(big.Int).SetBytes(r.bytes()) }
