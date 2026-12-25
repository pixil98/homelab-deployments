package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestSigningKeyPublishesOnlyItsPublicHalf(t *testing.T) {
	key := newTestSigningKey(t)

	recorder := httptest.NewRecorder()
	key.ServeHTTP(recorder, httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/test-path", nil))
	if contentType := recorder.Header().Get(headerContentType); contentType != contentTypeJSON {
		t.Errorf("content type: expected: %q; received: %q", contentTypeJSON, contentType)
	}

	var set struct {
		Keys []map[string]any `json:"keys"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &set); err != nil {
		t.Fatalf("reading the key set: %v", err)
	}
	if len(set.Keys) != 1 {
		t.Fatalf("keys: expected: 1; received: %d", len(set.Keys))
	}
	published := set.Keys[0]
	// The private part of an EC key (RFC 7518 section 6.2.2.1).
	if _, found := published["d"]; found {
		t.Error("the key set holds the private key")
	}
	expected := map[string]string{"kid": key.id, "alg": signingMethod.Alg(), "use": "sig", "kty": "EC"}
	for name, value := range expected {
		if published[name] != value {
			t.Errorf("%s: expected: %q; received: %v", name, value, published[name])
		}
	}
}
