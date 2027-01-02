# TODO

## Remove the XWiki token gateway once Authentik sends `at+jwt`

campaign-manager calls XWiki's REST API through the token gateway, a sidecar
in XWiki's pod. campaign-manager swaps its Kubernetes service account token
for an Authentik access token, the same way it does to call Authentik, and
sends that to the gateway. The gateway checks the token and passes the request
on to XWiki with the same claims in a token XWiki accepts. Once Authentik can
send `typ: at+jwt`, XWiki can take Authentik's tokens directly and the gateway
goes away.

### Why the gateway exists

XWiki's OIDC authenticator (2.32.0) only accepts access tokens whose JWT
header has `typ: at+jwt`, which RFC 9068 requires resource servers to check.
Authentik (2026.11.1) always sends `typ: JWT` and has no setting to change it.

- Authentik issue: https://github.com/goauthentik/authentik/issues/22070
  (we commented with our case on 2026-12-20)
- Related, not enough on its own:
  https://github.com/goauthentik/authentik/pull/27855 lets a token name the
  service it's for in `aud`, but doesn't change `typ`

### What the switch needs

- An Authentik release that can issue access tokens with `typ: at+jwt`.
  Authentik is deployed from flux-core, so the upgrade is a platform change.
- XWiki's external token settings (`oidc.externalToken.*`) pointed back at the
  Authentik provider's issuer and JWKS, with `algorithms=RS256`. Drop
  `userIssuer`: the tokens' own issuer is then Authentik's, which is what the
  users already record, so they stay the same users.
- campaign-manager calling XWiki's own address in place of the gateway's.
- The gateway removed: its container, its Service, and its repo archived.

The XWiki trial ran the gateway. It was torn down on 2027-01-02; its
manifests are in git history under `manifests/xwiki-trial/`, in the commit
before the teardown. Its `m2m-check.sh` steps 3 to 7 checked it.

If the gateway ever has to go before Authentik is ready, the fallback is a
stored password for campaign-manager's own XWiki account. The trial's account
check (`account-check.sh`) shows that works, and that ordinary accounts can't
make the same calls. Its weak spot: anyone who can reach XWiki's password
login can lock the account out.
