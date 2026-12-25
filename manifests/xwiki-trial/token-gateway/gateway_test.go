package main

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/MicahParks/jwkset"
	"github.com/MicahParks/keyfunc/v3"
	"github.com/golang-jwt/jwt/v5"
)

const (
	testUpstreamIssuer = "https://test-upstream.invalid/"
	testAudience       = "test-audience"
	testIssuer         = "http://test-gateway.invalid"
	testSubject        = "test-subject"
	testKeyID          = "test-key"
	testUnknownKeyID   = "test-unknown-key"
	testGroupsClaim    = "test-groups"
	testGroup          = "test-group"
	testPath           = "/test/path"
	testQuery          = "test=query"
	testBody           = "test-body"

	claimAudience = "aud"
	claimSubject  = "sub"
	claimExpiry   = "exp"

	rsaTestKeyBits = 2048
)

// upstream stands in for authentik: an RSA key, published as a key set at a
// URL the gateway reads it from.
type upstream struct {
	key  *rsa.PrivateKey
	keys jwt.Keyfunc
}

func newUpstream(t *testing.T) upstream {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, rsaTestKeyBits)
	if err != nil {
		t.Fatalf("generating the upstream key: %v", err)
	}
	jwk, err := jwkset.NewJWKFromKey(&key.PublicKey, jwkset.JWKOptions{
		Metadata: jwkset.JWKMetadataOptions{ALG: jwkset.AlgRS256, KID: testKeyID, USE: jwkset.UseSig},
	})
	if err != nil {
		t.Fatalf("making the upstream key set: %v", err)
	}
	set := jwkset.NewMemoryStorage()
	if err := set.KeyWrite(t.Context(), jwk); err != nil {
		t.Fatalf("making the upstream key set: %v", err)
	}
	publicSet, err := set.JSONPublic(t.Context())
	if err != nil {
		t.Fatalf("making the upstream key set: %v", err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(publicSet)
	}))
	t.Cleanup(server.Close)

	keys, err := keyfunc.NewDefaultCtx(t.Context(), []string{server.URL})
	if err != nil {
		t.Fatalf("reading the upstream key set: %v", err)
	}
	return upstream{key: key, keys: keys.Keyfunc}
}

// validClaims are the claims of a token the gateway accepts.
func validClaims() jwt.MapClaims {
	return jwt.MapClaims{
		claimIssuer:     testUpstreamIssuer,
		claimAudience:   testAudience,
		claimSubject:    testSubject,
		claimExpiry:     time.Now().Add(time.Minute).Unix(),
		testGroupsClaim: []any{testGroup},
	}
}

// withClaim returns valid claims with one claim set to value.
func withClaim(name string, value any) jwt.MapClaims {
	claims := validClaims()
	claims[name] = value
	return claims
}

func mint(t *testing.T, method jwt.SigningMethod, key any, keyID string, claims jwt.MapClaims) string {
	t.Helper()
	token := jwt.NewWithClaims(method, claims)
	token.Header[jwtHeaderKeyID] = keyID
	signed, err := token.SignedString(key)
	if err != nil {
		t.Fatalf("signing a test token: %v", err)
	}
	return signed
}

// forwarded is a request as XWiki's stand-in received it.
type forwarded struct {
	method        string
	host          string
	path          string
	rawQuery      string
	authorization string
	body          string
}

// newTestGateway starts a gateway in front of a stand-in for XWiki, which
// reports each request it gets on the returned channel.
func newTestGateway(t *testing.T, u upstream, key signingKey) (*httptest.Server, <-chan forwarded) {
	t.Helper()
	received := make(chan forwarded, 1)
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		received <- forwarded{
			method:        r.Method,
			host:          r.Host,
			path:          r.URL.Path,
			rawQuery:      r.URL.RawQuery,
			authorization: r.Header.Get(headerAuthorization),
			body:          string(body),
		}
	}))
	t.Cleanup(target.Close)
	targetURL, err := url.Parse(target.URL)
	if err != nil {
		t.Fatalf("parsing the target URL: %v", err)
	}

	cfg := config{upstreamIssuer: testUpstreamIssuer, audience: testAudience, issuer: testIssuer}
	gateway := httptest.NewServer(newGateway(cfg, u.keys, key, targetURL))
	t.Cleanup(gateway.Close)
	return gateway, received
}

