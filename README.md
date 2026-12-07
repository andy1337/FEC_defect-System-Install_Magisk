# Magisk Live 启动 — system 分区部署说明

通过修改 system 分区的 `init.rc` 与 SELinux 策略，让 init 在开机时拉起一个"live 安装"的 Magisk：不改 boot 镜像、不 patch ramdisk、SELinux 保持 Enforcing。Magisk 二进制与启动脚本全部放在 `/data/local/tmp`（shell 可写，无需 root 即可布置），system 镜像内只改策略和拉起入口，不新增任何 Magisk 文件。

- Magisk 版本：31.1（aarch64）
- SELinux：Enforcing，`magisk` 域以策略方式放行（`plat_sepolicy.cil` 中声明为 permissive 域），不使用 `setenforce 0`，不做运行时策略重载
- MAGISKTMP：`/debug_ramdisk`（tmpfs，live 挂载，重启即恢复原状）

## 文件清单

| 文件 | 说明 |
|---|---|
| `magisk_live_boot.sh` | 启动脚本。子命令：`up`（安装并启动）、`service`、`postboot`（`--boot-complete`）、`status`、`stop` |
| `magisk_payload/magisk` | Magisk 主二进制（magiskd / su / resetprop 入口） |
| `magisk_payload/magisk32` | 32 位支持二进制 |
| `magisk_payload/magiskboot` | boot 镜像工具（本流程不 patch boot，随包备用） |
| `magisk_payload/magiskinit` | magiskinit（随包备用） |
| `magisk_payload/magiskpolicy` | 策略工具（本流程不运行时加载，随包备用） |
| `magisk_payload/busybox` | 静态链接 BusyBox，脚本第一阶段用它重新执行自身 |
| `magisk_payload/assets/*.sh` | Magisk 六个官方 assets 脚本（`util_functions.sh` 等） |
| `magisk_payload/Magisk-31.1.apk` | Manager 安装包；部署不安装它，仅备用 |
| `magisk_payload/SHA256SUMS.txt` | 全部 payload 文件的 SHA-256 校验清单 |
| `plat_sepolicy.cil` | 需并入 system 策略的 5 行 CIL：`magisk` 域定义 + `magisk`/`adbd`/`shell` permissive |

## 设备上的目录约定

- 启动脚本：`/data/local/tmp/magisk_live_boot.sh`（与 init.rc 的 exec 命令一致）
- 二进制与 assets：`/data/local/tmp/magisk-adb/`（脚本内的固定运行目录 `PERSIST_DIR`）

## 一、部署到 system 分区

### 1. 修改 `system/etc/init/hw/init.rc`

在 `on post-fs-data`（`/data` 已挂载之后）末尾加入拉起动作：

```text
on post-fs-data
    ...
    exec u:r:shell:s0 root root -- /system/bin/sh -c "/data/local/tmp/magisk_live_boot.sh up"
```

说明：

- `exec` 的上下文/uid/gid 写法为 `u:r:shell:s0 root root`：以 root 身份、`shell` 域执行，脚本内的 root 自检直接通过。
- `exec` 在 post-fs-data 阶段执行、早于 zygote 启动，满足 Magisk 在框架起来之前就绪的时序。
- 可选（推荐）：由 init 拉起时给命令加 `MAGISK_INIT_BOOT=1` 前缀，脚本走"init boot"分支——只完成 daemon、`--post-fs-data`、`--service` 就返回，不自行启停 zygote，由 init 正常拉起 zygote，缩短 init 被阻塞的时间：

  ```text
  exec u:r:shell:s0 root root -- /system/bin/sh -c "MAGISK_INIT_BOOT=1 /data/local/tmp/magisk_live_boot.sh up"
  ```

  注意 `sh -c` 的引号：`MAGISK_INIT_BOOT=1` 必须写在命令字符串内部，作为 shell 环境变量传给脚本。

- 可选：保留/加入开机完成后的收尾动作（`--boot-complete` 与 Zygisk Next 模式持久化）：

  ```text
  on property:sys.boot_completed=1
      exec u:r:shell:s0 root root -- /system/bin/sh -c "/data/local/tmp/magisk_live_boot.sh postboot"
  ```

### 2. 并入 SELinux 策略

把 `plat_sepolicy.cil` 的内容追加到 system 树的 `system/etc/selinux/plat_sepolicy.cil`：

```cil
(type magisk)
(typeattributeset domain (magisk))
(typepermissive magisk)
(typepermissive adbd)
(typepermissive shell)
```

- `magisk` 域 permissive：magiskd / su 进程转换到该域后，AVC 只记录不拒绝，满足 Magisk 正常运行。
- `adbd`、`shell` permissive：放行 adb/shell 域对 live 安装目录的操作（推送、执行、socket 访问）。
- 随 system 镜像一起按现有打包流程编译生成 `plat_sepolicy`。

### 3. 文件上下文（无需改动）

