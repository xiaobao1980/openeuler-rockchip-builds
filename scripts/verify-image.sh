#!/usr/bin/env bash
# ============================================================================
# 镜像静态校验 —— 上板之前先把能查的都查完，避免把「能开机的废镜像」刷进卡
# 用法：sudo ./verify-image.sh <out.img>
# ============================================================================
set -uo pipefail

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

IMG="${1:?缺镜像路径}"

# 与 build-image.sh 保持一致的覆盖规则（独立运行时也不会误报）
CMA="${CMA_OVERRIDE:-$CMA}"
SELINUX="${SELINUX_MODE:-$SELINUX}"
case "${ROOT_PARTUUID:-}" in
  ????????-????-????-????-????????????) ;;
  *) echo "ERROR: 板级配置缺合法的 ROOT_PARTUUID（当前：${ROOT_PARTUUID:-<空>}）" >&2; exit 1 ;;
esac
MP=$(mktemp -d); LOOP=""
cleanup() { set +e; umount "$MP" 2>/dev/null; [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null; rmdir "$MP" 2>/dev/null; }
trap cleanup EXIT

PASS=0; FAIL=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS+1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
chk() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "== 镜像: $IMG ($(du -h "$IMG" | cut -f1)) =="

# --- 分区表 ---------------------------------------------------------------
echo "-- 引导与分区"
chk "GPT 有效 (sgdisk -v)"            "sgdisk -v '$IMG' | grep -q 'No problems found'"
# sgdisk 输出 "First sector: 32768 (at 16.0 MiB)"，只取前一个数字
FIRST=$(sgdisk -i 1 "$IMG" 2>/dev/null | sed -n 's/^First sector: \([0-9][0-9]*\).*/\1/p')
chk "分区 1 起点 = LBA $PART_START_LBA (实为 ${FIRST:-?})" "[ '${FIRST:-0}' = '$PART_START_LBA' ]"
chk "idbloader 区非空 (LBA 64 起)"      "dd if='$IMG' bs=512 skip=64 count=8 status=none | tr -d '\0' | grep -q ."
# 直接从镜像文件里的 GPT 分区项读 GUID —— 不依赖 loop 分区的 udev 元数据
GPT_PARTUUID=$(sgdisk -i 1 "$IMG" 2>/dev/null | sed -n 's/^Partition unique GUID: //p' | tr 'A-Z' 'a-z')

# --- 文件系统 -------------------------------------------------------------
LOOP=$(losetup --find --show --partscan "$IMG") || { bad "loop 挂载失败"; exit 1; }
P1="${LOOP}p1"
chk "分区 1 文件系统 = ext4"           "[ \"\$(blkid -o value -s TYPE '$P1')\" = ext4 ]"
chk "文件系统 UUID = $ROOT_UUID"        "[ \"\$(blkid -o value -s UUID '$P1')\" = '$ROOT_UUID' ]"
# 分区 GUID 是内核 cmdline root=PARTUUID= 唯一能查的东西（坑 #19）。
# sgdisk 从镜像文件的 GPT 表读，最权威；blkid/lsblk 再交叉验证一次。
chk "GPT 分区项 GUID = $ROOT_PARTUUID"  "[ '${GPT_PARTUUID:-}' = '$ROOT_PARTUUID' ]"
P1_PARTUUID=$(blkid -o value -s PARTUUID "$P1" 2>/dev/null | tr 'A-Z' 'a-z')
[ -n "$P1_PARTUUID" ] || P1_PARTUUID=$(lsblk -no PARTUUID "$P1" 2>/dev/null | awk 'NR==1')
[ -n "$P1_PARTUUID" ] || P1_PARTUUID="${GPT_PARTUUID:-}"   # loop 设备上 udev 可能未填充
chk "分区设备可见 PARTUUID 一致"        "[ '$P1_PARTUUID' = '$ROOT_PARTUUID' ]"
mount -o ro "$P1" "$MP" || { bad "挂载 $P1 失败"; exit 1; }

echo "-- 系统身份"
chk "/etc/os-release 是 openEuler"     "grep -q '^ID=\"*openEuler' '$MP/etc/os-release'"
chk "/etc/passwd 有 root"              "grep -q '^root:' '$MP/etc/passwd'"
# setuid 位回归防护：若构建环境工作盘以 nosuid 挂载，passwd/sudo/su 的 s 位会丢失，
# 普通用户将无法改密/提权（典型症状：首登强制改密报 Authentication token manipulation error）。
chk "/usr/bin/passwd 带 setuid 位"      "[ -u '$MP/usr/bin/passwd' ]"
chk "/usr/bin/sudo 带 setuid 位"        "[ -u '$MP/usr/bin/sudo' ]"
chk "/usr/bin/su 带 setuid 位"          "[ -u '$MP/usr/bin/su' ]"
# 管理员账号（逗号/空格分隔可多个；admin_user 留空=不创建，则跳过校验）
IFS=' ,' read -r -a _AV <<< "${ADMIN_USER:-}"
if [ "${#_AV[@]}" -gt 0 ] && [ -n "${_AV[0]}" ]; then
  _AG="${ADMIN_GROUPS:-wheel}"; _AG="${_AG//,/ }"
  for _au in "${_AV[@]}"; do
    [ -z "$_au" ] && continue
    chk "管理员账号 $_au 存在"        "grep -q '^${_au}:' '$MP/etc/passwd'"
    _ingrp=0
    for _g in $_AG; do
      [ -z "$_g" ] && continue
      if grep -q "^${_g}:.*${_au}" "$MP/etc/group"; then _ingrp=1; fi
    done
    chk "$_au 在附加组($_AG)中"      "[ $_ingrp -eq 1 ]"
    # 管理员口令已设且未过期（不再首登强制改密）：shadow 第 2 字段有哈希、第 3 字段非 0
    chk "$_au 口令已设且未置过期" "awk -F: -v u='${_au}' '\$1==u && \$2!=\"\" && \$2!=\"!\" && \$3!=0' '$MP/etc/shadow'"
  done
  chk "sudoers 放行 wheel"            "grep -q '%wheel' '$MP/etc/sudoers.d/wheel' 2>/dev/null || grep -q '%wheel' '$MP/etc/sudoers' 2>/dev/null"
else
  echo "（未配置管理员账号，跳过管理员校验）"
fi
chk "/usr/sbin/depmod 存在"             "[ -x '$MP/usr/sbin/depmod' ]"
chk "/usr/sbin/sshd 存在"               "[ -x '$MP/usr/sbin/sshd' ]"

# 时区（2026-11-17 .101 实测：出厂 UTC 导致 journal/日志时间错 8 小时）
chk "时区 = ${TIMEZONE:-Asia/Shanghai} (/etc/localtime)" \
  "[ \"\$(readlink '$MP/etc/localtime' 2>/dev/null)\" = '../usr/share/zoneinfo/${TIMEZONE:-Asia/Shanghai}' ]"
chk "时区 = ${TIMEZONE:-Asia/Shanghai} (/etc/timezone)" \
  "[ \"\$(cat '$MP/etc/timezone' 2>/dev/null)\" = '${TIMEZONE:-Asia/Shanghai}' ]"

# 桌面默认语言（仅桌面镜像：有 lightdm autologin 标记才断言，iot/headless 跳过）
if [ -f "$MP/etc/lightdm/lightdm.conf.d/10-autologin.conf" ]; then
  chk "系统默认语言 = zh_CN.UTF-8 (/etc/locale.conf)" \
    "grep -q '^LANG=zh_CN.UTF-8' '$MP/etc/locale.conf' 2>/dev/null"
  chk "GPU/桌面首启自检脚本就位可执行" \
    "[ -x '$MP/usr/sbin/rk-gpu-desktop-selfcheck' ]"
  chk "GPU/桌面首启自检服务已装且开机自启" \
    "[ -f '$MP/etc/systemd/system/rk-gpu-desktop-selfcheck.service' ] && [ -L '$MP/etc/systemd/system/multi-user.target.wants/rk-gpu-desktop-selfcheck.service' ]"
fi

# 首启自动扩容：镜像按内容定尺寸（约 3G），不装这个服务烧到大卡就是整盘浪费。
# 真机教训：根 100% 满时连 npm 都装不了，而板上没有 growpart/parted 可救。
if [ "${GROWFS_FIRSTBOOT:-1}" = "1" ]; then
  echo "-- 首启自动扩容"
  GROW=$MP/usr/sbin/firstboot-growfs
  UNIT=$MP/etc/systemd/system/firstboot-growfs.service
  WANTS=$MP/etc/systemd/system/multi-user.target.wants/firstboot-growfs.service
  chk "/usr/sbin/firstboot-growfs 存在可执行" "[ -x '$GROW' ]"
  chk "firstboot-growfs 语法正确"            "bash -n '$GROW'"
  chk "扩容服务 unit 存在"                   "[ -f '$UNIT' ]"
  chk "扩容服务开机自启"                     "[ -L '$WANTS' ]"
  chk "扩容服务 Type=oneshot"                "grep -q '^Type=oneshot' '$UNIT'"
  chk "扩容服务不启用 Restart（防循环）"     "! grep -q '^Restart=' '$UNIT'"
  chk "扩容服务幂等（marker 条件）"          "grep -q 'ConditionPathExists=!/var/lib/firstboot-growfs.done' '$UNIT'"
  chk "脚本保留 PARTUUID（原 \$UUID 写回）"  "grep -q 'PARTUUID=\$UUID' '$GROW' && grep -q 'uuid=%s' '$GROW'"
  chk "脚本带 DRYRUN 调试开关"               "grep -q 'FIRSTBOOT_GROWFS_DRYRUN' '$GROW'"
  chk "脚本用 --no-reread 写表"              "grep -q -- '--no-reread' '$GROW'"
  chk "脚本通知内核 partx -u"                "grep -q 'partx -u' '$GROW'"
else
  echo "（GROWFS_FIRSTBOOT=0，跳过首启扩容校验）"
fi

# 无 RTC 开机校时：RK35xx 板掉电重启归 1970，所有 HTTPS 报 certificate is
# not yet valid（真机实锤：2026-11-14 板端构建全挂于此）。没有它，镜像在
# 断电重启后 dnf/git/时钟全废，用户只能串口手敲 date -s。
if [ "${TIMESYNC_BOOT:-1}" = "1" ]; then
  echo "-- 无 RTC 开机校时"
  TS=$MP/usr/sbin/boot-time-sync
  TUNIT=$MP/etc/systemd/system/boot-time-sync.service
  TWANTS=$MP/etc/systemd/system/multi-user.target.wants/boot-time-sync.service
  chk "/usr/sbin/boot-time-sync 存在可执行"  "[ -x '$TS' ]"
  chk "boot-time-sync 语法正确"              "bash -n '$TS'"
  chk "校时服务 unit 存在"                   "[ -f '$TUNIT' ]"
  chk "校时服务开机自启（每次 boot）"        "[ -L '$TWANTS' ]"
  chk "校时服务 Type=oneshot"                "grep -q '^Type=oneshot' '$TUNIT'"
  chk "校时服务等网络（network-online）"     "grep -q 'network-online.target' '$TUNIT'"
  chk "校时为每次开机（无 done marker 门控）" "! grep -q 'ConditionPathExists=!.*/.*done' '$TUNIT'"
  chk "校时三级兜底（chronyd 路径）"         "grep -q 'chronyc waitsync' '$TS'"
  chk "校时三级兜底（timesyncd 路径）"       "grep -q 'systemd-timesyncd' '$TS'"
  chk "校时三级兜底（HTTP Date 路径）"       "grep -q 'HTTP Date' '$TS'"
  chk "校时脚本恒 exit 0（不阻塞 boot）"     "grep -q '^exit 0' '$TS'"
  if [ -x "$MP/usr/sbin/chronyd" ]; then
    chk "chronyd 开机自启已预置" \
      "[ -L '$MP/etc/systemd/system/multi-user.target.wants/chronyd.service' ]"
    chk "chrony 配置含 makestep（大钟差跳变）" \
      "grep -q '^makestep' '$MP/etc/chrony.conf' || grep -q '^makestep' '$MP/etc/chrony/chrony.conf'"
    chk "chrony 已换国内 NTP 源（非 pool.ntp.org）" \
      "{ grep -q '^server ntp.aliyun.com' '$MP/etc/chrony.conf' || grep -q '^server ntp.aliyun.com' '$MP/etc/chrony/chrony.conf'; } && { ! grep -qE '^pool[[:space:]]+pool\.ntp\.org' '$MP/etc/chrony.conf' && ! grep -qE '^pool[[:space:]]+pool\.ntp\.org' '$MP/etc/chrony/chrony.conf'; }"
  fi
else
  echo "（TIMESYNC_BOOT=0，跳过开机校时校验）"
fi

# 板级音频路由修复（h96-m9s HT5010 焊在 SAI1 SDO2，复位默认 PATH0→SDO0 静音）
if [ "${AUDIO_ROUTE_FIX:-1}" = "1" ]; then
  echo "-- 板级音频路由修复"
  chk "/usr/sbin/alsa-route-fix 存在可执行" "[ -x '$MP/usr/sbin/alsa-route-fix' ]"
  chk "alsa-route-fix 语法正确"             "bash -n '$MP/usr/sbin/alsa-route-fix'"
  chk "alsa-route-fix 含 SDO2 路由修复"     "grep -q \"Transmit SDO2 Source Select\" '$MP/usr/sbin/alsa-route-fix'"
  chk "alsa-route-fix 开机自启"             "[ -L '$MP/etc/systemd/system/multi-user.target.wants/alsa-route-fix.service' ]"
  chk "alsa-route-fix 等 sound.target"      "grep -q 'sound.target' '$MP/etc/systemd/system/alsa-route-fix.service'"
fi

echo "-- 内核与模块"
chk "/boot/Image 存在且 >10MB"          "[ -f '$MP/boot/Image' ] && [ \$(stat -c %s '$MP/boot/Image') -gt 10485760 ]"
chk "/boot/dtb/rockchip/$DTB 存在"      "[ -f '$MP/boot/dtb/rockchip/$DTB' ]"
chk "/lib/modules 只有 $KERNEL_VER"     "[ \"\$(ls '$MP/lib/modules')\" = '$KERNEL_VER' ]"
chk "modules.dep 非空"                  "[ -s '$MP/lib/modules/$KERNEL_VER/modules.dep' ]"
chk "无 openEuler 自带 vmlinuz 残留"    "! ls '$MP'/boot/vmlinuz* >/dev/null 2>&1"

echo "-- 引导配置"
CONF="$MP/boot/extlinux/extlinux.conf"
chk "extlinux.conf 存在"                "[ -f '$CONF' ]"
# 真机教训（坑 #19）：无 initrd 时内核 name_to_dev_t() 不认 root=UUID=，
# 日志只会停在 `Waiting for root device UUID=...` 且不报错、不 panic，极难自查。
chk "cmdline 含 root=PARTUUID=$ROOT_PARTUUID" "grep -q 'root=PARTUUID=$ROOT_PARTUUID' '$CONF'"
chk "cmdline 不含 root=UUID=（内核不解析）"  "! grep -q 'root=UUID=' '$CONF'"
chk "cmdline 含 rootfstype=ext4"        "grep -q 'rootfstype=ext4' '$CONF'"
# 闭环：把 conf 里的值反解出来，跟分区表实测值比。这样以后谁把 cmdline 改回
# UUID=、或改了 GUID 忘了同步 sgdisk，静态校验当场就会拦下来。
CONF_PARTUUID=$(sed -nE 's/.*root=PARTUUID=([^ ]+).*/\1/p' "$CONF" | awk 'NR==1')
chk "conf PARTUUID ↔ GPT 分区项一致"    "[ -n '$CONF_PARTUUID' ] && [ '$CONF_PARTUUID' = '${GPT_PARTUUID:-}' ] && [ '$CONF_PARTUUID' = '$ROOT_PARTUUID' ]"
chk "cmdline 含 cma=$CMA"               "grep -q 'cma=$CMA' '$CONF'"
chk "cmdline 含 selinux=$SELINUX"        "grep -q 'selinux=$SELINUX' '$CONF'"
chk "cmdline 未引用 initrd"             "! grep -qE '^[[:space:]]*(initrd|fdtdir)' '$CONF'"
chk "console=$CONSOLE"                  "grep -q 'console=$CONSOLE' '$CONF'"

# 真机教训：conf 里写了路径、镜像里却没有对应实体文件时，上面这些「字符串」校验
# 全过也照样起不来（U-Boot: ** File not found /Image **）。必须把路径解析出来落地查。
KPATH=$(sed -nE 's/^[[:space:]]*kernel[[:space:]]+//p' "$CONF" | awk 'NR==1')
FPATH=$(sed -nE 's/^[[:space:]]*fdt[[:space:]]+//p'    "$CONF" | awk 'NR==1')
chk "conf kernel 路径指向实体内核 (${KPATH:-无})" "[ -n '$KPATH' ] && [ -f '$MP/${KPATH#/}' ] && [ ! -L '$MP/${KPATH#/}' ] && [ \$(stat -c %s '$MP/${KPATH#/}') -gt 10485760 ]"
chk "conf fdt 路径指向实体 dtb (${FPATH:-无})"    "[ -n '$FPATH' ] && [ -f '$MP/${FPATH#/}' ] && [ ! -L '$MP/${FPATH#/}' ]"
chk "根兼容层 /Image 是实体文件"                  "[ -f '$MP/Image' ] && [ ! -L '$MP/Image' ]"
chk "根兼容层 /dtb/rockchip/$DTB"                 "[ -f '$MP/dtb/rockchip/$DTB' ] && [ ! -L '$MP/dtb/rockchip/$DTB' ]"

# --- dtb overlay / RK3588 Panthor -----------------------------------------
# 3566/3568/3576 的 Bifrost 由 panfrost 原生支持，不需要 overlay；这一段只对
# rk3588/rk3588s 有意义，其余板只在资产真带了 .dtbo 时做文件存在性检查。
# 与 build-image.sh 的同名判据保持一致：gpu-panthor 段里要同时出现
# status="okay" 与 mali-supply，才算 overlay 真落到了节点上（而不是只多了个文件）。
panthor_applied() {
  local seg
  seg=$(dtc -I dtb -O dts "$1" 2>/dev/null | sed -n '/gpu-panthor@/,/^\t};/p')
  case "$seg" in *'status = "okay"'*) ;; *) return 1 ;; esac
  case "$seg" in *mali-supply*) ;; *) return 1 ;; esac
}
DTB_ACTIVE="${DTB_ACTIVE:-$DTB}"
[ "$DTB_ACTIVE" = "$DTB" ] || \
  chk "根兼容层 /dtb/rockchip/$DTB_ACTIVE"        "[ -f '$MP/dtb/rockchip/$DTB_ACTIVE' ] && [ ! -L '$MP/dtb/rockchip/$DTB_ACTIVE' ]"
