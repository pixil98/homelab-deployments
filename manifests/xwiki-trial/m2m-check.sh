#!/bin/sh
# Machine-to-machine check: this pod swaps its Kubernetes service account token
# for an authentik access token, then calls XWiki, through the token gateway,
# and authentik with it, the way campaign-manager would. Prints PASS or FAIL
# for each step. Only the tokens' headers and claims are printed, never a
# whole token.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -u
. /scripts/m2m-lib.sh

wiki=http://xwiki.xwiki-trial.svc:8080
rest=$wiki/rest/wikis/xwiki
# The token gateway in XWiki's pod.
gateway_rest=http://xwiki-gateway.xwiki-trial.svc:8081/rest/wikis/xwiki
tokens=/var/run/secrets/ugre

# Decodes one base64url part of a JWT: $1 is the token, $2 the part number.
jwt_part() {
  part=$(printf '%s' "$1" | cut -d. -f"$2" | tr '_-' '/+')
  len=$(printf '%s' "$part" | wc -c)
  case $((len % 4)) in
    2) part="$part==" ;;
    3) part="$part=" ;;
  esac
  printf '%s' "$part" | base64 -d 2>/dev/null
  echo
}

# Prints the status; the body goes to /tmp/body and the headers to
# /tmp/headers. $1 is the bearer token.
call() {
  bearer=$1
  shift
  curl -sS -o /tmp/body -D /tmp/headers -w '%{http_code}' -H "Authorization: Bearer $bearer" "$@" || echo 000
}

# XWiki and the gateway answer a token they rejected with this header
# (RFC 6750).
rejected() {
  grep -i '^www-authenticate:' /tmp/headers | grep -qi 'invalid_token'
}

# Encodes stdin as base64url without padding, as in a JWT.
base64url() {
  base64 | tr -d '\n=' | tr '/+' '_-'
}

# The gateway's own refusals; XWiki's would be HTML.
gateway_refused() {
  [ "$1" = 401 ] && grep -qx "$2" /tmp/body
}

# XWiki may be restarting when this runs; give it up to 15 minutes.
tries=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$wiki/rest/" || true)" = 200 ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 90 ]; then
    echo "FAIL: XWiki never answered"
    exit 1
  fi
  sleep 10
done

echo "== 1. Swap this pod's service account token for an authentik token"
response=$(token_response "$tokens/authentik" "openid profile xwtrial")
token=$(printf '%s' "$response" | access_token)
if [ -z "$token" ]; then
  echo "FAIL: no access token. authentik said: $response"
  exit 1
fi
echo "PASS. Header:"
jwt_part "$token" 1
echo "Claims:"
claims=$(jwt_part "$token" 2)
echo "$claims"
# m2m-client's user is in the xwtrial-service group, and nothing else.
if printf '%s' "$claims" | grep -q '"wiki_groups": *\[ *"xwtrial-service" *\]'; then
  echo "PASS: wiki_groups comes from the user's group"
else
  echo "FAIL: wiki_groups isn't [\"xwtrial-service\"]"
fi

echo "== 2. The same swap with a token for another audience must be refused"
response=$(token_response "$tokens/other-audience" "openid xwtrial")
if printf '%s' "$response" | grep -q access_token; then
  echo "FAIL: authentik issued a token"
else
  echo "PASS: refused. authentik said: $response"
fi

echo "== 3. Through the gateway, XWiki accepts the token: write a page as the service account"
code=$(call "$token" -X PUT -H 'Content-Type: application/xml' \
  --data '<page xmlns="http://www.xwiki.org"><title>Written by the m2m check</title><content>Written with an authentik access token, through the token gateway.</content></page>' \
  "$gateway_rest/spaces/TrialM2M/pages/WebHome")
case "$code" in
  201 | 202) echo "PASS: $code" ;;
  *)
    echo "FAIL: $code"
    if rejected; then
      echo "Rejected: $(grep -i '^www-authenticate:' /tmp/headers)"
    fi
    head -c 300 /tmp/body
    echo
    ;;
