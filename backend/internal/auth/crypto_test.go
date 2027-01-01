package auth

import (
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
)

func TestPasswordHashAndVerify(t *testing.T) {
	h, err := HashPassword("correct horse battery")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(h, "$argon2id$v=19$m=19456,t=2,p=1$") {
		t.Errorf("unexpected PHC prefix: %s", h)
	}
	h2, _ := HashPassword("correct horse battery")
	if h == h2 {
		t.Error("hashes of the same password must differ (random salt)")
	}
	if ok, err := VerifyPassword("correct horse battery", h); err != nil || !ok {
		t.Errorf("verify correct = %v, %v", ok, err)
	}
	if ok, err := VerifyPassword("wrong password", h); err != nil || ok {
		t.Errorf("verify wrong = %v, %v", ok, err)
	}
	// Hashes made with other parameters still verify (params come from the string).
	p, err := parsePHC(h)
	if err != nil || p.memory != argonMemoryKiB || p.time != argonTime || p.threads != argonThreads || len(p.salt) != 16 || len(p.key) != 32 {
		t.Errorf("parsePHC = %+v, %v", p, err)
	}
}

func TestVerifyRejectsMalformedHashes(t *testing.T) {
	good, _ := HashPassword("x")
	parts := strings.Split(good, "$")
	for name, h := range map[string]string{
		"empty":        "",
		"bcrypt":       "$2a$10$abcdefghijklmnopqrstuuvwxyz",
		"argon2i":      strings.Replace(good, "argon2id", "argon2i", 1),
		"bad version":  strings.Replace(good, "v=19", "v=16", 1),
		"huge memory":  strings.Replace(good, "m=19456", "m=99999999", 1),
		"zero time":    strings.Replace(good, "t=2", "t=0", 1),
		"bad salt b64": strings.Join([]string{"", parts[1], parts[2], parts[3], "!!!", parts[5]}, "$"),
		"short key":    strings.Join([]string{"", parts[1], parts[2], parts[3], parts[4], "AAAA"}, "$"),
		"extra part":   good + "$x",
	} {
		if ok, err := VerifyPassword("x", h); err == nil || ok {
			t.Errorf("%s: VerifyPassword = %v, %v; want error", name, ok, err)
		}
	}
}

type testClock struct{ t time.Time }

func (c *testClock) now() time.Time          { return c.t }
func (c *testClock) advance(d time.Duration) { c.t = c.t.Add(d) }

var secret = []byte("0123456789abcdef0123456789abcdef")