OVL_ON_IMG=$(find "$MP/boot/dtb/rockchip/overlay" -maxdepth 1 -name '*.dtbo' 2>/dev/null | wc -l | tr -d ' ')
echo "-- dtb overlay（${OVL_ON_IMG:-0} 个 .dtbo）/ Panthor（状态 ${PANTHOR_STATE:-off}）"
if [ "${OVL_ON_IMG:-0}" -gt 0 ]; then
  chk "overlay 目录随镜像出厂"                    "[ -d '$MP/boot/dtb/rockchip/overlay' ]"
  chk "根兼容层也有 overlay（U-Boot 剥 /boot 前缀后仍能找到）" \
      "[ -d '$MP/dtb/rockchip/overlay' ] && [ \"\$(find '$MP/dtb/rockchip/overlay' -name '*.dtbo' | wc -l)\" = '$OVL_ON_IMG' ]"
else
  echo "  (跳过) 镜像里没有 .dtbo —— boot 资产是加 overlay 之前的旧版，重发资产即可带上"
fi
# conf 写了 fdtoverlays：路径必须落地成实体文件，否则 U-Boot 直接 File not found
OVL_LINES=$(sed -nE 's/^[[:space:]]*fdtoverlays[[:space:]]+//p' "$CONF" 2>/dev/null)
if [ -n "$OVL_LINES" ]; then
  for o in $OVL_LINES; do
    chk "fdtoverlays 指向的文件存在 ($o)"           "[ -f '$MP/${o#/}' ] && [ ! -L '$MP/${o#/}' ]"
    chk "fdtoverlays 剥掉 /boot 后也存在 (/${o#/boot/})" "[ -f '$MP/${o#/boot/}' ]"
  done
  echo "  注意：fdtoverlays 只有 U-Boot ≥ 2022.01 才认；vendor U-Boot 2017.09 会静默"
  echo "        忽略这一行 —— 上板后务必看 dmesg | grep -i panthor 是否真绑上了驱动"
