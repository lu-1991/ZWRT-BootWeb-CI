#!/bin/bash
# ================================================================
# diy-part2.sh —— ZWRT 默认值定制
#   1) 时区 CST-8 / Asia/Shanghai（含升级保留配置的 uci-defaults）
#   2) 主机名 = 机型名
#   3) LuCI 默认语言 zh_cn / 默认主题兜底（不覆盖用户已选主题）
#   4) 固件版本只追加构建时间（不带作者）
#
# 运行目录：上游源码根目录；时机：.config 已写入、make defconfig 之前。
# ================================================================

set -euo pipefail

FW_BUILD_TIME="${FW_BUILD_TIME:-}"
FW_DESC_SUFFIX="${FW_DESC_SUFFIX:-}"

echo "=========================================="
echo "默认值定制 (diy-part2.sh)"
echo "=========================================="

CFG="package/base-files/files/bin/config_generate"

# 1) 时区：改 config_generate，保证首次开机即生效
if [ -f "$CFG" ]; then
  sed -i "s/^[[:space:]]*set system\.@system\[-1\]\.timezone=.*/\t\tset system.@system[-1].timezone='CST-8'/" "$CFG"
  sed -i "s/^[[:space:]]*set system\.@system\[-1\]\.zonename=.*/\t\tset system.@system[-1].zonename='Asia\/Shanghai'/" "$CFG"
  echo "✅ config_generate 时区 -> CST-8 / Asia/Shanghai"
else
  echo "::warning::未找到 $CFG，跳过时区源码修改"
fi

# 2) 主机名：按 profile 生成
case "${PROFILE:-}" in
  zte_zxslc-sr1010)      HOSTNAME_MODEL="SR1010" ;;
  zte_zxslc-sr1010-max)  HOSTNAME_MODEL="SR1010-MAX" ;;
  star_sg350h)           HOSTNAME_MODEL="SG350H" ;;
  cmdc_hx5-9salite)      HOSTNAME_MODEL="HX5-9SALITE" ;;
  zte_f7005mv3)          HOSTNAME_MODEL="F7005MV3" ;;
  zte_f7005tv3)          HOSTNAME_MODEL="F7005TV3" ;;
  zte_f7015tv3)          HOSTNAME_MODEL="F7015TV3" ;;
  zte_f7015uv3b)         HOSTNAME_MODEL="F7015UV3B" ;;
  zte_f7615uv3b)         HOSTNAME_MODEL="F7615UV3B" ;;
  zte_g7615)             HOSTNAME_MODEL="G7615" ;;
  zte_g7615av5)          HOSTNAME_MODEL="G7615AV5" ;;
  zte_g7615v2)           HOSTNAME_MODEL="G7615V2" ;;
  zte_g7715v5)           HOSTNAME_MODEL="G7715V5" ;;
  skyworth_sk-d840n)     HOSTNAME_MODEL="SK-D840N" ;;
  skyworth_sk-d849n-cu)  HOSTNAME_MODEL="SK-D849N-CU" ;;
  *)
    HOSTNAME_MODEL=$(printf '%s' "${PROFILE:-}" \
      | sed -e 's/^zte_//; s/^star_//; s/^cmdc_//; s/^skyworth_//' \
      | tr '[:lower:]' '[:upper:]')
    ;;
esac

if [ -n "$HOSTNAME_MODEL" ] && [ -f "$CFG" ]; then
  sed -i -E "s/(set system\.@system\[-1\]\.hostname=).*/\1'${HOSTNAME_MODEL}'/" "$CFG"
  echo "✅ 默认主机名 -> $HOSTNAME_MODEL (profile=${PROFILE:-})"
fi

mkdir -p files/etc/uci-defaults

cat > files/etc/uci-defaults/99-zwrt-timezone-cn <<'EOF'
#!/bin/sh
uci -q batch <<'UCI'
set system.@system[0].zonename='Asia/Shanghai'
set system.@system[0].timezone='CST-8'
commit system
UCI
exit 0
EOF
chmod +x files/etc/uci-defaults/99-zwrt-timezone-cn

if [ -n "$HOSTNAME_MODEL" ]; then
  cat > files/etc/uci-defaults/96-zwrt-hostname <<EOF
#!/bin/sh
cur="\$(uci -q get system.@system[0].hostname)"
case "\$cur" in
  ''|OpenWrt|ImmortalWrt)
    uci -q set system.@system[0].hostname='${HOSTNAME_MODEL}'
    uci -q commit system
    ;;
esac
exit 0
EOF
  chmod +x files/etc/uci-defaults/96-zwrt-hostname
fi

# 2b) 固件更新客户端（fwupdate）用的机型/分支标识。
# 打进固件的 /etc/zwrt-profile 与 /etc/zwrt-ref，供魔改版 fwupdate.uc
# 精确匹配 Release tag：zwrt-bw-<profile>-<ref>。保留配置升级时会随 sysupgrade 更新。
if [ "${ENABLE_FWUPDATE:-false}" = "true" ] && [ -n "${PROFILE:-}" ]; then
  printf '%s\n' "$PROFILE" > files/etc/zwrt-profile
  printf '%s\n' "${UPSTREAM_REF:-master}" > files/etc/zwrt-ref
  echo "✅ 固件更新标识 -> profile=${PROFILE} ref=${UPSTREAM_REF:-master}（fwupdate 已启用）"
