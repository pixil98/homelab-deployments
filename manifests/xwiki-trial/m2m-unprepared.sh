#!/bin/sh
# Swaps this pod's service account token for an authentik token exactly once.
# m2m-unprepared has no pre-created user, so authentik creates one with an
# expiry, and README's service user check looks for it before and after
# authentik's cleanup. A second swap would clear the expiry, so this never
# retries.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -u
. /scripts/m2m-lib.sh

response=$(token_response /var/run/secrets/ugre/authentik openid)
if [ -n "$(printf '%s' "$response" | access_token)" ]; then
  echo "PASS: authentik issued a token"
else
  echo "FAIL: no access token. authentik said: $response"
  exit 1
fi
