#!/system/bin/sh

PERSIST_DIR=/data/local/tmp/magisk-adb
TMP_DIR=/data/local/tmp/magisk_live_boot
BOOT_FROM_TMP=0
case "$0" in
    "$TMP_DIR"/magisk_live_boot.sh)
        RDIR=$TMP_DIR
        BOOT_FROM_TMP=1
        ;;
    *)
        RDIR=$PERSIST_DIR
        ;;
esac
MAGISKBIN=/data/adb/magisk

if [ -z "${FIRST_STAGE:-}" ]; then
    FIRST_STAGE=1
    export FIRST_STAGE
    ASH_STANDALONE=1
    export ASH_STANDALONE
    if [ "$BOOT_FROM_TMP" = 1 ] && [ -f "$RDIR/busybox" ]; then
        chmod 0755 "$RDIR/busybox" 2>/dev/null
    fi
    if [ -x "$RDIR/busybox" ]; then
        exec "$RDIR/busybox" sh "$0" "$@"
    fi
fi

ui()   { echo "$*"; }
warn() { echo "!  $*" >&2; }
die()  { echo "!! $*" >&2; exit 1; }

migrate_tmp_payload() {
    [ "$BOOT_FROM_TMP" = 1 ] || return 0
    stage="$PERSIST_DIR/.magisk_live_stage.$$"
    mkdir -p "$stage/assets" || return 1
    for file in magisk magiskboot magiskinit magiskpolicy busybox magisk_live_boot.sh; do
        cp -f "$TMP_DIR/$file" "$stage/" || { rm -rf "$stage"; return 1; }
    done
    for file in util_functions.sh boot_patch.sh app_functions.sh module_installer.sh uninstaller.sh addon.d.sh; do
        cp -f "$TMP_DIR/assets/$file" "$stage/assets/" || { rm -rf "$stage"; return 1; }
    done
    for file in magisk32 Magisk-31.1.apk; do
        if [ -f "$TMP_DIR/$file" ]; then
            cp -f "$TMP_DIR/$file" "$stage/" || { rm -rf "$stage"; return 1; }
        fi
    done
    chmod 0755 "$stage"/magisk* "$stage/busybox" "$stage"/assets/*.sh || { rm -rf "$stage"; return 1; }
    [ ! -f "$stage/Magisk-31.1.apk" ] || chmod 0644 "$stage/Magisk-31.1.apk"
    cp -af "$stage"/. "$PERSIST_DIR"/ || { rm -rf "$stage"; return 1; }
    rm -rf "$stage"
    RDIR=$PERSIST_DIR
}

cleanup_tmp_payload() {
    [ "$BOOT_FROM_TMP" = 1 ] || return 0
    [ "$RDIR" = "$PERSIST_DIR" ] || return 1
    "$RDIR/busybox" rm -rf "$TMP_DIR" || return 1
    ui "临时 payload 已清理；后续启动使用 $PERSIST_DIR"
    return 0
}

migrate_tmp_payload || die "tmp payload 未能完整固化；保留 tmp 供重试"

get_mtmp() {
    if [ -e /debug_ramdisk/.magisk ]; then
        echo /debug_ramdisk
    elif [ -e /sbin/.magisk ]; then
        echo /sbin
    else
        echo ""
    fi
}

have_zygote() { pidof zygote64 zygote >/dev/null 2>&1; }
magiskd_ready() {
    pidof magiskd >/dev/null 2>&1 \
        && [ -S "$MAGISKTMP/.magisk/device/socket" ]
}

ensure_framework() {
    if ! have_zygote || ! pidof system_server >/dev/null 2>&1; then
        warn "zygote 或 system_server 未运行，启动 zygote"
        start zygote
    fi
    if ! pidof surfaceflinger >/dev/null 2>&1; then
        warn "surfaceflinger 未运行，启动 surfaceflinger"
        start surfaceflinger
    fi
}

start_magiskd() {
    magiskd_ready && return 0
    "$RDIR/busybox" timeout -k 2 20 "$MAGISKTMP/magisk" --daemon
    rc=$?
    n=0
    while [ "$n" -lt 10 ]; do
        magiskd_ready && return 0
        [ "$rc" -ne 0 ] && break
        sleep 1
        n=$((n + 1))
    done
    return 1
}

mount_tmpfs() {
    target=$1
    moved=0
    if [ -e ./magisk ]; then
        mv magisk magisk.tmp
        moved=1
    fi
    mount -t tmpfs -o mode=0755 magisk "$target"
    rc=$?
    if [ "$moved" = 1 ]; then
        mv magisk.tmp magisk
    fi
    return $rc
}

need_root() {
    [ "$(id -u)" = 0 ] || die "需要 root 权限：请先执行 adb root（只有 userdebug / eng 固件支持）"
}

persist_zygisk_next_mode() {
    [ -n "${MAGISKTMP:-}" ] && [ -x "$MAGISKTMP/magisk" ] || return 1
    "$RDIR/busybox" timeout -k 2 10 "$MAGISKTMP/magisk" --sqlite \
        "INSERT OR REPLACE INTO settings (key,value) VALUES('zygisk',0)" \
        >/dev/null 2>&1 \
        && { ui "    Magisk 内置 Zygisk 已关闭；由 Zygisk Next 接管"; return 0; }
    warn "无法持久化 zygisk=0；请检查 Magisk 数据库"
    return 1
}

require_daemon() {
    need_root
    MAGISKTMP=$(get_mtmp)
    [ -n "$MAGISKTMP" ] && [ -x "$MAGISKTMP/magisk" ] || die "Magisk 未初始化"
    n=0
    while ! magiskd_ready && [ "$n" -lt 20 ]; do
        sleep 1
        n=$((n + 1))
    done
    magiskd_ready || die "magiskd 未就绪"
}

cmd_service() {
    require_daemon
    "$RDIR/busybox" timeout -k 5 120 "$MAGISKTMP/magisk" --service || die "service 失败"
}

cmd_postboot() {
    require_daemon
    "$RDIR/busybox" timeout -k 2 30 "$MAGISKTMP/magisk" --boot-complete || die "boot-complete 失败"
    persist_zygisk_next_mode
}

cmd_up() {
    need_root

    old=$(get_mtmp)
    if pidof magiskd >/dev/null 2>&1; then
        if [ -z "$old" ] || [ ! -e "$old/.magisk/live" ]; then
            if [ -z "${FORCE:-}" ]; then
                die "检测到正式安装的 Magisk 守护进程(magiskd)正在运行。
   本工具只做「临时 live 安装」，请先在正式环境里卸载 Magisk，
   或者加 --force 强行继续（不推荐）。"
            fi
            warn "已有 magiskd 在运行，--force：继续"
        fi
    fi

    [ -d "$RDIR" ] || die "找不到 $RDIR，请用 magisk-adb.sh 运行"
    cd "$RDIR" || die "无法进入 $RDIR"
    [ -f magisk ] || die "缺少 $RDIR/magisk，请用 magisk-adb.sh 运行"
    [ -f busybox ] || die "缺少 $RDIR/busybox，请用 magisk-adb.sh 运行"

    _up_init_boot=${MAGISK_INIT_BOOT:-0}
    if [ "$_up_init_boot" != 1 ]; then
        trap ensure_framework EXIT
        trap 'ensure_framework; exit 130' INT
        trap 'ensure_framework; exit 143' TERM
        trap 'ensure_framework; exit 129' HUP
    fi

    ui "== Magisk ADB Live Setup (Magisk 31.1) =="
    ui "API: $(getprop ro.build.version.sdk)   ABI: $(getprop ro.product.cpu.abi)   SELinux: $(getenforce 2>/dev/null)"

    if [ -n "$old" ] && [ -x "$old/magisk" ]; then
        "$old/magisk" --stop >/dev/null 2>&1
    fi
    "$RDIR/magisk" --stop >/dev/null 2>&1
    if [ "$_up_init_boot" != 1 ]; then
        stop zygote surfaceflinger
        sleep 1
    fi
    [ -e /debug_ramdisk/.magisk ] && umount -l /debug_ramdisk 2>/dev/null
    [ -e /sbin/.magisk ] && umount -l /sbin 2>/dev/null

    [ -d /debug_ramdisk ] && [ ! -L /debug_ramdisk ] || die "缺少 /debug_ramdisk"
    MAGISKTMP=/debug_ramdisk
    mount_tmpfs "$MAGISKTMP" || die "tmpfs 挂载失败"
    ui "    MAGISKTMP = $MAGISKTMP"

    mkdir -p "$MAGISKBIN" || die "无法创建 $MAGISKBIN"
    chmod 755 "$MAGISKBIN"
    mkdir -p /data/adb/modules /data/adb/modules_update \
             /data/adb/post-fs-data.d /data/adb/service.d
    cp -af "$RDIR"/assets/*.sh "$MAGISKBIN"/ || die "复制 assets 失败"

    files="magisk magiskpolicy"
    if [ -e /system/bin/linker ] && [ -e /system/bin/linker64 ] && [ -f magisk32 ]; then
        files="$files magisk32"
    fi
    for f in $files; do
        [ -f "$f" ] || die "缺少 $RDIR/$f"
        chmod 755 "$f"
        cp -af "$f" "$MAGISKTMP/$f" || die "复制 $f 到 $MAGISKTMP 失败"
        cp -af "$f" "$MAGISKBIN/$f"
    done
    for f in magiskboot magiskinit busybox; do
        [ -f "$f" ] || die "缺少 $RDIR/$f"
        chmod 755 "$f"
        cp -af "$f" "$MAGISKBIN/$f"
    done

    ln -sf ./magisk "$MAGISKTMP/su"
    ln -sf ./magisk "$MAGISKTMP/resetprop"
    ln -sf ./magiskpolicy "$MAGISKTMP/supolicy"

    mkdir -p "$MAGISKTMP/.magisk/device" "$MAGISKTMP/.magisk/worker"
    chmod 711 "$MAGISKTMP/.magisk" "$MAGISKTMP/.magisk/device" \
        || die "无法开放 Magisk socket 路径的目录遍历权限"
    mount_tmpfs "$MAGISKTMP/.magisk/worker" || die "无法挂载 worker tmpfs"
    mount --make-private "$MAGISKTMP/.magisk/worker" 2>/dev/null \
        || mount -o rprivate "$MAGISKTMP/.magisk/worker" 2>/dev/null \
        || mount -o private "$MAGISKTMP/.magisk/worker" 2>/dev/null
    : > "$MAGISKTMP/.magisk/config"
    : > "$MAGISKTMP/.magisk/live"
    export MAGISKTMP
    ui "    二进制已就位"

    "$MAGISKTMP/magisk" --preinit-device 2>/dev/null \
        || warn "无法解析 Magisk preinit 设备"

    if [ -d /sys/fs/selinux ]; then
        ui "    使用镜像内固化的 SELinux 规则，跳过运行时策略重载"
    fi

    if [ $# -gt 0 ]; then
        for zip in "$@"; do
            ui "    -> $(basename "$zip")"
            if BOOTMODE=true MAGISKTMP="$MAGISKTMP" "$MAGISKTMP/magisk" \
                    --install-module "$zip"; then
                ui "       完成"
            else
                warn "模块安装失败: $zip"
            fi
        done
    else
        ui "    (没有指定模块，跳过)"
    fi

    if [ "$_up_init_boot" != 1 ]; then
        setprop sys.boot_completed 0 2>/dev/null || warn "无法重置 sys.boot_completed"
    fi
    if ! grep -q ' /cache ' /proc/mounts; then
        mount -t tmpfs -o mode=0755 tmpfs /cache 2>/dev/null
    fi

    ui "    启动 Magisk daemon"
    start_magiskd || die "magiskd socket 未就绪。检查进程域转换、目录权限和 AVC"
    ui "    magiskd 已启动"
    persist_zygisk_next_mode

    "$RDIR/busybox" timeout -k 2 20 "$MAGISKTMP/su" -c \
        "MAGISKTMP=$MAGISKTMP MAKEDEV=1 $MAGISKTMP/magisk --preinit-device" \
        || warn "preinit 设备节点创建失败（管理器环境自检可能提示修复）"
    [ -b "$MAGISKTMP/.magisk/device/preinit" ] \
        && ui "    preinit 块设备已就绪" \
        || warn "未找到 preinit 块设备节点"

    "$RDIR/busybox" timeout -k 5 120 "$MAGISKTMP/magisk" --post-fs-data \
        || die "magisk --post-fs-data 失败或超时，检查 $RDIR/busybox 和 AVC"

    if [ "$_up_init_boot" = 1 ]; then
        ui "在 zygote 启动前执行 Magisk service 阶段"
        "$RDIR/busybox" timeout -k 5 120 "$MAGISKTMP/magisk" --service \
            || warn "magisk --service 失败或超时；检查模块 daemon 日志"
        cleanup_tmp_payload || warn "Magisk 已启动，但 tmp 清理失败"
        ui "init boot 阶段已完成，交由 init 启动 zygote"
        return 0
    fi

    start zygote
    start surfaceflinger
    n=0
    while [ "$n" -lt 120 ]; do
        if have_zygote \
                && pidof system_server >/dev/null 2>&1 \
                && pidof surfaceflinger >/dev/null 2>&1 \
                && [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
            break
        fi
        sleep 1
        n=$((n + 1))
    done
    have_zygote \
            && pidof system_server >/dev/null 2>&1 \
            && pidof surfaceflinger >/dev/null 2>&1 \
            && [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] \
        || die "Android 框架未在 120 秒内完成启动"
    ui "    Android 框架已完成启动"

    "$RDIR/busybox" timeout -k 5 120 "$MAGISKTMP/magisk" --service \
        || warn "magisk --service 失败或超时"
    sleep 2
    "$RDIR/busybox" timeout -k 2 30 "$MAGISKTMP/magisk" --boot-complete \
        || warn "magisk --boot-complete 失败或超时"

    ui "Magisk 已启动: $MAGISKTMP"
    cleanup_tmp_payload || warn "Magisk 已启动，但 tmp 清理失败"
    return 0
}

cmd_status() {
    MAGISKTMP=$(get_mtmp)
    echo "SELinux: $(getenforce 2>/dev/null)"
    echo "MAGISKTMP: ${MAGISKTMP:-无}"
    if [ -n "$MAGISKTMP" ] && magiskd_ready; then
        echo "magiskd: running"
    else
        echo "magiskd: stopped"
    fi
}

cmd_stop() {
    need_root
    MAGISKTMP=$(get_mtmp)
    if [ -n "$MAGISKTMP" ] && [ -x "$MAGISKTMP/magisk" ]; then
        "$MAGISKTMP/magisk" --stop >/dev/null 2>&1
    fi
    stop zygote surfaceflinger
    sleep 1
    [ -e /debug_ramdisk/.magisk ] && umount -l /debug_ramdisk 2>/dev/null
    [ -e /sbin/.magisk ] && umount -l /sbin 2>/dev/null
    ensure_framework
    ui "已停止 live Magisk，zygote 已重启（Magisk 相关挂载已卸载）"
}

ACTION=${1:-up}
[ $# -gt 0 ] && shift

case "$ACTION" in
    up)      cmd_up "$@" ;;
    service) cmd_service ;;
    postboot) cmd_postboot ;;
    status)  cmd_status ;;
    stop)    cmd_stop ;;
    *)
        echo "未知子命令: $ACTION" >&2
        echo "可用: up | service | postboot | status | stop" >&2
        exit 2
        ;;
esac