esac
call "$token" "$gateway_rest/spaces/TrialM2M/pages/WebHome" > /dev/null
echo "Page author as XWiki sees it: $(grep -o '<author>[^<]*</author>' /tmp/body)"

echo "== 4. Through the gateway, the token's group reaches XWiki: read TrialC1, which needs xwtrial-service's admin rights"
code=$(call "$token" "$gateway_rest/spaces/TrialC1/pages/WebHome")
if [ "$code" = 200 ]; then
  echo "PASS: 200"
else
  echo "FAIL: $code"
fi

echo "== 5. XWiki still rejects authentik's token sent to it directly"
call "$token" "$rest/spaces/TrialM2M/pages/WebHome" > /dev/null
if rejected; then
  echo "PASS: $(grep -i '^www-authenticate:' /tmp/headers)"
else
  echo "FAIL: no invalid_token challenge"
fi

echo "== 6. XWiki rejects a token it can't verify"
call "not.a.token" "$rest/spaces/Main/pages/WebHome" > /dev/null
if rejected; then
  echo "PASS: $(grep -i '^www-authenticate:' /tmp/headers)"
else
  echo "FAIL: no invalid_token challenge, so the token wasn't checked"
fi

echo "== 7. The gateway refuses requests it can't vouch for, without passing them on"
code=$(curl -sS -o /tmp/body -D /tmp/headers -w '%{http_code}' "$gateway_rest/spaces/TrialC1/pages/WebHome" || echo 000)
if gateway_refused "$code" 'missing bearer token'; then
  echo "PASS: no token: $code $(cat /tmp/body)"
else
  echo "FAIL: no token: $code $(head -c 200 /tmp/body)"
fi
code=$(call "not.a.token" "$gateway_rest/spaces/TrialC1/pages/WebHome")
if gateway_refused "$code" 'invalid token'; then
  echo "PASS: not a JWT: $code $(cat /tmp/body)"
else
  echo "FAIL: not a JWT: $code $(head -c 200 /tmp/body)"
fi
# The same token with another subject in its claims, so the signature no
# longer matches.
tampered_claims=$(printf '%s' "$claims" | sed 's/"sub": *"[^"]*"/"sub": "m2m-check-tampered"/')
tampered="$(printf '%s' "$token" | cut -d. -f1).$(printf '%s' "$tampered_claims" | base64url).$(printf '%s' "$token" | cut -d. -f3)"
code=$(call "$tampered" "$gateway_rest/spaces/TrialC1/pages/WebHome")
if gateway_refused "$code" 'invalid token'; then
  echo "PASS: changed claims: $code $(cat /tmp/body)"
else
  echo "FAIL: changed claims: $code $(head -c 200 /tmp/body)"
fi

echo "== 8. Call authentik's own API with a token from the same swap"
response=$(token_response "$tokens/authentik" "openid goauthentik.io/api")
api_token=$(printf '%s' "$response" | access_token)
if [ -z "$api_token" ]; then
  echo "FAIL: no access token. authentik said: $response"
  exit 0
fi
code=$(call "$api_token" "$AUTH_URL/api/v3/core/users/me/")
# The source mapping names the user after the service account, and the
# blueprint created it under that name.
if [ "$code" = 200 ] && grep -q '"username":"m2m-client@xwiki-trial"' /tmp/body; then
  echo "PASS: users/me is m2m-client@xwiki-trial"
else
  echo "FAIL: users/me: $code $(grep -o '"username":"[^"]*"' /tmp/body)"
fi
# The blueprint gives this account view_group on xwtrial-c1-read only, so
# the list should hold that group and nothing else.
code=$(call "$api_token" "$AUTH_URL/api/v3/core/groups/?page_size=50&include_users=false&include_children=false&include_parents=false")
count=$(grep -o '"count":[0-9]*' /tmp/body | head -1)
names=$(grep -o '"name":"[^"]*"' /tmp/body | tr '\n' ' ')
if [ "$code" = 200 ] && [ "$count" = '"count":1' ] && printf '%s' "$names" | grep -q '"name":"xwtrial-c1-read"'; then
  echo "PASS: sees only the group it was given: $names"
else
  echo "FAIL: $code $count $names"
fi
