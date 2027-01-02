#!/usr/bin/env bash
# ============================================================================
# 组装镜像：openEuler 官方 qcow2 的 rootfs + Armbian 已验证的 bootloader/内核
#
# 全程只做文件操作，不编译任何东西。在 aarch64 Linux 上跑（depmod 必须原生）。
#
# 用法：
#   sudo ./build-image.sh <boot-assets.tar.zst> <oe.qcow2.xz> <out.img>
#
# 环境变量：
#   BOARD_CONF  板级配置（默认 boards/h96-m9/board.conf）
#   WORK        中间目录（默认 ./work，CI 里建议放 /mnt）
#   ROOT_PW     root 密码（默认 openeuler）
#   ADMIN_USER / ADMIN_PW   非 root 管理员账号（逗号/空格分隔可多个；留空=不创建默认管理员，只留 root；统一用 ADMIN_PW）
#   ADMIN_GROUPS           管理员附加组（逗号/空格分隔，默认 wheel；sudo 经 %wheel）
#   SSH_PUBKEY              root 及管理员账号的 SSH 公钥；传入则只允许密钥登录、关闭密码登录
#   SKIP_DEPMOD=1  跳过 chroot depmod（调试用，产物大概率起不来）
#   GROWFS_FIRSTBOOT=0  禁用首启自动扩容服务（默认启用；烧到大卡/eMMC 后自动吃满整盘）
#   TIMESYNC_BOOT=0     禁用开机校时服务（默认启用；无 RTC 板掉电重启归 1970 后
#                       所有 HTTPS 报 certificate is not yet valid，必须每次开机校时）
#   INTEGRATE=none|iot|desktop|mesa|media
#               烘焙 IoT 服务栈 / 桌面栈 / Mesa(panfrost) GPU 用户态 / 无桌面媒体栈
#               （逗号组合，例：INTEGRATE=desktop,mesa 同时烘焙桌面与 panfrost；
#                 INTEGRATE=media,mesa 烘焙无桌面 KMS 直控播放器 + panfrost）
#               media 走 integrate-desktop.sh --media-only=1，与桌面共用同一份
#               rkmpp/ffmpeg(Pitch 补丁)/mpv 源码与补丁，但不装桌面/显示管理器。
#   PANTHOR=auto|merged|overlay|0  仅对 rk3588/rk3588s 生效：把 GPU 节点切到开源 panthor 驱动。
#               auto（默认）= boot 资产里有 rockchip-rk3588-panthor-gpu.dtbo 且内核带
#               panthor 驱动时，构建期用 fdtoverlay 预叠成新 dtb 并让 extlinux 指向它；
#               叠不动才退回写 extlinux 的 fdtoverlays 行。
#               merged（等同旧值 1）= 必须预叠成功，否则构建直接失败；
#               overlay = 只写 fdtoverlays 行、不改 fdt（要求板上 U-Boot ≥ 2022.01）；
#               0 = 完全不动设备树。
#               3566/3568/3576/3562 是 Bifrost（gpu@ = arm,mali-bifrost，出厂即 okay），
#               3528 是 Mali-450（arm,mali-450，okay，用户态走 lima）：panfrost/lima 原生
#               接管，本开关对它们无操作。
#               实测卡上 dtb（rk3588-friendlyelec-cm3588-nas）：gpu@fb000000 是
#               arm,mali-valhall 且 okay，gpu-panthor@fb000000 是 disabled —— 同一地址两个
#               节点，rockchip-rk3588-panthor-gpu.dtbo 干的就是把前者 disabled、后者 okay。
#   IOT_STACK / IOT_MQTT_USER / IOT_MQTT_PASS / IOT_COORD / IOT_ADAPTER 等
#               见 scripts/integrate-iot.sh 的选项说明
# ============================================================================
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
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

BOOT_TAR="${1:?缺 boot assets tar}"
OE_XZ="${2:?缺 openEuler qcow2.xz}"
OUT_IMG="${3:?缺输出镜像路径}"
WORK="${WORK:-$HERE/../work}"
ROOT_PW="${ROOT_PW:-openeuler}"
ADMIN_USER="${ADMIN_USER:-}"
ADMIN_PW="${ADMIN_PW:-$ROOT_PW}"
# 管理员附加组：默认补齐设备访问组——audio（声卡节点 root:audio 660，.101 实测
# 不在组里 aplay 报 no soundcards found）、video/render（DRM/GPU 节点，SSH 会话
# 无 logind uaccess 便利时靠它）、input（HID 外设）
ADMIN_GROUPS="${ADMIN_GROUPS:-wheel,audio,video,render,input}"
SSH_PUBKEY="${SSH_PUBKEY:-}"

# --- CI 覆盖：workflow 的 inputs 落到 board.conf 推导出来的默认值上 -----------
# 不在这里合并的话，workflow 里选 selinux=permissive 会被 board.conf 的 disabled 静默吃掉
CMA="${CMA_OVERRIDE:-$CMA}"
SELINUX="${SELINUX_MODE:-$SELINUX}"
OE_VERSION="${OE_VER:-$OE_VERSION}"
INTEGRATE="${INTEGRATE:-none}"
# CN_REPO=1：构建期把 rootfs 的 dnf 源换成国内镜像，并且这份源随镜像出厂。
# chroot 里的 dnf 用的就是 rootfs 自带 repo（指向 license.coscl.org.cn 等），
# 换源同时解决「构建慢」和「烧完的板子 dnf 连不上」两件事。置 0 保持官方源。
case "${CN_REPO:-1}" in 1|true|yes|on|TRUE) CN_REPO=1 ;; *) CN_REPO=0 ;; esac

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    \033[1;33mWARN: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(uname -m)" = aarch64 ] || die "必须 aarch64（depmod 要原生跑）。当前 $(uname -m)。"

# 无 initrd 的内核只认 root=PARTUUID= / PARTLABEL= / /dev/xxx，不认 root=UUID=
# （文件系统 UUID 是 initramfs 里 udev/blkid 解析的）。所以 GPT 分区 GUID 必须
# 显式固定，且不能与文件系统 UUID 混为一谈。缺了就立刻停，别做出起不来的镜像。
case "${ROOT_PARTUUID:-}" in
  ????????-????-????-????-????????????) ;;
  *) die "板级配置缺合法的 ROOT_PARTUUID（当前：${ROOT_PARTUUID:-<空>}）。见 boards/_template/board.conf 坑 #19" ;;
esac