`/data/local/tmp(/.*)?` 在系统自带 `plat_file_contexts` 中已是 `shell_data_file`，脚本与 payload 均位于该目录下，不需要新增 label 规则。

### 4. 打包刷入

按你现有的 system 镜像制作流程重新打包（仅包含上面 1、2 两处修改），fastboot/刷机工具刷入 system 分区。镜像内不含任何 Magisk 文件；真正的二进制在刷机后、开机前用 adb 推到 `/data/local/tmp`（见下节"设备测试"第 1 步，该步骤同时就是正式部署）。

## 二、设备测试

### 第 1 步：布置 payload（无需 root）

设备开机、adb 可用时，在本目录执行：

```bash
adb shell mkdir -p /data/local/tmp/magisk-adb
adb push magisk_payload/. /data/local/tmp/magisk-adb/
adb push magisk_live_boot.sh /data/local/tmp/magisk_live_boot.sh
adb shell chmod 0755 /data/local/tmp/magisk_live_boot.sh
adb shell chmod 0755 /data/local/tmp/magisk-adb/magisk /data/local/tmp/magisk-adb/magisk32 \
    /data/local/tmp/magisk-adb/magiskboot /data/local/tmp/magisk-adb/magiskinit \
    /data/local/tmp/magisk-adb/magiskpolicy /data/local/tmp/magisk-adb/busybox
adb shell chmod 0755 /data/local/tmp/magisk-adb/assets/*.sh
```

校验完整性（与 `magisk_payload/SHA256SUMS.txt` 逐项比对，任何不一致都要停止并重新推送）：

```bash
adb shell sha256sum /data/local/tmp/magisk-adb/magisk /data/local/tmp/magisk-adb/magisk32 \
    /data/local/tmp/magisk-adb/magiskboot /data/local/tmp/magisk-adb/magiskinit \
    /data/local/tmp/magisk-adb/magiskpolicy /data/local/tmp/magisk-adb/busybox \
    /data/local/tmp/magisk-adb/assets/*.sh
```

语法检查：

```bash
adb shell /data/local/tmp/magisk-adb/busybox sh -n /data/local/tmp/magisk_live_boot.sh
```

### 第 2 步：刷 system 前的实机验证（可选但推荐）

不刷 system、直接手动拉起，验证 payload 本身可用。注意：手动执行时脚本会 stop/重启 zygote，屏幕会黑一下，属于正常现象。

```bash
adb shell su -c /data/local/tmp/magisk_live_boot.sh status
adb shell su -c /data/local/tmp/magisk_live_boot.sh up
```

- 需要 root 上下文（`su` 或 userdebug 固件的 `adb root`），否则脚本在 `need_root` 处退出。
- 手动执行时脚本自己负责启停 zygote 并等待 `sys.boot_completed=1`，成功标志是末尾输出 `Magisk 已启动: /debug_ramdisk`。

成功后逐项核对：

```bash
adb shell su -c id              # uid=0
adb shell su -c id -Z           # u:r:magisk:s0
adb shell su -c pidof magiskd   # 有 pid
adb shell getenforce            # Enforcing
adb shell su -c pidof lspd      # LSPosed 起来后有 pid
adb shell su -c cat /proc/net/unix | grep lspbridge
```

再测回退与状态：

```bash
adb shell su -c /data/local/tmp/magisk_live_boot.sh status
adb shell su -c /data/local/tmp/magisk_live_boot.sh stop
```

`stop` 会卸载 live 挂载并重启 zygote，设备恢复无 Magisk 状态；确认后再重新 `up` 或直接进入刷机联调。

### 第 3 步：刷入 system 后的开机联调

1. 刷入第 1 节修改好的 system 镜像（payload 已在第 1 步布置好；若中途清过 `/data/local/tmp`，先重新执行第 1 步）。
2. 重启设备，等待正常开机。
3. 确认 init 确实拉起了脚本（init 的 exec 输出会进 log）：

   ```bash
   adb shell logcat -d | grep -i magisk_live
   adb shell dmesg | grep -i magisk_live
   ```

4. 开机完成后执行与第 2 步相同的核对命令（`id`、`id -Z`、`pidof magiskd`、`getenforce`、`pidof lspd`、`@lspbridge-` socket）。验收标准：

   - 设备正常开机，`sys.boot_completed=1`；
   - `magiskd` 在运行，`su -c id` 得到 `uid=0`、`u:r:magisk:s0`；
   - `getenforce` 仍为 `Enforcing`；
   - Zygisk Next / LSPosed 模块正常加载。

5. 回归确认：连续重启 2~3 次，每次都重复第 4 条核对，确认开机拉起稳定。

### 回滚

- 设备侧：`adb shell rm -rf /data/local/tmp/magisk-adb /data/local/tmp/magisk_live_boot.sh`，重启后 `/debug_ramdisk` 的 live 挂载自动消失。
- system 侧：还原 `init.rc` 的 exec 行与 `plat_sepolicy.cil` 的 5 行追加，重新打包刷入即可，无其他残留。
