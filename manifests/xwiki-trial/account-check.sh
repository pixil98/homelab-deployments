#!/bin/sh
# Account check: can campaign-manager's own XWiki account do its work through
# the REST API with a password, and is an ordinary account refused the same
# calls? TrialService stands in for campaign-manager's account, an XWiki admin
# through xwtrial-service. TrialPlain has only the rights every logged-in user
# gets. Both are local accounts made by the bootstrap Job. Prints PASS, FAIL
# or INFO for each step, and exits 1 if anything failed.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -u

wiki=http://xwiki.xwiki-trial.svc:8080
rest=$wiki/rest/wikis/xwiki
pages=$rest/spaces
service="TrialService:$SERVICE_PASSWORD"
plain="TrialPlain:$PLAIN_PASSWORD"

# $1: the credentials; the rest go to curl. Prints the status; the body goes
# to /tmp/body.
as() {
  creds=$1
  shift
  curl -sS -u "$creds" -o /tmp/body -w '%{http_code}' "$@" || echo 000
}

# $1: the credentials, $2: the page URL, $3: its title.
put_page() {
  as "$1" -X PUT -H 'Content-Type: application/xml' \
    --data "<page xmlns=\"http://www.xwiki.org\"><title>$3</title><content></content></page>" "$2"
}

# XML, not a form: XWiki refuses form-encoded REST POSTs without a CSRF form
# token. $1: the credentials, $2: the page URL, $3: the object's properties.
add_object() {
  as "$1" -X POST -H 'Content-Type: application/xml' \
    --data "<object xmlns=\"http://www.xwiki.org\">$3</object>" "$2/objects"
}

# A rights object. $1: groups, $2: users, $3: the levels.
rights() {
  printf '<className>XWiki.XWikiGlobalRights</className><property name="groups"><value>%s</value></property><property name="users"><value>%s</value></property><property name="levels"><value>%s</value></property><property name="allow"><value>1</value></property>' "$1" "$2" "$3"
}

# A group membership object. $1: the member.
membership() {
  printf '<className>XWiki.XWikiGroups</className><property name="member"><value>%s</value></property>' "$1"
}

failed=0
# $1: what was tried, $2: the status.
allowed() {
  case "$2" in
    200 | 201 | 202 | 204) echo "PASS: $1 ($2)" ;;
    *)
      echo "FAIL: $1 was refused ($2)"
      head -c 300 /tmp/body
      echo
      failed=1
      ;;
  esac
}
refused() {
  case "$2" in
    401 | 403) echo "PASS: $1 was refused ($2)" ;;
    200 | 201 | 202 | 204) echo "FAIL: $1 was allowed ($2)"; failed=1 ;;
    *) echo "FAIL: $1 can't be judged ($2)"; failed=1 ;;
  esac
}

# Undoes an object TrialPlain should never have been able to add.
# $1: the page URL, $2: the class.
undo_object() {
  number=$(sed -n 's/.*<number>\([0-9]*\)<\/number>.*/\1/p' /tmp/body | head -1)
  if [ -n "$number" ]; then
    echo "  Removing it as TrialService: $(as "$service" -X DELETE "$1/objects/$2/$number")"
  fi
}

# Bootstrap makes the accounts. Wait for them as a guest, never by logging
# in: once a login fails 3 times in 5 minutes, XWiki refuses it until it
# restarts or an admin resets it. The first run tried TrialService's login
# before the account existed and locked it out that way.
tries=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$pages/XWiki/pages/TrialPlain")" = 200 ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 120 ]; then
    echo "FAIL: bootstrap never made the accounts"
    exit 1
  fi
  sleep 10
done

echo "== Logging in with a password"
allowed "TrialService reads TrialC1, which only its groups and admins can" \
  "$(as "$service" "$pages/TrialC1/pages/WebHome")"
code=$(put_page "$plain" "$pages/TrialPlain/pages/WebHome" "TrialPlain's page")
allowed "TrialPlain logs in and makes a page in a space with no rights of its own" "$code"
refused "TrialPlain reading TrialC1" "$(as "$plain" "$pages/TrialC1/pages/WebHome")"
refused "A wrong password" "$(put_page "TrialPlain:wrong" "$pages/TrialPlain/pages/WebHome" "Wrong password")"

echo "== campaign-manager's calls, as TrialService"
c2=$pages/TrialC2/pages
group=$pages/XWiki/pages/xwtrial-c2-write
allowed "Make TrialC2.WebHome" "$(put_page "$service" "$c2/WebHome" "Trial campaign 2")"
allowed "Make TrialC2.WebPreferences" "$(put_page "$service" "$c2/WebPreferences" "TrialC2 preferences")"
allowed "Give XWiki.xwtrial-c2-write view and edit on TrialC2" \
  "$(add_object "$service" "$c2/WebPreferences" "$(rights XWiki.xwtrial-c2-write '' view,edit,comment,delete)")"
allowed "Make the group page XWiki.xwtrial-c2-write" "$(put_page "$service" "$group" xwtrial-c2-write)"
allowed "Make XWiki.xwtrial-c2-write a group" "$(add_object "$service" "$group" "$(membership '')")"

echo "== The same kind of calls, as TrialPlain"
code=$(add_object "$plain" "$pages/TrialC1/pages/WebPreferences" "$(rights '' XWiki.TrialPlain view,edit)")
refused "TrialPlain giving itself view and edit on TrialC1" "$code"
[ "$code" = 201 ] && undo_object "$pages/TrialC1/pages/WebPreferences" XWiki.XWikiGlobalRights
code=$(add_object "$plain" "$pages/XWiki/pages/xwtrial-c1-write" "$(membership XWiki.TrialPlain)")
refused "TrialPlain adding itself to XWiki.xwtrial-c1-write" "$code"
[ "$code" = 201 ] && undo_object "$pages/XWiki/pages/xwtrial-c1-write" XWiki.XWikiGroups
code=$(put_page "$plain" "$pages/XWiki/pages/xwtrial-c9-write" xwtrial-c9-write)
refused "TrialPlain making the group page XWiki.xwtrial-c9-write" "$code"
case "$code" in
  201 | 202) echo "  Removing it as TrialService: $(as "$service" -X DELETE "$pages/XWiki/pages/xwtrial-c9-write")" ;;
esac
refused "TrialPlain deleting TrialC2.WebHome" "$(as "$plain" -X DELETE "$c2/WebHome")"

echo "== For information: can TrialPlain set rights on a space it made?"
put_page "$plain" "$pages/TrialPlain/pages/WebPreferences" "TrialPlain preferences" > /dev/null
code=$(add_object "$plain" "$pages/TrialPlain/pages/WebPreferences" "$(rights '' XWiki.TrialPlain view,edit)")
case "$code" in
  201) echo "INFO: yes ($code)" ;;
  *) echo "INFO: no ($code)" ;;
esac

echo "== Retiring TrialC2, as TrialService"
allowed "Delete TrialC2.WebPreferences" "$(as "$service" -X DELETE "$c2/WebPreferences")"
allowed "Delete TrialC2.WebHome" "$(as "$service" -X DELETE "$c2/WebHome")"
allowed "Delete XWiki.xwtrial-c2-write" "$(as "$service" -X DELETE "$group")"

# TrialPlain's own space, so the next run starts clean.
as "$service" -X DELETE "$pages/TrialPlain/pages/WebPreferences" > /dev/null
as "$service" -X DELETE "$pages/TrialPlain/pages/WebHome" > /dev/null

if [ "$failed" != 0 ]; then
  exit 1
fi