fi
if [ "$DTB_ACTIVE" != "$DTB" ] && [ -f "$MP/boot/dtb/rockchip/$DTB_ACTIVE" ]; then
  if command -v dtc >/dev/null 2>&1; then
    if panthor_applied "$MP/boot/dtb/rockchip/$DTB_ACTIVE"; then
      ok "预叠 dtb 生效：gpu-panthor 已 okay 且带 mali-supply"
    else
      bad "预叠 dtb 里 gpu-panthor 未启用（overlay 没落上？）"
    fi
    chk "预叠产物不是符号链接"                    "[ ! -L '$MP/boot/dtb/rockchip/$DTB_ACTIVE' ]"
  else
    echo "  (跳过) 校验机上没有 dtc，无法反编译预叠 dtb 验证节点状态"
  fi
fi
# 3566/3568/3576/3562 的 Mali-G52/G31/G57 属 Bifrost、3528 是 Mali-450：panfrost / lima
# 原生绑 dtb 里的 gpu@ 节点，既不需要 overlay 也不需要固件。它们唯一的失败模式是节点被
# 写成 disabled（改了 dts / 用了别的 overlay），那样 /dev/dri 只剩显示卡且没有任何报错。
# 只看顶层 gpu@ 节点自身的 status：早先用 sed 的 /gpu@/,/^\t};/ 区间会把整棵子树算进去，
# 子节点（gpu-power-model 一类）里一个 status="disabled" 就能把健康的板子判死 —— 实测
# 卡上 233 个 rk3528/3566/3568/3576 dtb 全部误报，而逐个节点看它们其实都是 "okay"。
gpu_disabled() { # $1=dtb；0=disabled 1=okay(含无 status 属性) 2=没有 gpu@ 节点
  local v
  v=$(dtc -I dtb -O dts "$1" 2>/dev/null | awk '
    BEGIN{found=0; st=""}
    /^\tgpu@[0-9a-f]+[ \t]*\{/   {found=1; inn=1; next}
    inn && /^\t\};/               {inn=0; next}
    inn && /^\t\tstatus[ \t]*=/   {st=$0; sub(/.*= *"/, "", st); sub(/".*/, "", st)}
    END{ if (!found) print "NONE"; else print (st == "" ? "okay" : st) }')
  case "$v" in disabled) return 0 ;; okay) return 1 ;; *) return 2 ;; esac
}
case "${FAMILY:-}" in
  rk3566|rk3568|rk3576|rk3562|rk3528)
    _drv=panfrost; [ "${FAMILY:-}" = rk3528 ] && _drv=lima   # 3528 是 Mali-450，不是 Bifrost
    if command -v dtc >/dev/null 2>&1 && [ -f "$MP/boot/dtb/rockchip/$DTB_ACTIVE" ]; then
      gpu_disabled "$MP/boot/dtb/rockchip/$DTB_ACTIVE"
      case $? in
        0) bad "$FAMILY 的 gpu@ 节点是 disabled —— $_drv 绑不上，检查 dtb/overlay" ;;
        1) ok "$FAMILY GPU 节点可用（gpu@ 未 disabled，$_drv 原生接管）" ;;
        2) echo "  (跳过) dtb 里没找到顶层 gpu@ 节点（非常规 dts？）" ;;
      esac
    else
      echo "  (跳过) 校验机上没有 dtc 或 dtb 不在位，无法核对 gpu@ 状态"
    fi ;;
