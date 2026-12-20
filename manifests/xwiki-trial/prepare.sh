#!/bin/bash
# Runs as the first init container, in the XWiki image, before every start.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -euo pipefail

webinf=/usr/local/tomcat/webapps/ROOT/WEB-INF
data=/usr/local/xwiki/data

# The image's libraries, so fetch-oidc.sh can add the OIDC jars next to them.
# The lib volume is mounted over WEB-INF/lib in the XWiki container.
cp -a "$webinf/lib/." /lib-out/

# The image's entrypoint copies xwiki.cfg and xwiki.properties from the
# permanent directory into WEB-INF on every start, so writing them here is
# what configures XWiki. Each is the image's own file with every key in the
# overrides file removed, then the overrides appended. Removing first matters:
# XWiki reads a repeated key as a list, not as the last value winning.
apply() {
  local base=$1 overrides=$2 out=$3 work key pattern
  work=$(mktemp)
  cp "$base" "$work"
  while IFS= read -r line; do
    case "$line" in '' | '#'*) continue ;; esac
    key=$(printf '%s' "$line" | cut -d= -f1 | sed 's/[[:space:]]*$//')
    # Keys are letters, digits and dots; only the dots need escaping.
    pattern=$(printf '%s' "$key" | sed 's/[.]/\\./g')
    grep -v -E "^[[:space:]]*$pattern[[:space:]]*=" "$work" > "$work.next" || true
    mv "$work.next" "$work"
  done < "$overrides"
  {
    cat "$work"
    echo
    echo "# From manifests/xwiki-trial"
    grep -v -E '^[[:space:]]*(#|$)' "$overrides"
  } > "$out"
  rm -f "$work"
}

mkdir -p "$data"
apply "$webinf/xwiki.properties" /config/xwiki.properties "$data/xwiki.properties"
apply "$webinf/xwiki.cfg" /config/xwiki.cfg "$data/xwiki.cfg"

# Kept out of the ConfigMap: it comes from the Secret the superadmin Job made.
sed -i '/^[[:space:]]*xwiki[.]superadminpassword[[:space:]]*=/d' "$data/xwiki.cfg"
printf 'xwiki.superadminpassword=%s\n' "$SUPERADMIN_PASSWORD" >> "$data/xwiki.cfg"
chmod 600 "$data/xwiki.cfg"

echo "Wrote $data/xwiki.properties and $data/xwiki.cfg"
