# Shared by the m2m check scripts; sourced, not run. Flux substitutes
# dollar-brace variables in everything under manifests/, this file included,
# so variables here are only ever written as $name.

# Swaps a Kubernetes service account token for an authentik access token
# from the trial's machine-to-machine provider. $1: the service account token
# file, $2: the scopes. Prints authentik's response.
token_response() {
  curl -sS -X POST "$AUTH_URL/application/o/token/" \
    --data-urlencode grant_type=client_credentials \
    --data-urlencode client_id=xwiki-trial-m2m \
    --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
    --data-urlencode "client_assertion=$(cat "$1")" \
    --data-urlencode "scope=$2"
}

# Reads a token response on stdin and prints its access token, if any.
access_token() {
  sed -n 's/.*"access_token": *"\([^"]*\)".*/\1/p'
}