esac
case "${FAMILY:-}" in
  rk3588|rk3588s)
    # 3588 系：dtb 里 gpu@ 是 arm,mali-valhall（okay，panfrost 不认 CSF）、同地址的
    # gpu-panthor@ 是 disabled —— 构建必须把两者对调（除非显式 PANTHOR=0/off）
    case "${PANTHOR:-auto}" in
      0|off) ;;
      *)
        case "${PANTHOR_STATE:-off}" in
          merged) ok "Panthor 已预叠进 ${DTB_ACTIVE}（新旧 U-Boot 一律生效）" ;;
          fdtoverlays)
            ok "Panthor 走 extlinux fdtoverlays —— 仅 U-Boot ≥ 2022.01 生效"
            echo "        vendor U-Boot 2017.09 会静默忽略该行，板上请核对：dmesg | grep -i panthor" ;;
          missing) bad "Panthor 未处理：boot 资产里没有 panthor overlay —— 重跑 publish-boot-assets.yml" ;;
          *)       bad "Panthor 未处理（状态 ${PANTHOR_STATE:-off}）—— 板上 GPU 两个节点都会是 disabled" ;;
        esac ;;
    esac
    # 第三层：CSF 固件。panthor.ko probe 时 request_firmware("arm/mali/arch10.8/
    # mali_csffw.bin")（在 cm3588-nas 上 modinfo -F firmware 实测）；缺它 dmesg 只有
    # 一行 Direct firmware load failed，设备树与模块都对也不会有 render 节点。
    if [ -n "$(find "$MP/lib/modules" -name 'panthor.ko*' -print -quit 2>/dev/null)" ]; then
      _n=0
      for _d in "$MP/usr/lib/firmware/arm/mali" "$MP/lib/firmware/arm/mali"; do
        [ -d "$_d" ] || continue
        _n=$(find "$_d" -name 'mali_csffw.bin' 2>/dev/null | wc -l | tr -d ' ')
        [ "${_n:-0}" -gt 0 ] && break
      done
      if [ "${_n:-0}" -gt 0 ]; then
        ok "Arm Mali CSF 固件随镜像出厂（$_n 个 mali_csffw.bin）"
      else
        bad "镜像里没有 arm/mali/*/mali_csffw.bin —— panthor 加载必失败（重跑 publish-boot-assets.yml 让资产带上固件）"
      fi
    fi ;;
