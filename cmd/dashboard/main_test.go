package main

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
		{loopbackIPv4, true},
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
		{loopbackIPv4, false},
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
		"non-loopback":     {flagFile, page, flagListen, "0.0.0.0:8096"},
		"hostname":         {flagFile, page, flagListen, "localhost:8096"},
		"unknown flag":     {flagFile, page, "--dir", "/"},
		"positional extra": {flagFile, page, "extra"},
	}
	for name, args := range cases {
		t.Run(name, func(t *testing.T) {
			if code := run(args); code != 2 {
				t.Errorf("run(%v) = %d, want 2", args, code)
			}
		})
	}
}

const (
	testPassword = "correct horse battery staple" // 28 bytes
	publicHost   = "dash.up.railway.app"
	publicAddr   = "0.0.0.0:8097"

	flagFile         = "--file"
	flagListen       = "--listen"
	flagPublicListen = "--public-listen"
	flagPublicHost   = "--public-host"
	flagPasswordFile = "--password-file"
)

// publicRequest sends one request to a public handler. Credentials are only
// attached when user or pass is non-empty.
func publicRequest(t *testing.T, h http.Handler, method, target, host, user, pass string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequestWithContext(t.Context(), method, target, http.NoBody)
	req.Host = host
	if user != "" || pass != "" {
		req.SetBasicAuth(user, pass)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestPublicRequiresBasicAuth(t *testing.T) {
	h := newPublicHandler(writePage(t, t.TempDir(), testPage), []string{publicHost}, []byte(testPassword))

	missing := publicRequest(t, h, http.MethodGet, "/", publicHost, "", "")
	if missing.Code != http.StatusUnauthorized {
		t.Fatalf("no credentials: status = %d, want 401", missing.Code)
	}
	if got := missing.Header().Get("WWW-Authenticate"); got != wwwAuthenticate {
		t.Errorf("WWW-Authenticate = %q, want %q", got, wwwAuthenticate)
	}

	for name, rec := range map[string]*httptest.ResponseRecorder{
		"wrong user": publicRequest(t, h, http.MethodGet, "/", publicHost, "root", testPassword),
		"wrong pass": publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, "wrong password"),
	} {
		if rec.Code != http.StatusUnauthorized {
			t.Errorf("%s: status = %d, want 401", name, rec.Code)
		}
		if rec.Body.String() != missing.Body.String() {
			t.Errorf("%s: body = %q, want the same refusal as missing credentials %q", name, rec.Body.String(), missing.Body.String())
		}
		if got := rec.Header().Get("WWW-Authenticate"); got != wwwAuthenticate {
			t.Errorf("%s: WWW-Authenticate = %q, want %q", name, got, wwwAuthenticate)
		}
	}

	ok := publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, testPassword)
	if ok.Code != http.StatusOK {
		t.Fatalf("correct credentials: status = %d, want 200", ok.Code)
	}
	if ok.Body.String() != testPage {
		t.Errorf("body = %q, want the page", ok.Body.String())
	}
	if got := ok.Header().Get("Content-Security-Policy"); got != pageCSP {
		t.Errorf("Content-Security-Policy = %q, want %q", got, pageCSP)
	}
}

func TestPublicHealthzNeedsNoAuth(t *testing.T) {
	h := newPublicHandler(writePage(t, t.TempDir(), testPage), []string{publicHost}, []byte(testPassword))
	rec := publicRequest(t, h, http.MethodGet, "/healthz", publicHost, "", "")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if rec.Body.String() != msgHealthz {
		t.Errorf("body = %q, want %q", rec.Body.String(), msgHealthz)
	}
}

func TestPublicAuthBeforeMethod(t *testing.T) {
	h := newPublicHandler(writePage(t, t.TempDir(), testPage), []string{publicHost}, []byte(testPassword))

	if rec := publicRequest(t, h, http.MethodPost, "/", publicHost, "", ""); rec.Code != http.StatusUnauthorized {
		t.Errorf("unauthenticated POST /: status = %d, want 401", rec.Code)
	}
	rec := publicRequest(t, h, http.MethodPost, "/", publicHost, authUser, testPassword)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("authenticated POST /: status = %d, want 405", rec.Code)
	}
	if got := rec.Header().Get("Allow"); got != "GET, HEAD" {
		t.Errorf("Allow = %q, want \"GET, HEAD\"", got)
	}
	if rec := publicRequest(t, h, http.MethodPost, "/healthz", publicHost, "", ""); rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST /healthz: status = %d, want 405", rec.Code)
	}
}