fi

# 3) LuCI 语言与主题兜底：仅在用户未设置时才写，保留配置升级不覆盖
cat > files/etc/uci-defaults/98-zwrt-luci-lang-cn <<'EOF'
#!/bin/sh
lang="$(uci -q get luci.main.lang)"
case "$lang" in
  ''|auto)
    uci -q set luci.main.lang='zh_cn'
    uci -q commit luci
    ;;
esac
exit 0
EOF
chmod +x files/etc/uci-defaults/98-zwrt-luci-lang-cn

cat > files/etc/uci-defaults/97-zwrt-luci-theme <<'EOF'
#!/bin/sh
# 上游 ZWRT 默认 Design 主题；仅当主题完全未配置时兜底，不覆盖用户选择。
uci -q get luci.themes.Design >/dev/null 2>&1 && exit 0
base="$(uci -q get luci.main.mediaurlbase 2>/dev/null)"
case "$base" in
  ''|/luci-static/*) exit 0 ;;
esac
uci -q batch <<'UCI'
set luci.themes.Design=/luci-static/design
set luci.main.mediaurlbase=/luci-static/design
commit luci
UCI
exit 0
EOF
chmod +x files/etc/uci-defaults/97-zwrt-luci-theme

# 时区数据库
if [ -f .config ]; then
  pkg=zoneinfo-asia
  sed -i "/^CONFIG_PACKAGE_${pkg}=/d; /^# CONFIG_PACKAGE_${pkg} is not set/d" .config
  echo "CONFIG_PACKAGE_${pkg}=y" >> .config
fi

# 4) 固件版本信息：只追加构建时间
# WiFi 首次启用的补丁已删除：上游 next 的 mac80211.uc 已是 disabled='0'，
# 无需再改；旧补丁匹配不到源码，属于死代码。
# 构建时间戳在编译开始时统一确定一次，写入 .zwrt_build_ts 供 build.yml 的
# 文件命名复用，保证"固件内描述时间"与"固件文件名时间"属于同一次构建，
# fwupdate 才能用分钟精度正确比对（否则开始/结束相差几十分钟会误报更新）。
NOW="$(TZ="${TZ:-Asia/Shanghai}" date '+%Y-%m-%d %H:%M:%S')"
DATE_PART="${NOW%% *}"
TIME_PART="${NOW#* }"
ZWRTS="${DATE_PART}_${TIME_PART//:/}"
if [ -n "${GITHUB_WORKSPACE:-}" ]; then
  printf '%s\n' "$ZWRTS" > "$GITHUB_WORKSPACE/.zwrt_build_ts"
  echo "✅ 构建时间戳 -> $ZWRTS (供固件命名复用)"
fi
[ -z "$FW_BUILD_TIME" ] && FW_BUILD_TIME="${DATE_PART} ${TIME_PART%:??}"
VER_CODE="$(sed -n 's/^CONFIG_VERSION_CODE="\(.*\)"$/\1/p' .config 2>/dev/null || true)"
if [ -n "$VER_CODE" ]; then
  DESC_BODY='%D %V %C'
else
  DESC_BODY='%D %V'
fi
[ -z "$FW_DESC_SUFFIX" ] && FW_DESC_SUFFIX="· ${FW_BUILD_TIME}"

FW_DESC_LINE="DISTRIB_DESCRIPTION='${DESC_BODY} ${FW_DESC_SUFFIX}'"
OSREL_LINE="OPENWRT_RELEASE=\"${DESC_BODY} ${FW_DESC_SUFFIX}\""
export FW_DESC_LINE OSREL_LINE

RELEASE_TPL="package/base-files/files/etc/openwrt_release"
OSREL_TPL="package/base-files/files/usr/lib/os-release"
replace_line() {
  local file="$1" pattern="$2" value="$3"
  if command -v perl >/dev/null 2>&1; then
    REPLACE_FILE="$file" REPLACE_PATTERN="$pattern" REPLACE_VALUE="$value" \
      perl -i -pe 's/$ENV{REPLACE_PATTERN}/$ENV{REPLACE_VALUE}/' "$file"
  else
    REPLACE_FILE="$file" REPLACE_PATTERN="$pattern" REPLACE_VALUE="$value" \
      python3 -c 'import os,re
p=os.environ["REPLACE_FILE"]
s=open(p,encoding="utf-8").read()
s=re.sub(os.environ["REPLACE_PATTERN"],lambda m:os.environ["REPLACE_VALUE"],s,flags=re.M)
open(p,"w",encoding="utf-8").write(s)'
  fi
}

if [ -f "$RELEASE_TPL" ]; then
  replace_line "$RELEASE_TPL" '^DISTRIB_DESCRIPTION=.*' "$FW_DESC_LINE"
  echo "✅ 固件版本 -> $FW_DESC_LINE"
fi
if [ -f "$OSREL_TPL" ]; then
  replace_line "$OSREL_TPL" '^OPENWRT_RELEASE=.*' "$OSREL_LINE"
  echo "✅ os-release 已同步"
fi

echo "🎉 diy-part2.sh 完成 (hostname=${HOSTNAME_MODEL:-?})"