func TestAccessTokens(t *testing.T) {
	clk := &testClock{t: time.Now()}
	iss := NewTokenIssuer(secret, 15*time.Minute, clk.now)
	uid, sid := uuid.New(), uuid.New()

	tok, exp, err := iss.Issue(uid, sid)
	if err != nil {
		t.Fatal(err)
	}
	if d := exp.Sub(clk.t); d < 14*time.Minute || d > 15*time.Minute {
		t.Errorf("expiry in %v, want ~15m", d)
	}
	id, err := iss.Verify(tok)
	if err != nil || id.UserID != uid || id.SessionID != sid {
		t.Fatalf("Verify = %+v, %v", id, err)
	}

	t.Run("wrong secret", func(t *testing.T) {
		other := NewTokenIssuer([]byte("ffffffffffffffffffffffffffffffff"), time.Minute, clk.now)
		if _, err := other.Verify(tok); err == nil {
			t.Error("accepted token signed with another secret")
		}
	})
	t.Run("tampered", func(t *testing.T) {
		if _, err := iss.Verify(tok[:len(tok)-2] + "xx"); err == nil {
			t.Error("accepted tampered token")
		}
	})
	t.Run("wrong algorithm", func(t *testing.T) {
		claims := jwt.MapClaims{"sub": uid.String(), "sid": sid.String(), "iss": "moneta", "aud": "moneta-api",
			"iat": clk.t.Unix(), "exp": clk.t.Add(time.Hour).Unix()}
		hs512, _ := jwt.NewWithClaims(jwt.SigningMethodHS512, claims).SignedString(secret)
		if _, err := iss.Verify(hs512); err == nil {
			t.Error("accepted HS512 token")
		}
		none, _ := jwt.NewWithClaims(jwt.SigningMethodNone, claims).SignedString(jwt.UnsafeAllowNoneSignatureType)
		if _, err := iss.Verify(none); err == nil {
			t.Error("accepted alg=none token")
		}
	})
	t.Run("wrong audience", func(t *testing.T) {
		claims := jwt.MapClaims{"sub": uid.String(), "sid": sid.String(), "iss": "moneta", "aud": "other",
			"iat": clk.t.Unix(), "exp": clk.t.Add(time.Hour).Unix()}
		s, _ := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(secret)
		if _, err := iss.Verify(s); err == nil {
			t.Error("accepted token for another audience")
		}
	})
	t.Run("missing sid", func(t *testing.T) {
		claims := jwt.MapClaims{"sub": uid.String(), "iss": "moneta", "aud": "moneta-api",
			"iat": clk.t.Unix(), "exp": clk.t.Add(time.Hour).Unix()}
		s, _ := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(secret)
		if _, err := iss.Verify(s); err == nil {
			t.Error("accepted token without sid")
		}
	})
	t.Run("expired", func(t *testing.T) {
		clk.advance(16 * time.Minute)
		if _, err := iss.Verify(tok); err == nil {
			t.Error("accepted expired token")
		}
	})
}

func TestRefreshTokenGeneration(t *testing.T) {
	a, ha, err := newRefreshToken()
	if err != nil {
		t.Fatal(err)
	}
	b, _, _ := newRefreshToken()
	if a == b || len(a) != 43 || len(ha) != 32 {
		t.Errorf("tokens %q %q, hash len %d", a, b, len(ha))
	}
	if string(hashRefreshToken(a)) != string(ha) {
		t.Error("hash not deterministic")
	}
}

func TestRateLimiter(t *testing.T) {
	clk := &testClock{t: time.Now()}
	l := newRateLimiter(2, time.Minute, clk.now)
	for i := 0; i < 2; i++ {
		if b, _ := l.blocked("k"); b {
			t.Fatalf("blocked after %d hits", i)
		}
		l.add("k")
	}
	b, wait := l.blocked("k")
	if !b || wait <= 0 || wait > time.Minute {
		t.Fatalf("blocked = %v, wait %v", b, wait)
	}
	if b, _ := l.blocked("other"); b {
		t.Error("keys are not independent")
	}
	clk.advance(time.Minute)
	if b, _ := l.blocked("k"); b {
		t.Error("window did not reset")
	}
}

func TestNormalizeEmail(t *testing.T) {
	for in, want := range map[string]bool{
		"  Brian@Example.COM ": true,
		"a@b.co":               true,
		"no-at-sign":           false,
		"a@localhost":          false,
		"Name <a@b.co>":        false,
		"a b@c.co":             false,
		"":                     false,
	} {
		got, ok := normalizeEmail(in)
		if ok != want {
			t.Errorf("normalizeEmail(%q) ok = %v, want %v", in, ok, want)
		}
		if ok && got != strings.ToLower(strings.TrimSpace(in)) {
			t.Errorf("normalizeEmail(%q) = %q", in, got)
		}
	}
}

func TestClientIP(t *testing.T) {
	r := httptest.NewRequest("POST", "/", nil)
	r.RemoteAddr = "10.0.0.1:5555"
	r.Header.Set("X-Forwarded-For", "1.2.3.4, 5.6.7.8")
	if got := (&Module{}).clientIP(r); got != "10.0.0.1" {
		t.Errorf("untrusted proxy: %q", got)
	}
	if got := (&Module{trustProxy: true}).clientIP(r); got != "5.6.7.8" {
		t.Errorf("trusted proxy: %q", got)
	}
}
