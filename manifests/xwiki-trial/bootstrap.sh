#!/bin/sh
# Grants the first rights in XWiki, as superadmin, once the standard flavor is
# installed: makes the trial's groups, and gives xwtrial-service (the
# machine-to-machine caller) and xwtrial-admin admin rights on the wiki. Safe
# to run again.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -eu

wiki=http://xwiki.xwiki-trial.svc:8080
rest=$wiki/rest/wikis/xwiki
creds="superadmin:$SUPERADMIN_PASSWORD"

# Prints the status; the body goes to /tmp/body.
call() {
  curl -sS -u "$creds" -o /tmp/body -w '%{http_code}' "$@" || echo 000
}

wait_for() {
  description=$1
  url=$2
  tries=0
  echo "Waiting for $description"
  until [ "$(call "$url")" = 200 ]; do
    tries=$((tries + 1))
    if [ "$tries" -ge 180 ]; then
      echo "Gave up waiting for $description" >&2
      exit 1
    fi
    sleep 10
  done
}

wait_for "XWiki's REST API" "$wiki/rest/"
wait_for "the standard flavor" "$rest/spaces/Main/pages/WebHome"
# Main.WebHome is one of the first pages the flavor installs; give the rest of
# it time to land before writing to XWiki.XWikiPreferences.
sleep 120

for group in xwtrial-service xwtrial-admin xwtrial-c1-read xwtrial-c1-write; do
  page=$rest/spaces/XWiki/pages/$group
  if [ "$(call "$page")" = 404 ]; then
    code=$(call -X PUT -H 'Content-Type: application/xml' \
      --data "<page xmlns=\"http://www.xwiki.org\"><title>$group</title><content>{{include reference=\"XWiki.XWikiGroupSheet\"/}}</content></page>" \
      "$page")
    echo "Made page XWiki.$group: $code"
  fi
  call "$page/objects/XWiki.XWikiGroups" > /dev/null
  if grep -q '<objectSummary' /tmp/body; then
    echo "XWiki.$group is already a group"
  else
    code=$(call -X POST -H 'Content-Type: application/x-www-form-urlencoded' \
      --data 'className=XWiki.XWikiGroups&property%23member=' "$page/objects")
    echo "Made XWiki.$group a group: $code"
  fi
done

prefs=$rest/spaces/XWiki/pages/XWikiPreferences/objects/XWiki.XWikiGlobalRights
found=no
n=0
while [ "$(call "$prefs/$n/properties/groups")" = 200 ]; do
  if grep -q 'xwtrial-service' /tmp/body; then
    found=yes
  fi
  n=$((n + 1))
done
if [ "$found" = yes ]; then
  echo "The admin right for the trial groups is already there"
else
  code=$(call -X POST -H 'Content-Type: application/x-www-form-urlencoded' \
    --data 'className=XWiki.XWikiGlobalRights&property%23groups=XWiki.xwtrial-service,XWiki.xwtrial-admin&property%23users=&property%23levels=admin&property%23allow=1' \
    "$rest/spaces/XWiki/pages/XWikiPreferences/objects")
  echo "Granted admin to XWiki.xwtrial-service and XWiki.xwtrial-admin: $code"
fi

echo "Bootstrap done"
