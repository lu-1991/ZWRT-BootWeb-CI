# ZWRT-BootWeb-CI

中兴 ZX279133 / ZX279132 系列路由与光猫的 **GitHub Actions 云编译仓库**，在
[lu-1991/ZWRT-CI](https://github.com/lu-1991/ZWRT-CI) 基础上**专为
[lu-1991/BootWeb](https://github.com/lu-1991/BootWeb) 网页恢复引导器适配**：
编出的固件分区布局、内核镜像与升级逻辑均与 BootWeb 匹配，可在 BootWeb 网页恢复台
（`http://192.168.1.1/`）直接刷入并启动。

- **上游源码**：[fxfall/ZWRT](https://github.com/fxfall/ZWRT)（ImmortalWrt `v25.12.1` + Linux 7.3，默认分支 `next`；`master` 已停更，仅保留兼容）
- **引导器**：[lu-1991/BootWeb](https://github.com/lu-1991/BootWeb)（裸机 AArch64 网页恢复台，接管一块连续 UBI 区域并从 UBI `kernel` 卷加载 FIT）
- 本仓库**只保存编译配置、脚本与工作流**；编译时从云端拉取上游源码，再由 `scripts/bootweb-adapt.py` 把分区布局/镜像规则/升级脚本改写为 BootWeb 版本。

> ⚠️ 本仓库产出的**已适配固件只适用于已安装 BootWeb 的设备**。仍使用原厂 U-Boot / zxboot
> 引导的设备请继续使用 [ZWRT-CI](https://github.com/lu-1991/ZWRT-CI)，不要交叉刷写。

## BootWeb 适配说明

BootWeb 用一块位于闪存尾部的连续 UBI 区域替代原厂多分区布局，FIT 内核存放在该 UBI 的
`kernel` 卷里（另有 `rootfs`、`rootfs_data` 卷）：

| BootWeb 固件 | SoC / 机型 | UBI 起止 | 大小 | PEB（128 KiB） |
|---|---|---|---|---|
| `bootweb-133.uImage` | ZX279133（G7615AV5 / G7611V2 / G7615V2 等） | `0x04700000..0x10000000` | 185 MiB（`0x0b900000`） | 568..2047 |
| `bootweb-g7615.uImage` | ZX279132（G7615 / HX5-FM1Pro） | `0x03f00000..0x10000000` | 193 MiB（`0x0c100000`） | 504..2047 |
| `bootweb-sg350h.uImage` | ZX279133 Star（SG350H） | `0x05800000..0x0ff00000` | 167 MiB（`0x0a700000`） | 704..2039 |

每次编译在 `scripts/prepare-config.sh` 阶段自动执行 `scripts/bootweb-adapt.py`（幂等）：

1. **DTS 分区表**（改写上游 `target/linux/zte/files/arch/arm64/boot/dts/zte/*.dts`）
   - 单 UBI 机型（ZX279133）：`ubi` 分区（`linux,ubi`）移到上表对应区域（`0x04700000 + 0x0b900000`），节点名同步为 `partition@4700000`；删除落在 UBI 区域内的 `bbt_reserved`。覆盖 G7615AV5 / G7615V2 / F7005 系列（F7005MV3、F7005TV3、F7015TV3、F7015UV3b、F7015MV3、F7615UV3b、F7615MV3、F7615MV30）/ G7715V5 / SK-D849N CU。
   - 单 UBI 机型（ZX279132）：HX5-FM1Pro 的 `ubi` 改为 `0x03f00000 + 0x0c100000` 并删除 `bbt_reserved`。
   - 只读 / 缺 `linux,ubi` 的单 UBI 机型（F7615MV3）：同时去掉 `ubi` 节点的 `read-only` 并补 `compatible = "linux,ubi"`。
   - SG350H：保留 `mtd-concat` 双段结构，`ubiconcat0` → `0x05800000 + 0x05380000`，`ubiconcat1` → `0x0ab80000 + 0x05380000`，concat 内 `ubi` → `0x0a700000`，`zte,boot-mode-mask/match` 清零（固定走并口 Denali NAND），保留 `0xff00000` 的 `GN25L95_datas`。
   - G7615 / G7615A（ZX279132）：由 Syzygy 双 UBI（`rootfs` + `rootfs_data`）改为单个 193 MiB `ubi` 分区 `0x03f00000 + 0x0c100000`（`partition@3f00000`），删除 `bbt_reserved`。
   - G7611V2（ZX279133）：保留 48 MiB `kernel1`，删除 `kernel2` / `osgi1` / `osgi2` / `plugin_data` / `bbt_reserved`，在 `0x04700000` 追加 185 MiB `ubi`。
   - 脚本会校验：分区互不重叠、不越过 256 MiB、恰好一个 `ubi` 分区且大小正确，否则构建直接失败。
2. **内核镜像**（改写上游 `target/linux/zte/image/pon-onus.mk` 与 `boards/community/*.mk`）
   - `zte-xgpon-onu-zxboot-ubi` 模板（SG350H 等）去掉 `zte-onu-kernel-slot 0x2000000` 的 `0x99999999` 外壳，`sysupgrade.bin` 的 `kernel` 直接是裸 FIT（BootWeb 从 UBI `kernel` 卷读取 FIT）。
   - `Device/zte_g7615` 与 `Device/zte_g7615a` 改用 nand-ubi 的 `sysupgrade-tar`（`root` 为 SquashFS，BootWeb 要求 `hsqs`），保留 `fit-64bit` 内核与 `conf@132SG` 配置。
   - G7611V2、F7615MV3 去掉上游的 `IMAGES :=` / `ARTIFACTS :=` 限制，让 nand-ubi 模板生成持久化 `sysupgrade.bin`。
3. **系统内升级**（改写上游 `base-files/lib/upgrade/platform.sh`）
   - 检测到 `ubi` 分区上存在名为 `kernel` 的 UBI 卷（即当前由 BootWeb 引导）时走 BootWeb 分支：校验 tar（SquashFS root + 裸 FIT 或 `0x99999999` 包裹的 FIT kernel），再以 `CI_KERNPART=kernel`、`CI_SKIP_KERNEL_MTD=1`、`CI_UBIPART=ubi` 调 `nand_do_upgrade`，重写 UBI 的 `kernel` / `rootfs` / `rootfs_data` 卷；不再写 raw `kernel` 分区或 `kernel1` 槽。
   - 未检测到 BootWeb 时保留上游原有升级逻辑（`sr1010` 等专用分支不受影响）。

## 支持机型

Target 为 `zte / zx279133`，下列 profile 与上游 `target/linux/zte/image/` 中的 `Device/*` 一一对应：

| 云编译选项 | 机型 | BootWeb 适配 | 说明 |
|---|---|---|---|
| `star_sg350h` | STAR SG350H / SG351 | ✅ 167 MiB 布局 | 对应 `bootweb-sg350h.uImage`，并口 NAND，已实机验证 |
| `zte_g7615av5` | ZTE ZXHN G7615AV5 | ✅ 185 MiB 布局 | 对应 `bootweb-133.uImage` |
| `zte_g7615v2` | ZTE ZXHN G7615V2 | ✅ 185 MiB 布局 | BootWeb-133 按 G7611V2 识别 |
| `zte_g7615` | ZTE ZXHN G7615 | ✅ 193 MiB 布局 | 对应 `bootweb-g7615.uImage`，内核/root 打包已改为 sysupgrade-tar |
| `zte_f7005mv3` | ZTE ZXHN F7005MV3 | ✅ 185 MiB 布局 | ZX279133 SPI-NAND；BootWeb 无专属硬件固件时保持同布局，待 BootWeb 支持后可直接刷入 |
| `zte_f7005tv3` | ZTE ZXHN F7005TV3 | ✅ 185 MiB 布局 | 同上 |
| `zte_f7015tv3` | ZTE ZXHN F7015TV3 | ✅ 185 MiB 布局 | 同上 |
| `zte_f7015uv3b` | ZTE ZXHN F7015UV3b | ✅ 185 MiB 布局 | 同上 |
| `zte_f7615uv3b` | ZTE ZXHN F7615UV3b | ✅ 185 MiB 布局 | 同上 |
| `zte_g7715v5` | ZTE ZXHN G7715V5（测试，WiFi 7） | ✅ 185 MiB 布局 | 同上 |
| `skyworth_sk-d849n-cu` | Skyworth SK-D849N CU | ✅ 185 MiB 布局 | 同上 |
| `zte_g7611v2` | ZTE ZXHN G7611V2 | ✅ 185 MiB 布局 | BootWeb 已有 G7611V2 板型识别；`kernel1` 后追加 `ubi`，并放开上游 `IMAGES :=` 生成 sysupgrade |
| `zte_hx5_fm1pro` | ZTE ZXHN HX5-FM1Pro（ZX279132） | ✅ 193 MiB 布局 | BootWeb 已有 HX5-FM1Pro 板型识别；`ubi` 改为 `0x03f00000 + 0x0c100000` |
| `zte_g7615a` | ZTE ZXHN G7615A（ZX279132） | ✅ 193 MiB 布局 | 同 G7615（Syzygy → 单 UBI，模板改为 sysupgrade-tar + fit-64bit）；待 BootWeb 增加板型 |
| `zte_f7015mv3` | ZTE ZXHN F7015MV3 | ✅ 185 MiB 布局 | ZX279133 SPI-NAND；待 BootWeb 支持板型 |
| `zte_f7615mv3` | ZTE ZXHN F7615MV3 | ✅ 185 MiB 布局 | 去掉 `ubi` 只读并放开 `IMAGES :=` 生成 sysupgrade；待 BootWeb 支持板型 |
| `zte_f7615mv30` | ZTE ZXHN F7615MV30 | ✅ 185 MiB 布局 | ZX279133 SPI-NAND；待 BootWeb 支持板型 |
| `cmdc_hx5-9salite` | CMDC HX5-9saLite | ⚠️ 保持原厂 ZWRT 布局 | `parameter tags` @`0x04800000` 落在 BootWeb-133 的 UBI 区域内，BootWeb 暂无匹配布局 |
| `skyworth_sk-d840n` | Skyworth SK-D840N | ⚠️ 保持原厂 ZWRT 布局 | 同上（SG350H 风格 zxboot 布局，`others`/`parameter tags` 在 UBI 区域内） |
| `skyworth_sk-d841n` | Skyworth SK-D841N | ⚠️ 保持原厂 ZWRT 布局 | 同上（新机型，zxboot-ubi 布局 `others`/`parameter tags`/`wlan` 落在 UBI 区域内） |
| `skyworth_sk-d847n` | Skyworth SK-D847N | ⚠️ 保持原厂 ZWRT 布局 | 同上 |
| `star_sg651h` | STAR SG651H | ⚠️ 保持原厂 ZWRT 布局 | 上游 initramfs-only（RAM-boot）；`others`/`parameter tags`/`wlan` 在 UBI 区域内 |
| `star_sg659hz` | STAR SG659HZ | ⚠️ 保持原厂 ZWRT 布局 | 上游 initramfs-only；`parameter tags` @`0x0a700000` 落在 UBI 区域内 |
| `zte_zxslc-sr1010` | ZTE ZXSLC SR1010（双槽） | ⚠️ 保持原厂 ZWRT 布局 | 128 MiB SPI-NAND，小于 BootWeb ZX279133 的 185 MiB UBI 区域；且为双槽 vendor 包 |
| `zte_zxslc-sr1010-max` | ZTE ZXSLC SR1010 Max | ⚠️ 保持原厂 ZWRT 布局 | 128 MiB SPI-NAND，UBI 区域放不下 |

> ⚠️ 标记的 8 个机型仍会正常编译（产出与 ZWRT-CI 相同的原厂布局固件），只是尚未适配 BootWeb。
> 上游新增机型时，需要在 `configs/` 新建同名 `.config`，在 `.github/workflows/build.yml` 的
> `prepare` 矩阵中加入一项，并在 `scripts/bootweb-adapt.py` 中登记其 DTS 适配规则（或列入
> `STOCK_PROFILES`）。
>
> 上游另有两个并口 Denali NAND 新机型（`cmdc_dcmg150`、`cmcc_fxm6000`）暂未纳入：上游仅出
> initramfs，且 BootWeb 当前的并口时序只适配 SG350H。

**内置插件**

- 默认启用（`configs/common.config`）：`luci-app-prism`、`luci-app-lumen`、`luci-theme-aerowrt`。
- 随上游 `target.mk` / `DEVICE_PACKAGES` 自动装配：`luci-app-cpufreq`（带 boot-loop 保护）、
  `luci-app-zte-pon`、`luci-app-zte-sqm`、`luci-app-zte-mesh`、`luci-app-zte-fttr`（新机型）等。
- 既有：`luci-app-zte-iptv`、`luci-app-flowproxy`、`luci-app-samba4` 等（见 `configs/common.config`）。

## 刷写方式

**方式 A：BootWeb 网页恢复台（推荐，首次刷写）**

1. 设备已安装 BootWeb，浏览器打开 `http://192.168.1.1/`（网线接任意 LAN 口）。
2. 首次刷机先点「重建 UBI」（会擦除并格式化 BootWeb 的 UBI 区域，保留引导/校准/参数分区）。
3. 选择本仓库 Release 里的 `*-squashfs-sysupgrade.bin`，上传并刷入，完成后重启。
   - BootWeb 网页会把 sysupgrade 的 `kernel`（FIT）与 `root`（SquashFS）合成为含 `kernel` / `rootfs` / `rootfs_data` 三个卷的 UBI；固件本体（kernel+root）需 ≤ 108 MiB。
4. 进入系统后由内核自动挂载 `ubi0:rootfs` + `rootfs_data`，无需修改 bootargs。

**方式 B：系统内 sysupgrade（日常升级）**

已运行本固件的设备可直接在 LuCI「备份/升级」或命令行执行 `sysupgrade <固件>`；
`platform.sh` 会自动识别 BootWeb 引导并更新 UBI 的 `kernel` / `rootfs` / `rootfs_data` 卷。

## 触发编译

在 Actions 页面选择 **Build ZWRT-BootWeb Firmware** → **Run workflow**：

- **多选机型 `devices`**：在 `devices` 输入框里填机型，空格或逗号分隔（key 或 profile 名均可，大小写与 `-`/`_` 不敏感，例如 `zte_g7615 zte_hx5_fm1pro`）。只要填了任意内容，就只编译匹配到的机型，`device` 单选被忽略；留空才按 `device` 走。默认同时最多 8 个并发（每个任务使用独立 runner，公开仓库并发额度足够）。
- `device`：机型单选；`all` 表示全部（`devices` 留空时生效）
- `upstream_ref`：上游分支，可选 `next`（默认）/ `master`（停更分支，仅用于复现旧固件）
- `plugins`：可选插件（`none` / `common` / `all` / 空格分隔的包名）
- `scope`：`firmware` 正常出包；`toolchain-only` 仅预热缓存
- `ignore_cache`：忽略缓存强制重编
- `fwupdate`：是否编译 Web"固件更新"插件（`false` 默认关闭 / `true` 启用，指向本仓库 Release）
- `upload_release` / `prune_release`：是否发布 Release、是否清理旧资产

## 仓库结构

```
.github/workflows/build.yml            # 云编译工作流
.github/workflows/cache-keepalive.yml  # 缓存保活：每 3 天恢复一次各缓存族最新一代，防 7 天回收
.github/workflows/cache-clean.yml      # 缓存清理：每周 rollover，手动可 all/prefix/runs
configs/common.config                  # 通用配置（含可选插件开关示例）
configs/<profile>.config               # 每个机型的 Target Profile 配置
configs/fwupdate.config                # 可选 fwupdate 插件开关
diy-part1.sh                           # 拉取可选插件到 package/custom
diy-part2.sh                           # 时区 / 主机名 / LuCI 语言主题 / 固件版本
files/                                 # 自定义覆盖层，prepare-config.sh 复制到源码根
patches/                               # 额外补丁（目前为 fwupdate 定制覆盖），路径与上游源码树一致
scripts/bootweb-adapt.py               # BootWeb 适配：改写 DTS 分区表 / 镜像模板 / platform.sh
scripts/build.sh                       # 本地一键编译
scripts/prepare-config.sh              # 应用 BootWeb 适配 + 生成 .config + 复制补丁与 files/
scripts/defconfig.sh                   # 唯一一次 defconfig，并校验目标/机型
scripts/build-cache.sh                 # 缓存认账助手：build_dir 戳镜像 + 工具链指纹判定 + 落地自检
scripts/cache-roll.jq                  # 缓存 rollover 族规则（clean 工作流用）
```

## 缓存维护

Actions 缓存 7 天无访问会被自动回收，`cache-keepalive.yml` 每 3 天把每个缓存族
（`zwrt-tool-*` / `zwrt-ccache-*` / `zwrt-dl-*` / 旧版 `zwrt-<ref>-*-final|early`）
最新的一条真实恢复一次以刷新访问时间；`cache-clean.yml` 每周一按同一族规则做
rollover（每族只留最新一代），也可手动选 `all` 清空缓存、`prefix` 按前缀删、
`runs` 清理构建历史。族规则统一在 `scripts/cache-roll.jq`。

编译缓存命中后的处理由 `scripts/build-cache.sh` 负责（思路来自
`qwe-qaq/Actions-OpenWrt-AN758X`）：

- **build_dir 戳镜像**：host 包（golang/rust/python 等）的 `.built/.configured/.prepared*`
  戳在 `build_dir/`，本不在缓存路径里，恢复后缺失会让 make 把整条依赖链重做（source
  模式自举一次多花 20~40 分钟）。`freeze` 把这些 0 字节戳冻进
  `staging_dir/host/.builddir-stamps`（随 `zwrt-tool-*` 缓存自动保存），`prepare` 时
  `thaw` 还原，host 包直接跳过。
- **工具链指纹判定**：工具链编好后，对核心输入（`include/version.mk` + `tools/**/Makefile`
  + `toolchain/**/Makefile`，递归含 `gcc/final` 等三级路径）算 sha256 写入
  `staging_dir/toolchain-fingerprint`（随 tool 缓存保存）。恢复后重算比对：
  一致就保留 compile 戳、完整 make 完全跳过工具链（哪怕 key 是前缀回退命中）；
  只有工具链源码真变了才删戳重编（ccache 加速），编完补存一次缓存避免重复重编。
  比"key 精确命中"精准——commit 天天变但绝大多数提交只改 DTS/驱动/LuCI，未动工具链。
- **ccache 补装**：缓存命中会跳过 `tools/install`，若那份缓存没有 `staging_dir/host/bin/ccache`，
  `Setup ccache` 步骤会补装 `tools/ccache`，仍失败则关闭 ccache，避免 `TARGET_CC` 报
  Error 127。另外 `prepare` 只刷新非 target 的 stamp，避免误让固件包跳过重编。

## SG350H 下行 TCP 乱序排查（不用重编）

上游 issue `fxfall/ZWRT#341` 反馈 SG350H 在 `br-wan = lan1 + pon.2001` 下下行 TCP 大量乱序。实测关掉 L2B 硬桥后软桥入口 `pon.2001` 依然乱序，问题不在 `zfp-l2b`，目前怀疑 XG-PON RX 的 `rx_hash`（`npu` 模块把 PON RX 按 8 桶 RSS 分到 CPU RX 队列 0/1，两个 NAPI 分别绑在 CPU0/CPU1）。可先用下面步骤做 A/B：

1. 确认当前 L2B / RSS 状态：
   ```sh
   cat /sys/kernel/debug/zx279133-l2br          # 看 ppu_armed / slot[0] / pon_active_count
   ethtool -x lan1                              # 默认 0 0 0 0 1 1 1 1（rx_rss_map[0]=0xf0）
   ```
2. 关 L2B 硬桥（回退 Linux 软桥，`pon.2001` 仍正常转发）：
   ```sh
   bridge link set dev pon.2001 isolated on
   ip link set pon.2001 down && ip link set pon.2001 up
   cat /sys/kernel/debug/zx279133-l2br          # pon_active_count 应为 0，reject reason=pon_port_invalid
   ```
   恢复：`bridge link set dev pon.2001 isolated off` 后再 down/up 一次。
3. 只测 RSS（不重启）：把全部哈希桶压到队列 0：
   ```sh
   ethtool -X lan1 indir 0 0 0 0 0 0 0 0
   ```
   恢复：`ethtool -X lan1 indir 0 0 0 0 1 1 1 1`。若报 `Remove hardware-offloaded flows`/`Operation not supported`，改走下一步冷启动测试。
4. 冷启动关闭 RX hash（模块参数只读，只能加载时传）：
   ```sh
   sed -i '/^npu/s/$/ rx_hash=0 rx_hash_ipv6=0/' /etc/modules.d/30-npu
   sync && reboot
   cat /sys/module/npu/parameters/rx_hash     # 应为 N
   ethtool -x lan1                            # 应报 Operation not supported
   ```
   恢复：删掉 `30-npu` 里追加的 `rx_hash=0 rx_hash_ipv6=0` 后重启。

> 说明：`isolated on` 只让 `zfp-l2b` 拒绝该 PON slot，不影响 Linux 桥的 `pon.2001 <-> lan1` 转发；`rx_hash` / `rx_hash_ipv6` 为 0444 只读参数，运行期改不了，所以第 4 步要重启。

## 修改配置

- **增加软件包**：编辑 `configs/common.config` 或对应机型的 `configs/<profile>.config`。
- **新增机型**：在上游 `target/linux/zte/image/Makefile`（及其 `boards/*.mk`）确认 Profile 名，新建同名 `.config`，在 `build.yml` 矩阵加入一项，并在 `scripts/bootweb-adapt.py` 增加对应的 DTS 适配规则。
- **补丁**：按上游相对路径放到 `patches/`，例如 `patches/target/linux/zte/patches-7.3/`；构建时按相对路径覆盖同名文件。

## DIY 定制

- `diy-part1.sh`：`plugins=common` 拉 passwall / smartdns / mosdns / taskplan / nikki / fluent；`all` 拉全部插件；也可填空格分隔的包名。拉取到 `package/custom/`，源码树或 feeds 已有同名包会跳过，失败只告警不中断编译。
- **拉了包不等于会编译**：还要在 `configs/common.config` 里取消对应 `CONFIG_PACKAGE_xxx=y` 的注释。
- `diy-part2.sh`：默认时区 `CST-8 / Asia/Shanghai`（含保留配置升级的 uci-defaults）；主机名按机型生成；LuCI 默认语言 zh_cn、Design 主题兜底；固件版本只追加构建时间。WiFi 首次启用由上游 `mac80211.uc`（`disabled='0'`）负责，不再单独打补丁。
- 需要额外开机文件可在本仓库创建 `files/`，`prepare-config.sh` 会复制到上游源码根目录。

## 产物与发布

- 固件目录：`bin/targets/zte/zx279133`
- 产物按构建时间重命名并生成 `sha256sums`，同时上传为 Actions artifact（`zwrt-bw-<机型>-<时间>`）。
- Release 使用固定 tag `zwrt-bw-<profile>-<ref>` 滚动更新，每个机型一个 prerelease；下载时取文件名时间戳最新的一份。
- **Web 后台"固件更新"（可选，默认不编译）**：Run workflow 选 `fwupdate=true` 才启用；此时 `configs/fwupdate.config` 追加进 `.config`、`patches/package/utils/fwupdate/` 的魔改版生效（只改了检查与识别逻辑——从本仓库按 `zwrt-bw-<profile>-<ref>` 精确匹配对应机型的 Release，用构建时间戳（分钟精度）比对新旧；下载/校验/安装流程与上游一致）。机型与分支由 `diy-part2.sh` 在编译时写入固件的 `/etc/zwrt-profile`、`/etc/zwrt-ref`，也可用 `/etc/config/fwupdate` 的 `model`、`ref` 覆盖。构建时间戳在编译开始时生成一次并复用于文件命名，保证固件内描述时间与文件名时间一致。关闭时上述配置、补丁与标识文件均不进入固件。

## 本地编译

需要 Ubuntu/Debian 环境（上游源码要求 Perl、Python3、build-essential 等完整依赖）：

```bash
bash scripts/build.sh zte_g7615av5 next
# 可选：BUILD_DIR=/path/to/ZWRT DIY_PLUGINS=common bash scripts/build.sh ...
```

`scripts/build.sh` 会先克隆上游，再调用 `scripts/prepare-config.sh`（其中自动执行
`scripts/bootweb-adapt.py`），因此本地构建与云端行为一致。