func TestPublicHostHeader(t *testing.T) {
	h := newPublicHandler(writePage(t, t.TempDir(), testPage), []string{publicHost}, []byte(testPassword))
	cases := []struct {
		host string
		ok   bool
	}{
		{publicHost, true},
		{"DASH.UP.RAILWAY.APP", true},
		{publicHost + ":443", true},
		{publicHost + ":8097", true},
		{"evil.example", false},
		{publicHost + ".evil.example", false},
		{"www." + publicHost, false},
		{publicHost + ":", false},
		{publicHost + ":0", false},
		{loopbackIPv4, false},
		{"[::1]", false},
		{"", false},
	}
	for _, tc := range cases {
		t.Run(tc.host, func(t *testing.T) {
			rec := publicRequest(t, h, http.MethodGet, "/", tc.host, authUser, testPassword)
			if tc.ok && rec.Code != http.StatusOK {
				t.Errorf("status = %d, want 200", rec.Code)
			}
			if !tc.ok && (rec.Code != http.StatusMisdirectedRequest || rec.Body.String() != msgMisdirected) {
				t.Errorf("got %d %q, want 421 with the fixed body", rec.Code, rec.Body.String())
			}
		})
	}
}

func TestPublicSendsHSTS(t *testing.T) {
	h := newPublicHandler(writePage(t, t.TempDir(), testPage), []string{publicHost}, []byte(testPassword))
	cases := map[string]*httptest.ResponseRecorder{
		"page 200":    publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, testPassword),
		"refused 401": publicRequest(t, h, http.MethodGet, "/", publicHost, "", ""),
		"foreign 421": publicRequest(t, h, http.MethodGet, "/", "evil.example", authUser, testPassword),
		"healthz":     publicRequest(t, h, http.MethodGet, "/healthz", publicHost, "", ""),
	}
	for name, rec := range cases {
		if got := rec.Header().Get("Strict-Transport-Security"); got != hstsValue {
			t.Errorf("%s: Strict-Transport-Security = %q, want %q", name, got, hstsValue)
		}
	}
}

func TestReadPassword(t *testing.T) {
	dir := t.TempDir()
	write := func(name, content string) string {
		t.Helper()
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}

	good := write("good", testPassword+"\r\nignored second line\n")
	got, err := readPassword(good)
	if err != nil {
		t.Fatalf("readPassword(good) = %v", err)
	}
	if string(got) != testPassword {
		t.Errorf("password = %q, want the first line without its CRLF", got)
	}

	short := strings.Repeat("a", minPasswordBytes-1)
	if _, err := readPassword(write("short", short+"\n")); err == nil {
		t.Error("a too-short password was accepted")
	} else if strings.Contains(err.Error(), short) {
		t.Errorf("the error echoes the password value: %v", err)
	}

	cases := map[string]string{
		"missing":      filepath.Join(dir, "absent"),
		"directory":    dir,
		"control char": write("control", strings.Repeat("a", minPasswordBytes)+"\x00\n"),
		"tab":          write("tab", strings.Repeat("a", minPasswordBytes)+"\t\n"),
		"delete":       write("delete", strings.Repeat("a", minPasswordBytes)+"\x7f\n"),
	}
	for name, path := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := readPassword(path); err == nil {
				t.Errorf("readPassword(%q) accepted a bad file", path)
			}
		})
	}
}

