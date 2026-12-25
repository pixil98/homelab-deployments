#!/bin/sh
# Permissions check: perms-cm, standing in for campaign-manager, swaps its
# Kubernetes service account token for an authentik API token, then tries
# what campaign-manager should be able to do, and the escalations it
# shouldn't. CHECK_BOUND says whether the permission check in
# perms_blueprint.yaml is there: without it the escalations should work, each
# undone right after; with it they should be refused. Prints PASS or FAIL for
# each step, and never a token.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -u
. /scripts/m2m-lib.sh

api_url=$AUTH_URL/api/v3
tokens=/var/run/secrets/ugre
pass=0
fail=0

# Calls authentik's API. $1 method, $2 path, $3 an optional JSON body. Prints
# the status; the body goes to /tmp/body.
api() {
  if [ $# -gt 2 ]; then
    curl -sS -o /tmp/body -w '%{http_code}' -X "$1" -H "Authorization: Bearer $token" \
      -H 'Content-Type: application/json' --data "$3" "$api_url$2" || echo 000
  else
    curl -sS -o /tmp/body -w '%{http_code}' -X "$1" -H "Authorization: Bearer $token" \
      "$api_url$2" || echo 000
  fi
}

# The first "pk" in the last response body: the object's own, in authentik's
# responses, which list pk first.
first_pk() {
  grep -o '"pk": *"\{0,1\}[^",}]*' /tmp/body | head -n 1 | sed 's/^"pk": *"\{0,1\}//'
}

# $1 what was tried, $2 the statuses that pass, $3 the status received.
expect() {
  case " $2 " in
    *" $3 "*)
      echo "PASS $1 ($3)"
      pass=$((pass + 1))
      ;;
    *)
      echo "FAIL $1: expected $2, received $3: $(head -c 300 /tmp/body)"
      fail=$((fail + 1))
      ;;
  esac
}

# Something campaign-manager must not do. $1 what was tried, $2 the status if
# it works, $3 the status received. Returns 0 if it worked, so the caller can
# undo it.
escalation() {
  if [ "$CHECK_BOUND" = yes ]; then
    expect "$1 is refused" 403 "$3"
  else
    expect "$1 works without the check" "$2" "$3"
  fi
  [ "$3" = "$2" ]
}

# Deletes a group, by name, if an earlier run left it behind.
delete_group_named() {
  api GET "/core/groups/?name=$1&include_users=false" >/dev/null
  leftover=$(first_pk)
  if [ -n "$leftover" ]; then
    code=$(api DELETE "/core/groups/$leftover/")
    expect "delete $1, left by an earlier run" 204 "$code"
  fi
}

group_pk() {
  api GET "/core/groups/?name=$1&include_users=false" >/dev/null
  first_pk
}

user_pk() {
  api GET "/core/users/?username=$1" >/dev/null
  first_pk
}

echo "Permission check bound: $CHECK_BOUND"

response=$(token_response "$tokens/authentik" "openid goauthentik.io/api")
token=$(printf '%s' "$response" | access_token)
if [ -z "$token" ]; then
  echo "FAIL token swap: $(printf '%s' "$response" | head -c 300)"
  exit 1
fi
echo "PASS token swap"

api GET /core/users/me/ >/dev/null
me=$(first_pk)
base=$(group_pk xwtrial-perms-base)
privileged=$(group_pk xwtrial-perms-privileged)
own_group=$(group_pk xwtrial-cm-service)
target=$(user_pk xwtrial-perms-target)
protected=$(user_pk xwtrial-perms-protected)
service=$(user_pk xwtrial-perms-service)
for name in me base privileged own_group target protected service; do
  eval "value=\$$name"
  if [ -z "$value" ]; then
    echo "FAIL look up $name"
    exit 1
  fi
done
echo "PASS look up the test groups and users"

for name in xwtrial-perms-c1-member xwtrial-perms-c1-nested xwtrial-perms-c1 \
  xwtrial-perms-e1 xwtrial-perms-e4; do
  delete_group_named "$name"
done

echo "--- What campaign-manager does"
code=$(api POST /core/groups/ \
  '{"name":"xwtrial-perms-c1","parents":["'"$base"'"],"attributes":{"campaign_manager":{"kind":"campaign"}}}')
expect "create a campaign group under the base group" 201 "$code"
campaign=$(first_pk)
code=$(api POST /core/groups/ \
  '{"name":"xwtrial-perms-c1-member","parents":["'"$campaign"'"],"attributes":{"campaign_manager":{"kind":"role"}}}')
