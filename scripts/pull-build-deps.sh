#!/usr/bin/env bash
# Some examples build on ANOTHER language's build image: tomcat's example WAR is packaged with
# java-build. In the publish job only the language being published is pulled (pull-candidates.sh),
# so fetch those build images from the registry and tag them local/<image>:<tag>, which is where
# smoke-test.sh (REGISTRY=local) looks. They are throw-away toolchain images and never ship, so
# the last published floating tag is good enough. Languages without such a dependency are a no-op.
#   REGISTRY=ghcr.io/<owner> scripts/pull-build-deps.sh [lang | lang:version]...
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/lib.sh
. scripts/lib.sh

REGISTRY=${REGISTRY:?set REGISTRY, e.g. ghcr.io/<owner>}
run() { if [[ -n "${DRY_RUN:-}" ]]; then echo "+ $*"; else "$@"; fi; }

while read -r l v; do
  [[ "$l" == tomcat ]] || continue            # only tomcat borrows another language's build image
  img=$(build_image "$l" "$v")                # e.g. java-build:21
  if docker image inspect "local/$img" >/dev/null 2>&1; then echo "have     local/$img"; continue; fi
  echo "pull     $REGISTRY/$img -> local/$img"
  run docker pull --quiet "$REGISTRY/$img"
  run docker tag "$REGISTRY/$img" "local/$img"
done < <(selection "$@" | sort -u)
