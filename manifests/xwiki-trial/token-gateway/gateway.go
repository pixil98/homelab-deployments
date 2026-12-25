package main

import (
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"

	"github.com/golang-jwt/jwt/v5"
)

const (
	headerAuthorization   = "Authorization"
	headerWWWAuthenticate = "WWW-Authenticate"
	bearerScheme          = "Bearer"

	// RFC 6750 section 3: no error code when the request has no token.
	challengeMissing = bearerScheme
	challengeInvalid = bearerScheme + ` error="invalid_token"`

	claimIssuer = "iss"

	jwtHeaderType  = "typ"
	jwtHeaderKeyID = "kid"
	// RFC 9068 section 2.1.
	typeAccessToken = "at+jwt"
)

// authentik signs the machine-to-machine provider's tokens with RS256.
var upstreamMethods = []string{jwt.SigningMethodRS256.Alg()}

var errNoSubject = errors.New("token has no subject")

// gateway checks each request's authentik token and passes the request on to
// XWiki with a token of its own.
type gateway struct {
	upstreamKeys  jwt.Keyfunc
	parserOptions []jwt.ParserOption
	issuer        string
	key           signingKey
	proxy         *httputil.ReverseProxy
}

func newGateway(cfg config, upstreamKeys jwt.Keyfunc, key signingKey, target *url.URL) *gateway {
	return &gateway{
		upstreamKeys: upstreamKeys,
		parserOptions: []jwt.ParserOption{
			jwt.WithValidMethods(upstreamMethods),
			jwt.WithIssuer(cfg.upstreamIssuer),
			jwt.WithAudience(cfg.audience),
			jwt.WithExpirationRequired(),
			// Keeps numeric claims as they were written.
			jwt.WithJSONNumber(),
		},
		issuer: cfg.issuer,
		key:    key,
		proxy: &httputil.ReverseProxy{
			Rewrite: func(r *httputil.ProxyRequest) {
				r.SetURL(target)
				// XWiki builds the links in its answers from the host, so they
				// point back through the gateway.
				r.Out.Host = r.In.Host
			},
		},
	}
}

func (g *gateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	raw, found := bearerToken(r)
	if !found {
		w.Header().Set(headerWWWAuthenticate, challengeMissing)
		http.Error(w, "missing bearer token", http.StatusUnauthorized)
		return
	}
	token, err := g.reissue(raw)
	if err != nil {
		slog.Info("refused a token", logKeyMethod, r.Method, logKeyPath, r.URL.Path, logKeyError, err)
		w.Header().Set(headerWWWAuthenticate, challengeInvalid)
		http.Error(w, "invalid token", http.StatusUnauthorized)
		return
	}
	r.Header.Set(headerAuthorization, bearerScheme+" "+token)
	g.proxy.ServeHTTP(w, r)
}

// reissue checks an authentik token and returns a token with the same claims,
// signed by the gateway, marked as an access token, with the gateway as its
// issuer. The expiry stays the same.
func (g *gateway) reissue(raw string) (string, error) {
	claims := jwt.MapClaims{}
	if _, err := jwt.ParseWithClaims(raw, claims, g.upstreamKeys, g.parserOptions...); err != nil {
		return "", err
	}
	// XWiki identifies the user by issuer and subject.
	if subject, err := claims.GetSubject(); err != nil || subject == "" {
		return "", errors.Join(errNoSubject, err)
	}
	claims[claimIssuer] = g.issuer

	token := jwt.NewWithClaims(signingMethod, claims)
	token.Header[jwtHeaderType] = typeAccessToken
	token.Header[jwtHeaderKeyID] = g.key.id
	signed, err := token.SignedString(g.key.private)
	if err != nil {
		return "", fmt.Errorf("signing: %w", err)
	}
	return signed, nil
}

// bearerToken returns the token of an Authorization header that uses the
// Bearer scheme, which is case-insensitive.
func bearerToken(r *http.Request) (string, bool) {
	scheme, token, found := strings.Cut(r.Header.Get(headerAuthorization), " ")
	if !found || !strings.EqualFold(scheme, bearerScheme) {
		return "", false
	}
	token = strings.TrimSpace(token)
	return token, token != ""
}
