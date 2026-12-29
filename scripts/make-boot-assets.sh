#!/usr/bin/env bash
# ============================================================================
# 打包「已验证可启动的 boot 资产」
#
# 为什么单独打包：openEuler 只换用户态，bootloader / Image / dtb / modules
# 必须用 Armbian 板上已经跑通的那一份。整包 2.6 GB 的 Armbian 镜像搬进 CI
# 太慢，抽出来只有 ~130 MB（zst 后 ~50 MB），作为 Release 资产一次发布、
# 后续每次构建复用。
#
# 用法（在 Linux / aarch64 板子上跑，macOS 无 loop 设备不可用）：
#   sudo ./make-boot-assets.sh --from-dev /dev/mmcblk0   # 从正在跑这张卡抓
#   sudo ./make-boot-assets.sh --from-image Armbian-*.img.xz
#
# 产物：out/boot-<board>-<kver>.tar.zst + .sha256
# ============================================================================
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# BOARD=<id> 指定板卡；配置由 board-resolve.sh 统一解析（手写 conf 优先，其次 TSV 推导）
BOARD="${BOARD:-h96-m9}"
if [ -n "${BOARD_CONF:-}" ]; then
  # shellcheck disable=SC1090
  . "$BOARD_CONF"
else
  # 不用进程替换：部分环境 /dev/fd 不可用，落临时文件更稳
  _CF=$(mktemp)
  bash "$HERE/board-resolve.sh" "$BOARD" > "$_CF"
  # shellcheck disable=SC1090
  . "$_CF"
  rm -f "$_CF"
fi

OUT_DIR="${OUT_DIR:-$HERE/../out}"
MNT=$(mktemp -d)
mkdir -p "$MNT/ro"   # mount 的挂载点必须已存在，否则 mount 直接失败
LOOP=""

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
cleanup() {
  set +e
  umount "$MNT/ro" 2>/dev/null
  [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
  rmdir "$MNT/ro" "$MNT" 2>/dev/null
}
trap cleanup EXIT

MODE=""; SRC=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from-dev)   MODE=dev;   SRC="$2"; shift 2 ;;
    --from-image) MODE=image; SRC="$2"; shift 2 ;;
    *) die "未知参数 $1" ;;
  esac
done
[ -n "$MODE" ] || die "必须给 --from-dev <块设备> 或 --from-image <.img|.img.xz>"

mkdir -p "$OUT_DIR/stage"

# --- 1. 取出前 16 MiB（MBR + GPT + idbloader + u-boot.itb）------------------
# 找根分区：不按文件系统类型猜。Armbian 不同版本/分支给的是 ext4、xfs、btrfs 都有，
# 只看 FSTYPE=="ext4" 会在非 ext4 的镜像上直接失败。改为逐个试挂、看 /etc/os-release。
find_root_part() {
  local dev="$1" p
  local cands
  cands=$(lsblk -lnpo NAME,FSTYPE "$dev" | awk '$2!=""{print $1}')
  [ -n "$cands" ] || return 1
  for p in $cands; do
    mkdir -p "$MNT/ro"
    if mount -o ro "$p" "$MNT/ro" 2>/dev/null; then
      if [ -f "$MNT/ro/etc/os-release" ]; then
        printf '%s\n' "$p"
        return 0
      fi
      umount "$MNT/ro" 2>/dev/null
    fi
  done
  return 1
}

dump_layout() {
  printf '\033[1;33m    实际布局：\033[0m\n' >&2
  lsblk -lnpo NAME,SIZE,FSTYPE "$1" 2>/dev/null | sed 's/^/      /' >&2 || true
  sgdisk -p "$1" 2>/dev/null | sed 's/^/      /' >&2 || true
}

log "抽取 bootloader 区（前 ${BOOTLOADER_BYTES} 字节）"
if [ "$MODE" = dev ]; then
  [ -b "$SRC" ] || die "$SRC 不是块设备"
  dd if="$SRC" of="$OUT_DIR/stage/bootloader-16M.bin" bs=512 count=$((BOOTLOADER_BYTES / 512)) status=none
  ROOTDEV="$(find_root_part "$SRC")" || true
  [ -n "$ROOTDEV" ] || { dump_layout "$SRC"; die "在 $SRC 上找不到含 /etc/os-release 的分区"; }
  # find_root_part 命中时会保持挂载（它就是这么判断的），不要重复 mount
  mountpoint -q "$MNT/ro" || mount -o ro "$ROOTDEV" "$MNT/ro" || die "挂载 $ROOTDEV 失败"
  SYSROOT="$MNT/ro"
