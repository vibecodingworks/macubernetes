package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"path"
	"regexp"
	"strings"
	"time"
)

// Every listener has its own ephemeral trust root. Neither private key leaves
// this process. A process reusing the port cannot use the old kubeconfig.
func contextTLS() (tls.Certificate, []byte, error) {
	var empty tls.Certificate
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return empty, nil, err
	}
	now := time.Now()
	ca := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Macubernetes local session CA"},
		NotBefore: now.Add(-time.Minute), NotAfter: now.AddDate(5, 0, 0),
		BasicConstraintsValid: true, IsCA: true, MaxPathLenZero: true, KeyUsage: x509.KeyUsageCertSign,
	}
	root, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	if err != nil {
		return empty, nil, err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return empty, nil, err
	}
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "Macubernetes loopback"},
		NotBefore: ca.NotBefore, NotAfter: ca.NotAfter,
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
		KeyUsage:    x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, leaf, ca, &key.PublicKey, caKey)
	if err != nil {
		return empty, nil, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root}), nil
}

// http.Server.Close ignores hijacked connections (SPDY, WebSocket).
// Bind every accepted socket to the generation, including after a hijack.
type contextListener struct {
	net.Listener
	ctx context.Context
}
type contextConn struct {
	net.Conn
	stop func() bool
}

func (l *contextListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return &contextConn{Conn: c, stop: context.AfterFunc(l.ctx, func() { _ = c.Close() })}, nil
}
func (c *contextConn) Close() error { c.stop(); return c.Conn.Close() }

var contextUpgradePath = regexp.MustCompile(`^/api/v1/namespaces/[a-z0-9-]+/pods/[a-z0-9.-]+/(exec|attach|portforward)$`)
var contextEscapes = regexp.MustCompile(`(?i)%(?:25|2f|5c)`)

func validContextRequest(r *http.Request) bool {
	switch r.Method {
	case "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS":
	default:
		return false
	}
	u := r.URL
	if u.IsAbs() || u.Host != "" || u.Opaque != "" || u.User != nil || u.Fragment != "" || !strings.HasPrefix(u.Path, "/") ||
		strings.Contains(u.Path, "//") || strings.ContainsAny(u.Path, "\\;\x00\r\n") || contextEscapes.MatchString(u.EscapedPath()) {
		return false
	}
	if clean := path.Clean(u.Path); u.Path != clean && u.Path != clean+"/" {
		return false
	}
	if upgrades := r.Header.Values("Upgrade"); len(upgrades) > 0 {
		if len(upgrades) != 1 || !contextUpgradePath.MatchString(u.Path) ||
			(!strings.EqualFold(upgrades[0], "websocket") && !strings.EqualFold(upgrades[0], "SPDY/3.1")) {
			return false
		}
	}
	// Kubernetes also understands bearer credentials disguised as WebSocket
	// subprotocols. The sole upstream identity is the active client.
	for _, v := range r.Header.Values("Sec-WebSocket-Protocol") {
		if strings.Contains(strings.ToLower(v), "bearer.authorization.k8s.io") {
			return false
		}
	}
	return true
}

func (s *server) contextProxy(live *activeClient, target *url.URL, host, token string) http.Handler {
	proxy := httputil.ReverseProxy{
		Transport:     live.client.http.Transport,
		FlushInterval: -1,
		ErrorLog:      log.New(io.Discard, "", 0),
		Rewrite: func(p *httputil.ProxyRequest) {
			p.SetURL(target)
			p.Out.Host = target.Host
			p.Out.Trailer = nil
			// Never pass the local bearer, cookies, user-supplied auth,
			// impersonation or forwarding headers to the cluster.
			for name := range p.Out.Header {
				switch strings.ToLower(name) {
				case "accept", "accept-encoding", "content-type", "content-encoding", "user-agent",
					"if-match", "if-none-match", "if-modified-since", "if-unmodified-since", "cache-control",
					"upgrade", "connection", "x-stream-protocol-version", "sec-websocket-key", "sec-websocket-version",
					"sec-websocket-protocol", "sec-websocket-extensions":
				default:
					delete(p.Out.Header, name)
				}
			}
		},
		ModifyResponse: func(r *http.Response) error {
			if r.StatusCode >= 300 && r.StatusCode < 400 && r.StatusCode != http.StatusNotModified {
				return errors.New("redirect refused")
			}
			for _, h := range []string{"Location", "Refresh", "Alt-Svc", "Set-Cookie", "Proxy-Authenticate", "Authorization"} {
				r.Header.Del(h)
			}
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, _ error) {
			http.Error(w, "Kubernetes API unavailable", http.StatusBadGateway)
		},
	}
	want := []byte("Bearer " + token)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil || r.Host != host || len(r.Header.Values("Authorization")) != 1 || subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), want) != 1 {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		// Dropping --as and proceeding could execute a command with the
		// active identity's broader permissions than the caller intended.
		for name := range r.Header {
			if strings.HasPrefix(strings.ToLower(name), "impersonate-") {
				http.Error(w, "This session cannot override the Kubernetes identity", http.StatusBadRequest)
				return
			}
		}
		if !validContextRequest(r) {
			http.Error(w, "Invalid Kubernetes request", http.StatusBadRequest)
			return
		}
		if r.Context().Err() != nil || s.currentClient(live.profile) != live {
			http.Error(w, "Cluster session ended", http.StatusServiceUnavailable)
			return
		}
		proxy.ServeHTTP(w, r)
	})
}