esac

echo "-- 挂载表"
chk "fstab 根挂载用 UUID=$ROOT_UUID"     "grep -qE '^UUID=$ROOT_UUID[[:space:]]+/[[:space:]]' '$MP/etc/fstab'"
chk "fstab 无 /boot/efi 残留"           "! grep -q '/boot/efi' '$MP/etc/fstab'"

# --- IoT 服务栈（仅 INTEGRATE != none 时检查）-----------------------------
if [ "${INTEGRATE:-none}" != "none" ]; then
  echo "-- IoT 服务栈（$IOT_STACK）"
  case ",${IOT_STACK:-}," in
    *",mosquitto,"*)
      chk "mosquitto 可执行"                 "[ -x '$MP/usr/sbin/mosquitto' ] || [ -x '$MP/usr/bin/mosquitto' ]"
      chk "mosquitto 支持 WebSocket"          "grep -aq 'libwebsockets\.so' '$MP/usr/sbin/mosquitto'"
      chk "mosquitto 密码文件 600"            "[ \"\$(stat -c %a '$MP/etc/mosquitto/passwd')\" = 600 ]"
      chk "listener ${IOT_MQTT_PORT:-1883}"   "grep -q 'listener ${IOT_MQTT_PORT:-1883}' '$MP/etc/mosquitto/conf.d/zigbee2mqtt.conf'"
      chk "listener ${IOT_WS_PORT:-8083} ws"  "grep -q 'listener ${IOT_WS_PORT:-8083}' '$MP/etc/mosquitto/conf.d/zigbee2mqtt.conf'"
      chk "mosquitto 开机自启"                "[ -L '$MP/etc/systemd/system/multi-user.target.wants/mosquitto.service' ]"
      chk "mosquitto 不用 log_dest journal（openEuler 未编 journal 支持，会 exit 3）" "! grep -qE '^log_dest[[:space:]]+journal' '$MP/etc/mosquitto/conf.d/zigbee2mqtt.conf'"
      chk "mosquitto 用 log_dest stderr"      "grep -qE '^log_dest[[:space:]]+stderr' '$MP/etc/mosquitto/conf.d/zigbee2mqtt.conf'"
      ;;
  esac
  case ",${IOT_STACK:-}," in
    *",node-red,"*)
      # 不能测 $MP/usr/local/bin/node 的 -x：它是指向 /usr/local/lib/nodejs/... 的
      # 绝对软链，挂载到 $MP 后解析到的是宿主机路径，必然不存在。要直接测真实文件。
      chk "node 实体存在"                    "ls '$MP'/usr/local/lib/nodejs/*/bin/node >/dev/null 2>&1"
      chk "node-red 实体存在"                "ls '$MP'/usr/local/lib/nodejs/*/bin/node-red >/dev/null 2>&1"
      chk "/usr/local/bin/node 软链"         "[ -L '$MP/usr/local/bin/node' ]"
      chk "/usr/local/bin/node-red 软链"     "[ -L '$MP/usr/local/bin/node-red' ]"
      chk "node-red.service 存在"            "[ -f '$MP/etc/systemd/system/node-red.service' ]"
      chk "node-red 开机自启"                "[ -L '$MP/etc/systemd/system/multi-user.target.wants/node-red.service' ]"
      chk "node-red 非 root 运行"            "grep -qE '^User=nodered' '$MP/etc/systemd/system/node-red.service'"
      # 默认清单必须真的烘焙进镜像（不是只写在 workflow 里）。显式填 none 时跳过。
      case "${IOT_NODERED_NODES:-}" in
        none|off|-|disable) echo "  （IOT_NODERED_NODES=none，跳过扩展节点校验）" ;;
        *)
          NR_PKG=$MP/var/lib/node-red/package.json
          chk "默认扩展节点清单已烘焙"        "grep -q 'node-red-contrib-zigbee2mqtt' '$NR_PKG' && grep -q 'node-red-contrib-modbus' '$NR_PKG' && grep -q '@flowfuse/node-red-dashboard' '$NR_PKG'"
          # 不把 GitHub 引用的 onvif 算进硬性断言：偶发网络失败不该阻塞发布
          chk "扩展节点数 ≥28"                "[ \$(grep -c 'node-red-' '$NR_PKG') -ge 28 ]"
          ;;
      esac
      ;;
  esac
  case ",${IOT_STACK:-}," in
    *",z2m,"*)
      # 入口是仓库根 index.js，它 require ./dist/controller —— dist/index.js 不存在
      chk "z2m dist/controller.js 已构建"      "[ -f '$MP/opt/zigbee2mqtt/dist/controller.js' ]"
      chk "z2m configuration.yaml"            "[ -f '$MP/opt/zigbee2mqtt/data/configuration.yaml' ]"
      chk "z2m 前端端口 ${IOT_Z2M_PORT:-8080}" "grep -q 'port: ${IOT_Z2M_PORT:-8080}' '$MP/opt/zigbee2mqtt/data/configuration.yaml'"
      chk "z2m 开机自启"                      "[ -L '$MP/etc/systemd/system/multi-user.target.wants/zigbee2mqtt.service' ]"
      ;;
  esac
  # iot-stack.env 只有 iot 集成才写（INTEGRATE 可为 desktop/iot,desktop 组合，不能无条件校验）
  case ",${INTEGRATE:-none}," in
    *",iot,"*) chk "/etc/iot-stack.env 已写入" "[ -f '$MP/etc/iot-stack.env' ]" ;;
  esac
  # dnf clean all 会重建目录骨架，判空目录会误报；只关心有没有真包留在里面
  chk "无 dnf 包缓存残留"                   "[ -z \"\$(find '$MP/var/cache/dnf' -name '*.rpm' -print -quit 2>/dev/null)\" ]"