func newTestSigningKey(t *testing.T) signingKey {
	t.Helper()
	key, err := newSigningKey(t.Context())
	if err != nil {
		t.Fatalf("making the gateway's key: %v", err)
	}
	return key
}

func send(t *testing.T, gateway *httptest.Server, authorization string) *http.Response {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodPut, gateway.URL+testPath+"?"+testQuery,
		strings.NewReader(testBody))
	if err != nil {
		t.Fatalf("making the request: %v", err)
	}
	if authorization != "" {
		req.Header.Set(headerAuthorization, authorization)
	}
	resp, err := gateway.Client().Do(req)
	if err != nil {
		t.Fatalf("sending the request: %v", err)
	}
	t.Cleanup(func() { _ = resp.Body.Close() })
	return resp
}

func TestGatewayChecksTokens(t *testing.T) {
	u := newUpstream(t)
	key := newTestSigningKey(t)
	otherKey, err := rsa.GenerateKey(rand.Reader, rsaTestKeyBits)
	if err != nil {
		t.Fatalf("generating another key: %v", err)
	}
	publicKeyBytes, err := x509.MarshalPKIXPublicKey(&u.key.PublicKey)
	if err != nil {
		t.Fatalf("encoding the upstream public key: %v", err)
	}
	without := func(name string) jwt.MapClaims {
		claims := validClaims()
		delete(claims, name)
		return claims
	}

	cases := map[string]struct {
		authorization func() string
		// Empty when the request should reach XWiki.
		expectedChallenge string
	}{
		"passes on a request with a valid token": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, validClaims())
			},
		},
		"accepts the bearer scheme in any case": {
			authorization: func() string {
				return "bEaReR " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, validClaims())
			},
		},
		"refuses a request without a token": {
			authorization:     func() string { return "" },
			expectedChallenge: challengeMissing,
		},
		"refuses a request with another scheme": {
			authorization:     func() string { return "Basic dGVzdDp0ZXN0" },
			expectedChallenge: challengeMissing,
		},
		"refuses a bearer header with no token": {
			authorization:     func() string { return "Bearer " },
			expectedChallenge: challengeMissing,
		},
		"refuses something that isn't a JWT": {
			authorization:     func() string { return "Bearer test-not-a-token" },
			expectedChallenge: challengeInvalid,
		},
		"refuses a token signed by another key under the same key ID": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodRS256, otherKey, testKeyID, validClaims())
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token signed with a key that isn't published": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodRS256, otherKey, testUnknownKeyID, validClaims())
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token signed with HMAC, using the public key as the secret": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodHS256, publicKeyBytes, testKeyID, validClaims())
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses an unsigned token": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodNone, jwt.UnsafeAllowNoneSignatureType, testKeyID,
					validClaims())
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token from another issuer": {
			authorization: func() string {
				claims := withClaim(claimIssuer, "https://test-other.invalid/")
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, claims)
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token for another audience": {
			authorization: func() string {
				claims := withClaim(claimAudience, "test-other-audience")
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, claims)
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses an expired token": {
			authorization: func() string {
				claims := withClaim(claimExpiry, time.Now().Add(-time.Minute).Unix())
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, claims)
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token without an expiry": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, without(claimExpiry))
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token without a subject": {
			authorization: func() string {
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, without(claimSubject))
			},
			expectedChallenge: challengeInvalid,
		},
		"refuses a token with an empty subject": {
			authorization: func() string {
				claims := withClaim(claimSubject, "")
				return "Bearer " + mint(t, jwt.SigningMethodRS256, u.key, testKeyID, claims)
			},
			expectedChallenge: challengeInvalid,
		},
	}
	for name, test := range cases {
		t.Run(name, func(t *testing.T) {
			gateway, received := newTestGateway(t, u, key)
			resp := send(t, gateway, test.authorization())

			if test.expectedChallenge == "" {
				if resp.StatusCode != http.StatusOK {
					t.Errorf("status: expected: %d; received: %d", http.StatusOK, resp.StatusCode)
				}
				select {
				case <-received:
				default:
					t.Error("the request didn't reach XWiki")
				}
				return
			}

			if resp.StatusCode != http.StatusUnauthorized {
				t.Errorf("status: expected: %d; received: %d", http.StatusUnauthorized, resp.StatusCode)
			}
			if challenge := resp.Header.Get(headerWWWAuthenticate); challenge != test.expectedChallenge {
				t.Errorf("challenge: expected: %q; received: %q", test.expectedChallenge, challenge)
			}
			// XWiki's stand-in reports a request before it answers, so by now
			// it would have.
			select {
			case f := <-received:
				t.Errorf("the request reached XWiki with %q", f.authorization)
			default:
			}
		})
	}
}