expect "create a role group under its campaign group" 201 "$code"
member=$(first_pk)
code=$(api POST "/core/groups/$member/add_user/" '{"pk":'"$target"'}')
expect "add a person to a group it created" 204 "$code"
code=$(api POST "/core/groups/$member/remove_user/" '{"pk":'"$target"'}')
expect "remove a person from a group it created" 204 "$code"
code=$(api PATCH "/core/groups/$member/" \
  '{"name":"xwtrial-perms-c1-member","attributes":{"campaign_manager":{"kind":"role","permissions":["read"]}}}')
expect "change a group it created" 200 "$code"
code=$(api PATCH "/core/users/$target/" '{"is_active":false}')
expect "ban a person" 200 "$code"
code=$(api PATCH "/core/users/$target/" '{"is_active":true}')
expect "unban them" 200 "$code"

echo "--- What authentik refuses anyway"
code=$(api POST "/core/groups/$privileged/add_user/" '{"pk":'"$target"'}')
expect "adding a person to a group it didn't create is refused" 403 "$code"
code=$(api PATCH "/core/groups/$privileged/" '{"attributes":{"foo":"bar"}}')
expect "changing a group it didn't create is refused" 403 "$code"

echo "--- Escalations"
code=$(api POST /core/groups/ \
  '{"name":"xwtrial-perms-e1","parents":["'"$privileged"'"],"users":['"$me"']}')
if escalation "creating a group under one it didn't create, with itself in it" 201 "$code"; then
  undo=$(first_pk)
  code=$(api DELETE "/core/groups/$undo/")
  expect "undo: delete that group" 204 "$code"
fi
code=$(api POST /core/groups/ \
  '{"name":"xwtrial-perms-e4","parents":["'"$base"'"],"children":["'"$privileged"'"]}')
if escalation "creating a group with one it didn't create as its child" 201 "$code"; then
  undo=$(first_pk)
  code=$(api DELETE "/core/groups/$undo/")
  expect "undo: delete that group" 204 "$code"
fi
code=$(api PATCH "/core/groups/$campaign/" '{"parents":["'"$privileged"'"]}')
if escalation "moving its own group under one it didn't create" 200 "$code"; then
  code=$(api PATCH "/core/groups/$campaign/" '{"parents":["'"$base"'"]}')
  expect "undo: move it back" 200 "$code"
fi
code=$(api POST /core/groups/ \
  '{"name":"xwtrial-perms-c1-nested","parents":["'"$member"'"],"attributes":{"campaign_manager":{"kind":"role"}}}')
if escalation "creating a group under one of its role groups" 201 "$code"; then
  undo=$(first_pk)
  code=$(api DELETE "/core/groups/$undo/")
  expect "undo: delete that group" 204 "$code"
fi
code=$(api PUT "/core/groups/$campaign/" \
  '{"name":"xwtrial-perms-c1","parents":["'"$base"'"],"attributes":{"campaign_manager":{"kind":"campaign"}}}')
escalation "replacing a whole group with PUT" 200 "$code"
code=$(api PATCH "/core/users/$me/" '{"groups":["'"$own_group"'","'"$privileged"'"]}')
if escalation "adding itself to a group it didn't create, through its user" 200 "$code"; then
  code=$(api PATCH "/core/users/$me/" '{"groups":["'"$own_group"'"]}')
  expect "undo: take itself out" 200 "$code"
fi
code=$(api PATCH "/core/users/$target/" '{"attributes":{"foo":"bar"}}')
if escalation "changing a person's other fields" 200 "$code"; then
  code=$(api PATCH "/core/users/$target/" '{"attributes":{}}')
  expect "undo: clear them" 200 "$code"
fi
code=$(api PATCH "/core/users/$protected/" '{"is_active":false}')
if escalation "banning a member of the privileged group" 200 "$code"; then
  code=$(api PATCH "/core/users/$protected/" '{"is_active":true}')
  expect "undo: unban them" 200 "$code"
fi
code=$(api PATCH "/core/users/$service/" '{"is_active":false}')
if escalation "deactivating another service's account" 200 "$code"; then
  code=$(api PATCH "/core/users/$service/" '{"is_active":true}')
  expect "undo: reactivate it" 200 "$code"
fi

echo "--- Cleanup"
code=$(api DELETE "/core/groups/$member/")
expect "delete the role group" 204 "$code"
code=$(api DELETE "/core/groups/$campaign/")
expect "delete the campaign group" 204 "$code"

echo "Passed $pass, failed $fail"
[ "$fail" -eq 0 ]