mkdir -p "$WORK"
R="$WORK/rootfs"
MNT_OE="$WORK/mnt-oe"
# 归一化绝对路径：find 输出与下方还原时的前缀剥离必须用同一份绝对路径，
# 否则 $WORK 为相对路径时前缀对不上，setuid 位会还原到错误位置。
mkdir -p "$MNT_OE"
MNT_OE_ABS="$(readlink -f "$MNT_OE" 2>/dev/null || echo "$MNT_OE")"
LOOP_OE=""; LOOP_OUT=""
cleanup() {
  set +e
  umount "$R/dev/pts" 2>/dev/null; umount "$R/dev" 2>/dev/null
  umount "$R/proc" 2>/dev/null;    umount "$R/sys" 2>/dev/null
  umount "$MNT_OE" 2>/dev/null
  command -v vgchange >/dev/null 2>&1 && vgchange -an >/dev/null 2>&1
  [ -n "$LOOP_OE"  ] && losetup -d "$LOOP_OE" 2>/dev/null
  [ -n "$LOOP_OUT" ] && losetup -d "$LOOP_OUT" 2>/dev/null
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. boot 资产
# ---------------------------------------------------------------------------
log "解包 boot 资产"
rm -rf "$WORK/ba"; mkdir -p "$WORK/ba"
tar -I zstd -xf "$BOOT_TAR" -C "$WORK/ba"
BA="$WORK/ba"

# --- 内核版本以 boot 资产为准 -----------------------------------------------
# board.conf 里的 KERNEL_VER 只是模板默认值（6.1.172），而板上/官方镜像里实际跑的
# 可能是 6.1.115、6.1.172 等不同小版本。资产里有且只有一个 lib/modules/<ver>，
# 那才是必须一字不差用在 depmod 和 /lib/modules 上的值。
if [ -d "$BA/lib/modules" ]; then
  _kv=$(find "$BA/lib/modules" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | awk 'NR==1')
  if [ -n "$_kv" ] && [ "$_kv" != "$KERNEL_VER" ]; then
    info "⚠ 内核版本以资产为准：$KERNEL_VER → $_kv"
    KERNEL_VER=$_kv
  fi
fi

# --- DTB 名也以资产为准 -----------------------------------------------------
# 上游 96 块板里，board.conf 推导出的 dtb 名来自 BOOT_FDT_FILE，个别板（走 fdtdir）
# 与镜像里实际文件名不一致。资产里只有一个 dtb 时直接采用，避免无谓失败。
if [ ! -f "$BA/boot/dtb/rockchip/$DTB" ] && [ -d "$BA/boot/dtb/rockchip" ]; then
  _n=$(find "$BA/boot/dtb/rockchip" -maxdepth 1 -name '*.dtb' | wc -l | tr -d ' ')
  if [ "$_n" = 1 ]; then
    _d=$(find "$BA/boot/dtb/rockchip" -maxdepth 1 -name '*.dtb' -exec basename {} \;)
    # SoC 家族护栏：dtb 文件名以 rkNNNN 开头（rk3588s 归一到 rk3588）。两边都能解析
    # 却不相等 → 资产抽自另一块/另一代板的镜像，必须停 —— 静默换 dtb 会把隔壁板的
    # 设备树烘进产物（cm3588-nas 曾拿到 rk3576-h96-m9s.dtb），显卡、网口、panthor
    # 预叠全部对不上， yet 构建全绿出坏图。
    _p1=$(printf '%s' "$DTB"  | sed -E 's/^([[:alpha:]]+[0-9]+).*/\1/')
    _p2=$(printf '%s' "$_d"   | sed -E 's/^([[:alpha:]]+[0-9]+).*/\1/')
    if [ "$_p1" != "$DTB" ] && [ "$_p2" != "$_d" ] && [ "$_p1" != "$_p2" ]; then
      die "boot 资产里的 dtb（$_d，SoC $_p2）与本板 $BOARD（$DTB，SoC $_p1）不是同一代 —— 资产抽错镜像了。重跑 publish-boot-assets.yml 并传与板卡匹配的 armbian_tag / image_url"
    fi
    info "⚠ DTB 以资产为准：$DTB → $_d"
    DTB=$_d
  fi
fi

[ -f "$BA/bootloader-16M.bin" ] || die "boot 资产缺 bootloader-16M.bin"
[ -f "$BA/boot/Image" ]         || die "boot 资产缺 boot/Image"
[ -d "$BA/lib/modules/$KERNEL_VER" ] || die "boot 资产缺 lib/modules/$KERNEL_VER（资产里只有：$(ls "$BA/lib/modules" 2>/dev/null | tr '\n' ' ')）"
BSZ=$(stat -c %s "$BA/bootloader-16M.bin")
[ "$BSZ" -eq "$BOOTLOADER_BYTES" ] || die "bootloader 区大小 $BSZ != $BOOTLOADER_BYTES"
info "Image     : $(du -h "$BA/boot/Image" | cut -f1)"
info "modules   : $(du -sh "$BA/lib/modules/$KERNEL_VER" | cut -f1)"
info "bootloader: $(du -h "$BA/bootloader-16M.bin" | cut -f1)"
_ov=$(find "$BA/boot/dtb/rockchip/overlay" -maxdepth 1 -name '*.dtbo' 2>/dev/null | wc -l | tr -d ' ')
info "dtb overlay: ${_ov:-0} 个 .dtbo$([ "${_ov:-0}" -gt 0 ] || echo '（旧资产没打 overlay 目录，RK3588 panthor 需重发资产）')"

# bootloader 区自带 GPT，分区 1 的起始 LBA 就在里面（GPT 项偏移 1056 = LBA2*512 + 32）。
# 以实测为准：不同板厂给的镜像不保证都是 32768，配置里那个只是兜底。
DET_LBA=$(od -An -tu8 -j 1056 -N 8 "$BA/bootloader-16M.bin" | tr -d ' \n')
if [ -n "$DET_LBA" ] && [ "$DET_LBA" != "0" ]; then
  if [ "$DET_LBA" -ne "$PART_START_LBA" ]; then
    info "⚠ bootloader 内 GPT 的分区起点是 LBA $DET_LBA（配置写的是 $PART_START_LBA）→ 以实测为准"
    PART_START_LBA=$DET_LBA
  else
    info "分区起点校验通过：LBA $PART_START_LBA"
  fi
else
  info "⚠ bootloader 区内没读到有效 GPT 项，沿用配置值 LBA $PART_START_LBA"
fi

# ---------------------------------------------------------------------------
# 2. openEuler rootfs
# ---------------------------------------------------------------------------
log "解压 openEuler 整机镜像"
OE_RAW="$WORK/oe.raw"
if [ "${OE_XZ##*.}" = xz ]; then
  xz -dc "$OE_XZ" > "$OE_RAW.unc"   # 官方给的是 .qcow2.xz
  MV_SRC="$OE_RAW.unc"
else
  MV_SRC="$OE_XZ"
fi
if qemu-img info "$MV_SRC" 2>/dev/null | grep -qi 'file format: qcow2'; then
  info "qcow2 → raw 转换（稀疏，约 10 GiB 虚拟大小）"
  qemu-img convert -p -O raw "$MV_SRC" "$OE_RAW"
  rm -f "$MV_SRC"
else
  mv "$MV_SRC" "$OE_RAW"
fi

log "定位 openEuler 根分区"
LOOP_OE=$(losetup --find --show --partscan "$OE_RAW") || die "losetup 失败"
partprobe "$LOOP_OE" 2>/dev/null || true
sleep 1

# openEuler 官方整机镜像默认走 LVM：p1=/boot(ext4)、p2=LVM PV → /dev/openeuler/root。
# 未激活时 lsblk 对 PV 的 FSTYPE 是空的，按 FSTYPE 挑分区必然挑不到，所以：
#   ① 先 vgchange -ay 激活；② 再按「试挂载 + 看 /etc/os-release」判定，不猜类型。
if command -v vgchange >/dev/null 2>&1; then
  vgchange -ay >/dev/null 2>&1 || true
fi

mkdir -p "$MNT_OE"
ROOTDEV=""
CANDS=$( { lsblk -lnpo NAME,FSTYPE "$LOOP_OE" | awk '$2!=""{print $1}'; ls /dev/mapper/* 2>/dev/null; } | awk '!seen[$0]++' )
for p in $CANDS; do
  mount -o ro "$p" "$MNT_OE" 2>/dev/null || continue
  if grep -qs '^ID="*openEuler' "$MNT_OE/etc/os-release"; then ROOTDEV="$p"; break; fi
  umount "$MNT_OE" 2>/dev/null
done
[ -n "$ROOTDEV" ] || die "qcow2 里没找到 openEuler 根分区。分区：$(lsblk -lnpo NAME,SIZE,FSTYPE "$LOOP_OE" | tr '\n' ' ')| mapper：$(ls /dev/mapper 2>/dev/null | tr '\n' ' ')"
info "根分区: $ROOTDEV ($(findmnt -no SIZE --target "$MNT_OE" 2>/dev/null || echo '?'))"
info "$(grep -E '^(PRETTY_NAME|VERSION_ID)=' "$MNT_OE/etc/os-release" | tr '\n' ' ')"

log "抄出 rootfs（保留 xattr / ACL / SELinux 上下文）"
rm -rf "$R"; mkdir -p "$R"
rsync -aHAX --numeric-ids "$MNT_OE/" "$R/"
# 抓取源 rootfs 的全部 setuid/setgid 文件（含精确权限），供最终镜像还原。
# 某些 CI/构建环境的工作盘以 nosuid 挂载：rsync 抄写时 setuid 位会被静默丢弃，
# 导致 /usr/bin/passwd、sudo、su 等失去 s 位 → 普通用户无法改密、无法提权。
# 最终 ext4 镜像（loop 挂载）支持 setuid，下方 §10 会按此清单还原。
find "$MNT_OE_ABS" -type f \( -perm -4000 -o -perm -2000 \) -printf '%m %p\n' > "$WORK/setuid.list" 2>/dev/null || true
umount "$MNT_OE"
losetup -d "$LOOP_OE"; LOOP_OE=""
rm -f "$OE_RAW"
info "rootfs 内容: $(du -sh "$R" | cut -f1)"

# ---------------------------------------------------------------------------
# 3. 换内核：清掉 openEuler 自带的，装上 Armbian 的
# ---------------------------------------------------------------------------
log "替换内核与模块"
rm -rf "${R:?}/lib/modules/"*
rm -rf "${R:?}/boot/"*
mkdir -p "$R/boot/dtb/rockchip" "$R/boot/extlinux" "$R/lib/modules"
# -L：万一资产里的 Image 仍是符号链接（旧资产），解引用成真实文件
cp -aL "$BA/boot/Image" "$R/boot/Image"
ISZ=$(stat -c %s "$R/boot/Image" 2>/dev/null || echo 0)
[ "$ISZ" -gt 5242880 ] || die "/boot/Image 只有 $ISZ 字节，不是内核（符号链接没解引用？）"
cp -a "$BA/boot/dtb/rockchip/$DTB" "$R/boot/dtb/rockchip/$DTB"
cp -a "$BA/lib/modules/$KERNEL_VER" "$R/lib/modules/"
info "已装 /boot/Image、/boot/dtb/rockchip/$DTB、/lib/modules/$KERNEL_VER"
# dtb overlay 一并带上：RK3588 的 panthor 切换靠 rockchip-rk3588-panthor-gpu.dtbo，
# 其余 .dtbo（屏线/摄像头/sata）留着让板主能自己叠，不必重烧镜像。
OVL_DIR="$R/boot/dtb/rockchip/overlay"
if [ -d "$BA/boot/dtb/rockchip/overlay" ]; then
  mkdir -p "$OVL_DIR"
  cp -a "$BA"/boot/dtb/rockchip/overlay/*.dtbo "$OVL_DIR/" 2>/dev/null || true
  # 兼容层同样给一份（U-Boot 会把 /boot 前缀剥掉，见下方 ln -f 的说明）
  mkdir -p "$R/dtb/rockchip/overlay"
  cp -a "$BA"/boot/dtb/rockchip/overlay/*.dtbo "$R/dtb/rockchip/overlay/" 2>/dev/null || true
  info "dtb overlay: $(find "$OVL_DIR" -name '*.dtbo' 2>/dev/null | wc -l | tr -d ' ') 个 .dtbo"
fi

# --- GPU 固件：panthor 链路里唯一既不在 /boot 也不在 /lib/modules 的一环 -------
# panthor.ko probe 时要 request_firmware("arm/mali/arch10.8/mali_csffw.bin")
# （modinfo -F firmware 实测）。openEuler 根文件系统自带的 linux-firmware 不一定有
# Arm 那份，缺了就只有 dmesg 里一行 Direct firmware load failed —— 设备树叠得再对
# GPU 也不会有节点。资产（来自 Armbian 卡）里有就补，rootfs 已有同名文件则不覆盖。
if [ -d "$BA/lib/firmware" ]; then
  _fwadd=0
  while read -r f; do
    [ -n "$f" ] || continue
    t="$R/usr/lib/firmware/$f"
    [ -f "$t" ] && continue
    mkdir -p "$(dirname "$t")" && cp -a "$BA/lib/firmware/$f" "$t" && _fwadd=$((_fwadd + 1))
  done < <(cd "$BA/lib/firmware" && find . -type f | sed 's|^\./||')
  info "GPU 固件: 补入 $_fwadd 个文件（资产共 $(find "$BA/lib/firmware" -type f | wc -l | tr -d ' ') 个）"
fi

# ---------------------------------------------------------------------------
# 4. extlinux.conf —— cmdline 优先继承板上原文件，路径一律按本镜像布局重写
# ---------------------------------------------------------------------------
# 真机教训 1（坑 #18，U-Boot 2017.09_armbian）：该 Armbian 镜像根本没有
# extlinux.conf，内置模板写的 `kernel /Image`、`fdt /dtb/rockchip/...` 是
# 「相对 /boot」口径；vendor U-Boot 的 sysboot 却按分区根解析 → /Image 找不到。
# 本仓库把内核与 dtb 固定装在 /boot/ 下，故 kernel/fdt 必须自己重写，只继承 append。
#
# 真机教训 2（坑 #19，第二轮上板）：append 里的 `root=UUID=<文件系统UUID>` 让
# 内核卡死在 `Waiting for root device UUID=...`。vendor 6.1 内核 init/do_mounts.c
# 的 name_to_dev_t() 只接受 PARTUUID= / PARTLABEL= / /dev/xxx / 设备号，没有
# UUID= 分支——文件系统 UUID 是 initramfs 里 udev/blkid 解析的，而我们按设计
# 不装 initrd。上游 Armbian 的 boot-rk35xx.cmd 也用 PARTUUID=${partuuid} 做
# rootdev，并明确警告硬编码 /dev/mmcblk0p1 会因 mmc 编号漂移指错设备。
# 因此：固定 GPT 分区项 1 的 GUID，cmdline 用 root=PARTUUID= 指向它。
log "生成 extlinux.conf"
SRC_CONF="$BA/boot/extlinux/extlinux.conf"
KL="  kernel /boot/Image"
FL="  fdt /boot/dtb/rockchip/$DTB"
FD=""                      # extlinux 的 fdtoverlays 行（只在没法预叠时才写）

# --- RK3588 Panthor：GPU 节点切换 ------------------------------------------
# 3566/3568/3576（Mali-G52 MC3 那代 Bifrost）由 panfrost 驱动原生认，dtb 里
# &gpu 已经 okay，下面整段对它们不触发。
# 3588/3588s 是 Valhall(CSF) 的 Mali-G610：rk3588s.dtsi 里两个节点
#   gpu@fb000000          compatible="arm,mali-valhall"（panthor 不认）
#   gpu-panthor@fb000000  compatible="rockchip,rk3588-mali","arm,mali-valhall-csf"
# **默认全是 status="disabled"**（2026-12-01 在 cm3588-nas 卡的
# rk3588-friendlyelec-cm3588-nas.dtb 上反编译实测），不叠 overlay 就一个 GPU
# 驱动都绑不上，/dev/dri 只有显示卡。Armbian linux-rockchip 的
# rockchip-rk3588-panthor-gpu.dtbo 正是这次切换：关掉 &gpu、打开 &gpu_panthor
# 并补 mali-supply=<&vdd_gpu_s0>。上游镜像自己就在用 —— 同一张卡的
# /boot/armbianEnv.txt 里写着 overlay_prefix=rk3588 rockchip-rk3588、
# overlays=panthor-gpu，由 Armbian 的 boot.scr 在 fdt 载入后 fdt apply；
# 我们走 extlinux(sysboot) 不经过 boot.scr，所以必须自己把 overlay 落进去。
#
# 为什么在构建期用 fdtoverlay 预叠成 *-panthor.dtb，而不是只写 extlinux 的
# fdtoverlays：该关键字 U-Boot 到 v2022.01 才有（commit 69076dff2284，
# "cmd: pxe: add support for FDT overlays"；实测 v2021.10 的 cmd/pxe.c 里搜不到，
# v2022.01 的 boot/pxe_utils.c 首次出现），而本仓库实测能启动的 boot 资产带的是
# vendor U-Boot 2017.09_armbian —— 它把未知关键字**静默忽略**，于是变成
# 「conf 里明明写了、dmesg 里就是没有 panthor」这种最难自查的哑坑。预叠后的 dtb
# 对新旧 U-Boot 一律生效；overlay 原件仍随镜像出厂，将来换 mainline U-Boot 想走
# fdtoverlays 也不用重烧。两条路都依赖 base dtb 的 /__symbols__（Armbian
# linux-rockchip 的 scripts/Makefile.lib 无条件 `DTC_FLAGS += -@`，实测有）。
# 判据一律避开 `... | grep -q`：pipefail 下 grep 提前退出会让上游 dtc/find 收到
# SIGPIPE（141），整条判据被当成假失败 —— 真件测试就是这么把 __symbols__ 误判没的。
panthor_applied() { # $1=dtb；判 overlay 是否真落到 gpu-panthor 节点上
  local seg
  seg=$(dtc -I dtb -O dts "$1" 2>/dev/null | sed -n '/gpu-panthor@/,/^\t};/p')
  case "$seg" in *'status = "okay"'*) ;; *) return 1 ;; esac
  case "$seg" in *mali-supply*) ;; *) return 1 ;; esac
}
# CSF 固件只报警、不参与「叠不叠」的决策：叠了以后 panthor 绑不绑得上取决于运行时
# 有没有 mali_csffw.bin，缺固件时反而该保留 overlay（板主补上固件就能直接用）；
# 真正拦下镜像交给 verify-image.sh。需求以镜像里那份 panthor.ko 自己声明的为准
# （modinfo -F firmware）；没有 modinfo 就退回按 arm/mali/*/mali_csffw.bin 通配判断。
csf_fw_check() {
  local _ko _need _miss _f
  _ko=$(find "$R/lib/modules/$KERNEL_VER" -name 'panthor.ko*' 2>/dev/null | awk 'NR==1')
  _need=""
  [ -n "${_ko:-}" ] && command -v modinfo >/dev/null 2>&1 && \
    _need=$(modinfo -F firmware "$_ko" 2>/dev/null | tr -d ' \r')
  [ -n "$_need" ] || _need=$(find "$R/usr/lib/firmware/arm/mali" -name 'mali_csffw.bin' 2>/dev/null | sed "s|$R/usr/lib/firmware/||" | tr -d ' \r')
  _miss=""
  for _f in $_need; do
    [ -f "$R/usr/lib/firmware/$_f" ] || _miss="$_miss $_f"
  done
  if [ -n "$_miss" ]; then
    PANTHOR_FW="missing"
    warn "缺 Arm Mali CSF 固件：${_miss# }（资产里没有 arm/mali 那份；重跑 publish-boot-assets.yml 才会带上）—— overlay 叠了 panthor 也绑不上，verify 阶段会拦"
  elif [ -z "$_need" ]; then
    PANTHOR_FW="unknown"
    warn "无法确定 panthor 要哪个固件（既没 modinfo，镜像里也没有 arm/mali/*/mali_csffw.bin）"
  else
    PANTHOR_FW="ok"
    info "CSF 固件齐：$(printf '%s ' $_need)"
  fi
}
PANTHOR="${PANTHOR:-auto}"          # auto=能叠就叠 / merged(=1)=必须预叠 / overlay=只写
                                    # extlinux 的 fdtoverlays 行 / 0=完全不动设备树
PANTHOR_STATE="off"
PANTHOR_FW="n/a"            # CSF 固件：ok / missing / unknown / n/a（未处理或非 3588）
DTB_ACTIVE="$DTB"
case "$FAMILY" in rk3588|rk3588s) PANTHOR_APPLY=1 ;; *) PANTHOR_APPLY=0 ;; esac
OVL_PANTHOR="${OVL_DIR:-$R/boot/dtb/rockchip/overlay}/rockchip-rk3588-panthor-gpu.dtbo"
if [ "$PANTHOR_APPLY" = "1" ] && [ "$PANTHOR" = "overlay" ]; then
  # 只做最小改动：往 extlinux 写 fdtoverlays，不动 fdt 指向的 dtb。
  # 代价是这条路径只有 U-Boot ≥ 2022.01 会执行；板上跑的 vendor 2017.09
  # 不认识这个关键字，会静默跳过 → gpu-panthor@ 保持 disabled，GPU 仍是那个
  # panfrost 不认的 arm,mali-valhall 节点。
  FD="  fdtoverlays /boot/dtb/rockchip/overlay/rockchip-rk3588-panthor-gpu.dtbo"
  if [ -f "$OVL_PANTHOR" ]; then
    PANTHOR_STATE="fdtoverlays"
    warn "PANTHOR=overlay：只写 fdtoverlays，未预叠 —— U-Boot < 2022.01 时 GPU 不会绑上"
    csf_fw_check
  else
    FD=""; PANTHOR_STATE="missing"
    warn "PANTHOR=overlay 但镜像里没有 rockchip-rk3588-panthor-gpu.dtbo，fdtoverlays 无处可叠"
  fi
elif [ "$PANTHOR_APPLY" = "1" ] && [ "$PANTHOR" != "0" ]; then
  why=""
  [ -f "$OVL_PANTHOR" ] || why="boot 资产里没有 rockchip-rk3588-panthor-gpu.dtbo（overlay 目录是后加的，重跑 publish-boot-assets.yml 才会带上）"
  if [ -z "$why" ]; then
    # 命令替换取全量，不靠 grep 提前退出
    _pnk=$(find "$R/lib/modules/$KERNEL_VER" -name 'panthor.ko*' 2>/dev/null)
    if [ -z "$_pnk" ] && ! grep -qs 'panthor' "$R/lib/modules/$KERNEL_VER/modules.builtin"; then
      why="内核 $KERNEL_VER 里没有 panthor 驱动 —— 叠上只会两个 GPU 节点都不绑"
    fi
  fi
  if [ -z "$why" ] && { ! command -v fdtoverlay >/dev/null 2>&1 || ! command -v dtc >/dev/null 2>&1; }; then
    why="构建机缺 device-tree-compiler（fdtoverlay/dtc）"
  fi
  if [ -z "$why" ]; then
    csf_fw_check
  fi
  if [ -z "$why" ]; then
    # grep -c 会读到底，不会像 grep -q 那样提前退出把 dtc 打成 SIGPIPE
    _sym=$(dtc -I dtb -O dts "$R/boot/dtb/rockchip/$DTB" 2>/dev/null | grep -c '__symbols__')
    if [ "${_sym:-0}" = "0" ]; then
      why="base dtb 里没有 /__symbols__（不是用 DTC_FLAGS=-@ 编的，overlay 解析不了标签）"
    fi
  fi
  if [ -z "$why" ]; then
    MDTB="${DTB%.dtb}-panthor.dtb"
    # dtc 1.7 的 fdtoverlay 是 `-o 输出 -i base 覆盖层...`，base 必须走 -i：
    # 写成位置参数会 "Error: missing input file"（内核自己的 cmd_fdtoverlay 也用 -i）
    if fdtoverlay -o "$R/boot/dtb/rockchip/$MDTB" -i "$R/boot/dtb/rockchip/$DTB" "$OVL_PANTHOR" >/dev/null 2>&1 \
       && [ -s "$R/boot/dtb/rockchip/$MDTB" ] && panthor_applied "$R/boot/dtb/rockchip/$MDTB"; then
      FL="  fdt /boot/dtb/rockchip/$MDTB"
      DTB_ACTIVE="$MDTB"
      PANTHOR_STATE="merged"
      info "Panthor overlay 已预叠进 $MDTB（旧 vendor U-Boot 不认 fdtoverlays 也照样生效）"
    else
      rm -f "$R/boot/dtb/rockchip/$MDTB"
      why="fdtoverlay 执行失败或叠完 gpu-panthor 仍未 okay+mali-supply"
    fi
  fi
  if [ -n "$why" ]; then
    # 退到 extlinux fdtoverlays：至少给 mainline U-Boot（≥2022.01）留一条能生效的路
    FD="  fdtoverlays /boot/dtb/rockchip/overlay/rockchip-rk3588-panthor-gpu.dtbo"
    PANTHOR_STATE="fdtoverlays"
    if [ -f "$OVL_PANTHOR" ]; then
      warn "Panthor 未预叠：$why —— 改写 extlinux fdtoverlays（仅 U-Boot ≥ 2022.01 生效，vendor 2017.09 会静默忽略）"
    else
      FD=""; PANTHOR_STATE="missing"
      warn "Panthor 跳过：$why（镜像里没有 overlay 原件，fdtoverlays 写了也没文件可读）"
    fi
    # PANTHOR=1/merged 是硬要求：不许悄悄退化成 fdtoverlays/missing，构建直接停
    case "$PANTHOR" in 1|merged) die "PANTHOR=$PANTHOR 要求构建期预叠 panthor overlay 成功，但：$why" ;; esac
  fi