else
  IMG="$SRC"
  case "$IMG" in
    *.xz) log "解压 $IMG（数分钟）"; xz -dc "$IMG" > "$OUT_DIR/stage/armbian.img" ;;
    *)    cp --reflink=auto "$IMG" "$OUT_DIR/stage/armbian.img" ;;
  esac
  IMG="$OUT_DIR/stage/armbian.img"
  info_sz=$(du -h "$IMG" | cut -f1)
  printf '    解压后大小: %s\n' "$info_sz"
  dd if="$IMG" of="$OUT_DIR/stage/bootloader-16M.bin" bs=512 count=$((BOOTLOADER_BYTES / 512)) status=none
  LOOP=$(losetup --find --show --partscan "$IMG") || die "losetup 失败（runner 需要 loop 设备权限）"
  partprobe "$LOOP" 2>/dev/null || true
  sleep 1   # 让内核完成分区扫描，避免紧接着的 lsblk 看不到 p1
  ROOTDEV="$(find_root_part "$LOOP")" || true
  [ -n "$ROOTDEV" ] || { dump_layout "$LOOP"; die "镜像里找不到含 /etc/os-release 的分区"; }
  # find_root_part 命中时会保持挂载（它就是这么判断的），不要重复 mount
  mountpoint -q "$MNT/ro" || mount -o ro "$ROOTDEV" "$MNT/ro" || die "挂载 $ROOTDEV 失败"
  SYSROOT="$MNT/ro"
fi

# --- 2. 抄出 Image / dtb / modules / extlinux.conf -------------------------
log "抄出内核与模块（$KERNEL_VER）"
[ -f "$SYSROOT/boot/Image" ] || die "$SYSROOT/boot/Image 不存在 — 不是 Armbian 镜像？"

