package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"net/http"

	"github.com/MicahParks/jwkset"
	"github.com/golang-jwt/jwt/v5"
)

// The gateway signs with ES256, which XWiki accepts.
var signingMethod = jwt.SigningMethodES256

const (
	keyIDBytes = 16

	headerContentType = "Content-Type"
	contentTypeJSON   = "application/json"
)

// signingKey is the key the gateway signs its tokens with. It lives only in
// memory: a restart makes a new one, and XWiki fetches the new public key
// when it sees a token signed with a key it doesn't know.
type signingKey struct {
	private *ecdsa.PrivateKey
	id      string
	// The public key as a JSON Web Key Set, for XWiki.
	publicSet []byte
}

func newSigningKey(ctx context.Context) (signingKey, error) {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return signingKey{}, fmt.Errorf("generating the signing key: %w", err)
	}
	idBytes := make([]byte, keyIDBytes)
	if _, err := rand.Read(idBytes); err != nil {
		return signingKey{}, fmt.Errorf("generating the key ID: %w", err)
	}
	id := base64.RawURLEncoding.EncodeToString(idBytes)

	// Only the public half goes into the set.
	jwk, err := jwkset.NewJWKFromKey(&private.PublicKey, jwkset.JWKOptions{
		Metadata: jwkset.JWKMetadataOptions{
			ALG: jwkset.ALG(signingMethod.Alg()),
			KID: id,
			USE: jwkset.UseSig,
		},
	})
	if err != nil {
		return signingKey{}, fmt.Errorf("making the public key set: %w", err)
	}
	set := jwkset.NewMemoryStorage()
	if err := set.KeyWrite(ctx, jwk); err != nil {
		return signingKey{}, fmt.Errorf("making the public key set: %w", err)
	}
	publicSet, err := set.JSONPublic(ctx)
	if err != nil {
		return signingKey{}, fmt.Errorf("making the public key set: %w", err)
	}
	return signingKey{private: private, id: id, publicSet: publicSet}, nil
}

// ServeHTTP serves the public key set, at any path.
func (k signingKey) ServeHTTP(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set(headerContentType, contentTypeJSON)
	_, _ = w.Write(k.publicSet)
}
