// Command token-gateway lets services call XWiki's API with authentik access
// tokens. XWiki only accepts access tokens marked typ at+jwt (RFC 9068), and
// authentik marks its own typ JWT
// (https://github.com/goauthentik/authentik/issues/22070). The gateway checks
// each request's authentik token, then passes the request on to XWiki with the
// same claims in a new token: marked at+jwt, signed with a key the gateway
// makes when it starts, and with the gateway as its issuer.
//
// It runs in XWiki's pod. XWiki reads the gateway's public key from a
// loopback address, the only plain HTTP address it accepts keys from. Once
// authentik marks its tokens at+jwt, XWiki can take them directly and the
// gateway goes away.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"

	"github.com/MicahParks/keyfunc/v3"
)

const (
	// The issuer the authentik tokens must carry.
	envUpstreamIssuer = "UPSTREAM_ISSUER"
	// Where authentik publishes the keys it signs those tokens with.
	envUpstreamJWKSURL = "UPSTREAM_JWKS_URL"
	// The audience the authentik tokens must carry. It's kept in the new token.
	envAudience = "AUDIENCE"
	// The issuer of the tokens the gateway signs, as XWiki is told to expect.
	envIssuer = "ISSUER"

	// Services call the gateway here.
	apiAddr = ":8081"
	// XWiki reads the gateway's public key here. Loopback only: XWiki is in
	// the same pod, and nothing else needs it.
	keysAddr = "127.0.0.1:8082"
	// XWiki, in the same pod.
	targetURL = "http://127.0.0.1:8080"

	readHeaderTimeout = 10 * time.Second
	shutdownTimeout   = 10 * time.Second
)

// Keys of the log fields.
const (
	logKeyError  = "error"
	logKeyAPI    = "api"
	logKeyKeys   = "keys"
	logKeyTarget = "target"
	logKeyMethod = "method"
	logKeyPath   = "path"
)

// config is what the deployment sets.
type config struct {
	upstreamIssuer  string
	upstreamJWKSURL string
	audience        string
	issuer          string
}

func configFromEnv() (config, error) {
	var missing []string
	get := func(name string) string {
		value := os.Getenv(name)
		if value == "" {
			missing = append(missing, name)
		}
		return value
	}
	cfg := config{
		upstreamIssuer:  get(envUpstreamIssuer),
		upstreamJWKSURL: get(envUpstreamJWKSURL),
		audience:        get(envAudience),
		issuer:          get(envIssuer),
	}
	if len(missing) > 0 {
		return config{}, fmt.Errorf("missing environment variables %q", missing)
	}
	return cfg, nil
}

func main() {
	if err := run(); err != nil {
		slog.Error("token-gateway stopped", logKeyError, err)
		os.Exit(1)
	}
}

func run() error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	cfg, err := configFromEnv()
	if err != nil {
		return err
	}
	target, err := url.Parse(targetURL)
	if err != nil {
		return fmt.Errorf("parsing the target URL: %w", err)
	}
	upstreamKeys, err := keyfunc.NewDefaultCtx(ctx, []string{cfg.upstreamJWKSURL})
	if err != nil {
		return fmt.Errorf("setting up authentik's keys: %w", err)
	}
	key, err := newSigningKey(ctx)
	if err != nil {
		return err
	}

	servers := []*http.Server{
		{
			Addr:              apiAddr,
			Handler:           newGateway(cfg, upstreamKeys.Keyfunc, key, target),
			ReadHeaderTimeout: readHeaderTimeout,
		},
		{Addr: keysAddr, Handler: key, ReadHeaderTimeout: readHeaderTimeout},
	}
	// Buffered so a server that fails after another one doesn't block.
	failed := make(chan error, len(servers))
	var serving sync.WaitGroup
	for _, server := range servers {
		serving.Go(func() {
			if err := server.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
				failed <- fmt.Errorf("serving on %q: %w", server.Addr, err)
			}
		})
	}
	slog.Info("token-gateway started", logKeyAPI, apiAddr, logKeyKeys, keysAddr, logKeyTarget, targetURL)

	select {
	case err = <-failed:
	case <-ctx.Done():
	}
	// ctx may be done already; shutting down still gets its own time.
	shutdownCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), shutdownTimeout)
	defer cancel()
	for _, server := range servers {
		if shutdownErr := server.Shutdown(shutdownCtx); shutdownErr != nil {
			err = errors.Join(err, shutdownErr)
		}
	}
	serving.Wait()
	return err
}
