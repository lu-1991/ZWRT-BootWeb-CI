#!/usr/bin/env bash
# Local convenience build: clone ZWRT upstream, configure, then compile one profile.
# Usage: bash scripts/build.sh <profile> [upstream_ref]
set -euo pipefail

PROFILE="${1:?Usage: build.sh <profile> [upstream_ref]}"
REF="${2:-next}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/fxfall/ZWRT.git}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${BUILD_DIR:-$ROOT/openwrt}"

if [[ ! -d "$SRC/.git" ]]; then
  echo "拉取上游: $UPSTREAM_URL @ $REF"
  git clone --depth 1 --branch "$REF" "$UPSTREAM_URL" "$SRC"
else
  git -C "$SRC" fetch --depth 1 origin "$REF"
  git -C "$SRC" checkout --detach FETCH_HEAD
fi
echo "上游提交: $(git -C "$SRC" rev-parse --short HEAD)"

cd "$SRC"
./scripts/feeds update -a
./scripts/feeds install -a

DIY_PLUGINS="${DIY_PLUGINS:-none}" bash "$ROOT/diy-part1.sh"
bash "$ROOT/scripts/prepare-config.sh" "$PROFILE"
PROFILE="$PROFILE" bash "$ROOT/diy-part2.sh"
bash "$ROOT/scripts/defconfig.sh" "$SRC" "$PROFILE"

make -j"$(nproc)" download || make -j1 download
make -j"$(nproc)" || make -j1 V=s

echo "完成: $SRC/bin/targets/zte/zx279133"