# 内核版本以镜像实际内容为准：board.conf 里的 6.1.172 只是模板默认值，
# Armbian 官方镜像可能是 6.1.115 / 6.1.x 其它小版本。只有一个模块目录时直接采用，
# 省掉每次手工传 kver_override（也能保证 Release tag 与真实内核一致）。
if [ ! -d "$SYSROOT/lib/modules/$KERNEL_VER" ]; then
  _n=$(find "$SYSROOT/lib/modules" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
  if [ "$_n" = 1 ]; then
    _kv=$(find "$SYSROOT/lib/modules" -mindepth 1 -maxdepth 1 -type d -exec basename {} \;)
    printf '\033[1;33m    注意：%s 不存在，以镜像实际内核 %s 为准\033[0m\n' "$KERNEL_VER" "$_kv"
    KERNEL_VER=$_kv
  else
    die "$SYSROOT/lib/modules/$KERNEL_VER 不存在。镜像里实际有：$(ls "$SYSROOT/lib/modules" | tr '\n' ' ')— 用 KERNEL_VER 或 workflow 的 kver_override 指定"
  fi
fi

B="$OUT_DIR/stage/asset"
rm -rf "$B"; mkdir -p "$B/boot/dtb/rockchip" "$B/boot/extlinux" "$B/lib/modules"
# Armbian 的 /boot/Image 几乎总是指向 vmlinuz-<ver> 的符号链接。必须 -L 解引用，
# 否则资产里存的是悬空链接（目标文件根本没被复制），镜像装到板上必然起不来。
cp -aL "$SYSROOT/boot/Image" "$B/boot/Image"
[ -f "$B/boot/Image" ] && [ -s "$B/boot/Image" ] || die "解引用 Image 失败（原路径 $SYSROOT/boot/Image）"
# dtb 可能在 /boot/dtb/rockchip/ 也可能在 /boot/dtb/ 根
for d in "$SYSROOT/boot/dtb/rockchip/$DTB" "$SYSROOT/boot/dtb/$DTB" "$SYSROOT/boot/$DTB"; do
  [ -f "$d" ] && { cp -a "$d" "$B/boot/dtb/rockchip/"; break; }
done
# 上游个别板（BOOT_FDT_FILE 走 fdtdir）推导出的名字与镜像里实际文件名不同；
# 只有一个 dtb 时直接采用，不让名字差异卡住整个流程
if [ ! -f "$B/boot/dtb/rockchip/$DTB" ] && [ -d "$SYSROOT/boot/dtb/rockchip" ]; then
  _n=$(find "$SYSROOT/boot/dtb/rockchip" -maxdepth 1 -name '*.dtb' | wc -l | tr -d ' ')
  if [ "$_n" = 1 ]; then
    _d=$(find "$SYSROOT/boot/dtb/rockchip" -maxdepth 1 -name '*.dtb' -exec basename {} \;)
    # SoC 家族护栏（与 build-image.sh 同款）：镜像唯一 dtb 与本板不是同一代 SoC，
    # 说明选源选到了别的板的镜像 —— 在这里停，比让错资产发出去再污染下游便宜得多。
    _p1=$(printf '%s' "$DTB" | sed -E 's/^([[:alpha:]]+[0-9]+).*/\1/')
    _p2=$(printf '%s' "$_d"  | sed -E 's/^([[:alpha:]]+[0-9]+).*/\1/')
    if [ "$_p1" != "$DTB" ] && [ "$_p2" != "$_d" ] && [ "$_p1" != "$_p2" ]; then
      die "镜像里的 dtb（$_d，SoC $_p2）与板卡 $BOARD（$DTB，SoC $_p1）不匹配 —— 这张镜像不是本板的。传与板卡匹配的 armbian_tag / 镜像来源"
    fi
    printf '\033[1;33m    注意：%s 不存在，采用镜像里唯一的 %s\033[0m\n' "$DTB" "$_d"
    DTB=$_d
    cp -a "$SYSROOT/boot/dtb/rockchip/$DTB" "$B/boot/dtb/rockchip/"
  fi
fi
[ -f "$B/boot/dtb/rockchip/$DTB" ] || die "找不到 $DTB（$SYSROOT/boot/dtb/rockchip 里有：$(ls "$SYSROOT/boot/dtb/rockchip" 2>/dev/null | awk 'NR<=5' | tr '\n' ' ')）"

# --- dtb overlay（RK3588 的 panthor 链路必须有它）--------------------------
# 3588/3588s 的 Mali-G610 是 Valhall(CSF)：rk3588s.dtsi 里 gpu@fb000000
# （compatible="arm,mali-bifrost"）和 gpu-panthor@fb000000（"arm,mali-valhall-csf"）
# **默认都是 status="disabled"**，不打 overlay 就一个 GPU 驱动都绑不上。
# Armbian linux-rockchip 用 rockchip-rk3588-panthor-gpu.dtbo 完成这次切换
# （关掉 &gpu、打开 &gpu_panthor 并补 mali-supply=<&vdd_gpu_s0>）。
# .dtbo 在镜像里的落点不唯一：vendor 内核 deb 装在
# /usr/lib/linux-image-<kver>/rockchip/overlay/，mainline 分支走
# /usr/lib/kernel-overlays-<branch>/dtb/rockchip/overlay/，Armbian 再拷到
# /boot/dtb/rockchip/overlay/ —— 逐个探测，取第一个非空的，统一落到资产里。
OVL_N=0; OVL_SRC=""
for d in "$SYSROOT/boot/dtb/rockchip/overlay" \
         "$SYSROOT/usr/lib/linux-image-$KERNEL_VER/rockchip/overlay" \
         "$SYSROOT"/usr/lib/kernel-overlays-*/dtb/rockchip/overlay \
         "$SYSROOT/boot/overlay/rockchip"; do
  [ -d "$d" ] || continue
  n=$(find "$d" -maxdepth 1 -name '*.dtbo' 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -gt 0 ] || continue
  mkdir -p "$B/boot/dtb/rockchip/overlay"
  # 只收 *.dtbo：overlay 目录里偶尔混着 README/dtb，没必要进资产
  find "$d" -maxdepth 1 -name '*.dtbo' -exec cp -a {} "$B/boot/dtb/rockchip/overlay/" \;
  OVL_N=$n; OVL_SRC=${d#"$SYSROOT"}
  printf '    overlay: %s（%d 个 .dtbo，%.1f MB）\n' "${d#"$SYSROOT"}" "$n" \
    "$(du -sm "$B/boot/dtb/rockchip/overlay" | cut -f1)"
  break
done
[ "$OVL_N" -gt 0 ] || printf '\033[1;33m    注意：镜像里没找到任何 .dtbo —— RK3588 的 panthor 叠层将不可用（3566/3568/3576 的 panfrost 不受影响）\033[0m\n'
if [ "$OVL_N" -gt 0 ] && [ ! -f "$B/boot/dtb/rockchip/overlay/rockchip-rk3588-panthor-gpu.dtbo" ]; then
  printf '\033[1;33m    注意：overlay 目录里没有 rockchip-rk3588-panthor-gpu.dtbo（该内核分支未打 Panthor overlay）\033[0m\n'
fi

cp -a "$SYSROOT/lib/modules/$KERNEL_VER" "$B/lib/modules/"
[ -f "$SYSROOT/boot/extlinux/extlinux.conf" ] && cp -a "$SYSROOT/boot/extlinux/extlinux.conf" "$B/boot/extlinux/"

# --- GPU 固件（panthor 链路里唯一不在 /boot 也不在 /lib/modules 的东西）------
# panthor.ko 起来以后要 request_firmware("arm/mali/arch10.8/mali_csffw.bin")
# （2026-12-01 在 cm3588-nas 上 `modinfo -F firmware` 实测），缺它的话设备树叠得再对
# 也只是 dmesg 里一行 "Direct firmware load for ... failed"。这份固件在 Armbian 上
# 由 armbian-firmware 提供，openEuler 仓库里的 linux-firmware 不一定有 Arm 那部分 ——
# 所以整棵 arm/mali 目录（6 个 arch、~1.8 MB）随资产走，比让板子去网上抓靠谱。
FW_N=0; FW_SRC=""
for d in "$SYSROOT/usr/lib/firmware/arm/mali" "$SYSROOT/lib/firmware/arm/mali"; do
  [ -d "$d" ] || continue
  mkdir -p "$B/lib/firmware/arm/mali"
  # `"$d"/.` 而不是 `"$d"`：前者把内容铺进已存在的目标，后者会在里面再套一层 mali/
  cp -a "$d"/. "$B/lib/firmware/arm/mali/"
  FW_N=$(find "$B/lib/firmware/arm/mali" -name '*.bin' 2>/dev/null | wc -l | tr -d ' ')
  FW_SRC=${d#"$SYSROOT"}
  printf '    GPU 固件: %s（%d 个 .bin，%.1f MB）\n' "${d#"$SYSROOT"}" "$FW_N" \
    "$(du -sm "$B/lib/firmware/arm/mali" | cut -f1)"
  break
done
[ "$FW_N" -gt 0 ] || printf '\033[1;33m    注意：镜像里没有 arm/mali 的 CSF 固件 —— RK3588 的 panthor 加载会失败（panfrost 家族不需要）\033[0m\n'

# 顺手把原 cmdline 存一份，构建时按它改写（不自己凭空捏 root=/console=）
[ -f "$SYSROOT/boot/armbianEnv.txt" ] && cp -a "$SYSROOT/boot/armbianEnv.txt" "$B/boot/" || true

umount "$MNT/ro"; SYSROOT=""
[ "$MODE" = image ] && rm -f "$OUT_DIR/stage/armbian.img"
# bootloader 放到资产根：最终布局 = bootloader-16M.bin + boot/ + lib/
mv -f "$OUT_DIR/stage/bootloader-16M.bin" "$B/bootloader-16M.bin"

# --- 3. 记录清单，便于回溯 ------------------------------------------------
log "生成清单"
{
  echo "board=$BOARD_ID"
  echo "model=$MODEL"
  echo "kernel=$KERNEL_VER"
  echo "dtb=$DTB"
  # overlays=0 意味着这块资产的镜像里没有 .dtbo —— RK3588 的 panthor 叠层用不了
  echo "overlays=$OVL_N"
  echo "overlay_src=${OVL_SRC:-none}"
  # csf_fw=0 意味着资产里没有 Arm Mali CSF 固件 —— RK3588 的 panthor 起不来
  echo "csf_fw=$FW_N"
  echo "csf_src=${FW_SRC:-none}"
  echo "built_at=$(date -u +%FT%TZ)"
  echo "source=$MODE:$SRC"
  echo "--- bootloader sha256 ---"
  sha256sum "$B/bootloader-16M.bin" | awk '{print $1}'
  echo "--- files ---"
  ( cd "$B" && find . -type f -printf '%s\t%p\n' | sort -k2 )
} > "$B/MANIFEST.txt"
# 不要 cat ... | head：pipefail 下 cat 收到 SIGPIPE 会被判失败，整个脚本中止
head -12 "$B/MANIFEST.txt"

# --- 4. 打包 --------------------------------------------------------------
TAR="$OUT_DIR/boot-${BOARD_ID}-${KERNEL_VER%%-*}.tar.zst"
log "打包 $TAR"
# -C "$B"：资产根就是 bootloader-16M.bin + boot/ + lib/ 三层，
# 之前 -C stage 会把路径写成 boot/boot/Image（多一层 boot），下游全部对不上
tar --numeric-owner -I 'zstd -19 -T0 --long=27' -cf "$TAR" \
    -C "$B" bootloader-16M.bin boot lib MANIFEST.txt
sha256sum "$TAR" | sed 's| .*/| |' > "$TAR.sha256"
ls -lh "$TAR" "$TAR.sha256"

log "完成。发布到 Release 后 CI 即可消费："
echo "  gh release create ${BOOT_ASSETS_TAG} \"$TAR\" \"$TAR.sha256\" \\"
echo "    --repo <owner>/openeuler-rockchip-builds --title \"boot assets ${BOARD_ID} ${KERNEL_VER}\""