elif [ "$PANTHOR_APPLY" = "1" ]; then
  info "PANTHOR=0：保持 $FAMILY 的 GPU 设备树原状（&gpu / &gpu_panthor 均按镜像 dtb 默认值）"
  PANTHOR_STATE="off"
fi
if [ -f "$SRC_CONF" ]; then
  AP=$(grep -m1 -E '^[[:space:]]*append[[:space:]]' "$SRC_CONF" | sed -E 's/^[[:space:]]*append[[:space:]]+//' || true)
  if [ -n "$AP" ]; then
    info "继承板上原始 cmdline：$AP"
  else
    AP="root=PARTUUID=$ROOT_PARTUUID rootwait rw rootfstype=ext4 console=$CONSOLE"
    warn "资产里的 extlinux.conf 读不到 append 行，改用内置 cmdline（root= 会强制对齐 PARTUUID）"
  fi
else
  AP="root=PARTUUID=$ROOT_PARTUUID rootwait rw rootfstype=ext4 console=$CONSOLE"
  info "板上无 extlinux.conf，使用内置 cmdline（kernel/fdt/root 全部按本镜像重写）"
fi
# root= 强制对齐到 GPT 分区 GUID；rootfstype 补上，省得内核逐个试文件系统
AP=$(printf '%s' "$AP" | sed -E "s#root=[^ ]+#root=PARTUUID=$ROOT_PARTUUID#")
case " $AP " in *" rootfstype="*) ;; *) AP="$AP rootfstype=ext4" ;; esac
case " $AP " in *" cma="*) AP=$(printf '%s' "$AP" | sed -E "s#cma=[^ ]+#cma=$CMA#") ;; *) AP="$AP cma=$CMA" ;; esac
case " $AP " in *" selinux="*) AP=$(printf '%s' "$AP" | sed -E "s#selinux=[^ ]+#selinux=$SELINUX#") ;; *) AP="$AP selinux=$SELINUX" ;; esac
case " $AP " in *cgroup_enable=*) ;; *) AP="$AP cgroup_enable=memory" ;; esac

