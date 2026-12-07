# FEC_defect-System-Install_Magisk

通过修改 system 分区的 `init.rc` 与 SELinux 策略，让 init 在开机时拉起一个sh来启动Magisk，SELinux 保持 Enforcing。Magisk 二进制与启动脚本全部放在 `/data/local/tmp`，system 镜像内只改策略和拉起入口，部分文件和思路感谢项目https://github.com/djakh564/LIO-AL00-Proot

- Magisk 版本：31.1（aarch64）
- SELinux：Enforcing，`magisk` 域以策略方式放行（`plat_sepolicy.cil` 中声明为 permissive 域），不使用 `setenforce 0`，不做运行时策略重载

## 部署到 system 分区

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

  ```text
  exec u:r:shell:s0 root root -- /system/bin/sh -c "MAGISK_INIT_BOOT=1 /data/local/tmp/magisk_live_boot.sh up"
  ```

  注意 `sh -c` 的引号：`MAGISK_INIT_BOOT=1` 必须写在命令字符串内部，作为 shell 环境变量传给脚本。

### 2. 合并 SELinux 策略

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


## 设备测试

### 布置 payload（无需 root）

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


成功后核对：

```bash
adb shell su -c id              # uid=0
adb shell su -c id -Z           # u:r:magisk:s0
adb shell su -c pidof magiskd   # 有 pid
adb shell getenforce            # Enforcing
```

再测回退与状态：

```bash
adb shell su -c /data/local/tmp/magisk_live_boot.sh status
adb shell su -c /data/local/tmp/magisk_live_boot.sh stop
```

`stop` 会卸载 live 挂载并重启 zygote，设备恢复无 Magisk 状态；确认后再重新 `up` 或直接进入刷机联调。

### 刷入 system 后的开机联调

1. 刷入第 1 节修改好的 system 镜像（payload 已在第 1 步布置好；若中途清过 `/data/local/tmp`，先重新执行第 1 步）。
2. 重启设备，等待正常开机。
3. 确认 init 确实拉起了脚本（init 的 exec 输出会进 log）：

   ```bash
   adb shell logcat -d | grep -i magisk_live
   adb shell dmesg | grep -i magisk_live
   ```


5. 回归确认：连续重启 2~3 次，每次都重复第 4 条核对，确认开机拉起稳定。

### 卸载回滚

- 设备侧：`adb shell rm -rf /data/local/tmp/magisk-adb /data/local/tmp/magisk_live_boot.sh`，重启后 `/debug_ramdisk` 的 live 挂载自动消失。
- system 侧：还原 `init.rc` 的 exec 行与 `plat_sepolicy.cil` 的 5 行追加。
