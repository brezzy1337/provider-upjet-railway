package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const testPage = "<!doctype html><title>t</title><style>b{}</style><p>one</p>"

// do sends one request to the handler; host "" means the default "localhost".
func do(t *testing.T, h http.Handler, method, target, host string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequestWithContext(t.Context(), method, target, http.NoBody)
	req.Host = "localhost"
	if host != "" {
		req.Host = host
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func writePage(t *testing.T, dir, content string) string {
	t.Helper()
	path := filepath.Join(dir, "index.html")
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(tmp, path); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestPageServedWithHeaders(t *testing.T) {
	h := newHandler(writePage(t, t.TempDir(), testPage))
	want := map[string]string{
		"Content-Type":                 "text/html; charset=utf-8",
		"Cache-Control":                "no-store",
		"X-Content-Type-Options":       "nosniff",
		"X-Frame-Options":              "DENY",
		"Referrer-Policy":              "no-referrer",
		"Cross-Origin-Resource-Policy": "same-origin",
		"Content-Security-Policy":      pageCSP,
	}
	for _, method := range []string{http.MethodGet, http.MethodHead} {
		t.Run(method, func(t *testing.T) {
			rec := do(t, h, method, "/", "")
			if rec.Code != http.StatusOK {
				t.Fatalf("status = %d, want 200", rec.Code)
			}
			for k, v := range want {
				if got := rec.Header().Get(k); got != v {
					t.Errorf("%s = %q, want %q", k, got, v)
				}
			}
			if method == http.MethodGet && rec.Body.String() != testPage {
				t.Errorf("body = %q, want the page", rec.Body.String())
			}
		})
	}
}

func TestSecurityHeadersOnEveryResponse(t *testing.T) {
	h := newHandler(filepath.Join(t.TempDir(), "absent.html"))
	cases := map[string]*httptest.ResponseRecorder{
		"503":     do(t, h, http.MethodGet, "/", ""),
		"404":     do(t, h, http.MethodGet, "/nope", ""),
		"405":     do(t, h, http.MethodPost, "/", ""),
		"421":     do(t, h, http.MethodGet, "/", "evil.example"),
		"healthz": do(t, h, http.MethodGet, "/healthz", ""),
	}
	for name, rec := range cases {
		for k, v := range map[string]string{
			"Cache-Control":                "no-store",
			"X-Content-Type-Options":       "nosniff",
			"X-Frame-Options":              "DENY",
			"Referrer-Policy":              "no-referrer",
			"Cross-Origin-Resource-Policy": "same-origin",
			"Content-Type":                 "text/plain; charset=utf-8",
		} {
			if got := rec.Header().Get(k); got != v {
				t.Errorf("%s: %s = %q, want %q", name, k, got, v)
			}
		}
	}
}

func TestReplacedFileIsPickedUp(t *testing.T) {
	dir := t.TempDir()
	h := newHandler(writePage(t, dir, testPage))
	if got := do(t, h, http.MethodGet, "/", "").Body.String(); got != testPage {
		t.Fatalf("first body = %q", got)
	}
	writePage(t, dir, "<p>two</p>")
	if got := do(t, h, http.MethodGet, "/", "").Body.String(); got != "<p>two</p>" {
		t.Fatalf("second body = %q, want the replaced page", got)
	}
}

func TestPageFailures(t *testing.T) {
	dir := t.TempDir()
	big := filepath.Join(dir, "big.html")
	if err := os.WriteFile(big, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(big, maxPageBytes+1); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name, file string
		status     int
		body       string
	}{
		{"missing file", filepath.Join(dir, "absent.html"), http.StatusServiceUnavailable, msgNotGenerated},
		{"directory", dir, http.StatusInternalServerError, msgUnavailable},
		{"oversized file", big, http.StatusInternalServerError, msgUnavailable},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rec := do(t, newHandler(tc.file), http.MethodGet, "/", "")
			if rec.Code != tc.status {
				t.Errorf("status = %d, want %d", rec.Code, tc.status)
			}
			if rec.Body.String() != tc.body {
				t.Errorf("body = %q, want the fixed text %q", rec.Body.String(), tc.body)
			}
			if strings.Contains(rec.Body.String(), dir) {
				t.Errorf("body leaks the path: %q", rec.Body.String())
			}
			if rec.Header().Get("Content-Security-Policy") != "" {
				t.Errorf("a failure carries the page CSP header")
			}
		})
	}
}

func TestHostHeader(t *testing.T) {
	h := newHandler(writePage(t, t.TempDir(), testPage))
	cases := []struct {
		host string
		ok   bool
	}{
		{"localhost", true},
		{"LOCALHOST:8096", true},
		{"localhost:8096", true},
		{"127.0.0.1", true},
		{"127.0.0.1:8096", true},
		{"[::1]", true},
		{"[::1]:8096", true},
		{"evil.example", false},
		{"evil.example:8096", false},
		{"localhost.evil.example", false},
		{"localhost.", false},
		{"127.0.0.2", false},
		{"0.0.0.0:8096", false},
		{"::1", false},
		{"[::1", false},
		{"localhost:abc", false},
		{"localhost:", false},
		{"10.0.0.1", false},
	}
	for _, tc := range cases {
		t.Run(tc.host, func(t *testing.T) {
			for _, target := range []string{"/", "/healthz"} {
				rec := do(t, h, http.MethodGet, target, tc.host)
				if tc.ok && rec.Code != http.StatusOK {
					t.Errorf("%s: status = %d, want 200", target, rec.Code)
				}
				if !tc.ok && (rec.Code != http.StatusMisdirectedRequest || rec.Body.String() != msgMisdirected) {
					t.Errorf("%s: got %d %q, want 421 with the fixed body", target, rec.Code, rec.Body.String())
				}
			}
		})
	}
	t.Run("empty", func(t *testing.T) {
		if hostAllowed("") {
			t.Error("an empty Host is accepted")
		}
	})
}

func TestMethodsAndPaths(t *testing.T) {
	dir := t.TempDir()
	h := newHandler(writePage(t, dir, testPage))
	cases := []struct {
		method, target string
		status         int
	}{
		{http.MethodPost, "/", http.StatusMethodNotAllowed},
		{http.MethodPut, "/", http.StatusMethodNotAllowed},
		{http.MethodDelete, "/healthz", http.StatusMethodNotAllowed},
		{http.MethodOptions, "/", http.StatusMethodNotAllowed},
		{http.MethodGet, "/index.html", http.StatusNotFound},
		{http.MethodGet, "/healthz/", http.StatusNotFound},
		{http.MethodGet, "//", http.StatusNotFound},
		{http.MethodGet, "/../etc/passwd", http.StatusNotFound},
		{http.MethodGet, dir + "/index.html", http.StatusNotFound},
		{http.MethodHead, "/nope", http.StatusNotFound},
		{http.MethodGet, "/?x=1", http.StatusOK},
	}
	for _, tc := range cases {
		t.Run(tc.method+" "+tc.target, func(t *testing.T) {
			rec := do(t, h, tc.method, tc.target, "")
			if rec.Code != tc.status {
				t.Fatalf("status = %d, want %d", rec.Code, tc.status)
			}
			if tc.status == http.StatusMethodNotAllowed && rec.Header().Get("Allow") != "GET, HEAD" {
				t.Errorf("Allow = %q, want \"GET, HEAD\"", rec.Header().Get("Allow"))
			}
			if tc.status != http.StatusOK && strings.Contains(rec.Body.String(), "one") {
				t.Errorf("a refused request returned the page")
			}
		})
	}
}

func TestHealthzWithoutFile(t *testing.T) {
	h := newHandler(filepath.Join(t.TempDir(), "absent.html"))
	for _, method := range []string{http.MethodGet, http.MethodHead} {
		rec := do(t, h, method, "/healthz", "")
		if rec.Code != http.StatusOK {
			t.Errorf("%s: status = %d, want 200", method, rec.Code)
		}
		if method == http.MethodGet && rec.Body.String() != "ok\n" {
			t.Errorf("body = %q, want ok", rec.Body.String())
		}
	}
}

func TestValidateListen(t *testing.T) {
	cases := []struct {
		addr string
		ok   bool
	}{
		{"127.0.0.1:8096", true},
		{"[::1]:8096", true},
		{"127.5.5.5:1", true},
		{"127.0.0.1:65535", true},
		{"0.0.0.0:8096", false},
		{":8096", false},
		{"localhost:8096", false},
		{"10.0.0.1:80", false},
		{"example.com:80", false},
		{"[::]:8096", false},
		{"[::ffff:127.0.0.1]:8096", false},
		{"[::1%lo]:8096", false},
		{"127.0.0.1", false},
		{"127.0.0.1:", false},
		{"127.0.0.1:0", false},
		{"127.0.0.1:65536", false},
		{"127.0.0.1:-1", false},
		{"127.0.0.1:+80", false},
		{"127.0.0.1:http", false},
		{"", false},
	}
	for _, tc := range cases {
		t.Run(tc.addr, func(t *testing.T) {
			if err := validateListen(tc.addr); (err == nil) != tc.ok {
				t.Errorf("validateListen(%q) = %v, want ok=%v", tc.addr, err, tc.ok)
			}
		})
	}
}

func TestRunRefusesBadConfiguration(t *testing.T) {
	page := writePage(t, t.TempDir(), testPage)
	cases := map[string][]string{
		"no file":          {},
		"non-loopback":     {"--file", page, "--listen", "0.0.0.0:8096"},
		"hostname":         {"--file", page, "--listen", "localhost:8096"},
		"unknown flag":     {"--file", page, "--dir", "/"},
		"positional extra": {"--file", page, "extra"},
	}
	for name, args := range cases {
		t.Run(name, func(t *testing.T) {
			if code := run(args); code != 2 {
				t.Errorf("run(%v) = %d, want 2", args, code)
			}
		})
	}
}
