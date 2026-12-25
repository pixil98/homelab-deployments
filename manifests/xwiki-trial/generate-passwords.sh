#!/bin/sh
# Makes a Secret with a random password, under the key "password", for each
# name given, once each. The passwords never go through git; only this Job
# and the pods that mount them read them. To rotate one, change its Secret's
# name here and everywhere it's referenced.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -eu

api=https://kubernetes.default.svc
sa=/var/run/secrets/kubernetes.io/serviceaccount
ns=$(cat "$sa/namespace")
token=$(cat "$sa/token")

for name in "$@"; do
  code=$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$sa/ca.crt" \
    -H "Authorization: Bearer $token" "$api/api/v1/namespaces/$ns/secrets/$name")
  case "$code" in
    200) echo "Secret $name already exists"; continue ;;
    404) ;;
    *) echo "Unexpected status $code reading Secret $name" >&2; exit 1 ;;
  esac

  password=$(head -c 96 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
  body=$(printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"%s","labels":{"app.kubernetes.io/instance":"xwiki-trial"}},"type":"Opaque","stringData":{"password":"%s"}}' "$name" "$password")
  code=$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$sa/ca.crt" \
    -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    -X POST --data "$body" "$api/api/v1/namespaces/$ns/secrets")
  if [ "$code" != 201 ]; then
    echo "Creating Secret $name failed with status $code" >&2
    exit 1
  fi
  echo "Created Secret $name"
done