fi

# --- GPU 用户态（Mesa panfrost）—— 仅 INTEGRATE 含 mesa 时检查 -------------
# 防回归：openEuler 仓库 mesa 不带 panfrost_dri.so（.102 实测），镜像必须自编烘焙；
# 任何一环（编译失败被忽略 / 环境变量没预置）都会让 GL 静默掉回软渲染，必须静态拦下。
case ",${INTEGRATE:-none}," in
  *",mesa,"*)
    echo "-- GPU 用户态（Mesa panfrost/panthor/lima + GBM/EGL）"
    # 驱动名跟 GPU 架构走，别写死 panfrost：3528 的 Mali-450 由 lima 服务
    # （compatible 实测自卡上 dtb：arm,mali-450；vendor 内核带 lima.ko）
    _gd=panfrost; [ "${FAMILY:-}" = rk3528 ] && _gd=lima
    # -e 而不是 -f：Mesa 24.2+ 是 dril megadriver，驱动名是指向 libdril_dri.so 的符号链接
    chk "$_gd 用户态驱动已烘焙 (${_gd}_dri.so)" "[ -e '$MP/usr/local/lib64/dri/${_gd}_dri.so' ]"
    chk "swrast 软渲染兜底已烘焙 (swrast_dri.so)"     "[ -e '$MP/usr/local/lib64/dri/swrast_dri.so' ]"
    chk "Mesa 运行库入 ld 搜索路径"                   "[ -f '$MP/etc/ld.so.conf.d/000-mesa-local.conf' ]"
    chk "LIBGL_DRIVERS_PATH 已预置 (/etc/environment)" "grep -qs 'LIBGL_DRIVERS_PATH=' '$MP/etc/environment'"
    chk "LIBGL_DRIVERS_PATH 已预置 (profile.d)"       "grep -qs 'LIBGL_DRIVERS_PATH=' '$MP/etc/profile.d/mesa-panfrost.sh'"
    # 不用 `find | grep -q`：pipefail 下 grep 提前退出会让 find 收 SIGPIPE(141) 假失败
    chk "$_gd 内核模块随 vendor 内核"                  "[ -n \"\$(find '$MP/lib/modules' -name '${_gd}.ko*' -print -quit 2>/dev/null)\" ]"
    # rk3588 系走 panthor 时 GPU 由 panthor 绑定，panfrost 只服务显示以外的路径
    if [ -n "$(find "$MP/lib/modules" -name 'panthor.ko*' -print -quit 2>/dev/null)" ]; then
      chk "panthor 内核模块随 vendor 内核"            "[ -n \"\$(find '$MP/lib/modules' -name 'panthor.ko*' -print -quit 2>/dev/null)\" ]"
    fi
    # --- Mesa 版本门（四层链路的最后一层）------------------------------------
    # 设备树/内核模块/CSF 固件都对，但 Mesa < 24.1 时 pan_csf.c 根本不存在，
    # panthor_dri.so 就装不出来 → RK3588 桌面仍然纯软渲染。离线挂载跑不了 glxinfo，
    # 所以只静态断言产物名 + 从 libgallium 文件名读版本。
    case "$FAMILY" in
      rk3588|rk3588s)
        chk "panthor 用户态驱动已烘焙 (panthor_dri.so)" "[ -e '$MP/usr/local/lib64/dri/panthor_dri.so' ]"
        # §3.2 实体断言：链接在 ≠ 实体含码。dril megadriver 下 panthor_dri.so 是指向
        # libdril_dri.so 的符号链接，跨版本错链会让入口悬空/指错文件 → loader 静默回落
        # swrast（蓝屏根因）。解引用到实体后验其真含 panthor UMD 入口符号。用 grep -a
        # 而非 strings：符号是 .so dynstr 里的字面串，grep -a 等价且免依赖 binutils。
        if [ -e "$MP/usr/local/lib64/dri/panthor_dri.so" ]; then
          _preal=$(readlink -f "$MP/usr/local/lib64/dri/panthor_dri.so" 2>/dev/null)
          if [ -n "$_preal" ] && [ -f "$_preal" ]; then
            chk "panthor 实体含 UMD 入口符号 (__driDriverGetExtensions_panthor)" \
              "grep -aq '__driDriverGetExtensions_panthor' '$_preal'"
          else
            bad "panthor_dri.so 是悬空链接（readlink -f 解析不到实体）—— loader 会静默回落 swrast"
          fi
        fi
        _mv=$(ls "$MP"/usr/local/lib64/libgallium-*.so* 2>/dev/null \
              | sed -n 's|.*libgallium-\([0-9][0-9]*\.[0-9][0-9.]*\).*|\1|p' | sed 's|\.*$||' | awk 'NR==1')
        case "$_mv" in
          [0-9]*.[0-9]*)
            _maj=${_mv%%.*}; _min=${_mv#*.}; _min=${_min%%.*}
            if [ "$_maj" -gt 24 ] || { [ "$_maj" -eq 24 ] && [ "$_min" -ge 1 ]; }; then
              ok "Mesa $_mv >= 24.1（带 panthor/CSF 前端）"
            else
              bad "Mesa $_mv < 24.1 —— 该版本没有 pan_csf.c，RK3588 只有 swrast；integrate-mesa.sh 需按 FAMILY=rk3588 取 mesa-25.0.7"
            fi
            ;;
          *) echo "  (跳过) 未从 libgallium 文件名读出版本（unversioned libgallium？）—— 靠上面的 panthor_dri.so 判定" ;;
        esac
        ;;
      *) [ -e "$MP/usr/local/lib64/dri/panthor_dri.so" ] && echo "  (提示) $FAMILY 是 Bifrost，panthor_dri.so 多余但无害" ;;
    esac
    ;;
