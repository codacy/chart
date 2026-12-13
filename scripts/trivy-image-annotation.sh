#!/usr/bin/env bash
# Copies the codacy-trivy image that this release ships into codacy/Chart.yaml, as the annotation
# codacy.com/trivy-image. codacy-trivy's scheduled job reads it from the stable channel and keeps that
# image's vulnerability databases fresh for 6 months after the release
# (codacy/codacy-trivy, scripts/refresh_self_hosted_image_dbs.sh). Self-hosted installs pull Trivy's
# image before every scan, so they get the fresh databases without upgrading.
#
# The image comes from the codacy-tools-sh chart this release depends on, which records it from its own
# docker-list.txt. Run after helm dependency build or update, so that codacy/charts holds that chart.
# Fails when the chart doesn't record it: a release without the annotation never gets fresh databases.
set -euo pipefail

cd "$(dirname "$0")/.."

chart=codacy/Chart.yaml
key=codacy.com/trivy-image

packages=(codacy/charts/codacy-tools-sh-*.tgz)
if [[ ${#packages[@]} -ne 1 || ! -f "${packages[0]}" ]]; then
  echo "Expected one codacy-tools-sh package in codacy/charts, found: ${packages[*]}. Run helm dependency build first."
  exit 1
fi

image=$(tar -xzOf "${packages[0]}" codacy-tools-sh/Chart.yaml \
  | sed -n "s#^  $key: *\"\{0,1\}\([^\"]*\)\"\{0,1\} *\$#\1#p")
if [[ ! "$image" =~ ^codacy/codacy-trivy:[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
  echo "${packages[0]} doesn't record the codacy-trivy image ($key: '${image}')."
  echo "Pin a codacy-tools-sh version whose chart has it (codacy-sh/codacy-tools-sh, scripts/sh-trivy-image-annotation.sh)."
  exit 1
fi

current=$(sed -n "s#^  $key: *\"\{0,1\}\([^\"]*\)\"\{0,1\} *\$#\1#p" "$chart")
# Replaces the annotation, or adds it under annotations:, or adds both
awk -v key="$key" -v image="$image" -v replace="${current:+1}" '
  replace && index($0, "  " key ":") == 1 { print "  " key ": \"" image "\""; next }
  { print }
  !replace && !done && /^annotations:/ { print "  " key ": \"" image "\""; done = 1 }
  END { if (!replace && !done) { print "annotations:"; print "  " key ": \"" image "\"" } }
' "$chart" > "$chart.tmp"
mv "$chart.tmp" "$chart"
echo "$chart: $key is $image"
