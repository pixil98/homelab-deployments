# TODO

## Switch campaign-manager's XWiki calls to Authentik access tokens

For now campaign-manager calls XWiki's REST API with a stored password for
its own XWiki account. The goal is for it to call XWiki the same way it calls
Authentik: swap its Kubernetes service account token for an Authentik access
token, and send that. Then no password is stored anywhere.

### Why it's blocked

XWiki's OIDC authenticator (2.32.0) only accepts access tokens whose JWT
header has `typ: at+jwt`, which RFC 9068 requires resource servers to check.
Authentik (2026.11.1) always sends `typ: JWT` and has no setting to change it.

- Authentik issue: https://github.com/goauthentik/authentik/issues/22070
  (we commented with our case on 2026-12-20)
- Related, not enough on its own:
  https://github.com/goauthentik/authentik/pull/27855 lets a token name the
  service it's for in `aud`, but doesn't change `typ`

### What we need

- An Authentik release that can issue access tokens with `typ: at+jwt`.
  Authentik is deployed from flux-core, so the upgrade is a platform change.
- An Authentik provider for XWiki's API: `client_credentials`, with the
  Kubernetes service account source as a JWT federation source, and a policy
  that lets only campaign-manager's service account through.
- XWiki's external token settings (`oidc.externalToken.*`) pointed at that
  provider's issuer, JWKS and audience.
- campaign-manager's service user in the Authentik group that XWiki gives the
  rights it needs.
- campaign-manager's wiki client sending the swapped token in place of the
  password.
- The password removed: its Secret, whatever generates it, and the password on
  campaign-manager's XWiki account.

The XWiki trial already has all of this except the Authentik release:
`manifests/xwiki-trial/`, or commit 6d7f192 if it's been torn down. Its
`m2m-check.sh` step 3 should pass once Authentik sends `at+jwt`. XWiki stops
at the `typ` check today, so we haven't seen whether anything after it fails.