func TestPublicThrottleLocksOutClient(t *testing.T) {
	page := writePage(t, t.TempDir(), testPage)
	h, ok := newPublicHandler(page, []string{publicHost}, []byte(testPassword)).(*handler)
	if !ok {
		t.Fatal("newPublicHandler did not return *handler")
	}
	now := time.Unix(0, 0)
	h.throttle = newThrottle()
	h.throttle.now = func() time.Time { return now }

	for i := 1; i <= maxFailedAttempts; i++ {
		rec := publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, "wrong password")
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("failure %d: status = %d, want 401", i, rec.Code)
		}
	}
	for name, pass := range map[string]string{"wrong password": "wrong password", "no password": ""} {
		user := authUser
		if pass == "" {
			user = ""
		}
		locked := publicRequest(t, h, http.MethodGet, "/", publicHost, user, pass)
		if locked.Code != http.StatusTooManyRequests || locked.Body.String() != msgTooManyAttempts {
			t.Fatalf("%s after %d failures: got %d %q, want 429 %q", name, maxFailedAttempts, locked.Code, locked.Body.String(), msgTooManyAttempts)
		}
	}
	if rec := publicRequest(t, h, http.MethodGet, "/healthz", publicHost, "", ""); rec.Code != http.StatusOK {
		t.Errorf("/healthz during the lockout = %d, want 200", rec.Code)
	}

	// A correct guess during the lockout looks like any other: 429.
	if rec := publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, testPassword); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("correct credentials during the lockout: status = %d, want 429", rec.Code)
	}
	// Another client is unaffected.
	other := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/", http.NoBody)
	other.Host = publicHost
	other.RemoteAddr = "192.0.2.200:1234"
	other.SetBasicAuth(authUser, testPassword)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, other)
	if rec.Code != http.StatusOK {
		t.Errorf("another client during the lockout: status = %d, want 200", rec.Code)
	}

	now = now.Add(lockoutDuration + time.Second)
	if rec := publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, testPassword); rec.Code != http.StatusOK {
		t.Fatalf("after the lockout expired: status = %d, want 200", rec.Code)
	}
	if rec := publicRequest(t, h, http.MethodGet, "/", publicHost, authUser, "wrong password"); rec.Code != http.StatusUnauthorized {
		t.Errorf("after a successful reset: status = %d, want 401", rec.Code)
	}
}

func TestThrottleExpiredLockoutStartsAFreshWindow(t *testing.T) {
	now := time.Unix(0, 0)
	th := newThrottle()
	th.now = func() time.Time { return now }
	for range maxFailedAttempts {
		th.fail("a")
	}
	if !th.locked("a") {
		t.Fatal("not locked after the maximum failures")
	}
	// Still inside the failure window, but past the lockout.
	now = now.Add(lockoutDuration + time.Second)
	if th.locked("a") {
		t.Fatal("still locked after the lockout expired")
	}
	th.fail("a")
	if th.locked("a") {
		t.Error("one failure after an expired lockout locked the client again")
	}
}

func TestThrottleEvictsUnlockedEntriesFirst(t *testing.T) {
	now := time.Unix(0, 0)
	th := newThrottle()
	th.now = func() time.Time { return now }
	for range maxFailedAttempts {
		th.fail("victim")
	}
	for i := range maxThrottleEntries + 50 {
		now = now.Add(time.Millisecond)
		th.fail(fmt.Sprintf("flood-%d", i))
	}
	if len(th.clients) > maxThrottleEntries {
		t.Errorf("throttle holds %d entries, want at most %d", len(th.clients), maxThrottleEntries)
	}
	if !th.locked("victim") {
		t.Error("flooding the throttle with new keys cleared an active lockout")
	}
}

// edgeAddr stands for the address Railway's edge appends to X-Forwarded-For.
const edgeAddr = "198.51.100.7"

func TestClientKey(t *testing.T) {
	cases := []struct {
		name string
		xff  []string
		want string
	}{
		{"no header", nil, "192.0.2.1"},
		{"one value", []string{edgeAddr}, edgeAddr},
		{"client-supplied prefix", []string{"203.0.113.9, 198.51.100.7"}, edgeAddr},
		{"several lines", []string{"203.0.113.9", edgeAddr}, edgeAddr},
		{"empty last value", []string{"203.0.113.9, "}, "192.0.2.1"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			req := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/", http.NoBody)
			req.RemoteAddr = "192.0.2.1:4321"
			for _, v := range c.xff {
				req.Header.Add("X-Forwarded-For", v)
			}
			if got := clientKey(req); got != c.want {
				t.Errorf("clientKey = %q, want %q", got, c.want)
			}
		})
	}
}