cat > "$R/boot/extlinux/extlinux.conf" <<EOF
# 由 openeuler-rockchip-builds 生成 —— 手工修改会在下次构建被覆盖
# GPU 设备树：$FAMILY panthor 状态 = $PANTHOR_STATE（merged=已预叠进 fdt 指向的 dtb；
# fdtoverlays=交给 U-Boot 叠，需 U-Boot ≥ 2022.01；off/missing=未处理）
label openEuler
$KL
$FL
$FD
  append $AP
EOF
cat "$R/boot/extlinux/extlinux.conf"
# 兼容层：有些 vendor U-Boot 会把 conf 路径剥成 /Image、/dtb/... 去分区根找。
# 用硬链接把 /boot 下的实体文件再挂一份到根：同 inode、不额外占空间，也不是
# 符号链接（U-Boot 2017.09 的 ext4 驱动不跟随 symlink，软链必然读成一小段文本）。
# rsync -aHAX 的 -H 会把这层硬链接带进最终 ext4。
ln -f "$R/boot/Image" "$R/Image"
mkdir -p "$R/dtb/rockchip"
ln -f "$R/boot/dtb/rockchip/$DTB" "$R/dtb/rockchip/$DTB"
# 预叠出来的 dtb 也要在分区根有一份，否则 fdt 路径被剥掉 /boot 后就是 File not found
[ "$DTB_ACTIVE" = "$DTB" ] || ln -f "$R/boot/dtb/rockchip/$DTB_ACTIVE" "$R/dtb/rockchip/$DTB_ACTIVE"
info "根兼容层：/Image、/dtb/rockchip/$DTB_ACTIVE（硬链接，零额外占用）"
# 不要 initrd：MMC/SDHCI/EXT4 全 =y，rootfs 自带的内核 initramfs 与 6.1.172 无关
rm -f "$R/boot/initrd"* "$R/boot/uInitrd"* 2>/dev/null || true

# ---------------------------------------------------------------------------
# 5. fstab —— 官方 qcow2 的条目（/boot、/boot/efi、xfs 根）会直接进 emergency
# ---------------------------------------------------------------------------
log "重写 /etc/fstab"
# 注意：fstab 用文件系统 UUID（用户态 blkid/udev 解析，没问题），
# cmdline 用分区 GUID（内核自己解析，无 initrd 时唯一可行）。两者指向同一分区。
cat > "$R/etc/fstab" <<EOF
UUID=$ROOT_UUID  /      ext4  defaults,noatime,errors=remount-ro  0 1
tmpfs            /tmp   tmpfs defaults,nosuid,nodev,size=2G       0 0
EOF
cat "$R/etc/fstab"

