#!/usr/bin/env bash
# Compose .config for one ZWRT profile, copy patches/files overlay.
# Must be called AFTER feeds update/install.
# Usage: bash scripts/prepare-config.sh <profile>
set -euo pipefail

PROFILE="${1:?Usage: prepare-config.sh <profile>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${BUILD_DIR:-$ROOT/openwrt}"
COMMON="$ROOT/configs/common.config"
DEVICE="$ROOT/configs/${PROFILE}.config"
FWUPDATE_CFG="$ROOT/configs/fwupdate.config"
ENABLE_FWUPDATE="${ENABLE_FWUPDATE:-false}"

[ -f "$COMMON" ] || { echo "缺少 $COMMON" >&2; exit 1; }
[ -f "$DEVICE" ] || { echo "缺少 $DEVICE" >&2; exit 1; }
[ -d "$SRC" ] || { echo "找不到上游源码目录 $SRC" >&2; exit 1; }

# Adapt the upstream flash layout / image rules / sysupgrade path to the
# lu-1991/BootWeb bootloader (idempotent, runs on every build).
echo "应用 BootWeb 适配 (scripts/bootweb-adapt.py)..."
python3 "$ROOT/scripts/bootweb-adapt.py" "$SRC"

cat "$COMMON" "$DEVICE" > "$SRC/.config"

# Optional firmware-update plugin: opt-in only (Run workflow -> fwupdate=true).
if [ "$ENABLE_FWUPDATE" = "true" ]; then
  [ -f "$FWUPDATE_CFG" ] || { echo "缺少 $FWUPDATE_CFG" >&2; exit 1; }
  cat "$FWUPDATE_CFG" >> "$SRC/.config"
  echo "已启用 fwupdate（固件更新）插件"
else
  echo "未启用 fwupdate（固件更新）插件（默认）"
fi

# Keep exactly one device profile selected.
sed -i '/^CONFIG_TARGET_zte_zx279133_DEVICE_.*=/d' "$SRC/.config"
echo "CONFIG_TARGET_zte_zx279133_DEVICE_${PROFILE}=y" >> "$SRC/.config"

# Extra patches: relative paths under patches/ mirror the upstream source tree.
# fwupdate overlays are applied only when the plugin is enabled.
if [ -d "$ROOT/patches" ]; then
  while IFS= read -r -d '' patch; do
    rel="${patch#"$ROOT/patches/"}"
    case "$rel" in
      package/utils/fwupdate/*)
        if [ "$ENABLE_FWUPDATE" != "true" ]; then
          echo "跳过 fwupdate 补丁（未启用）: $rel"
          continue
        fi
        ;;
    esac
    mkdir -p "$SRC/$(dirname "$rel")"
    cp "$patch" "$SRC/$rel"
    echo "应用补丁文件: $rel"
  done < <(find "$ROOT/patches" -type f ! -name 'README.md' ! -name '.gitkeep' -print0)
fi

# Optional files/ overlay, copied to the upstream source tree as-is.
if [ -d "$ROOT/files" ]; then
  mkdir -p "$SRC/files"
  cp -r "$ROOT/files/." "$SRC/files/"
  echo "已复制 files/ 覆盖层"
fi

# NOTE: defconfig is deliberately NOT run here.
# diy-part2.sh runs next; scripts/defconfig.sh expands .config exactly once.
echo "配置已生成: $SRC/.config (profile=$PROFILE)"
