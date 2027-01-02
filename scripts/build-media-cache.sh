#!/usr/bin/env bash
# ============================================================================
# 独立生产 rkmpp 媒体栈预编译缓存（media-cache Release）
#
# 与镜像构建彻底解耦：本脚本只准备一份「纯净 openEuler aarch64 rootfs」，
# 再调用 integrate-desktop.sh --media-cache-only=1 完成 6 个组件的源码现编、
# media_stack_verify() 断言与 media-cache 回填，随后退出（不烘焙 UKUI/音频/udev）。
#
# 为什么必须用与镜像构建相同的 rootfs 与前置工具链：
#   缓存键含 openEuler VERSION + chroot 内 gcc/glibc/libdrm 版本 +
#   MPV_CONF/MEDIA_ONLY；使用同一份 fetch-base-image.sh 和同一份
#   integrate-desktop.sh 前置 dnf 安装，才能与消费端算出同一把键。
#
# 用法：
#   sudo -E GH_TOKEN=... bash scripts/build-media-cache.sh <OE_VER> <desktop|media> [WORK_DIR]
#     profile=desktop → MPV_X11=1, MEDIA_ONLY=0（供 build-openeuler-desktop.yml 消费）
#     profile=media   → MPV_X11=0, MEDIA_ONLY=1（供 build-openeuler.yml 消费）
# ============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OE_VER="${1:?用法: $0 <OE_VER:24.03-LTS-SP4> <desktop|media> [WORK_DIR]}"
PROFILE="${2:-desktop}"
WORK="${3:-/tmp/media-cache-build}"
CN_REPO="${CN_REPO:-1}"

log()  { printf '\n\033[1;36m[MEDIA-CACHE] %s\033[0m\n' "$*"; }
info() { printf '      %s\n' "$*"; }
die()  { printf '\033[1;31m[MEDIA-CACHE-ERR] %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "需要 root（losetup / vgchange / mount / chroot）"
[ "$(uname -m)" = aarch64 ] || die "必须 aarch64 runner（chroot 原生编译），当前 $(uname -m)"
command -v gh   >/dev/null 2>&1 || die "缺 gh"
command -v zstd >/dev/null 2>&1 || die "缺 zstd"
command -v qemu-img >/dev/null 2>&1 || die "缺 qemu-img"
[ -n "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] || die "缺 GH_TOKEN/GITHUB_TOKEN，无法回填 media-cache"
case "$PROFILE" in
  desktop) MPV_X11=1; MEDIA_ONLY=0 ;;
  media)   MPV_X11=0; MEDIA_ONLY=1 ;;
  *) die "未知 profile=$PROFILE（只支持 desktop / media）" ;;
esac

LOOP_OE=""
MNT_OE="$WORK/mnt-oe"
R="$WORK/rootfs"
cleanup() {
  set +e
  mountpoint -q "$MNT_OE" && umount "$MNT_OE" 2>/dev/null
  command -v vgchange >/dev/null 2>&1 && vgchange -an >/dev/null 2>&1
  [ -n "$LOOP_OE" ] && losetup -d "$LOOP_OE" 2>/dev/null
}
trap cleanup EXIT

rm -rf "$WORK"
mkdir -p "$WORK/in" "$MNT_OE" "$R"
export MPV_X11 MEDIA_ONLY MEDIA_CACHE_ONLY=1 MEDIA_CACHE=refresh

log "profile=$PROFILE（MPV_X11=$MPV_X11, MEDIA_ONLY=$MEDIA_ONLY） / openEuler=$OE_VER"
OE_XZ=$(bash "$HERE/fetch-base-image.sh" "$OE_VER" "$WORK/in") || die "基础镜像下载失败"
info "base image: $OE_XZ"

log "解压 qcow2 → raw（稀疏）"
if [ "${OE_XZ##*.}" = xz ]; then
  xz -dc "$OE_XZ" > "$WORK/oe.raw.unc"
  MV_SRC="$WORK/oe.raw.unc"
else
  MV_SRC="$OE_XZ"
fi
if qemu-img info "$MV_SRC" 2>/dev/null | grep -qi 'file format: qcow2'; then
  qemu-img convert -p -O raw "$MV_SRC" "$WORK/oe.raw"
  rm -f "$MV_SRC"
else
  mv "$MV_SRC" "$WORK/oe.raw"
fi

log "定位并抄出 openEuler 根分区"
LOOP_OE=$(losetup --find --show --partscan "$WORK/oe.raw") || die "losetup 失败"
partprobe "$LOOP_OE" 2>/dev/null || true
sleep 1
command -v vgchange >/dev/null 2>&1 && vgchange -ay >/dev/null 2>&1 || true

ROOTDEV=""
CANDS=$( { lsblk -lnpo NAME,FSTYPE "$LOOP_OE" | awk '$2!=""{print $1}'; ls /dev/mapper/* 2>/dev/null; } | awk '!seen[$0]++' )
for p in $CANDS; do
  mount -o ro "$p" "$MNT_OE" 2>/dev/null || continue
  if grep -qs '^ID="*openEuler' "$MNT_OE/etc/os-release"; then ROOTDEV="$p"; break; fi
  umount "$MNT_OE" 2>/dev/null
done
[ -n "$ROOTDEV" ] || die "qcow2 里没找到 openEuler 根分区"
info "根分区: $ROOTDEV / $(grep -E '^VERSION=' "$MNT_OE/etc/os-release" | head -1)"
rsync -aHAX --numeric-ids "$MNT_OE/" "$R/" || die "rootfs 抄出失败"
umount "$MNT_OE"
losetup -d "$LOOP_OE"; LOOP_OE=""
vgchange -an >/dev/null 2>&1 || true
# 及时释放 raw/qcow2，给 6 组件编译腾 runner 磁盘
rm -f "$WORK/oe.raw" "$WORK/in"/*.qcow2*
info "rootfs 就绪: $(du -sh "$R" | cut -f1)"

# 与 build-image.sh §6b 完全一致：换源必须在任何 chroot dnf 之前做。
# 漏掉这步会让生产端与消费端从各自 dnf 源装出不同的 gcc/libdrm，
# 导致缓存键指纹不同、消费端永远 miss（实测 2f4831e7 vs bfce5d44）。
if [ "$CN_REPO" = "1" ] && [ -f "$HERE/switch-cn-repo.sh" ]; then
  log "换国内 dnf 源（与 build-image.sh 6b 对齐，保证工具链指纹一致）"
  bash "$HERE/switch-cn-repo.sh" "$R" --soft || info "换源脚本非零退出，沿用镜像自带源"
fi

log "调用 integrate-desktop.sh --media-cache-only=1（现编 → 断言 → 回填）"
bash "$HERE/integrate-desktop.sh" "$R" --media-cache-only=1 || die "媒体栈生产失败"

log "清理临时 rootfs"
rm -rf "$WORK"