# ---------------------------------------------------------------------------
# 6. 用户态收尾：root 密码 / sshd / SELinux
# ---------------------------------------------------------------------------
log "用户态配置"
grep -q '^root:' "$R/etc/passwd" || die "/etc/passwd 无 root"
# 直接写 shadow 哈希，避免 chroot 里 passwd 依赖 PAM/SELinux 而失败
if command -v openssl >/dev/null; then
  HASH=$(openssl passwd -6 "$ROOT_PW")
  awk -F: -v h="$HASH" 'BEGIN{OFS=":"} $1=="root"{ $2=h } {print}' "$R/etc/shadow" > "$R/etc/shadow.new"
  mv "$R/etc/shadow.new" "$R/etc/shadow"; chmod 000 "$R/etc/shadow"
  info "root 密码已设为构建参数值"
else
  info "无 openssl，root 密码保持官方默认（首次登录需改）"
fi
# sshd：允许 root 密码登录（headless bring-up 期必需）
if [ -f "$R/etc/ssh/sshd_config" ]; then
  sed -i -E 's/^#?\s*PermitRootLogin\s+.*/PermitRootLogin yes/' "$R/etc/ssh/sshd_config"
  grep -qE '^PermitRootLogin\s+yes' "$R/etc/ssh/sshd_config" || echo 'PermitRootLogin yes' >> "$R/etc/ssh/sshd_config"
  sed -i -E 's/^#?\s*PasswordAuthentication\s+.*/PasswordAuthentication yes/' "$R/etc/ssh/sshd_config"
fi
# SELinux 配置文件与 cmdline 保持一致（cmdline 里的 selinux=0 优先级最高，这里是双保险）
if [ -d "$R/etc/selinux" ]; then
  echo "SELINUX=$SELINUX" > "$R/etc/selinux/config"
  echo "SELINUXTYPE=targeted" >> "$R/etc/selinux/config"
fi
# 拿掉 openEuler 对 qcow2 的 cloud-init 依赖（无 metadata 服务会拖慢首启）
for u in cloud-init cloud-init-local cloud-config cloud-final; do
  rm -f "$R/etc/systemd/system/multi-user.target.wants/$u.service" 2>/dev/null || true
done

# ---------------------------------------------------------------------------
# 6a. 首启自动扩容：镜像按「内容 + slack」定尺寸（约 3G），烧到 32G 卡 / 116G
#     eMMC 后不扩就白白浪费整盘。装一个 oneshot 服务，首次启动用 sfdisk 在线
#     扩 GPT 分区项再 resize2fs；失败一律 exit 0，绝不阻塞启动。
#     细节与板上实测踩过的坑见 scripts/firstboot-growfs.sh 文件头。
# ---------------------------------------------------------------------------
GROWFS_FIRSTBOOT="${GROWFS_FIRSTBOOT:-1}"
if [ "$GROWFS_FIRSTBOOT" = "1" ]; then
  [ -f "$HERE/firstboot-growfs.sh" ] || die "缺 scripts/firstboot-growfs.sh"
  mkdir -p "$R/usr/sbin" "$R/etc/systemd/system/multi-user.target.wants"
  install -m 0755 "$HERE/firstboot-growfs.sh" "$R/usr/sbin/firstboot-growfs"
  cat > "$R/etc/systemd/system/firstboot-growfs.service" <<'UNIT'
[Unit]
Description=First boot: grow root partition and filesystem to fill the disk
After=local-fs.target
ConditionPathExists=!/var/lib/firstboot-growfs.done
FailureAction=none
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStart=/usr/sbin/firstboot-growfs
TimeoutStartSec=180
StandardOutput=journal
StandardError=journal
# 脚本本身恒 exit 0；这里再兜一层，任何异常都不许把 boot 拖成 degraded
SuccessExitStatus=0 1 2 3 4 5 6 7
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
UNIT
  # 构建期不走 systemctl enable（chroot 里不可靠），直接建 wants 软链
  ln -sf ../firstboot-growfs.service \
    "$R/etc/systemd/system/multi-user.target.wants/firstboot-growfs.service"
  info "已预置 firstboot-growfs：首启自动把根分区扩到整盘（PARTUUID 不变，失败不阻塞启动）"
else
  info "GROWFS_FIRSTBOOT=0：跳过首启自动扩容服务"
fi

# ---------------------------------------------------------------------------
# 6a-2. 无 RTC 开机校时：RK35xx 板普遍无 RTC/RTC 掉电，重启归 1970 后所有
#       HTTPS（dnf/git/curl）报 certificate is not yet valid。装一个【每次
#       开机】跑的 oneshot 服务：chronyd -> timesyncd -> HTTP Date 三级兜底；
#       恒 exit 0 绝不阻塞启动。rootfs 自带 chronyd 则构建期顺手 enable。
# ---------------------------------------------------------------------------
TIMESYNC_BOOT="${TIMESYNC_BOOT:-1}"
if [ "$TIMESYNC_BOOT" = "1" ]; then
  [ -f "$HERE/boot-time-sync.sh" ] || die "缺 scripts/boot-time-sync.sh"
  mkdir -p "$R/usr/sbin" "$R/etc/systemd/system/multi-user.target.wants"
  install -m 0755 "$HERE/boot-time-sync.sh" "$R/usr/sbin/boot-time-sync"
  cat > "$R/etc/systemd/system/boot-time-sync.service" <<'UNIT'
[Unit]
Description=Sync system clock every boot (RTC-less boards reset to 1970)
Wants=network-online.target
After=network-online.target chronyd.service systemd-timesyncd.service
ConditionPathExists=!/var/lib/boot-time-sync.skip

[Service]
Type=oneshot
ExecStart=/usr/sbin/boot-time-sync
TimeoutStartSec=150
StandardOutput=journal
StandardError=journal
# 脚本恒 exit 0；这里再兜一层，校时异常不许把 boot 拖成 degraded
SuccessExitStatus=0 1 2 3 4 5 6 7
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
UNIT
  ln -sf ../boot-time-sync.service \
    "$R/etc/systemd/system/multi-user.target.wants/boot-time-sync.service"
  # rootfs 自带 chronyd：构建期 enable + 确保 makestep（钟差一年也能一步跳正）
  if [ -x "$R/usr/sbin/chronyd" ]; then
    ln -sf ../chronyd.service \
      "$R/etc/systemd/system/multi-user.target.wants/chronyd.service"
    _CC="$R/etc/chrony.conf"
    [ -f "$_CC" ] || _CC="$R/etc/chrony/chrony.conf"
    if [ -f "$_CC" ]; then
      # openEuler 默认 pool.ntp.org 在 fake-ip 代理网络里解析到 198.18.0.0/15
      # （chrony 实测拿到 198.18.0.13 不可达）→ 校时一直不生效、时间停在 RTC 旧值。
      # 改国内直连源（aliyun / tencent），原 pool 行注释保留。
      if grep -qE '^pool[[:space:]]+pool\.ntp\.org' "$_CC"; then
        sed -i -E 's|^([[:space:]]*pool[[:space:]]+pool\.ntp\.org.*)$|# \1|' "$_CC"
        {
          echo 'server ntp.aliyun.com iburst'
          echo 'server ntp1.aliyun.com iburst'
          echo 'server time1.cloud.tencent.com iburst'
        } >> "$_CC"
      fi
      if ! grep -q '^makestep' "$_CC"; then
        echo 'makestep 1.0 3' >> "$_CC"
      fi
    fi
    info "chronyd 已预置开机自启（makestep 大钟差直接跳变）"
  else
    info "rootfs 无 chronyd：校时交给 boot-time-sync 的 timesyncd/HTTP 兜底"
  fi
  info "已预置 boot-time-sync：每次开机自动校时（chronyd -> timesyncd -> HTTP Date）"
else
  info "TIMESYNC_BOOT=0：跳过开机校时服务"
fi

