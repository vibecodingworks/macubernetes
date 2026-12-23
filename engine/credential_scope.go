package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strings"
)

// Only the app needs equality across retries. A process-local key prevents
// exposing a reusable credential fingerprint over IPC. If the engine restarts,
// mutable sources must establish fresh snapshots, even at the same endpoint.
var scopeKey = func() [32]byte {
	var key [32]byte
	rand.Read(key[:])
	return key
}()

func (c *targetConfig) credentialScope(p Profile) string {
	// Each managed vault replacement already creates a fresh Swift Session.
	if strings.HasPrefix(p.File, "managed://") && len(c.externalFiles) == 0 && !p.TrustExec {
		return "managed"
	}
	r := c.cfg
	mac := hmac.New(sha256.New, scopeKey[:])
	enc := json.NewEncoder(mac)
	// Separate JSON values keep all field boundaries unambiguous. These
	// string, byte slice and impersonation fields contain no custom encoders.
	for _, field := range []any{p.ID, r.Host, r.ServerName, r.CAData, r.CertData, r.KeyData,
		r.Username, r.Password, r.BearerToken, r.Impersonate} {
		_ = enc.Encode(field)
	}
	return hex.EncodeToString(mac.Sum(nil))
}