esac

# --- dnf 软件源 -------------------------------------------------------------
# 防回归：镜像自带 repo 指向 license.coscl.org.cn 一类主机，板子连不上 → 装不了包
# （Release #23 修 lightdm 就卡在这一步）。构建传 CN_REPO=0 时属合法跳过，故不判死。
echo "-- dnf 软件源"
if grep -qs '^baseurl=' "$MP/etc/yum.repos.d/openEuler-cn.repo" 2>/dev/null; then
  SRCHOST=$(grep -m1 -oE 'https://[^/]+' "$MP/etc/yum.repos.d/openEuler-cn.repo" | sed 's#https://##')
  chk "国内源已烘焙 ($SRCHOST)"               "grep -qs '^baseurl=' '$MP/etc/yum.repos.d/openEuler-cn.repo'"
  chk "源含 EPOL（lightdm 只在这个仓）"        "grep -qs '^\\[EPOL\\]' '$MP/etc/yum.repos.d/openEuler-cn.repo'"
  chk "死源已禁用（启用中的 .repo 只剩一个）"    "[ \"\$(ls '$MP'/etc/yum.repos.d/*.repo 2>/dev/null | wc -l)\" = 1 ]"
  chk "板上可自助重选源 (/usr/local/bin)"      "[ -x '$MP/usr/local/bin/switch-cn-repo.sh' ]"
else
  echo "  (跳过) 未烘焙国内源 —— CN_REPO=0 构建；板上需自己跑 switch-cn-repo.sh"
fi

umount "$MP"
echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m全部通过：%d 项\033[0m\n' "$PASS"
else
  printf '\033[1;31m失败 %d 项 / 通过 %d 项\033[0m\n' "$FAIL" "$PASS"
  exit 1
fi
