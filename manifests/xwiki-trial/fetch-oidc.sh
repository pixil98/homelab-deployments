#!/bin/bash
# Runs as the second init container, in a Maven image. Resolves the OIDC
# authenticator and the libraries it needs that XWiki doesn't already ship,
# and adds their jars to the lib volume prepare.sh filled from the image.
# Jars in WEB-INF/lib are core extensions, loaded at farm level, which an
# authenticator named in xwiki.cfg has to be.
#
# Flux substitutes dollar-brace variables in everything under manifests/, this
# file included, so variables here are only ever written as $name.
set -euo pipefail

work=$(mktemp -d)
cp /config/oidc-pom.xml "$work/pom.xml"
cd "$work"

mvn -B -q -Dmaven.repo.local=/m2 \
  dependency:copy-dependencies -DincludeScope=runtime -DoutputDirectory="$work/deps"

added=0
for jar in "$work"/deps/*.jar; do
  name=$(basename "$jar")
  # The artifact ID: the file name without its version and extension.
  artifact=$(printf '%s' "$name" | sed -E 's/-[0-9][^-]*(-[A-Za-z0-9.]+)*\.jar$//')
  # A glob, not ls piped to grep -q: with pipefail, grep stopping early
  # makes ls fail on SIGPIPE, and the check silently says no.
  if compgen -G "/lib-out/$artifact-[0-9]*" > /dev/null; then
    echo "skip $name: XWiki already ships $artifact"
  else
    cp "$jar" /lib-out/
    echo "add $name"
    added=$((added + 1))
  fi
done
echo "Added $added jars"