func TestGatewayPassesOnTheRequestWithItsOwnToken(t *testing.T) {
	u := newUpstream(t)
	key := newTestSigningKey(t)
	gateway, received := newTestGateway(t, u, key)
	expiry := time.Now().Add(time.Minute).Unix()
	sent := withClaim(claimExpiry, expiry)

	resp := send(t, gateway, "Bearer "+mint(t, jwt.SigningMethodRS256, u.key, testKeyID, sent))
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status: expected: %d; received: %d", http.StatusOK, resp.StatusCode)
	}
	var f forwarded
	select {
	case f = <-received:
	default:
		t.Fatal("the request didn't reach XWiki")
	}

	gatewayURL, err := url.Parse(gateway.URL)
	if err != nil {
		t.Fatalf("parsing the gateway URL: %v", err)
	}
	request := map[string]struct{ expected, received string }{
		"method": {http.MethodPut, f.method},
		"host":   {gatewayURL.Host, f.host},
		"path":   {testPath, f.path},
		"query":  {testQuery, f.rawQuery},
		"body":   {testBody, f.body},
	}
	for part, values := range request {
		if values.expected != values.received {
			t.Errorf("%s: expected: %q; received: %q", part, values.expected, values.received)
		}
	}

	// Checked the way XWiki checks it: against the gateway's published key.
	gatewayKeys, err := keyfunc.NewJWKSetJSON(key.publicSet)
	if err != nil {
		t.Fatalf("reading the gateway's key set: %v", err)
	}
	raw, found := strings.CutPrefix(f.authorization, bearerScheme+" ")
	if !found {
		t.Fatalf("authorization: expected a bearer token; received: %q", f.authorization)
	}
	claims := jwt.MapClaims{}
	token, err := jwt.ParseWithClaims(raw, claims, gatewayKeys.Keyfunc,
		jwt.WithValidMethods([]string{signingMethod.Alg()}),
		jwt.WithIssuer(testIssuer),
		jwt.WithAudience(testAudience),
		jwt.WithExpirationRequired(),
	)
	if err != nil {
		t.Fatalf("checking the gateway's token: %v", err)
	}
	if token.Header[jwtHeaderType] != typeAccessToken {
		t.Errorf("typ: expected: %q; received: %v", typeAccessToken, token.Header[jwtHeaderType])
	}
	if token.Header[jwtHeaderKeyID] != key.id {
		t.Errorf("kid: expected: %q; received: %v", key.id, token.Header[jwtHeaderKeyID])
	}
	if claims[claimSubject] != testSubject {
		t.Errorf("sub: expected: %q; received: %v", testSubject, claims[claimSubject])
	}
	if !reflect.DeepEqual(claims[testGroupsClaim], sent[testGroupsClaim]) {
		t.Errorf("%s: expected: %v; received: %v", testGroupsClaim, sent[testGroupsClaim], claims[testGroupsClaim])
	}
	receivedExpiry, err := claims.GetExpirationTime()
	if err != nil {
		t.Fatalf("reading the forwarded expiry: %v", err)
	}
	if receivedExpiry.Unix() != expiry {
		t.Errorf("exp: expected: %d; received: %d", expiry, receivedExpiry.Unix())
	}
}