func TestValidatePublicListen(t *testing.T) {
	cases := []struct {
		addr string
		ok   bool
	}{
		{publicAddr, true},
		{"[::]:8097", true},
		{"127.0.0.1:8097", true},
		{"10.1.2.3:1", true},
		{"[2001:db8::1]:8097", true},
		{"localhost:8097", false},
		{":8097", false},
		{"example.com:8097", false},
		{"[::ffff:127.0.0.1]:8097", false},
		{"[fe80::1%lo]:8097", false},
		{"[::]:0", false},
		{"0.0.0.0:65536", false},
		{"0.0.0.0:", false},
		{"0.0.0.0", false},
		{"", false},
	}
	for _, tc := range cases {
		t.Run(tc.addr, func(t *testing.T) {
			if err := validatePublicListen(tc.addr); (err == nil) != tc.ok {
				t.Errorf("validatePublicListen(%q) = %v, want ok=%v", tc.addr, err, tc.ok)
			}
		})
	}
}

func TestValidatePublicHost(t *testing.T) {
	names, err := validatePublicHost("Dash.Up.Railway.App, www.example.com")
	if err != nil {
		t.Fatalf("validatePublicHost = %v", err)
	}
	want := []string{"dash.up.railway.app", "www.example.com"}
	if len(names) != len(want) {
		t.Fatalf("names = %v, want %v", names, want)
	}
	for i := range want {
		if names[i] != want[i] {
			t.Errorf("names[%d] = %q, want %q", i, names[i], want[i])
		}
	}

	for _, spec := range []string{
		"", ",", "a,,b", "dash up", "https://x", "*", "a_b", ".", "-x", "x-", "a..b", "dash.up.railway.app:443",
	} {
		t.Run(spec, func(t *testing.T) {
			if _, err := validatePublicHost(spec); err == nil {
				t.Errorf("validatePublicHost(%q) accepted a bad name", spec)
			}
		})
	}
}

func TestBadPublicConfigurationKeepsLoopback(t *testing.T) {
	page := writePage(t, t.TempDir(), testPage)
	pw := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(pw, []byte(testPassword+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cases := map[string][]string{
		"hostname public listen":         {flagFile, page, flagPublicListen, "localhost:8097", flagPublicHost, publicHost, flagPasswordFile, pw},
		"public listen without host":     {flagFile, page, flagPublicListen, publicAddr, flagPasswordFile, pw},
		"public listen without password": {flagFile, page, flagPublicListen, publicAddr, flagPublicHost, publicHost},
		"bad public host":                {flagFile, page, flagPublicListen, publicAddr, flagPublicHost, "bad host", flagPasswordFile, pw},
		"missing password file":          {flagFile, page, flagPublicListen, publicAddr, flagPublicHost, publicHost, flagPasswordFile, filepath.Join(t.TempDir(), "absent")},
	}
	for name, args := range cases {
		t.Run(name, func(t *testing.T) {
			cfg := loadConfig(args)
			if cfg == nil {
				t.Fatalf("loadConfig(%v) refused the whole configuration; want the loopback listener kept", args)
			}
			if cfg.publicAddr != "" || cfg.password != nil {
				t.Errorf("loadConfig(%v) kept a public listener (%q); want none", args, cfg.publicAddr)
			}
		})
	}
}

func TestPublicBindFailureKeepsLoopback(t *testing.T) {
	var lc net.ListenConfig
	busy, err := lc.Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	free, err := lc.Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	loopAddr := free.Addr().String()
	_ = free.Close()

	cfg := &config{
		file:        writePage(t, t.TempDir(), testPage),
		listen:      loopAddr,
		publicAddr:  busy.Addr().String(),
		publicHosts: []string{publicHost},
		password:    []byte(testPassword),
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan int, 1)
	go func() { done <- serve(ctx, cfg) }()

	deadline := time.Now().Add(5 * time.Second)
	for {
		select {
		case code := <-done:
			t.Fatalf("serve exited with %d after the public bind failed; want the loopback listener kept", code)
		default:
		}
		req, _ := http.NewRequestWithContext(t.Context(), http.MethodGet, "http://"+loopAddr+"/healthz", http.NoBody)
		if resp, err := http.DefaultClient.Do(req); err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("loopback /healthz = %d, want 200", resp.StatusCode)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the loopback listener never answered")
		}
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	if code := <-done; code != 0 {
		t.Errorf("serve after cancel = %d, want 0", code)
	}
}
