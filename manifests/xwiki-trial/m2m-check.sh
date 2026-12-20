#!/bin/sh
# Machine-to-machine check: this pod swaps its Kubernetes service account token
# for an authentik access token, then calls XWiki and authentik with it, the
# way campaign-manager would. Prints PASS or FAIL for each step; the access
# tokens themselves are never printed.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -u

wiki=http://xwiki.xwiki-trial.svc:8080
rest=$wiki/rest/wikis/xwiki
tokens=/var/run/secrets/ugre

# The claims of a JWT, without its signature.
claims() {
  part=$(printf '%s' "$1" | cut -d. -f2 | tr '_-' '/+')
  len=$(printf '%s' "$part" | wc -c)
  case $((len % 4)) in
    2) part="$part==" ;;
    3) part="$part=" ;;
  esac
  printf '%s' "$part" | base64 -d 2>/dev/null
  echo
}

# $1: the service account token file, $2: the scopes.
token_response() {
  curl -sS -X POST "$AUTH_URL/application/o/token/" \
    --data-urlencode grant_type=client_credentials \
    --data-urlencode client_id=xwiki-trial-m2m \
    --data-urlencode client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer \
    --data-urlencode "client_assertion=$(cat "$1")" \
    --data-urlencode "scope=$2"
}

access_token() {
  sed -n 's/.*"access_token": *"\([^"]*\)".*/\1/p'
}

# Prints the status; the body goes to /tmp/body. $1 is the bearer token.
call() {
  bearer=$1
  shift
  curl -sS -o /tmp/body -w '%{http_code}' -H "Authorization: Bearer $bearer" "$@" || echo 000
}

echo "== 1. Swap this pod's service account token for an authentik token"
response=$(token_response "$tokens/authentik" "openid xwtrial")
token=$(printf '%s' "$response" | access_token)
if [ -z "$token" ]; then
  echo "FAIL: no access token. authentik said: $response"
  exit 1
fi
echo "PASS. Claims:"
claims "$token"

echo "== 2. The same swap with a token for another audience must be refused"
response=$(token_response "$tokens/other-audience" "openid xwtrial")
if printf '%s' "$response" | grep -q access_token; then
  echo "FAIL: authentik issued a token"
else
  echo "PASS: refused. authentik said: $response"
fi

echo "== 3. XWiki accepts the token: make the TrialC1 space"
code=$(call "$token" -X PUT -H 'Content-Type: application/xml' \
  --data '<page xmlns="http://www.xwiki.org"><title>Trial campaign 1</title><content>Made by the m2m check.</content></page>' \
  "$rest/spaces/TrialC1/pages/WebHome")
case "$code" in
  201 | 202 | 304) echo "PASS: $code" ;;
  *) echo "FAIL: $code"; head -c 500 /tmp/body; echo ;;
esac
call "$token" "$rest/spaces/TrialC1/pages/WebHome" > /dev/null
echo "Page author as XWiki sees it: $(grep -o '<author>[^<]*</author>' /tmp/body)"

echo "== 4. Set rights on TrialC1 with the token"
prefs=$rest/spaces/TrialC1/pages/WebPreferences
if [ "$(call "$token" "$prefs")" = 404 ]; then
  code=$(call "$token" -X PUT -H 'Content-Type: application/xml' \
    --data '<page xmlns="http://www.xwiki.org"><title>TrialC1 preferences</title><content></content></page>' "$prefs")
  echo "Made TrialC1.WebPreferences: $code"
fi
call "$token" "$prefs/objects/XWiki.XWikiGlobalRights" > /dev/null
if grep -q '<objectSummary' /tmp/body; then
  echo "PASS: rights already set"
else
  # XML, not a form: XWiki refuses form-encoded REST POSTs without a CSRF
  # form token.
  read_code=$(call "$token" -X POST -H 'Content-Type: application/xml' \
    --data '<object xmlns="http://www.xwiki.org"><className>XWiki.XWikiGlobalRights</className><property name="groups"><value>XWiki.xwtrial-c1-read</value></property><property name="users"><value></value></property><property name="levels"><value>view</value></property><property name="allow"><value>1</value></property></object>' \
    "$prefs/objects")
  write_code=$(call "$token" -X POST -H 'Content-Type: application/xml' \
    --data '<object xmlns="http://www.xwiki.org"><className>XWiki.XWikiGlobalRights</className><property name="groups"><value>XWiki.xwtrial-c1-write</value></property><property name="users"><value></value></property><property name="levels"><value>view,edit,comment,delete</value></property><property name="allow"><value>1</value></property></object>' \
    "$prefs/objects")
  if [ "$read_code" = 201 ] && [ "$write_code" = 201 ]; then
    echo "PASS"
  else
    echo "FAIL: read group $read_code, write group $write_code"
  fi
fi

echo "== 5. A guest can no longer read TrialC1"
code=$(curl -sS -o /dev/null -w '%{http_code}' "$rest/spaces/TrialC1/pages/WebHome" || echo 000)
case "$code" in
  401 | 403) echo "PASS: $code" ;;
  *) echo "FAIL: $code" ;;
esac

echo "== 6. A forged token is refused"
code=$(call "not.a.token" "$rest/spaces/TrialC1/pages/WebHome")
case "$code" in
  401) echo "PASS: $code" ;;
  *) echo "FAIL: $code" ;;
esac

echo "== 7. Call authentik's own API with a token from the same swap"
response=$(token_response "$tokens/authentik" "openid goauthentik.io/api")
api_token=$(printf '%s' "$response" | access_token)
if [ -z "$api_token" ]; then
  echo "FAIL: no access token. authentik said: $response"
  exit 0
fi
code=$(call "$api_token" "$AUTH_URL/api/v3/core/users/me/")
echo "users/me: $code"
head -c 800 /tmp/body
echo
code=$(call "$api_token" "$AUTH_URL/api/v3/core/groups/?page_size=1")
echo "Listing groups, which needs a permission the generated account doesn't have yet: $code"