# ---------------------------------------------------------------------------
# 6b. 安全加固：非 root 管理员 + 可选 SSH 公钥
#     默认 root/openeuler 密码直登只是 bring-up 期方便；长期应登管理员账号、用密钥。
# ---------------------------------------------------------------------------
# 1) 非 root 管理员账号（可多个，逗号/空格分隔；留空=不创建默认管理员，只留 root）
#    统一用 ADMIN_PW；都加入 ADMIN_GROUPS（默认 wheel，sudo 需密码）
IFS=' ,' read -r -a ADMINS <<< "${ADMIN_USER//,/ }"
if [ "${#ADMINS[@]}" -gt 0 ] && [ -n "${ADMINS[0]}" ]; then
  _n=0
  # sudoers 兜底：明确放行 wheel（openEuler 自带的可能被注释）—— 一次覆盖所有管理员
  if [ -d "$R/etc/sudoers.d" ]; then
    printf '%%wheel ALL=(ALL) ALL\n' > "$R/etc/sudoers.d/wheel"
    chmod 440 "$R/etc/sudoers.d/wheel"
  fi
  AG="${ADMIN_GROUPS//,/ }"
  for AU in "${ADMINS[@]}"; do
    [ -z "$AU" ] && continue
    if ! grep -q "^${AU}:" "$R/etc/passwd"; then
      useradd -R "$R" -m -s /bin/bash "$AU" 2>/dev/null \
        || useradd -m -s /bin/bash "$AU" 2>/dev/null
      # 兜底：直接写账号库（useradd -R 在精简环境可能不可用），UID 自增避免多账号冲突
      grep -q "^${AU}:" "$R/etc/passwd" || {
        _UID=$((1000 + _n)); _n=$((_n + 1))
        echo "${AU}:x:${_UID}:${_UID}::/home/${AU}:/bin/bash" >> "$R/etc/passwd"
        grep -q "^${AU}:" "$R/etc/group" || echo "${AU}:x:${_UID}:" >> "$R/etc/group"
        mkdir -p "$R/home/${AU}"; chmod 750 "$R/home/${AU}"
      }
    fi
    # 设密码（写 shadow 哈希，绕开 PAM/SELinux）
    if command -v openssl >/dev/null; then
      AH=$(openssl passwd -6 "$ADMIN_PW")
      awk -F: -v u="$AU" -v h="$AH" 'BEGIN{OFS=":"} $1==u{ $2=h } {print}' "$R/etc/shadow" > "$R/etc/shadow.new"
      if ! grep -q "^${AU}:" "$R/etc/shadow"; then
        echo "${AU}:${AH}:18000:0:99999:7:::" >> "$R/etc/shadow.new"
      fi
      mv "$R/etc/shadow.new" "$R/etc/shadow"; chmod 000 "$R/etc/shadow"
    fi
    # 加入 ADMIN_GROUPS（每个组：缺失则建；usermod 失败则 sed 直写，保留既有成员、逗号分隔）
    for g in $AG; do
      [ -z "$g" ] && continue
      if ! grep -q "^${g}:" "$R/etc/group"; then
        if ! groupadd -R "$R" "$g" 2>/dev/null; then
          _GID=$(( $(awk -F: 'BEGIN{m=99} $3>m{m=$3} END{print m}' "$R/etc/group") + 1 ))
          echo "${g}:x:${_GID}:" >> "$R/etc/group"
        fi
      fi
      if ! usermod -R "$R" -aG "$g" "$AU" 2>/dev/null; then
        if grep -Eq "^${g}:.*(^|,)${AU}(,|$)" "$R/etc/group"; then
          :  # 已在组内，跳过
        elif grep -q "^${g}:[^:]*:[^:]*:$" "$R/etc/group"; then
          sed -i -E "s/^(${g}:[^:]*:[^:]*:)$/\\1${AU}/" "$R/etc/group"
        else
          sed -i -E "s/^(${g}:[^:]*:[^:]*:[^:]*)$/\\1,${AU}/" "$R/etc/group"
        fi
      fi
    done
    # 不设「首登强制改密」：置 chage -d 0 会让口令登录即过期，而 lightdm 图形登录处理不了
    # PAM 的强制改密交互 → 桌面镜像进不去。管理员保持 ADMIN_PW 直登，上板后自行 passwd 改密。
    chmod 000 "$R/etc/shadow" 2>/dev/null || true
  done
  _ALIST=$(IFS=,; echo "${ADMINS[*]}")
  _GLIST=$(echo "$AG" | tr ' ' ',')
  # 注意：set -u 下 bash 对“含中文的双引号串 + 命令替换变量内插”有 unbound 误报，
  # 故把动态变量拼在双引号之外，再整体传给 info（已验证稳定）。
  _MSG="已建管理员账号："$_ALIST"（组："$_GLIST"，sudo 需密码），日常登这些而非 root"
  info "$_MSG"
else
  info "未配置管理员账号（admin_user 留空）：只保留 root，建议上板后手动建账号"
fi

# 2) SSH 公钥（可选）：传入则只允许密钥登录（root 与所有管理员账号均注入公钥），关闭密码登录
if [ -n "$SSH_PUBKEY" ]; then
  mkdir -p "$R/root/.ssh"; chmod 700 "$R/root/.ssh"
  printf '%s\n' "$SSH_PUBKEY" >> "$R/root/.ssh/authorized_keys"
  chmod 600 "$R/root/.ssh/authorized_keys"; chown -R 0:0 "$R/root/.ssh"
  # 同时把公钥给每个管理员账号（admin_user），使其可密钥登录；否则设了 ssh_pubkey 后
  # 全局 PasswordAuthentication=no，iot 等管理员既无密钥又被禁密码，将完全无法 SSH 登入。
  IFS=' ,' read -r -a _ADM <<< "${ADMIN_USER//,/ }"
  for _au in "${_ADM[@]}"; do
    [ -z "$_au" ] && continue
    grep -q "^${_au}:" "$R/etc/passwd" || continue
    _h=$(awk -F: -v u="$_au" '$1==u{print $6}' "$R/etc/passwd"); [ -z "$_h" ] && _h="/home/$_au"
    mkdir -p "$R$_h/.ssh"; chmod 700 "$R$_h/.ssh"
    printf '%s\n' "$SSH_PUBKEY" >> "$R$_h/.ssh/authorized_keys"
    chmod 600 "$R$_h/.ssh/authorized_keys"; chown -R "$_au:$_au" "$R$_h/.ssh"
  done
  if [ -f "$R/etc/ssh/sshd_config" ]; then
    sed -i -E 's/^#?\s*PermitRootLogin\s+.*/PermitRootLogin prohibit-password/' "$R/etc/ssh/sshd_config"
    grep -qE '^PermitRootLogin\s+prohibit-password' "$R/etc/ssh/sshd_config" || echo 'PermitRootLogin prohibit-password' >> "$R/etc/ssh/sshd_config"
    sed -i -E 's/^#?\s*PasswordAuthentication\s+.*/PasswordAuthentication no/' "$R/etc/ssh/sshd_config"
    grep -qE '^PasswordAuthentication\s+no' "$R/etc/ssh/sshd_config" || echo 'PasswordAuthentication no' >> "$R/etc/ssh/sshd_config"
  fi
  info "已注入 root 及管理员公钥并关闭密码登录（prohibit-password）"
else
  info "未传 SSH_PUBKEY：保留 root 密码登录（上板后建议改强密码 + 关闭密码登录）"
fi

# ---------------------------------------------------------------------------
# 7. 集成安装（可选）：把 IoT 服务栈烘焙进 rootfs
#    必须在「定尺寸」之前 —— 装完会多出几百 MB，尺寸要按最终内容算
# ---------------------------------------------------------------------------
mount_chroot() {
  mountpoint -q "$R/dev"     || mount --bind /dev "$R/dev"
  mountpoint -q "$R/dev/pts" || mount --bind /dev/pts "$R/dev/pts" 2>/dev/null || true
  mountpoint -q "$R/proc"    || mount -t proc proc "$R/proc"
  mountpoint -q "$R/sys"     || mount -t sysfs sys "$R/sys"
}
umount_chroot() {
  # dnf 脚本件/安装收尾可能 daemon 化遗留进程，占住 /dev /proc 使 umount 报 EBUSY
  # （util-linux umount 退出码 32），在 set -e 下会直接终止整个构建。
  # 先杀掉所有以 $R 为根的进程，再卸载；仍失败用 -l 懒卸载兜底（从此命名空间摘除）。
  local p
  for p in /proc/[0-9]*; do
    if [ "$(readlink "$p/root" 2>/dev/null)" = "$R" ]; then
      kill -9 "${p#/proc/}" 2>/dev/null || true
    fi
  done
  sleep 1
  umount "$R/dev/pts" 2>/dev/null || umount -l "$R/dev/pts" 2>/dev/null || true
  umount "$R/dev"    2>/dev/null || umount -l "$R/dev"    2>/dev/null || true
  umount "$R/proc"   2>/dev/null || umount -l "$R/proc"   2>/dev/null || true
  umount "$R/sys"    2>/dev/null || umount -l "$R/sys"    2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 6b. 换国内 dnf 源（CN_REPO=1）—— 必须在任何 chroot dnf 之前跑
#     站点靠实测 repomd.xml 选优；--soft 表示全部不可达时保持原样，
#     绝不允许因为「换了个更慢/不通的源」把本来能过的构建弄挂。
# ---------------------------------------------------------------------------
if [ "$CN_REPO" = "1" ]; then
  log "换国内 dnf 源（构建期与出厂镜像共用）"
  if [ -f "$HERE/switch-cn-repo.sh" ]; then
    bash "$HERE/switch-cn-repo.sh" "$R" --soft || warn "换源脚本非零退出，沿用镜像自带源"
    grep -qs '^baseurl=' "$R/etc/yum.repos.d/openEuler-cn.repo" \
      || warn "rootfs 里没生成 openEuler-cn.repo —— 板子出厂后 dnf 可能连不上"
    # 顺手把脚本装进镜像：选的站点哪天挂了，板上 `switch-cn-repo.sh` 一条命令重选
    install -m 755 "$HERE/switch-cn-repo.sh" "$R/usr/local/bin/switch-cn-repo.sh" 2>/dev/null \
      || warn "switch-cn-repo.sh 未能装进镜像"
  else
    warn "找不到 scripts/switch-cn-repo.sh，沿用镜像自带源"
  fi
fi

# INTEGRATE 支持逗号分隔组合：none | iot | desktop | mesa | media（例：iot,desktop 同时烘焙）
# media = 无桌面媒体栈（ffmpeg-rockchip 9.1 + pitch 补丁 + mpv + mpv-auto KMS 直控）
# 每个分支独立 mount/umount chroot（mount_chroot 幂等，重复挂载安全）
IFS=',' read -ra _INTS <<< "${INTEGRATE:-none}"
for _INT in "${_INTS[@]}"; do
  case "$_INT" in
    none|"") : ;;   # 无集成
    iot)
      log "集成安装：iot（${IOT_STACK:-node-red,mosquitto}）"
      [ -f "$HERE/integrate-iot.sh" ] || die "找不到 scripts/integrate-iot.sh"
      mount_chroot
      # integrate-iot.sh 自己也会检查挂载点，这里的挂载是幂等的
      bash "$HERE/integrate-iot.sh" "$R" \
        --stack="${IOT_STACK:-node-red,mosquitto}" \
        --mqtt-user="${IOT_MQTT_USER:-user-mqtt}" \
        --mqtt-pass="${IOT_MQTT_PASS:-Ab123456}" \
        --mqtt-port="${IOT_MQTT_PORT:-1883}" \
        --ws-port="${IOT_WS_PORT:-8083}" \
        --nodered-port="${IOT_NODERED_PORT:-1880}" \
        --z2m-port="${IOT_Z2M_PORT:-8080}" \
        --coord="${IOT_COORD:-}" \
        --adapter="${IOT_ADAPTER:-zstack}" \
        --node-version="${IOT_NODE_VERSION:-22}" \
        || die "集成安装(iot)失败"
      # 先卸载再统计：/proc 还挂着时 du 会走进进程目录，刷一屏 "cannot access .../fd"
      umount_chroot
      info "集成后 rootfs: $(du -sh "$R" | cut -f1)"
      ;;
    desktop)
      log "集成安装：desktop（X11 → UKUI）"
      [ -f "$HERE/integrate-desktop.sh" ] || die "找不到 scripts/integrate-desktop.sh"
      mount_chroot
      FAMILY="${FAMILY:-}" bash "$HERE/integrate-desktop.sh" "$R" \
        --mpv-x11="${MPV_X11:-1}" \
        --admin-user="${ADMIN_USER:-iot}" \
        --kiosk="${KIOSK:-0}" \
        || die "集成安装(desktop)失败"
      umount_chroot
      info "集成后 rootfs: $(du -sh "$R" | cut -f1)"
      ;;
    media)
      log "集成安装：media（无桌面 rkmpp 媒体栈 + mpv-auto KMS 直控）"
      [ -f "$HERE/integrate-desktop.sh" ] || die "找不到 scripts/integrate-desktop.sh"
      mount_chroot
      # 复用 integrate-desktop.sh 的 --media-only=1：同一份源码/补丁，跳过所有桌面组件
      bash "$HERE/integrate-desktop.sh" "$R" \
        --media-only=1 \
        --admin-user="${ADMIN_USER:-iot}" \
        || die "集成安装(media)失败"
      umount_chroot
      info "集成后 rootfs: $(du -sh "$R" | cut -f1)"
      ;;
    mesa)
      log "集成安装：mesa（panfrost/panthor 用户态 + GBM/EGL 后端）"
      [ -f "$HERE/integrate-mesa.sh" ] || die "找不到 scripts/integrate-mesa.sh"
      mount_chroot
      # FAMILY 决定 Mesa 版本门：rk3588* 要 >= 24.1 才有 panthor（CSF）入口，
      # 其余 Bifrost 家族沿用板端实测过的 24.0.3（见 integrate-mesa.sh 头部取证）
      FAMILY="$FAMILY" bash "$HERE/integrate-mesa.sh" "$R" || die "集成安装(mesa)失败"
      umount_chroot
      info "集成后 rootfs: $(du -sh "$R" | cut -f1)"
      ;;
    *) die "未知 INTEGRATE=$_INT（仅支持 none/iot/desktop/mesa/media，逗号组合）" ;;
  esac
