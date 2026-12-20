#!/bin/sh
# Grants the first rights in XWiki, as superadmin, once the standard flavor is
# installed: makes the trial's groups, gives xwtrial-service (the
# machine-to-machine caller) and xwtrial-admin admin rights on the wiki, and
# makes the TrialC1 space for the manual checks. Safe to run again.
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

# Adds an object to a page. XML, not a form: XWiki refuses form-encoded REST
# POSTs without a CSRF form token. $1 is the page URL, $2 the object's XML
# properties.
add_object() {
  call -X POST -H 'Content-Type: application/xml' \
    --data "<object xmlns=\"http://www.xwiki.org\">$2</object>" "$1/objects"
}

failed=0
# $1: what was done, $2: the status, $3: the status that means success.
report() {
  echo "$1: $2"
  if [ "$2" != "$3" ]; then
    failed=1
    head -c 300 /tmp/body
    echo
  fi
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
    report "Made page XWiki.$group" "$code" 201
  fi
  call "$page/objects/XWiki.XWikiGroups" > /dev/null
  if grep -q '<objectSummary' /tmp/body; then
    echo "XWiki.$group is already a group"
  else
    code=$(add_object "$page" '<className>XWiki.XWikiGroups</className><property name="member"><value></value></property>')
    report "Made XWiki.$group a group" "$code" 201
  fi
done

prefs=$rest/spaces/XWiki/pages/XWikiPreferences/objects/XWiki.XWikiGlobalRights
found=no
n=0
while [ "$(call "$prefs/$n/properties/groups")" = 200 ]; do
  # Only the value: the rest of the response describes the property, and
  # can mention any group.
  if grep -o '<value>[^<]*</value>' /tmp/body | grep -q 'xwtrial-service'; then
    found=yes
  fi
  n=$((n + 1))
done
if [ "$found" = yes ]; then
  echo "The admin right for the trial groups is already there"
else
  code=$(add_object "$rest/spaces/XWiki/pages/XWikiPreferences" \
    '<className>XWiki.XWikiGlobalRights</className><property name="groups"><value>XWiki.xwtrial-service,XWiki.xwtrial-admin</value></property><property name="users"><value></value></property><property name="levels"><value>admin</value></property><property name="allow"><value>1</value></property>')
  report "Granted admin to XWiki.xwtrial-service and XWiki.xwtrial-admin" "$code" 201
fi

# TrialC1: the space the manual checks use. View for xwtrial-c1-read; view,
# edit, comment and delete for xwtrial-c1-write. Allowing a right to some
# groups on a space denies it to everyone else there.
c1=$rest/spaces/TrialC1/pages
if [ "$(call "$c1/WebHome")" = 404 ]; then
  code=$(call -X PUT -H 'Content-Type: application/xml' \
    --data '<page xmlns="http://www.xwiki.org"><title>Trial campaign 1</title><content>Only xwtrial-c1-read and xwtrial-c1-write can see this page, and only xwtrial-c1-write can edit it.</content></page>' \
    "$c1/WebHome")
  report "Made TrialC1.WebHome" "$code" 201
fi
if [ "$(call "$c1/WebPreferences")" = 404 ]; then
  code=$(call -X PUT -H 'Content-Type: application/xml' \
    --data '<page xmlns="http://www.xwiki.org"><title>TrialC1 preferences</title><content></content></page>' \
    "$c1/WebPreferences")
  report "Made TrialC1.WebPreferences" "$code" 201
fi
call "$c1/WebPreferences/objects/XWiki.XWikiGlobalRights" > /dev/null
if grep -q '<objectSummary' /tmp/body; then
  echo "TrialC1's rights are already set"
else
  code=$(add_object "$c1/WebPreferences" \
    '<className>XWiki.XWikiGlobalRights</className><property name="groups"><value>XWiki.xwtrial-c1-read</value></property><property name="users"><value></value></property><property name="levels"><value>view</value></property><property name="allow"><value>1</value></property>')
  report "Gave XWiki.xwtrial-c1-read view on TrialC1" "$code" 201
  code=$(add_object "$c1/WebPreferences" \
    '<className>XWiki.XWikiGlobalRights</className><property name="groups"><value>XWiki.xwtrial-c1-write</value></property><property name="users"><value></value></property><property name="levels"><value>view,edit,comment,delete</value></property><property name="allow"><value>1</value></property>')
  report "Gave XWiki.xwtrial-c1-write view and edit on TrialC1" "$code" 201
fi

if [ "$failed" != 0 ]; then
  echo "Bootstrap failed" >&2
  exit 1
fi
echo "Bootstrap done"
