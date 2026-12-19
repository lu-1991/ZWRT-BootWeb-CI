# patches/

在此目录放置需要在编译前覆盖到上游源码的文件。

目录结构必须与上游源码树一致，例如：

```
patches/target/linux/zte/patches-7.3/0999-my-fix.patch
```

构建脚本会把这里的文件复制到拉取下来的 `openwrt/` 对应路径后再开始编译。
不需要额外补丁时保持本目录为空即可。

> 注意：BootWeb 的 DTS 分区表 / 镜像模板 / 升级脚本适配不放在这里，而是由
> `scripts/bootweb-adapt.py` 在 `scripts/prepare-config.sh` 阶段直接改写上游源码树
> （幂等，可重复执行），详见仓库根目录 `README.md`。

## 当前包含的覆盖文件

### `package/utils/fwupdate/files/`

固件更新（fwupdate）插件的定制覆盖文件，仅在编译时 `fwupdate=true` 时才会生效，默认不参与编译：

- `fwupdate.uc`：只修改检查更新与机型/分支识别逻辑——默认指向本仓库 `lu-1991/ZWRT-BootWeb-CI`，按编译时写入的 `/etc/zwrt-profile`、`/etc/zwrt-ref` 精确匹配 Release tag `zwrt-bw-<profile>-<ref>`，用构建时间戳比对 Release 资产名以判断是否有新版本；下载、校验、安装流程与上游保持一致。若配置里仍残留旧仓库 `lu-1991/ZWRT-CI` / `cnjn/immortalwrt`，会自动回落到本仓库。
- `fwupdate.config`：默认 `repo` / `ref` 配置，指向 `lu-1991/ZWRT-BootWeb-CI`。

说明：有线 WAN 相关问题（G7615 / ZX279132 的 WAN DHCP、端口角色同步、PPU 指令槽翻译）上游已通过 `next` 分支提交 `ce48c36` 修复，本仓库不再覆盖 `package/zte/zte-core/src/wan_ports.c`，直接使用上游源码即可。