done

# ---------------------------------------------------------------------------
# 8. depmod —— 必须用 rootfs 自带的 depmod，宿主的 kmod 版本不同会写出
#    不兼容的 modules.dep.bin（症状：能起、串口能登，但 lsmod 空、网卡/音频全哑）
# ---------------------------------------------------------------------------
if [ "${SKIP_DEPMOD:-0}" != 1 ]; then
  log "chroot 内执行 depmod（目标 rootfs 自带）"
  [ -x "$R/usr/sbin/depmod" ] || die "rootfs 里没有 /usr/sbin/depmod"
  mount_chroot
  chroot "$R" /usr/sbin/depmod -a "$KERNEL_VER"
  umount_chroot
  [ -s "$R/lib/modules/$KERNEL_VER/modules.dep" ] || die "modules.dep 生成失败"
  info "modules.dep: $(wc -l < "$R/lib/modules/$KERNEL_VER/modules.dep") 条依赖"
else
  info "SKIP_DEPMOD=1，跳过（首启后需手动 depmod -a && reboot）"
fi

# ---------------------------------------------------------------------------
# 8a. 中国区默认配置：时区 + chrony（三级校时的首选层）
#     2026-11-17 .101 实测：基础镜像出厂 UTC、无 chrony，校时只靠 HTTP 兜底
# ---------------------------------------------------------------------------
TZ_SET="${TIMEZONE:-Asia/Shanghai}"
if [ -f "$R/usr/share/zoneinfo/$TZ_SET" ]; then
  ln -sf "../usr/share/zoneinfo/$TZ_SET" "$R/etc/localtime"
  printf '%s\n' "$TZ_SET" > "$R/etc/timezone"
  info "时区已设为 $TZ_SET"
else
  info "缺 /usr/share/zoneinfo/$TZ_SET，时区保持 UTC"
fi
if [ ! -x "$R/usr/sbin/chronyd" ] && [ "$TIMESYNC_BOOT" = "1" ]; then
  log "chroot 内补装 chrony（校时首选层）"
  mount_chroot
  if chroot "$R" /usr/bin/dnf install -y chrony >/dev/null 2>&1 \
     && [ -x "$R/usr/sbin/chronyd" ]; then
    ln -sf ../chronyd.service \
      "$R/etc/systemd/system/multi-user.target.wants/chronyd.service"
    _CC="$R/etc/chrony.conf"
    [ -f "$_CC" ] || _CC="$R/etc/chrony/chrony.conf"
    if [ -f "$_CC" ]; then
      # openEuler 默认 pool.ntp.org 在 fake-ip 代理网络里解析到 198.18.0.0/15
      # （chrony 实测拿到 198.18.0.13 不可达）→ 校时一直不生效、时间停在 RTC 旧值。
      # 改国内直连源（aliyun / tencent），原 pool 行注释保留。
      if grep -qE '^pool[[:space:]]+pool\.ntp\.org' "$_CC"; then
        sed -i -E 's|^([[:space:]]*pool[[:space:]]+pool\.ntp\.org.*)$|# \1|' "$_CC"
        {
          echo 'server ntp.aliyun.com iburst'
          echo 'server ntp1.aliyun.com iburst'
          echo 'server time1.cloud.tencent.com iburst'
        } >> "$_CC"
      fi
      if ! grep -q '^makestep' "$_CC"; then
        echo 'makestep 1.0 3' >> "$_CC"
      fi
    fi
    info "chrony 已补装并预置开机自启（makestep 大钟差跳变）"
  else
    info "chrony 补装失败：校时退回 timesyncd/HTTP 兜底（不影响开机）"
  fi
  umount_chroot
fi

# ---------------------------------------------------------------------------
# 8b. 板级音频路由修复（h96-m9s HT5010 静音，2026-11-17 .101 真机复现并实测修复）
#     根因（同 Armbian 侧 2026-08-26 定位）：HT5010 的 I2S 数据脚只焊在 SAI1
#     SDO2（pinctrl sai1m0_sdo2），而 SAI 复位默认把播放 PATH0 路由到 SDO0
#     （该板 SDO0 引脚未引出）→ 3.5mm 无声。
#     修复：开机把 'Transmit SDO2 Source Select' 设回 PATH0(0)；并保证
#     'Transmit SDOx Select'（TX lane 数）= Auto(0)——非 Auto 会算出 bclk=0
#     导致 hw_params -EINVAL（见 Armbian audio/h96-m9-audio-fix.sh 头注）。
#     控件前缀随驱动而异 → 按后缀匹配；卡/控件缺失一律静默跳过，其它板零影响。
# ---------------------------------------------------------------------------
if [ "${AUDIO_ROUTE_FIX:-1}" = "1" ]; then
  install -m 0755 /dev/stdin "$R/usr/sbin/alsa-route-fix" <<'ROUTE'
#!/bin/sh
# 板级 SAI 输出路由修复：PATH0 -> SDO2（HT5010 实焊位置）。无匹配控件即退出。
set -u
CARD=$(aplay -l 2>/dev/null | awk '/dummy_codec/ {print $2}' | tr -d ':' | head -n1)
[ -z "$CARD" ] && exit 0
set_ctl() {
  N=$(amixer -c "$CARD" controls 2>/dev/null \
      | sed -n "s/.*name='\([^']*$1\)'.*/\1/p" | head -n1)
  [ -n "$N" ] && amixer -c "$CARD" cset "name=$N" "$2" >/dev/null 2>&1
}
set_ctl 'Transmit SDO2 Source Select' 0
set_ctl 'Transmit SDOx Select' 0
exit 0
ROUTE
  cat > "$R/etc/systemd/system/alsa-route-fix.service" <<'UNIT'
[Unit]
Description=Board audio output route fix (HT5010 SAI1 SDO2)
After=sound.target
Wants=sound.target
ConditionPathExists=/usr/sbin/alsa-route-fix

[Service]
Type=oneshot
ExecStart=/usr/sbin/alsa-route-fix
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
UNIT
  ln -sf ../alsa-route-fix.service \
    "$R/etc/systemd/system/multi-user.target.wants/alsa-route-fix.service"
  info "已预置 alsa-route-fix：开机把 SAI1 PATH0 路由到 SDO2（HT5010 出声）"
else
  info "AUDIO_ROUTE_FIX=0：跳过板级音频路由服务"
fi

# ---------------------------------------------------------------------------
# 9. 定尺寸：分区 = 内容 + slack，mkfs 按分区大小 → 首启无需 resize2fs
# ---------------------------------------------------------------------------
log "计算分区大小"
USED_KB=$(du -s -B1K "$R" | cut -f1)
USED_BYTES=$((USED_KB * 1024))
PART_BYTES=$(( USED_BYTES * (100 + SLACK_PCT) / 100 ))
# 对齐到 1 MiB
PART_BYTES=$(( (PART_BYTES + 1048575) / 1048576 * 1048576 ))
PART_START_BYTES=$(( PART_START_LBA * 512 ))
IMG_BYTES=$(( PART_START_BYTES + PART_BYTES + 1048576 ))   # 尾部留 1 MiB 给 GPT backup
info "内容 $(numfmt --to=iec "$USED_BYTES") → 分区 $(numfmt --to=iec "$PART_BYTES")，整镜像 $(numfmt --to=iec "$IMG_BYTES")"

# ---------------------------------------------------------------------------
# 10. 拼装
# ---------------------------------------------------------------------------
log "拼装镜像"
rm -f "$OUT_IMG"
truncate -s "$IMG_BYTES" "$OUT_IMG"
# ① bootloader 区原样写入（含 GPT 主表与分区项）
dd if="$BA/bootloader-16M.bin" of="$OUT_IMG" bs=1M conv=notrunc status=none
# ② rootfs
FSIMG="$WORK/rootfs.ext4"
rm -f "$FSIMG"
truncate -s "$PART_BYTES" "$FSIMG"
mkfs.ext4 -q -F -L "$ROOT_LABEL" -U "$ROOT_UUID" -m 1 "$FSIMG"
LOOP_OUT=$(losetup --find --show "$FSIMG")
mkdir -p "$WORK/mnt-out"; mount "$LOOP_OUT" "$WORK/mnt-out"
rsync -aHAX --numeric-ids "$R/" "$WORK/mnt-out/"
# 还原 setuid/setgid 位：源 rootfs 经 nosuid 工作盘抄写后 s/g 位可能丢失。
# 按 setuid.list（源真实权限）在最终 ext4 上逐文件还原，确保 passwd/sudo/su 等可用。
if [ -s "$WORK/setuid.list" ]; then
  while read -r _mode _path; do
    [ -n "$_path" ] || continue
    _rel=${_path#"$MNT_OE_ABS"}
    _tgt="$WORK/mnt-out$_rel"
    [ -e "$_tgt" ] || continue
    chmod "$_mode" "$_tgt" 2>/dev/null || true
  done < "$WORK/setuid.list"
fi
# 兜底：即便源清单缺失，也强制保证最常用的提权/改密二进制为 setuid root。
for _b in /usr/bin/passwd /usr/bin/su /usr/bin/sudo /usr/bin/pkexec; do
  [ -x "$WORK/mnt-out$_b" ] || continue
  chown 0:0 "$WORK/mnt-out$_b" 2>/dev/null
  chmod u+rws,g+rx,o+rx "$WORK/mnt-out$_b" 2>/dev/null || true
done
sync
umount "$WORK/mnt-out"
losetup -d "$LOOP_OUT"; LOOP_OUT=""
dd if="$FSIMG" of="$OUT_IMG" bs=1M seek=$((PART_START_BYTES / 1048576)) conv=notrunc status=none
rm -f "$FSIMG"
# ③ GPT 分区项改成新尺寸（bootloader 里带的是旧的 2659 MiB）
log "修正 GPT 分区表"
sgdisk -d 1 "$OUT_IMG" >/dev/null
sgdisk -n "1:${PART_START_LBA}:0" -t 1:8300 -c "1:${ROOT_LABEL}" "$OUT_IMG" >/dev/null
sgdisk -e "$OUT_IMG" >/dev/null 2>&1 || true
# -n 会生成**随机**分区 GUID；必须显式覆盖成 ROOT_PARTUUID，否则 extlinux.conf
# 里写死的 root=PARTUUID= 找不到分区，内核又会在 `Waiting for root device` 死等。
# 放在 -e（重定位 backup GPT）之后再设，避免后续操作改写分区项。
sgdisk -u "1:${ROOT_PARTUUID}" "$OUT_IMG" >/dev/null
ACTUAL_PU=$(sgdisk -i 1 "$OUT_IMG" | sed -n 's/^Partition unique GUID: //p' | tr 'A-Z' 'a-z')
[ "$ACTUAL_PU" = "$ROOT_PARTUUID" ] || die "分区 GUID 写入失败：期望 $ROOT_PARTUUID，实为 ${ACTUAL_PU:-<空>}"
sgdisk -v "$OUT_IMG" | tail -3
info "分区 1 PARTUUID = $ROOT_PARTUUID（cmdline root=PARTUUID= 指向它）"
# 注意不能用 awk -F: '{print $2}' —— sgdisk 输出是 "First sector: 32768 (at 16.0 MiB)"，
# 去空格后会变成 "32768(at16.0MiB)"，拿去做算术直接报错
info "分区 1 起点 LBA $(sgdisk -i 1 "$OUT_IMG" | sed -n 's/^First sector: \([0-9][0-9]*\).*/\1/p')"

# ---------------------------------------------------------------------------
# 11. 校验
# ---------------------------------------------------------------------------
log "校验"
# 把本次真正生效的值固化成一份 conf 交给校验脚本。
# 不这么做的话 verify 会重新跑 board-resolve，把 PART_START_LBA 拿回配置里的兜底值、
# 把 CMA/SELINUX 拿回模板默认值 —— 上面做的实测与 CI 覆盖全都白做，校验误报失败。
RESOLVED="$WORK/board.resolved.conf"
{
  echo "BOARD_ID=$BOARD_ID"
  echo "MODEL=\"$MODEL\""
  echo "FAMILY=$FAMILY"
  echo "KERNEL_VER=$KERNEL_VER"
  echo "DTB=$DTB"
  # verify-image.sh 按这两个值分流断言：DTB_ACTIVE 是 extlinux 真正指向的 dtb
  echo "DTB_ACTIVE=${DTB_ACTIVE:-$DTB}"
  echo "PANTHOR=${PANTHOR:-auto}"
  echo "PANTHOR_STATE=${PANTHOR_STATE:-off}"
  echo "PANTHOR_FW=${PANTHOR_FW:-n/a}"
  echo "PART_START_LBA=$PART_START_LBA"
  echo "BOOTLOADER_BYTES=$BOOTLOADER_BYTES"
  echo "CONSOLE=$CONSOLE"
  echo "ROOT_UUID=$ROOT_UUID"
  echo "ROOT_PARTUUID=$ROOT_PARTUUID"
  echo "ROOT_LABEL=$ROOT_LABEL"
  echo "SLACK_PCT=$SLACK_PCT"
  echo "CMA=$CMA"
  echo "SELINUX=$SELINUX"
  echo "INTEGRATE=$INTEGRATE"
  # 实际烘焙进镜像的 Mesa 版本（integrate-mesa.sh 按 FAMILY 选 tag，可能被 MESA_TAG 覆盖）：
  # 从 libgallium 实体文件名读，比回显环境变量可靠——那是真编译出来的东西
  echo "MESA_VER=$(ls "$R"/usr/local/lib64/libgallium-*.so* 2>/dev/null | sed -n 's|.*libgallium-||p' | sed 's|\.so.*||' | awk 'NR==1')"
  echo "CN_REPO=$CN_REPO"
  echo "TIMESYNC_BOOT=$TIMESYNC_BOOT"
  echo "IOT_STACK=${IOT_STACK:-}"
  echo "IOT_MQTT_PORT=${IOT_MQTT_PORT:-1883}"
  echo "IOT_WS_PORT=${IOT_WS_PORT:-8083}"
  echo "IOT_NODERED_PORT=${IOT_NODERED_PORT:-1880}"
  echo "IOT_Z2M_PORT=${IOT_Z2M_PORT:-8080}"
} > "$RESOLVED"
# 两个开关显式带入 verify：新增的「首启扩容」与「默认扩展节点」断言靠它们分流，
# 不能只靠环境继承（本地直接跑 / sudo 不带 -E 时会静默跳过，失去防回归意义）。
ADMIN_USER="$ADMIN_USER" ADMIN_GROUPS="$ADMIN_GROUPS" BOARD_CONF="$RESOLVED" \
  GROWFS_FIRSTBOOT="$GROWFS_FIRSTBOOT" TIMESYNC_BOOT="$TIMESYNC_BOOT" \
  IOT_NODERED_NODES="${IOT_NODERED_NODES:-}" \
  bash "$HERE/verify-image.sh" "$OUT_IMG"

# 被 sudo 调用时把产物交还给调用者。否则 out.img 属 root:root，后续非 root 的
# xz -6 会报 "Cannot set the file group: Operation not permitted" 直接失败。
if [ "$(id -u)" = 0 ] && [ -n "${SUDO_UID:-}" ]; then
  chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$OUT_IMG" 2>/dev/null || true
  chown -R "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$WORK" 2>/dev/null || true
  info "产物属主已交还 UID $SUDO_UID（xz/gh 需要非 root 才能改属组）"
fi

log "完成：$OUT_IMG ($(du -h "$OUT_IMG" | cut -f1))"
