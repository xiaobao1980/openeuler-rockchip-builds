#!/usr/bin/env bash
# ============================================================================
# 集成安装：把 X11(UKUI) 单桌面 + rkmpp 媒体栈烘焙进「离线 rootfs」
#
# 与 integrate-iot.sh 同接口：
#   sudo bash integrate-desktop.sh <rootfs目录> [--mpv-x11=1] [--admin-user=iot] [--kiosk=0|1] [--kiosk-video=<文件>]
#   sudo bash integrate-desktop.sh <rootfs目录> --media-only=1        # 无桌面：只烘焙 rkmpp 媒体栈 + mpv-auto(KMS 直控)
#
# 设计要点：
#   ① 由 build-image.sh 在 chroot 已挂载的前提下调用；本脚本再做幂等挂载 + resolv 修复
#   ② git clone 在宿主机跑（runner 网络更稳），编译（meson/ninja/cmake）在 chroot 内跑
#   ③ mpv 补丁在宿主机对 $R/opt/rk-src/mpv 打（chroot 内看不到仓库 scripts/ 路径）
#   ④ 桌面环境只保留 X11 → UKUI（openEuler 官方源 dnf install ukui）。Wayland 合成器栈
#      （labwc/wlroots/seatd/foot）已整体移除：openEuler 24.03 仓库无 wlroots，且无成熟
#      的 Wayland 完整桌面可用，自编一套只换来「合成器 + 终端」，收益不抵维护成本。
#   ⑤ mpv 后端：桌面 x11egl + drm 双后端（-Dwayland=disabled），rkmpp 硬解零拷贝
#   ⑥ lightdm 统一显示管理器：autologin-user=<admin> 直接进 UKUI(X11) 会话
#   ⑦ --media-only=1（或 MEDIA_ONLY=1）：桌面/无桌面共用同一份媒体栈源码与补丁，
#      media-only 跳过 UKUI/lightdm/graphical.target/kiosk，
#      只留 libplacebo/mpp/rga/ffmpeg-rockchip(锁 9.1)/mpv + mpv-auto 的 KMS 后端链。
#      libdisplay-info 是 mpv drm VO 硬依赖（解析 EDID），两种模式都编译。
#   ⑧ --media-cache-only=1（或 MEDIA_CACHE_ONLY=1）：只跑媒体栈现编 → 断言 → 回填
#      media-cache Release 后立即退出，供独立工作流 build-media-cache.yml 生产缓存；
#      镜像构建（build-openeuler-desktop.yml / build-openeuler.yml）只消费缓存。
#
# 前置：openEuler aarch64 rootfs、arm runner（chroot 原生编译）、root、网络
# ============================================================================
set -euo pipefail

R="${1:?用法: $0 <rootfs目录> [选项]}"
shift || true

MPV_X11="${MPV_X11:-1}"
ADMIN_USER="${ADMIN_USER:-iot}"
KIOSK="${KIOSK:-0}"
KIOSK_VIDEO="${KIOSK_VIDEO:-}"
MEDIA_ONLY="${MEDIA_ONLY:-0}"
MEDIA_CACHE_ONLY="${MEDIA_CACHE_ONLY:-0}"
for a in "$@"; do
  case "$a" in
    --flavor=*)           : ;;   # 已弃用：桌面环境固定 X11→UKUI，忽略 flavor 参数（兼容旧调用）
    --mpv-x11=*)          MPV_X11="${a#*=}" ;;
    --admin-user=*)       ADMIN_USER="${a#*=}" ;;
    --kiosk=*)            KIOSK="${a#*=}" ;;
    --kiosk-video=*)      KIOSK_VIDEO="${a#*=}" ;;
    --media-only=*)       MEDIA_ONLY="${a#*=}" ;;
    --media-cache-only=*) MEDIA_CACHE_ONLY="${a#*=}" ;;
    *) echo "未知参数: $a" >&2; exit 2 ;;
  esac
done
case "$MEDIA_CACHE_ONLY" in 1|true|yes|on|TRUE) MEDIA_CACHE_ONLY=1 ;; *) MEDIA_CACHE_ONLY=0 ;; esac

# DESKTOP=1 表示烘焙 X11(UKUI) 桌面；media-only 置 0（headless，只留媒体栈）
DESKTOP=1

# media-only：无桌面(headless) 镜像只烘焙媒体栈 + mpv-auto(KMS 直控)，与桌面共用同一份源码和补丁。
# 强制关掉桌面相关开关（DESKTOP/MPV_X11/KIOSK），避免后续 lightdm 段误启用桌面组件。
case "$MEDIA_ONLY" in 1|true|yes|on|TRUE) MEDIA_ONLY=1 ;; *) MEDIA_ONLY=0 ;; esac
if [ "$MEDIA_ONLY" = 1 ]; then
  DESKTOP=0
  MPV_X11=0
  KIOSK=0
  KIOSK_VIDEO=""
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$R/opt/rk-src"                      # 源码树落在 rootfs 内，chroot 编译即用
mkdir -p "$SRC"

log()  { printf '\n\033[1;35m[DESKTOP] %s\033[0m\n' "$*"; }
info() { printf '      %s\n' "$*"; }
warn() { printf '\033[1;33m[DESKTOP-WARN] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[DESKTOP-ERR] %s\033[0m\n' "$*" >&2; exit 1; }

# 规范化 KIOSK 为 1/0（兼容工作流传入的 true/false/yes/on）
case "$KIOSK" in 1|true|yes|on|TRUE) KIOSK=1 ;; *) KIOSK=0 ;; esac

[ "$(id -u)" = 0 ] || die "需要 root（要 chroot + mount）"
[ -d "$R/etc" ] || die "$R 不像 rootfs"
[ "$(uname -m)" = aarch64 ] || die "必须 aarch64（chroot 原生编译），当前 $(uname -m)"
grep -qs '^ID="*openEuler' "$R/etc/os-release" || die "$R/etc/os-release 不是 openEuler"

# ---------------------------------------------------------------------------
# chroot 挂载 + resolv 修复（幂等）
# ---------------------------------------------------------------------------
mountpoint -q "$R/proc" || { mount -t proc proc "$R/proc"; }
mountpoint -q "$R/sys"  || { mount -t sysfs sys "$R/sys"; }
mkdir -p "$R/dev" "$R/dev/pts" "$R/run"
mountpoint -q "$R/dev"     || { mount --bind /dev "$R/dev"; }
mountpoint -q "$R/dev/pts" || { mount --bind /dev/pts "$R/dev/pts"; }

SAVED_RESOLV=""
if [ -e "$R/etc/resolv.conf" ] && [ ! -L "$R/etc/resolv.conf" ]; then
  SAVED_RESOLV="$R/etc/resolv.conf.desktopbak"
  cp -f "$R/etc/resolv.conf" "$SAVED_RESOLV"
fi
rm -f "$R/etc/resolv.conf"
{ echo "# temporary, restored after integrate"; grep -E '^(nameserver|options)' /etc/resolv.conf 2>/dev/null || echo "nameserver 223.5.5.5"; } \
  > "$R/etc/resolv.conf"

cleanup() {
  set +e
  [ -n "$SAVED_RESOLV" ] && [ -f "$SAVED_RESOLV" ] && mv -f "$SAVED_RESOLV" "$R/etc/resolv.conf"
  umount "$R/dev/pts" 2>/dev/null; umount "$R/dev" 2>/dev/null
  umount "$R/sys" 2>/dev/null;     umount "$R/proc" 2>/dev/null
}
trap cleanup EXIT

# chroot 内执行编译/安装命令。
# PKG_CONFIG_PATH 里 /usr/local/share/pkgconfig 必须有：源码编译组件（libplacebo 等）
# 的 .pc 装在这里，漏掉会搜到系统自带的旧版本。
cr() {
  chroot "$R" /usr/bin/env -i \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    PKG_CONFIG_PATH="/usr/local/lib64/pkgconfig:/usr/local/lib/pkgconfig:/usr/local/share/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig" \
    HOME=/root LANG=C.UTF-8 \
    bash -c "$*"
}

# 逐个安装开发库：容忍单个包在源里不存在，避免整笔 dnf 事务因个别坏包名全部中止
# （早期踩坑：libudev-devel/x264-devel 等不存在会让 libinput-devel 等必需包连带装不上）
dnf_install_loose() {
  local p
  for p in "$@"; do
    if cr "$DNFC install $p" >"/tmp/dnf-loose-$p.log" 2>&1; then
      log "dnf ok: $p"
    else
      warn "dnf 未安装(若非必需可忽略): $p"
    fi
  done
}

log "目标系统: $(grep -E '^(PRETTY_NAME)=' "$R/etc/os-release" | cut -d= -f2- | tr -d '\"')"
if [ "$DESKTOP" = 1 ]; then
  log "桌面环境: X11 → UKUI（autologin 用户: $ADMIN_USER）"
else
  log "模式: media-only（无桌面 headless）"
fi

# ---------------------------------------------------------------------------
# 前置：dnf 源修复（必须先于任何 dnf install，桌面与 --media-only 两条路径都走）
#   2026-11-27 CI 第三次网络故障：repomd checksum 不匹配，4 个 calculated
#   sha512 全相同（缓存中毒 + 多镜像校验）。清缓存 + 固定单源 + 主备源自动回退。
# ---------------------------------------------------------------------------
# shellcheck source=lib-dnf-repair.sh
. "$HERE/lib-dnf-repair.sh"
dnf_repair_sources || die "dnf 源修复失败，基础依赖必然装不上，提前中止"

# ---------------------------------------------------------------------------
# 0. 基础依赖（合并：UKUI/lightdm/mesa/X11 编译链/媒体栈编译链）
# ---------------------------------------------------------------------------
log "安装基础依赖（dnf）"
DNFC="dnf -y --setopt=install_weak_deps=False --setopt=timeout=30 --setopt=retries=2"

# 关键构建工具链（必须成功，否则后续 meson/ninja/cmake 缺失无法编译；单独成笔避免被坏包名拖垮整笔事务）
cr "$DNFC install tar xz git curl ca-certificates shadow util-linux hostname findutils \
  meson ninja-build cmake gcc gcc-c++ make nasm yasm pkgconf-pkg-config \
  bison flex gperf" >/tmp/desktop-dnf-tools.log 2>&1 \
  || { tail -30 /tmp/desktop-dnf-tools.log >&2; die "基础构建工具链安装失败（meson/ninja/cmake/bison 缺失），桌面集成中止"; }

# 开发库与运行时：逐个安装、容忍缺失（避免整笔 dnf 因个别包名不存在而全部中止）。
# libudev 头由 systemd-devel 提供。Wayland 合成器栈已移除，不再装 wayland-protocols-devel
# 与 Xwayland（mpv -Dwayland=disabled，桌面走 X11；libxkbcommon 仍留，UKUI/X11 输入需要）。
dnf_install_loose \
  libdrm-devel expat-devel libffi-devel \
  libX11-devel libXext-devel libXrandr-devel libXv-devel libxcb-devel \
  xcb-util-wm-devel xcb-util-renderutil-devel xcb-util-keysyms-devel xcb-util-image-devel xcb-util-cursor-devel \
  libxkbcommon-devel libxkbcommon \
  libinput-devel pixman-devel libxml2-devel cairo-devel pango-devel glib2-devel \
  freetype-devel fontconfig-devel mesa-libGL-devel mesa-libEGL-devel mesa-libgbm-devel \
  libass-devel uchardet-devel lua-devel x264-devel x265-devel libdav1d-devel gnutls-devel \
  alsa-lib-devel libXScrnSaver-devel libXpresent-devel libXfixes-devel \
  systemd-devel hwdata xterm

# 中文字体：最小 rootfs 无任何 :lang=zh 字体（实测 fc-list :lang=zh = 0），
# Kodi/mpv OSD、UKUI 桌面与文件名中文都会显示成方框。
# google-noto-cjk-fonts 覆盖简/繁/日/韩，为 openEuler OE-OS 源稳定包；
# cjkuni-ukai-fonts（楷体）作补充，两者均走 dnf_install_loose 容忍缺包。
log "安装中文字体"
dnf_install_loose google-noto-cjk-fonts cjkuni-ukai-fonts
if cr "fc-list :lang=zh 2>/dev/null | grep -q ."; then
  cr "fc-cache -f >/dev/null 2>&1" || warn "fc-cache 刷新失败（不影响字体文件本身）"
  info "中文字体已装: $(cr 'fc-list :lang=zh 2>/dev/null | wc -l') 款"
else
  warn "中文字体未装上：Kodi/mpv OSD 与桌面中文可能显示方框"
fi

# ---------------------------------------------------------------------------
# 1. git clone（宿主机执行，网络更稳）
# ---------------------------------------------------------------------------
git_clone_retry() {
  local branch="${1:-}"; local dest="$2"; shift 2
  local bflag=""; [ -n "$branch" ] && bflag="-b $branch"
  for url in "$@"; do
    for attempt in 1 2 3 4 5; do
      log "[clone] 尝试 $attempt/5: $url"
      rm -rf "$dest"
      if git clone --depth=1 --recurse-submodules $bflag "$url" "$dest" >"/tmp/clone-$$.log" 2>&1 && [ -d "$dest" ]; then
        log "[clone] 成功: $url"; return 0
      fi
      sleep 8
    done
  done
  die "所有源/重试均失败: $*"
}
# ---- libdisplay-info 源码（始终：mpv 的 drm VO 硬依赖 EDID 解析，桌面/无桌面都要） ----
git_clone_retry ""         "$SRC/libdisplay-info" \
  https://gitlab.freedesktop.org/emersion/libdisplay-info.git https://github.com/emersion/libdisplay-info.git

# ---- 媒体栈源码（始终，桌面 + 无桌面共用） ----
MPV_TAG=v0.41.0
# ffmpeg-rockchip 锁 9.1（libavcodec 63）：与 media_stack_verify() 的 libavcodec 63 断言对齐，
# 跟随默认分支 HEAD 一旦上游改版，产物断言会 die（宁可硬失败不可静默坏镜像）。
FFMPEG_TAG=9.1
git_clone_retry ""         "$SRC/libplacebo" https://github.com/haasn/libplacebo.git
git_clone_retry jellyfin-mpp "$SRC/mpp" https://github.com/nyanmisaka/mpp.git https://gitee.com/nyanmisaka/mpp.git
git_clone_retry jellyfin-rga "$SRC/rkrga" https://github.com/nyanmisaka/rk-mirrors.git https://gitee.com/nyanmisaka/rga.git
git_clone_retry "$FFMPEG_TAG" "$SRC/ffmpeg-rockchip" \
  https://github.com/nyanmisaka/ffmpeg-rockchip.git https://gitee.com/nyanmisaka/ffmpeg-rockchip.git
# 版本校验：-b 分支名不会带 tag，git describe 判不了；直接核对 libavcodec major=63。
FF_MAJ="$(sed -n 's/^#define[[:space:]]*LIBAVCODEC_VERSION_MAJOR[[:space:]]*//p' "$SRC/ffmpeg-rockchip/libavcodec/version_major.h" 2>/dev/null | head -1 | tr -d '[:space:]')"
[ "$FF_MAJ" = "63" ] || die "ffmpeg-rockchip 版本校验失败：期望 libavcodec 63（9.1），实际 ${FF_MAJ:-未找到}（clone 未落在 $FFMPEG_TAG？）"
log "ffmpeg-rockchip 版本校验 OK: tag=$FFMPEG_TAG / libavcodec=$FF_MAJ"
git_clone_retry "$MPV_TAG" "$SRC/mpv" https://github.com/mpv-player/mpv.git

# ---------------------------------------------------------------------------
# 3. 编译 rkmpp 媒体栈（chroot 内；补丁在宿主对源码打）
# ---------------------------------------------------------------------------
# 预编译缓存（本仓库 media-cache Release，由独立工作流 build-media-cache.yml 生产）：
#   6 个组件的编译输入全部可指纹化 —— 各仓 clone 后 HEAD SHA、3 个补丁文件内容、
#   configure/meson 参数串、openEuler 版本、chroot 内 gcc/glibc/libdrm。
#   生产：build-media-cache.yml → build-media-cache.sh → 本脚本 --media-cache-only=1，
#         现编 → 断言 → 打包回填（同一份源码/补丁/工具链，保证键与消费端一致）。
#   消费：镜像构建下载 → sha256 → 解包 → ldconfig → 过 media_stack_verify()；
#         断言不过按投毒处理：删资产。未命中不现编，可选自动触发生产流程并等待重试。
#   开关：MEDIA_CACHE=require(默认，只消费) / off(本地手工直编调试，不回填)；
#         MEDIA_CACHE_AUTO_TRIGGER=1 时未命中自动触发 build-media-cache.yml。
# ---------------------------------------------------------------------------
log "== 编译 rkmpp 媒体栈（libdisplay-info/libplacebo/mpp/rga/ffmpeg-rockchip/mpv）=="
FFMPEG_LIBDIR=/usr/local/lib/ffmpeg-rkmpp

# --- mpv 后端开关（缓存键与编译命令共用同一份参数定义）------
# Wayland 合成器栈已移除，mpv 一律 -Dwayland=disabled；桌面 x11egl + drm 双后端，
# media-only 仅 drm（x11 关，供 mpv-auto 的 KMS 链使用）。
_X11=""
[ "${MPV_X11:-1}" = "1" ] && _X11="-Dx11=enabled -Dgl-x11=enabled -Degl-x11=enabled"
[ "$MEDIA_ONLY" = 1 ] && info "media-only：mpv 仅 drm 后端（x11/wayland 关闭），供 mpv-auto 的 KMS 链使用"

# 编译参数钉成字符串：build 与缓存键同用一份，杜绝「键与实际产物脱节」
FF_CONF="--prefix=/usr/local --libdir=$FFMPEG_LIBDIR --enable-gpl --enable-version3 --enable-nonfree \
--enable-shared --disable-static --enable-libdrm --enable-rkmpp --enable-rkrga \
--extra-cflags='-I/usr/local/include' \
--extra-ldflags='-L/usr/local/lib -L/usr/local/lib64 -Wl,-rpath,$FFMPEG_LIBDIR' \
--disable-doc --disable-debug --disable-ffplay"
# --sysconfdir=/etc：mpv 默认 read /usr/local/etc/mpv/mpv.conf，而配置写在 /etc/mpv/mpv.conf；
# 不指定则整份配置（含 10bit 相关项）从未被读取（rkmpp-deb-scaffold 检测报告 §7.3）。
MPV_CONF="--prefix=/usr/local --sysconfdir=/etc --buildtype=release $_X11 -Ddrm=enabled -Dwayland=disabled \
-Dalsa=enabled -Dgpl=true -Dlibmpv=true -Dlua=disabled"

# --- 源码级门（补丁 + 上游改版拦截）：命中与否都先跑 --------------------------
# 放在查缓存之前有三重意义：① 坏源码/上游改版必须挡在缓存门外，不能靠「键一样」
# 蒙混；② 命中路径的 rootfs 里 /opt/rk-src 会原样进成品镜像，打过补丁的源码才
# 与缓存产物一致；③ 补丁应用只要秒级。
# 【2026-12-30 撤销 ffmpeg 10-bit pitch 补丁】此处曾对 NV15/NV20 把 rkmpp_export_frame 的
#   layer->planes[0].pitch <<= 1，前提是"MPP 的 hor_stride 对 10bit 是像素数"——CM3588(RK3588)
#   实测证伪：MPP 对 3840 宽 NV15 返回 hor_stride=4864（=4800 数据 + 64 对齐），单位本就是字节。
#   再乘 2 反而让 planes[1].offset 与 linesize 全部错位：10bit 零拷贝偏蓝、拷回 imgutils.c
#   断言/段错误（即当年 10bit 蓝屏的根因）。撤销后零拷贝导出帧与软解逐字节一致，保持上游原样。
#   结论实测于 RK3588 vendor 6.1 + MPP ca9b2db9；换 SoC/内核需重验。
# 【2027-01-02 移植 ffmpeg-rkmpp-copy-p010.patch】与 pitch 补丁无关的另一处上游缺口：
#   hwcontext_rkmpp.c 的 transfer_get_formats 只报 sw_format（10bit 即 NV15），而 mpv 0.41
#   的 fmt-conversion 无 AV_PIX_FMT_NV15 映射 → hwdec=rkmpp-copy 对 10bit 拷回协商必失败、
#   静默回落软解（.241 实测 HEVC/VP9/AV1 10bit 全中此坑）。补丁在 sw=NV15 时把 P010 顶到
#   拷回列表首位，并实现 15bpp→16bit 高位对齐解包（样本 <<6，按 map->linesize 跳行尾对齐）。
#   来源：rkmpp-deb-scaffold/patches/ffmpeg-rkmpp-copy-p010.patch（REV 10 起生产启用）。
cd "$SRC/ffmpeg-rockchip" && git apply --check "$HERE/ffmpeg-rkmpp-copy-p010.patch" \
  || die "ffmpeg-rkmpp-copy-p010.patch 应用检查失败（上游已修或代码漂移，需人工核对）"
log "应用 ffmpeg rkmpp 10bit 拷回 P010 补丁"
( cd "$SRC/ffmpeg-rockchip" && git apply "$HERE/ffmpeg-rkmpp-copy-p010.patch" ) \
  || die "ffmpeg-rkmpp-copy-p010.patch 应用失败"
# 【2027-01-02 ffmpeg-rkmpp-hwconfig.patch】修 mpv 对 MPEG-TS HEVC 回退软解：
#   rkmpp_dec_hw_configs 声明了 HW_FRAMES_CTX 但 .hwaccel=NULL，mpv vd_lavc.c 的
#   init_generic_hwaccel() 调 avcodec_get_hw_frames_parameters() 必返 ENOENT
#   （实测日志 hevc_rkmpp: ff_get_format failed: -1 → 4 片 TS HEVC 软解）；
#   去掉 HW_FRAMES_CTX、保留 HW_DEVICE_CTX|INTERNAL 后，mpv 改走 hw_device_ctx 路径，
#   rkmpp 解码器内部自建 hwframe（Kodi DRM-Prime 已证明该路径可用）。
cd "$SRC/ffmpeg-rockchip" && git apply --check "$HERE/ffmpeg-rkmpp-hwconfig.patch" \
  || die "ffmpeg-rkmpp-hwconfig.patch 应用检查失败（上游已修或代码漂移，需人工核对）"
log "应用 ffmpeg rkmpp hwconfig 补丁（去 HW_FRAMES_CTX，修 TS HEVC 软解）"
( cd "$SRC/ffmpeg-rockchip" && git apply "$HERE/ffmpeg-rkmpp-hwconfig.patch" ) \
  || die "ffmpeg-rkmpp-hwconfig.patch 应用失败"

cd "$SRC/mpv" && git checkout "$MPV_TAG" 2>/dev/null
log "应用 rkmpp 后端补丁"
git apply "$HERE/mpp.patch" 2>/tmp/mpv-patch.err || patch -p1 --forward < "$HERE/mpp.patch" 2>>/tmp/mpv-patch.err \
  || die "mpp.patch 应用失败: $(head -5 /tmp/mpv-patch.err)"
log "应用 vd_lavc-rkmpp-drm 补丁"
git apply "$HERE/vd_lavc-rkmpp-drm.patch" 2>/tmp/vd-patch.err || patch -p1 --forward < "$HERE/vd_lavc-rkmpp-drm.patch" 2>>/tmp/vd-patch.err \
  || die "vd_lavc-rkmpp-drm.patch 应用失败: $(head -5 /tmp/vd-patch.err)"

# --- 产物级断言（命中/现编两条路共用，这是缓存可信的地基）--------------------
media_stack_verify() {
  local out plb
  # 取完整 -version：命令非零=ffmpeg 不可执行；libavcodec 版本在库版本行（非首行），
  # 且 ffmpeg 按列对齐成 "libavcodec     63. 24.100"，须用 [[:space:]]+ 匹配。
  out=$(cr "/usr/local/bin/ffmpeg -hide_banner -version 2>/dev/null") || { warn "ffmpeg 不可执行"; return 1; }
  printf '%s\n' "$out" | grep -Eq 'libavcodec[[:space:]]+63\.' \
    || { warn "ffmpeg 产物 libavcodec 非 63（9.1 钉版）：$(printf '%s\n' "$out" | head -1)"; return 1; }
  cr "/usr/local/bin/ffmpeg -hide_banner -buildconf 2>/dev/null | grep -q enable-rkmpp" \
    || { warn "ffmpeg buildconf 里没有 --enable-rkmpp"; return 1; }
  cr "/usr/local/bin/mpv --hwdec=help 2>/dev/null | grep -q rkmpp" \
    || { warn "mpv --hwdec=help 无 rkmpp（补丁未生效或 ffmpeg 头没找到）"; return 1; }
  cr "grep -a -q rkmpp /usr/local/bin/mpv" \
    || { warn "mpv 二进制里没有 rkmpp 字符串（疑似未打补丁的旧产物）"; return 1; }
  cr "pkg-config --exists rockchip_mpp && pkg-config --exists librga && pkg-config --exists libdisplay-info" >/dev/null \
    || { warn "mpp/librga/libdisplay-info 的 pkg-config 不齐（解包不完整？）"; return 1; }
  plb=$(cr "pkg-config --modversion libplacebo" 2>/dev/null) || plb=""
  [ "$(printf '%s\n' 6.338.2 "${plb:-0}" | sort -V | head -1)" = "6.338.2" ] \
    || { warn "libplacebo=${plb:-缺失} < 6.338.2"; return 1; }
  cr "ldconfig -p | grep -q ffmpeg-rkmpp" \
    || { warn "ldconfig 缓存里没有 ffmpeg-rkmpp 目录（99-ffmpeg-rockchip.conf 缺失？）"; return 1; }
  info "媒体栈断言 OK：ffmpeg(Lavc63+rkmpp) / mpv(rkmpp hwdec+串) / mpp+rga+di / placebo=$plb"
  return 0
}

# --- 缓存键 ------------------------------------------------------------------
media_cache_key() {
  local _sha fp
  _sha() { git -C "$SRC/$1" rev-parse HEAD 2>/dev/null || echo NA; }
  fp=$( { printf 'oe=%s\n' "$(grep -E '^VERSION=' "$R/etc/os-release" | head -1)"
          printf 'di=%s\nmpp=%s\nrga=%s\nff=%s\nmpv=%s\nplb=%s\n' \
            "$(_sha libdisplay-info)" "$(_sha mpp)" "$(_sha rkrga)" \
            "$(_sha ffmpeg-rockchip)" "$(_sha mpv)" "$(_sha libplacebo)"
          sha256sum "$HERE/mpp.patch" "$HERE/vd_lavc-rkmpp-drm.patch" \
                    "$HERE/ffmpeg-rkmpp-copy-p010.patch" \
                    "$HERE/ffmpeg-rkmpp-hwconfig.patch" 2>/dev/null
          printf 'ff_conf=%s\nmpv_conf=%s\nmedia_only=%s\ncn_repo=%s\n' \
            "$FF_CONF" "$MPV_CONF" "$MEDIA_ONLY" "${CN_REPO:-1}"
          printf 'gcc=%s\nglibc=%s\nlibdrm=%s\n' \
            "$(cr 'gcc --version | head -1')" "$(cr 'ldd --version | head -1')" "$(cr 'pkg-config --modversion libdrm')"
        } | tee /tmp/media-cache-fingerprint | sha256sum | awk '{print substr($1,1,16)}') || return 1
  [ -n "$fp" ] || return 1
  info "缓存键指纹明细: $(tr '\n' ' ' < /tmp/media-cache-fingerprint)"
  MC_KEY="rkmedia-ff${FFMPEG_TAG}-mpv${MPV_TAG}-${fp}"
  info "媒体栈缓存键: $MC_KEY"
}

media_cache_on() {
  case "${MEDIA_CACHE:-auto}" in off|OFF|0) return 1 ;; esac
  command -v gh    >/dev/null 2>&1 || { info "宿主无 gh：媒体栈缓存不可用（本地直编）"; return 1; }
  command -v zstd  >/dev/null 2>&1 || { info "宿主无 zstd：媒体栈缓存不可用"; return 1; }
  [ -n "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] || { info "无 GH_TOKEN：媒体栈缓存不可用"; return 1; }
  return 0
}

# --- 命中路径：下载 → 校验 → 解包 → 断言 ------------------------------------
media_cache_restore() {
  mkdir -p "$MC_DIR"
  rm -f "$MC_DIR/$MC_KEY.tar.zst" "$MC_DIR/$MC_KEY.tar.zst.sha256"
  if ! gh release download media-cache -R "$MC_REPO" -p "$MC_KEY.tar.zst*" -D "$MC_DIR" \
        >/dev/null 2>"$MC_DIR-dl.err"; then
    info "媒体栈缓存未命中（$(head -c 140 "$MC_DIR-dl.err" | tr -d '\n')）→ 源码编译"
    return 1
  fi
  ( cd "$MC_DIR" && sha256sum -c "$MC_KEY.tar.zst.sha256" ) >/dev/null \
    || { warn "缓存 sha256 校验失败：忽略缓存，回退源码编译"; return 1; }
  zstd -dcq "$MC_DIR/$MC_KEY.tar.zst" | tar -C "$R" -xf - \
    || { warn "缓存解包失败：回退源码编译"; return 1; }
  cr ldconfig
  info "缓存已解包（$(du -h "$MC_DIR/$MC_KEY.tar.zst" | cut -f1)），跑产物断言…"
  if media_stack_verify; then
    log "媒体栈缓存命中：$MC_KEY（跳过 6 个组件编译，省 ~15 分钟）"
    return 0
  fi
  warn "缓存产物未过断言：按投毒处理（删除资产 + 回退源码编译）"
  gh release delete-asset media-cache "$MC_KEY.tar.zst" -R "$MC_REPO" -y >/dev/null 2>&1 || true
  gh release delete-asset media-cache "$MC_KEY.tar.zst.sha256" -R "$MC_REPO" -y >/dev/null 2>&1 || true
  return 1
}

# --- 回填路径：打包段 3 新落盘产物 → 上传 → 剪枝 ------------------------------
media_cache_store() {
  local fl="$MC_DIR/files" n id
  mkdir -p "$MC_DIR"   # refresh 路径不经过 restore，目录可能还没建
  ( cd "$R" && find usr/local etc/ld.so.conf.d \( -type f -o -type l \) -newer "$MC_STAMP" -print0 ) > "$fl" \
    || { warn "缓存打包清单收集失败，跳过回填"; return 0; }
  n=$(tr -cd '\0' < "$fl" | wc -c | tr -d ' ')
  [ "${n:-0}" -gt 20 ] || { warn "媒体栈新产物文件数异常（$n），跳过回填"; return 0; }
  # GNU tar 1.35+ 严格按 POSIX 解析选项：-C 是 positional，--no-recursion 放在 -T 之后会报
  # "options were used after non-option arguments" 并失败（实测 runner 上回填被跳过）。
  # 改为先 cd 进 rootfs，所有选项前置、列表放最后，GNU tar / bsdtar 均兼容。
  ( cd "$R" && tar -cf - --no-recursion --null -T "$fl" ) | zstd -q -T0 -12 -o "$MC_DIR/$MC_KEY.tar.zst" \
    || { warn "缓存打包压缩失败，跳过回填"; return 0; }
  ( cd "$MC_DIR" && sha256sum "$MC_KEY.tar.zst" > "$MC_KEY.tar.zst.sha256" )
  local title="媒体栈预编译缓存（build-media-cache.yml 独立生产）"
  local notes="由独立工作流 .github/workflows/build-media-cache.yml 生产（scripts/build-media-cache.sh → integrate-desktop.sh --media-cache-only=1）。键 = 各组件源码 SHA + 补丁文件内容 + configure/meson 参数 + 工具链指纹 的 sha256 前 16 位；仅构建链自用，非交付物。消费逻辑见 scripts/integrate-desktop.sh（MEDIA_CACHE=require/off，缺失时可由 MEDIA_CACHE_AUTO_TRIGGER=1 自动触发独立生产流程）；断言与现编共用 media_stack_verify()，不过即删。desktop 与 media 两档 profile 各对应一把独立缓存键。"
  # Release 已存在时 create 只会报错，必须再 edit 一次刷新标题与说明（否则文案永远停在首次创建的旧版）
  gh release create media-cache -R "$MC_REPO" --prerelease --title "$title" --notes "$notes" \
    >/dev/null 2>&1 || true
  gh release edit media-cache -R "$MC_REPO" --title "$title" --notes "$notes" \
    >/dev/null 2>&1 || true
  if gh release upload media-cache "$MC_DIR/$MC_KEY.tar.zst" "$MC_DIR/$MC_KEY.tar.zst.sha256" \
       -R "$MC_REPO" --clobber >/dev/null 2>&1; then
    info "媒体栈缓存已回填：media-cache / $MC_KEY（$(du -h "$MC_DIR/$MC_KEY.tar.zst" | cut -f1)，$n 个文件）"
  else
    warn "缓存上传失败（不影响本次产物）"
    return 0
  fi
  # 剪枝：新包替换老包 —— desktop/media 两档 profile 各保留最新 1 份，
  # 因此 tar 与 sha 各按最新 2 份保留（资产 id 单调增，倒序截尾）。
  # 两 profile 并行生产时，后完成者会把先完成者留下的旧资产一并清掉；
  # 单 profile 触发刷新时也不会误删另一 profile 的最新缓存。
  # 注意：GitHub REST 列资产只认 release_id，没有按 tag 的 /assets 端点；
  # 用 releases/tags/media-cache 返回体的 .assets[] 读取（别写 releases/media-cache/assets）。
  for n in .tar.zst .tar.zst.sha256; do
    for id in $(gh api "repos/$MC_REPO/releases/tags/media-cache" \
                  --jq ".assets[] | select(.name | endswith(\"$n\")) | \"\(.id) \(.name)\"" \
                  | sort -rn | awk 'NR>2{print $1}'); do
      gh api -X DELETE "repos/$MC_REPO/releases/assets/$id" >/dev/null 2>&1 || true
    done
  done
  rm -f "$MC_DIR/$MC_KEY.tar.zst" "$MC_DIR/$MC_KEY.tar.zst.sha256"
  return 0
}

# --- 编译函数（现编路径；打包时间戳必须先于第一笔 install）-------------------
MC_REPO="${GITHUB_REPOSITORY:-xiaobao1980/openeuler-rockchip-builds}"
MC_DIR=/tmp/media-cache
MC_STAMP=/tmp/media-cache-stamp
MC_KEY=""
touch "$MC_STAMP"
media_build_stack() {
# 3.0 libdisplay-info（mpv drm VO 硬依赖：meson.build 解析 EDID；桌面/无桌面都编）
( cr "cd /opt/rk-src/libdisplay-info && rm -rf build && meson setup build --prefix=/usr/local --buildtype=release -Doptimization=2 && ninja -C build install && ldconfig" ) \
  || die "libdisplay-info 编译失败"
cr "pkg-config --exists libdisplay-info" || die "libdisplay-info 装完 pkg-config 找不到（mpv drm VO 会失败）"
info "libdisplay-info=$(cr 'pkg-config --modversion libdisplay-info')"

# 3.1 libplacebo（openEuler 无 -devel，源码编；mpv 0.40+ 硬依赖 >=6.338.2）
( cd "$SRC/libplacebo" && LPTAG="$(git tag -l 'v7.*' | sort -V | awk '$0 <= "v7.391.0"' | tail -1)"
  [ -z "$LPTAG" ] && LPTAG="$(git tag -l 'v6.338.2' | head -1)"
  git checkout "$LPTAG" 2>/dev/null; git submodule update --init --recursive 2>/dev/null || true
  cr "cd /opt/rk-src/libplacebo && rm -rf build && meson setup build --prefix=/usr/local --libdir=/usr/local/lib --buildtype=release -Dvulkan=disabled && ninja -C build install && ldconfig" ) \
  || die "libplacebo 编译失败"
cr "echo /usr/local/lib > /etc/ld.so.conf.d/00-rkmpp-stack.conf && ldconfig"
info "libplacebo=$(cr 'pkg-config --modversion libplacebo')"

# 3.2 mpp
( cd "$SRC/mpp" && mkdir -p build && cd build
  cr "cd /opt/rk-src/mpp/build && cmake -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=ON -DBUILD_TEST=OFF .. && make -j$(nproc) && make install && ldconfig" ) \
  || die "mpp 编译失败"
info "MPP=$(cr 'pkg-config --modversion rockchip_mpp')"

# 3.3 rkrga
( cd "$SRC/rkrga"
  cr "cd /opt/rk-src/rkrga && rm -rf build && meson setup build --prefix=/usr/local --libdir=/usr/local/lib --buildtype=release --default-library=shared -Dlibdrm=false -Dlibrga_demo=false && ninja -C build install && ldconfig" ) \
  || die "rkrga 编译失败"
info "RGA=$(cr 'pkg-config --modversion librga')"

# 3.4 ffmpeg-rockchip（隔离到 FFMPEG_LIBDIR；错误 pitch 补丁已撤，10bit 拷回 P010 补丁已打）
( cd "$SRC/ffmpeg-rockchip"
  cr "export PKG_CONFIG_PATH=/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:\$PKG_CONFIG_PATH; \
      cd /opt/rk-src/ffmpeg-rockchip && ./configure $FF_CONF && make -j\$(nproc) && make install" ) \
  || die "ffmpeg-rockchip 编译失败"
cr "echo $FFMPEG_LIBDIR > /etc/ld.so.conf.d/99-ffmpeg-rockchip.conf && ldconfig"
info "ffmpeg=$(cr '/usr/local/bin/ffmpeg -hide_banner -version 2>/dev/null | head -1')"

# 3.5 mpv 编译（桌面：x11egl + drm 双后端，wayland 关；无桌面 media-only：仅 drm）
#     补丁与后端开关（MPV_CONF/_X11）均已上提：补丁在查缓存门前，开关供键与命令共用
( cd "$SRC/mpv"
  cr "export PKG_CONFIG_PATH=$FFMPEG_LIBDIR/pkgconfig:/usr/local/lib/pkgconfig:/usr/local/share/pkgconfig:/usr/local/lib64/pkgconfig:\$PKG_CONFIG_PATH; \
      export LDFLAGS='-Wl,-rpath,/usr/local/lib -Wl,-rpath,/usr/local/lib64'; \
      cd /opt/rk-src/mpv && rm -rf build && meson setup build $MPV_CONF \
      && ninja -C build install && ldconfig" ) \
  || die "mpv 编译失败"
cr "ldconfig"
info "mpv=$(cr '/usr/local/bin/mpv --version 2>/dev/null | head -1')"
}

# --- 未命中时自动触发独立生产流程（可选，消费端 workflow 开 MEDIA_CACHE_AUTO_TRIGGER=1）---
media_cache_trigger_and_wait() {
  local prof oe
  prof=desktop; [ "$MEDIA_ONLY" = 1 ] && prof=media
  if [ "${CN_REPO:-1}" != 1 ]; then
    warn "CN_REPO=${CN_REPO:-1} 与独立流程默认 CN_REPO=1 不同，跳过自动触发（避免反复 miss）"
    return 1
  fi
  # openEuler /etc/os-release 的 VERSION 形如 "24.03 (LTS-SP4)"，
  # 而 build-media-cache.yml 的 oe_version choice 是 "24.03-LTS-SP4"，必须转换后传参
  oe="$(sed -n 's/^VERSION=//p' "$R/etc/os-release" | head -1 | tr -d '"' \
        | sed -E 's/[[:space:]]*\(/-/; s/\)//; s/[[:space:]]+/-/g')"
  case "$oe" in
    24.03-LTS-SP4|24.03-LTS-SP3|24.03-LTS-SP2|24.03-LTS) ;;
    *) warn "oe_version=$oe 不在 build-media-cache.yml 允许列表，跳过自动触发"; return 1 ;;
  esac
  log "媒体栈缓存未命中 → 触发独立生产流程 build-media-cache.yml（profile=$prof, oe=$oe）"
  gh workflow run build-media-cache.yml -R "$MC_REPO" \
      -f oe_version="$oe" -f profile="$prof" >/dev/null \
    || { warn "触发 build-media-cache.yml 失败"; return 1; }
  info "等待 $MC_KEY 出现于 media-cache Release（上限 45 分钟）…"
  for _i in $(seq 1 90); do
    sleep 30
    if gh api "repos/$MC_REPO/releases/tags/media-cache" \
         --jq ".assets[] | select(.name == \"$MC_KEY.tar.zst.sha256\") | .name" 2>/dev/null | grep -q .; then
      info "独立生产流程已回填 $MC_KEY"
      return 0
    fi
  done
  warn "等待媒体栈缓存生产超时"
  return 1
}

# --- 调度：生产端只现编回填；消费端只下载校验 --------------------------------
# 职责拆分（2027-01-02）：
#   生产 build-media-cache.yml → build-media-cache.sh → --media-cache-only=1：
#         强制现编 → media_stack_verify() → media_cache_store → exit 0（不烘焙桌面）。
#   消费 build-openeuler-desktop.yml / build-openeuler.yml：
#         只走 media_cache_restore()；未命中不现编，显式报错或按开关触发生产流程。
#   本地手工直编调试：MEDIA_CACHE=off（不查缓存、也不回填）。
if [ "$MEDIA_CACHE_ONLY" = 1 ]; then
  log "媒体栈缓存生产模式（--media-cache-only）：源码现编 → 断言 → 回填 media-cache"
  media_cache_on || die "生产模式缺少 gh/zstd/GH_TOKEN，无法回填（需在 CI 环境运行 build-media-cache.yml）"
  media_cache_key || die "缓存键计算失败，无法回填"
  media_build_stack
  media_stack_verify || die "媒体栈产物断言未过（生产路径必须过关）"
  info "ffmpeg=$(cr '/usr/local/bin/ffmpeg -hide_banner -version 2>/dev/null | head -1')"
  media_cache_store
  log "媒体栈缓存生产完成：$MC_KEY（退出，不烘焙桌面/音频/udev）"
  exit 0
fi

MC_HIT=0
case "${MEDIA_CACHE:-require}" in
  off|OFF|0)
    log "MEDIA_CACHE=off：跳过缓存，源码直编（本地调试用，不回填）"
    media_build_stack
    media_stack_verify || die "媒体栈产物断言未过（源码现编路径也要过关）"
    ;;
  *)
    if media_cache_on && media_cache_key && media_cache_restore; then
      MC_HIT=1
    elif [ "${MEDIA_CACHE_AUTO_TRIGGER:-0}" = 1 ] && media_cache_on && [ -n "$MC_KEY" ]; then
      if media_cache_trigger_and_wait && media_cache_restore; then
        MC_HIT=1
      fi
    fi
    [ "$MC_HIT" = 1 ] || die "媒体栈缓存未命中（${MC_KEY:-键计算失败}）：请运行 build-media-cache.yml 生成；本地调试可传 MEDIA_CACHE=off 直编"
    ;;
esac

# ---------------------------------------------------------------------------
# 4. 桌面环境：UKUI(X11)
# ---------------------------------------------------------------------------
if [ "$DESKTOP" = 1 ]; then
  log "安装 UKUI 桌面（X11）"
  cr "$DNFC install ukui" >/tmp/desktop-ukui.log 2>&1 \
    || { tail -20 /tmp/desktop-ukui.log >&2; die "UKUI 安装失败"; }
  info "UKUI 已装"
fi

# ---------------------------------------------------------------------------
# 4.5 系统默认语言：中文（zh_CN.UTF-8）
#     字体已在 §0 装（google-noto-cjk-fonts）；这里补 locale 数据并把默认语言写进
#     /etc/locale.conf。chroot 内 localectl 依赖运行态 systemd 不可用，故直接落文件，
#     systemd 开机读取 → UKUI 会话与 TTY 默认中文。media-only(headless) 不设，保持默认。
# ---------------------------------------------------------------------------
if [ "$DESKTOP" = 1 ]; then
  log "设系统默认语言为中文（zh_CN.UTF-8）"
  dnf_install_loose glibc-langpack-zh
  if cr "locale -a 2>/dev/null | grep -qi '^zh_CN\.\(utf8\|UTF-8\)$'"; then
    printf 'LANG=zh_CN.UTF-8\n' > "$R/etc/locale.conf"
    info "已写 /etc/locale.conf: LANG=zh_CN.UTF-8（glibc-langpack-zh 就位）"
  else
    warn "zh_CN.UTF-8 语言数据缺失（glibc-langpack-zh 未装上）：跳过设默认，避免指向不存在的 locale"
  fi
fi

# ---------------------------------------------------------------------------
# 4.6 GPU/桌面首启自检（§3.3 GL 实际后端 + §3.4 UKUI 合成器存活）
#     运行时检查，离线 verify 跑不了（CI 无 Mali GPU），故做成板侧首启 oneshot 服务。
#     只诊断不拦启动：脚本恒 exit 0，unit 再配 SuccessExitStatus 兜底。期望驱动名按
#     SoC 家族注入 unit 的 Environment；eglinfo 靠烘 mesa-utils 提供，缺则自检回退 sysfs。
# ---------------------------------------------------------------------------
if [ "$DESKTOP" = 1 ]; then
  log "预置 GPU/桌面首启自检服务"
  dnf_install_loose mesa-utils   # 提供 eglinfo；缺则自检自动回退 sysfs KMD 绑定判定
  case "${FAMILY:-}" in
    rk3588|rk3588s) _exp_drv=panthor ;;
    rk3528)         _exp_drv=lima ;;
    *)              _exp_drv=panfrost ;;
  esac
  [ -f "$HERE/gpu-desktop-selfcheck.sh" ] || die "缺 scripts/gpu-desktop-selfcheck.sh"
  mkdir -p "$R/usr/sbin" "$R/etc/systemd/system/multi-user.target.wants"
  install -m 0755 "$HERE/gpu-desktop-selfcheck.sh" "$R/usr/sbin/rk-gpu-desktop-selfcheck"
  cat > "$R/etc/systemd/system/rk-gpu-desktop-selfcheck.service" <<UNIT
[Unit]
Description=openEuler RK GPU/桌面首启自检（GL 后端 + UKUI 存活）
After=display-manager.service
Wants=display-manager.service
FailureAction=none
StartLimitIntervalSec=0

[Service]
Type=oneshot
Environment=EXPECTED_GL_DRIVER=$_exp_drv
ExecStart=/usr/sbin/rk-gpu-desktop-selfcheck
TimeoutStartSec=120
StandardOutput=journal
StandardError=journal
SuccessExitStatus=0 1 2 3 4 5 6 7
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
UNIT
  ln -sf ../rk-gpu-desktop-selfcheck.service \
    "$R/etc/systemd/system/multi-user.target.wants/rk-gpu-desktop-selfcheck.service"
  info "已预置 GPU/桌面首启自检（期望 GL 驱动: $_exp_drv）"
fi

# ---------------------------------------------------------------------------
# 5. 显示管理器：lightdm（统一，autologin 到 admin 用户）—— media-only 跳过
# ---------------------------------------------------------------------------
if [ "$MEDIA_ONLY" = 0 ]; then
log "安装并配置 lightdm（autologin -> $ADMIN_USER）"
cr "$DNFC install lightdm" >/tmp/desktop-lightdm.log 2>&1 \
  || { tail -20 /tmp/desktop-lightdm.log >&2; die "lightdm 安装失败"; }

# 桌面环境只保留 X11 → UKUI，默认会话恒为 ukui（kiosk 亦走 UKUI + XDG autostart）
DEF_SESSION=ukui

mkdir -p "$R/etc/lightdm/lightdm.conf.d"
cat > "$R/etc/lightdm/lightdm.conf.d/10-autologin.conf" <<EOF
[Seat:*]
autologin-user=$ADMIN_USER
autologin-user-timeout=0
autologin-session=$DEF_SESSION
user-session=$DEF_SESSION
EOF
info "lightdm autologin -> $ADMIN_USER / session=$DEF_SESSION"
fi

# X11（UKUI）显示配置：modesetting + glamor（走 panfrost GLES）
if [ "$DESKTOP" = 1 ]; then
  mkdir -p "$R/etc/X11/xorg.conf.d"
  cat > "$R/etc/X11/xorg.conf.d/99-rockchip.conf" <<'EOF'
Section "Device"
    Identifier "Rockchip DRM"
    Driver "modesetting"
    Option "AccelMethod" "glamor"
EndSection
EOF
  info "已写 X11 modesetting+glamor 配置"
fi

# ---------------------------------------------------------------------------
# 7. mpv 运行时配置 + mpv-auto（后端链：真判活 + 失败逐级降级）
# ---------------------------------------------------------------------------
log "写 mpv.conf / udev / mpv-auto"
mkdir -p "$R/etc/mpv"
cat > "$R/etc/mpv/mpv.conf" <<'EOF'
# RK35xx RKMPP 硬件加速配置（X11 桌面 / DRM headless 通用）
# 配套：mpv 编译加 --sysconfdir=/etc，本文件才会被读取（SC 检测报告 §7.3）
# 参考：Qoder-CN/Video-hardware-acceleration/mpv-rk35xx.conf（自动探测版）
#      剔除其无效项 wayland-edge-pixels（本版选项名只有 *-pointer/*-touch，且本构建禁用 wayland）
vo=gpu
gpu-api=opengl          # v0.41 默认可能走 Vulkan，panvk 在 RK35xx 不完整（SC 检测报告 §6）
opengl-es=yes           # Mali G610/G52 直接走 GLES，省桌面 GL 兼容层（实测 GLES 3.1、dmabuf 走 GL_OES_EGL_image、性能相当）
hwdec=rkmpp
hwdec-codecs=all
profile=fast            # 4K 流畅的关键，实测删掉必掉帧
vd-lavc-dr=yes
cache=yes
cache-secs=60
demuxer-max-bytes=50M
demuxer-max-back-bytes=25M
audio-buffer=0.2
# 字幕/音轨：优先中文，外挂字幕自动匹配；sub-ass-override=force 统一用播放器样式（忽略 ASS 自带样式）
slang=zh,chi,zho,eng
alang=zh,eng
sub-font-size=35
sub-auto=fuzzy
sub-ass-override=force
# 播放行为
# 注意：不要加 force-window=immediate —— 实测在 X11/GL 下会让 8K 播放严重劣化
# （8K AV1 100M：丢帧 2→194/5s，4K AV1 也有 15 左右劣化），已回退。
reset-on-next-file=pause
save-position-on-quit=yes
# HDR10(PQ)→SDR tone-mapping 是 GPU VO 在 4K@60 掉帧主因：同一片 4K@60 实测
# HEVC HDR10 90M 默认丢 112 → clip 丢 8；AV1 HDR10 50M 默认丢 122 → clip 丢 63。
# SDR 片源不受影响；代价是高光直接裁切、HDR 层次变弱。要保留 HDR 层次优先走
# Kodi GBM DRM-Prime（独立 video plane 直出，4K HDR 106 片实测 0 丢帧）。
tone-mapping=clip
hdr-compute-peak=no
# 10bit(NV15) 硬解由 ffmpeg-rkmpp-copy-p010.patch（拷回 P010）+ 零拷贝 NV15 直出解决；
# 不再全局挂 vf=lavfi=[scale_rkrga=force_yuv=8bit]：该滤镜是无 GPU KMS 直出的兜底，
# RK3576 vendor 6.1 上在 mpv 滤镜图里建立失败（Disabling filter scale_rkrga.00），
# 挂上反而劣化 10bit 播放；需要时走 MPV_AFBC 手动档，不进全局配置。
EOF

cat > "$R/etc/udev/rules.d/99-mpp.rules" <<'EOF'
KERNEL=="mpp_service", MODE="0666"
KERNEL=="rga", MODE="0666"
EOF

cat > "$R/usr/local/bin/mpv-auto" <<'EOF'
#!/usr/bin/env bash
# 显示后端选择链：先按会话挑链，再逐级试；只有 mpv 没能建立显示才降级，出过画面就认定后端无罪。
#
# 覆盖入口：
#   MPV_AUTO_BACKEND=<名>  钉死单后端、不降级（板级对比实测用）
#   MPV_AUTO_CONNECTOR / MPV_AUTO_MODE  覆盖 KMS 输出（默认 HDMI-A-1 / mode 1）
#   MPV_AUTO_STATE=<路径>  记录最终后端，默认 $XDG_RUNTIME_DIR/mpv-auto.backend
#                          （普通用户可写；XDG_RUNTIME_DIR 缺失/不可写时退回 /tmp）
set -u
MPV="$(command -v mpv 2>/dev/null || echo /usr/local/bin/mpv)"
CONN="${MPV_AUTO_CONNECTOR:-HDMI-A-1}"
MODE="${MPV_AUTO_MODE:-1}"
# /run 根目录只有 root 可写，iot 等普通用户播放时写 /run/mpv-auto.backend 必报
# Permission denied，导致后端缓存失效每次都白撞前几级；改用会话私有 runtime 目录。
default_state() {
  local d="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [ -d "$d" ] && [ -w "$d" ]; then
    printf '%s/mpv-auto.backend' "$d"
  else
    printf '%s/mpv-auto-%s.backend' "${TMPDIR:-/tmp}" "$(id -u)"
  fi
}
STATE="${MPV_AUTO_STATE:-$(default_state)}"
LOG="$(mktemp "${TMPDIR:-/tmp}/mpv-auto.XXXXXX")"
trap 'rm -f "$LOG"' EXIT
say() { printf 'mpv-auto: %s\n' "$*" >&2; }

BACKENDS="x11-copy x11-zero x11-soft kms-zero kms-copy kms-rga soft-drm"
spec() {
  case "$1" in
    # X11 会话态（UKUI）：X server 已占 DRM master，只能在会话内选解码路径
    x11-copy)  echo "--gpu-context=x11egl --hwdec=rkmpp-copy" ;;
    x11-zero)  echo "--gpu-context=x11egl --hwdec=rkmpp" ;;
    x11-soft)  echo "--gpu-context=x11egl --hwdec=no" ;;
    # 无桌面/服务态：零拷贝 -> 拷回 -> RGA+KMS 直出 -> 软解
    kms-zero)  echo "--hwdec=rkmpp --vo=gpu --gpu-context=drm --drm-connector=$CONN --drm-mode=$MODE" ;;
    kms-copy)  echo "--hwdec=rkmpp-copy --vo=gpu --gpu-context=drm --drm-connector=$CONN --drm-mode=$MODE" ;;
    kms-rga)   echo "--hwdec=rkmpp-copy --vo=drm --drm-connector=$CONN --drm-mode=$MODE" ;;
    soft-drm)  echo "--hwdec=no --vo=drm --drm-connector=$CONN --drm-mode=$MODE" ;;
    *)         return 1 ;;
  esac
}

for a in "$@"; do
  case "$a" in
    --vo=*|--gpu-context=*) exec "$MPV" "$@" ;;
    --version|--help)       exec "$MPV" "$@" ;;
    --backends)             echo $BACKENDS; exit 0 ;;
  esac
done

chain=()
if [ -n "${DISPLAY:-}" ] && "$MPV" --gpu-context=help 2>/dev/null | grep -q x11egl; then
  chain=(x11-copy x11-zero x11-soft)
fi
if [ ${#chain[@]} -eq 0 ]; then
  if [ -d /dev/dri ]; then chain=(kms-zero kms-copy kms-rga soft-drm); else chain=(soft-drm); fi
fi
if [ -n "${MPV_AUTO_BACKEND:-}" ]; then
  spec "$MPV_AUTO_BACKEND" >/dev/null 2>&1 || { say "未知后端 '$MPV_AUTO_BACKEND'，可用：$BACKENDS"; exit 2; }
  chain=("$MPV_AUTO_BACKEND")
else
  # 上次成功的后端放链首：GPU 起不来的板子不必每次播放都白撞前几级。
  # 只认同一条链内的缓存——会话态与无桌面的后端互斥（合成器占 DRM master），跨链提权会白试。
  prev="$(cat "$STATE" 2>/dev/null || true)"
  in_chain=0
  for c in "${chain[@]}"; do [ "$c" = "$prev" ] && in_chain=1; done
  if [ "$in_chain" -eq 1 ] && [ "${chain[0]}" != "$prev" ]; then
    rest=()
    for c in "${chain[@]}"; do [ "$c" != "$prev" ] && rest+=("$c"); done
    chain=("$prev" "${rest[@]}")
  fi
fi

for b in "${chain[@]}"; do
  say "后端=$b"
  read -r -a opts <<<"$(spec "$b")"
  "$MPV" "${opts[@]}" "$@" 2>&1 | tee -a "$LOG"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$b" > "$STATE" 2>/dev/null || say "状态文件不可写：$STATE（不影响本次播放）"
    exit 0
  fi
  # mpv 打出 "VO: [xxx] WxH ..." 就说明显示后端真建起来了，失败在片源/其它环节
  if grep -qE '^VO: \[' "$LOG"; then
    say "后端 $b 已建立显示，退出码 $rc 与后端无关，不降级"
    exit "$rc"
  fi
  if grep -qiE 'Failed to open|No such file|unrecognized file format' "$LOG"; then
    say "片源打不开，与显示后端无关，不降级"
    exit "$rc"
  fi
  : > "$LOG"
  say "后端 $b 未能建立显示 -> 降级"
done
say "后端链全部失败"
exit 1
EOF
chmod +x "$R/usr/local/bin/mpv-auto"

# mpv 桌面入口
cat > "$R/usr/share/applications/mpv.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Version=1.0
Name=mpv
Name[zh_CN]=mpv 播放器
GenericName=Media Player
Comment=RKMPP hardware-accelerated video player
Exec=/usr/local/bin/mpv --player-operation-mode=pseudo-gui --no-fullscreen --force-window=yes %U
TryExec=/usr/local/bin/mpv
Terminal=false
Categories=AudioVideo;Video;Player;
MimeType=video/mp4;video/x-matroska;video/webm;video/quicktime;video/x-msvideo;video/mp2t;audio/mpeg;audio/flac;
EOF
chmod 644 "$R/usr/share/applications/mpv.desktop"
info "mpv-auto / mpv.conf / udev 已写"

# ---------------------------------------------------------------------------
# 7.6 USB 自动挂载 + audio-switch 音频出口切换（headless/桌面通用系统工具）
#   参考脚本：setup-usb-automount.sh（U 盘/移动硬盘即插即挂 + 开机补挂）、
#             audio-switch.sh（写 /etc/asound.conf 切换 3.5mm/HDMI/SPDIF）。
#   注意：chroot 内 systemctl enable / udevadm 不可靠，故按本仓库惯例直接写
#         udev 规则文件 + 建 multi-user.target.wants 软链，开机由 systemd/udev 自行加载。
#   media-only 与桌面都写：U 盘片源与音频出口在两种模式下都需要。
# ---------------------------------------------------------------------------
log "写 USB 自动挂载 + audio-switch"

# USB 文件系统驱动：exFAT/NTFS 是测试 U 盘常见格式，缺则挂载助手 SKIP
dnf_install_loose ntfs-3g exfatprogs usbutils

# 挂载助手：udev 回调(usb-automount %k $env{ID_FS_TYPE} $env{ID_FS_LABEL}) + 手动补挂(usb-automount sda1)，幂等
cat > "$R/usr/local/bin/usb-automount" <<'USBAUTOEOF'
#!/usr/bin/env bash
# udev 回调：usb-automount <kernel名> <fs类型> <卷标...> 挂载 | usb-automount --remove <kernel名> 卸载
# 手动补挂：usb-automount sda1（开机服务也是逐个分区调它，此时无 fs 类型参数则回退 blkid）
set -u
LOG=/var/log/usb-automount.log
say(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
[ $# -ge 1 ] || exit 0

# systemd 255+ 的 udev worker 有三重限制，RUN 里直接 mount 必失败：
#   ① PrivateMounts=yes → 私有 mnt 命名空间，主系统看不到
#   ② Seccomp_filters=13 + SystemCallErrorNumber=EPERM → mount 被拦，报 permission denied
# 因此规则用 systemd-run 把挂载交给一次性 scope（普通 service 上下文，主命名空间、
# 无 seccomp 限制）。本脚本在 scope 里执行，直接 mount 即可，无需 nsenter。
if [ "$1" = "--remove" ]; then
    dev="/dev/$2"
    mp=$(findmnt -n -o TARGET "$dev" 2>/dev/null | head -1)
    [ -n "$mp" ] && umount -l "$dev" && rmdir "$mp" 2>/dev/null
    say "REMOVE $dev -> ${mp:-未挂载}"
    exit 0
fi

dev="/dev/$1"
# 已挂载则跳过（天然幂等：重复调用直接退出）
findmnt -n "$dev" >/dev/null 2>&1 && exit 0

# ★ 优先使用 udev 事件环境里现成的 ID_FS_TYPE / ID_FS_LABEL。
# 实测（openEuler 6.1.172 + UAS 桥接盘）：在 udev RUN 回调早期调 blkid 会一直拿不到
# 结果，等满 10 秒仍 TIMEOUT；但同一时刻 udevadm info 里 ID_FS_TYPE=exfat 早已就绪。
# 规则用 $env{} 把这两个值传进来，彻底绕开事件早期 blkid 的探测时序问题。
fstype="${2:-}"
label=""
if [ $# -ge 3 ]; then
    shift 2
    label="$*"                      # 卷标含空格时被拆成多个参数，这里拼回
fi

# 手动补挂 / 开机 oneshot 只传设备名：不在 udev 事件上下文，blkid 正常，保留探测+等待
if [ -z "$fstype" ]; then
    WAIT=10
    for i in $(seq 1 $((WAIT*2))); do
        fstype=$(blkid -o value -s TYPE "$dev" 2>/dev/null)
        [ -n "$fstype" ] && break
        sleep 0.5
    done
fi
[ -n "$fstype" ] || { say "TIMEOUT $dev 分区就绪超时"; exit 0; }

if [ -z "$label" ]; then
    label=$(blkid -o value -s LABEL "$dev" 2>/dev/null)
fi
label=$(printf '%s' "$label" | tr -cd '[:alnum:]_-')
mp="/mnt/usb${label:+-$label}"

mkdir -p "$mp"
case "$fstype" in
    ext4|ext3|ext2) mount "$dev" "$mp" ;;
    vfat|fat32)     mount -o iocharset=utf8,uid=1000,gid=1000,umask=022 "$dev" "$mp" ;;
    exfat)          mount -o uid=1000,gid=1000,umask=022 "$dev" "$mp" ;;
    ntfs)           mount -t ntfs-3g -o remove_hiberfile,big_writes,uid=1000,gid=1000,umask=022 "$dev" "$mp" ;;
    *)              say "SKIP $dev 未知文件系统 $fstype"; exit 0 ;;
esac
say "ADD $dev -> $mp ($fstype)"
USBAUTOEOF
chmod +x "$R/usr/local/bin/usb-automount"

cat > "$R/etc/udev/rules.d/99-usb-automount.rules" <<'USBRULEEOF'
# USB 存储自动挂载（integrate-desktop.sh 写入）
# 不能用 ID_BUS=="usb" 单一判定：UASP 桥接盘（JMS583 / ADATA 等 NVMe/SATA→USB 盒）
# 在 openEuler 的 udev 里被 SCSI/ata 层接管，ID_BUS 会是 ata，但它仍有 ID_USB_DRIVER=uas
# 与 ID_USB_TYPE=disk。下面三条 add 规则是「或」关系，任一命中即挂；脚本自身 findmnt 幂等，
# 多条同时命中也只会挂一次。remove 同理。
# ★ add 规则把 udev 已探测好的 $env{ID_FS_TYPE} / $env{ID_FS_LABEL} 直接传给脚本，
#   不在 RUN 里重新 blkid：事件早期 blkid 会拿不到结果（实测 UAS 盘等满 10s 仍 TIMEOUT，
#   而 udev 事件环境里 ID_FS_TYPE 早已就绪）。卷标含空格时由脚本拼回剩余参数。
# ★★ 必须用 systemd-run 包一层：systemd 255 的 udev worker 带 PrivateMounts=yes +
#   seccomp（SystemCallErrorNumber=EPERM），RUN 里直接 mount 报 permission denied，
#   即使 nsenter -t 1 -m 也一样被 seccomp 拦。systemd-run 起的一次性 scope 是普通
#   service 上下文（主命名空间 / 无 mount seccomp 限制），实测挂载成功。
#   --collect 让 scope 结束后自动回收，不留僵尸 unit。
ACTION=="add",    SUBSYSTEM=="block", ENV{ID_FS_TYPE}!="", ENV{ID_BUS}=="usb", \
    RUN+="/usr/bin/systemd-run --collect --unit=usb-mount-%k /usr/local/bin/usb-automount %k $env{ID_FS_TYPE} $env{ID_FS_LABEL}"
ACTION=="add",    SUBSYSTEM=="block", ENV{ID_FS_TYPE}!="", ENV{ID_USB_DRIVER}=="uas", \
    RUN+="/usr/bin/systemd-run --collect --unit=usb-mount-%k /usr/local/bin/usb-automount %k $env{ID_FS_TYPE} $env{ID_FS_LABEL}"
ACTION=="add",    SUBSYSTEM=="block", ENV{ID_FS_TYPE}!="", ENV{ID_USB_TYPE}=="disk", \
    RUN+="/usr/bin/systemd-run --collect --unit=usb-mount-%k /usr/local/bin/usb-automount %k $env{ID_FS_TYPE} $env{ID_FS_LABEL}"
ACTION=="remove", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", \
    RUN+="/usr/bin/systemd-run --collect --unit=usb-umount-%k /usr/local/bin/usb-automount --remove %k"
ACTION=="remove", SUBSYSTEM=="block", ENV{ID_USB_DRIVER}=="uas", \
    RUN+="/usr/bin/systemd-run --collect --unit=usb-umount-%k /usr/local/bin/usb-automount --remove %k"
ACTION=="remove", SUBSYSTEM=="block", ENV{ID_USB_TYPE}=="disk", \
    RUN+="/usr/bin/systemd-run --collect --unit=usb-umount-%k /usr/local/bin/usb-automount --remove %k"
USBRULEEOF

# 开机补挂：udev add 只在"插入瞬间"触发，开机时已插的盘靠这个 oneshot 轮询补挂
cat > "$R/usr/local/bin/usb-automount-boot" <<'USBOOTEOF'
#!/usr/bin/env bash
# 开机轮询未挂载的 USB 分区(sd*)，挂完全部或超时 5 分钟即退出
for round in $(seq 1 60); do
    did_something=0
    for sys in /sys/class/block/sd*; do
        [ -e "$sys/partition" ] || continue          # 只要分区，不要整盘
        k=$(basename "$sys")
        findmnt -n "/dev/$k" >/dev/null 2>&1 && continue
        /usr/local/bin/usb-automount "$k" && did_something=1
    done
    [ "$did_something" = 0 ] && exit 0               # 一轮无待处理项 = 全挂完
    sleep 5
done
echo "$(date '+%F %T') BOOT-TIMEOUT 仍有未挂载 USB 分区" >> /var/log/usb-automount.log
USBOOTEOF
chmod +x "$R/usr/local/bin/usb-automount-boot"

cat > "$R/etc/systemd/system/usb-automount-boot.service" <<'USBSVCEOF'
[Unit]
Description=USB storage auto mount at boot
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/usb-automount-boot

[Install]
WantedBy=multi-user.target
USBSVCEOF
mkdir -p "$R/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/usb-automount-boot.service \
  "$R/etc/systemd/system/multi-user.target.wants/usb-automount-boot.service"

# audio-switch：命令式切换默认音频出口（写 /etc/asound.conf，全部应用跟随）
# 与姊妹仓 armbian-custom-builds 的 common/extensions/audio-friendly-names.sh 同源，
# 参照 docs/cm3588-nas-hdmi-audio-guide.md §7 修三处实测坑：
#   ① 卡名读 /sys/class/sound/cardN/id 而非 /proc/asound/cards 方括号（15 字符卡名会截断带 "]:")
#   ② 按 ID_PATH 关键字探测而非写死卡号（HDMI-IN 是纯采集卡，不能当输出）
#   ③ 标签统一带「3.5mm」字样，和桌面友好命名一致，面板里一眼认得出绿色耳机口
cat > "$R/usr/local/bin/audio-switch" <<'AUDIOSWEOF'
#!/usr/bin/env bash
# audio-switch —— RK35xx 音频出口切换（3.5mm / HDMI-0 / HDMI-1 / DP / S/PDIF）
# 原理：写 /etc/asound.conf 把 alsa "default" 指向目标卡，全部应用跟随；
#       卡号按 ID_PATH 关键字现场探测，卡名取 sysfs id（不写死 0/1/2，不受 15 字符截断影响）；
#       3.5mm 若存在 HT5010 控件（numid=31/3）则自动补路由，其他 codec 自动跳过。
# 用法：
#   sudo audio-switch 3.5|hdmi|hdmi1|dp|spdif   切换（需 root）
#   audio-switch list|status                    查看候选 / 当前出口
#   sudo audio-switch test                      播 3 秒 1kHz 测试音
set -u
CONF=/etc/asound.conf

get_cur() { [ -f "$CONF" ] && grep -o 'hw:[A-Za-z_0-9]*' "$CONF" | head -1 || echo "未配置"; }

card_name() { cat "/sys/class/sound/card$1/id" 2>/dev/null; }

# $1 = ID_PATH 的扩展正则；命中回卡号。udevadm 拿不到时退回 card id
find_card() {
    local c idpath
    for c in /sys/class/sound/card[0-9]*; do
        [ -e "$c" ] || continue
        idpath=$(udevadm info --query=property --path="$c" 2>/dev/null | sed -n 's/^ID_PATH=//p')
        [ -n "$idpath" ] || idpath=$(cat "$c/id" 2>/dev/null)
        if printf '%s' "$idpath" | grep -Eq "$1"; then
            echo "${c##*/card}"
            return 0
        fi
    done
    return 1
}

has_playback() { ls -d "/proc/asound/card$1/pcm"*p >/dev/null 2>&1; }

# 与 rk-audio-names.sh 的 friendly_name 保持同一措辞；3.5mm 字样必须有
label_of() {
    case "$1" in
        *hdmiin*|*hdmirx*|*hdmi-rx*|*hdmi_rx*) echo "HDMI-IN 采集" ;;
        *hdmi0*) echo "HDMI-0" ;;
        *hdmi1*) echo "HDMI-1" ;;
        *it6621*) echo "HDMI(IT6621 桥)" ;;
        *hdmi*) echo "HDMI" ;;
        *dp0*|*dp1*|*dp2*|*usbdp*) echo "DP(USB-C)" ;;
        *edp*) echo "eDP" ;;
        *spdif*) echo "S/PDIF" ;;
        *es7243*|*linein*|*line-in*|*pdm-mic*) echo "线路/麦克风输入" ;;
        *ms4344*) echo "3.5mm(占位无声)" ;;
        *ht5010*) echo "3.5mm 耳机" ;;
        *rt5616*|*es8388*|*es8328*|*es8316*|*es8323*|*wm8960*) echo "3.5mm 耳机/麦克风" ;;
        *rk809*|*rk817*|*rk816*) echo "3.5mm(PMIC codec)" ;;
        *codec*|*headphone*|*audio*) echo "3.5mm 耳机/麦克风" ;;
        *) echo "其它" ;;
    esac
}

idpath_of() {
    local p
    p=$(udevadm info --query=property --path="/sys/class/sound/card$1" 2>/dev/null | sed -n 's/^ID_PATH=//p')
    [ -n "$p" ] && printf '%s' "$p" || cat "/sys/class/sound/card$1/id" 2>/dev/null
}

# HT5010 专属路由：仅当声卡真拿到 numid=31 控件才设置（amixer 声卡不可访问时也可能 rc=0）
fix_ht5010_route() {
    command -v amixer >/dev/null 2>&1 || return 0
    local probe
    probe="$(amixer -c "$1" cget numid=31 2>&1)"
    echo "$probe" | grep -q 'numid=31' || return 0
    amixer -c "$1" cset numid=31 0 >/dev/null 2>&1   # Transmit SDO2 Source = From PATH0
    amixer -c "$1" cset numid=3  0 >/dev/null 2>&1   # SDIx Select = Auto
}

do_switch() {
    local regex="$1" label="$2" num card
    [ "$(id -u)" = 0 ] || { echo "切换需要 root：sudo audio-switch $label"; return 1; }
    num=$(find_card "$regex") || { echo "没找到 $label 声卡，先跑 audio-switch list"; return 1; }
    card=$(card_name "$num")
    [ -n "$card" ] || { echo "读不到 card$num 的卡名"; return 1; }
    if ! has_playback "$num"; then
        echo "$label (card$num: $card) 没有播放设备（纯采集卡），不能当默认出口"
        return 1
    fi
    cat > "$CONF.tmp" << EOF
# 由 audio-switch 生成（$(date '+%F %T')）：默认输出 → $label (card$num: $card)
pcm.!default {
    type plug
    slave.pcm "hw:$card"
}
ctl.!default {
    type hw
    card $card
}
EOF
    mv "$CONF.tmp" "$CONF" || { echo "写 $CONF 失败（需要 root）"; return 1; }
    fix_ht5010_route "$num"
    echo "已切换默认音频出口 → $label (hw:$card / card$num)"
    echo "   当前 $CONF: $(get_cur)"
    echo "   验证：audio-switch status；听音用 audio-switch test 或直接播片"
}

show_list() {
    local c num id
    echo "== 声卡清单（card / 卡名 / 出口 / 播放设备）=="
    for c in /sys/class/sound/card[0-9]*; do
        [ -e "$c" ] || continue
        num=${c##*/card}
        id=$(idpath_of "$num")
        printf "  card%-2s %-18s %-22s %s\n" "$num" "$(card_name "$num")" "$(label_of "$id")" \
            "$(has_playback "$num" && echo 有 || echo 无-纯采集)"
    done
}

case "${1-}" in
    list|ls) show_list ;;
    # hdmi 目标用精确节点名排除 hdmiin-sound（纯采集，POSIX ERE 无负向断言）
    3.5|35|3.5mm|headphone) do_switch 'rt5616|es8388|es8328|es8316|es8323|wm8960|rk809|rk817|rk816|ht5010|codec|headphone' "3.5mm" ;;
    hdmi|hdmi0)             do_switch 'hdmi0|hdmi-sound|hdmi_sound' "HDMI-0" ;;
    hdmi1)                  do_switch 'hdmi1' "HDMI-1" ;;
    it6621|bridge)          do_switch 'it6621' "HDMI(IT6621 桥)" ;;
    dp|dp0|usb-c)           do_switch 'dp0|dp1|dp2|usbdp' "DP(USB-C)" ;;
    spdif|spdif-out)        do_switch 'spdif|iec958|digital' "S/PDIF" ;;
    status)
        show_list
        echo "== 当前 $CONF =="; get_cur
        if command -v amixer >/dev/null 2>&1; then
            num=$(find_card 'rt5616|es8388|ht5010|codec|headphone' || echo 0)
            probe="$(amixer -c "$num" cget numid=31 2>&1)"
            if echo "$probe" | grep -q 'numid=31'; then
                for id in 31 3; do
                    v="$(amixer -c "$num" cget numid=$id 2>/dev/null | grep -o 'values=[0-9]*' | head -1)"
                    echo "   HT5010 numid=$id: ${v:-?}（应为 values=0）"
                done
            else
                echo "   （未检测到 HT5010 控件 或 声卡不可访问）"
            fi
        else
            echo "   （未装 alsa-utils，无法读 HT5010 路由）"
        fi ;;
    test)
        [ "$(id -u)" = 0 ] || { echo "播测试音需要 root：sudo audio-switch test"; exit 1; }
        if command -v mpv >/dev/null 2>&1; then
            mpv --no-config --vo=null --ao=alsa --audio-device=alsa/default \
                --msg-level=ao=no 'av://lavfi:sine=frequency=1000:duration=3' 2>/dev/null \
                && echo "测试音已播 3 秒（1kHz）"
        elif command -v speaker-test >/dev/null 2>&1; then
            speaker-test -c2 -twav -l1 2>/dev/null | tail -1
        else
            echo "无 mpv / speaker-test，无法播测试音（dnf install alsa-utils 后再试）"
        fi ;;
    *)
        echo "用法:"
        echo "  sudo audio-switch 3.5     # 3.5mm 耳机（codec 卡，自动补 HT5010 路由）"
        echo "  sudo audio-switch hdmi    # HDMI-0"
        echo "  sudo audio-switch hdmi1   # HDMI-1"
        echo "  sudo audio-switch dp      # DP / USB-C"
        echo "  sudo audio-switch spdif   # S/PDIF"
        echo "  audio-switch list         # 候选声卡与播放能力"
        echo "  audio-switch status       # 当前默认出口与路由"
        echo "  sudo audio-switch test    # 播 3 秒测试音"
        exit 1 ;;
esac
AUDIOSWEOF
chmod +x "$R/usr/local/bin/audio-switch"
dnf_install_loose alsa-utils

info "USB 自动挂载(udev+开机 service)、audio-switch 已写入 /usr/local/bin"

# ---------------------------------------------------------------------------
# 7.5 kiosk 展示模式（可选）：UKUI(X11) 会话经 XDG autostart 全屏循环播 mpv
# ---------------------------------------------------------------------------
if [ "$KIOSK" = "1" ]; then
  log "启用 kiosk 展示模式（开机自动全屏播 mpv）"

  # kiosk 播放脚本：自动探测视频目录（/home/*/Videos 或 /opt/kiosk），可用 KIOSK_VIDEO 直接指定单个文件
  # 走 mpv-auto：UKUI 会话内 DISPLAY 已就绪，链首命中 x11egl + rkmpp 零拷贝，起不来逐级降级
  cat > "$R/usr/local/bin/kiosk-play.sh" <<'KOEOF'
#!/bin/sh
# kiosk 展示：全屏循环播放视频（rk35xx rkmpp 硬解，X11/UKUI 会话）
# 可用环境变量 KIOSK_VIDEO=<单个文件> 或 KIOSK_DIR=<目录> 覆盖默认探测
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
VIDEO="${KIOSK_VIDEO:-}"
DIR="${KIOSK_DIR:-}"
if [ -z "$DIR" ]; then
  for d in /home/*/Videos /opt/kiosk; do
    [ -d "$d" ] && DIR="$d" && break
  done
fi
if [ -z "$VIDEO" ] && [ -n "$DIR" ]; then
  VIDEO=$(find "$DIR" -maxdepth 2 -iname '*.mp4' 2>/dev/null | head -1)
fi
while true; do
  if [ -n "$VIDEO" ]; then
    /usr/local/bin/mpv-auto --no-terminal --fs --loop=inf --profile=fast \
      --no-border --cursor-autohide=always "$VIDEO"
  fi
  # 无视频时安静等待：每 5 秒重探测目录，直到出现 mp4 再播（不刷日志）
  if [ -z "$VIDEO" ]; then
    [ -z "$DIR" ] && for d in /home/*/Videos /opt/kiosk; do [ -d "$d" ] && DIR="$d" && break; done
    VIDEO=$( [ -n "$DIR" ] && find "$DIR" -maxdepth 2 -iname '*.mp4' 2>/dev/null | head -1 )
  fi
  sleep 5
done
KOEOF
  # 构建期固化指定视频：把 --kiosk-video 值注入脚本（运行时优先于目录探测）
  if [ -n "$KIOSK_VIDEO" ]; then
    sed -i "1a KIOSK_VIDEO='$KIOSK_VIDEO'" "$R/usr/local/bin/kiosk-play.sh"
    info "已固化 KIOSK_VIDEO=$KIOSK_VIDEO 进 kiosk-play.sh"
  fi
  chmod 755 "$R/usr/local/bin/kiosk-play.sh"
  info "kiosk-play.sh 已写（默认探测 /home/*/Videos 或 /opt/kiosk，可用 KIOSK_VIDEO 覆盖）"

  # XDG autostart（UKUI 遵循 freedesktop 自动启动规范）：系统级 + 用户级
  mkdir -p "$R/etc/xdg/autostart"
  cat > "$R/etc/xdg/autostart/kiosk-play.desktop" <<'KOEOF'
[Desktop Entry]
Type=Application
Name=kiosk-play
Comment=Kiosk fullscreen mpv loop (rkmpp)
Exec=/usr/local/bin/kiosk-play.sh
Terminal=false
X-GNOME-Autostart-enabled=true
KOEOF
  chmod 644 "$R/etc/xdg/autostart/kiosk-play.desktop"
  if id -u "$ADMIN_USER" >/dev/null 2>&1 && [ -d "$R/home/$ADMIN_USER" ]; then
    mkdir -p "$R/home/$ADMIN_USER/.config/autostart"
    cp "$R/etc/xdg/autostart/kiosk-play.desktop" "$R/home/$ADMIN_USER/.config/autostart/kiosk-play.desktop"
    cr "chown -R $ADMIN_USER:$ADMIN_USER /home/$ADMIN_USER/.config" 2>/dev/null || true
    info "用户级 autostart 已写 /home/$ADMIN_USER/.config/autostart/kiosk-play.desktop"
  fi
  info "kiosk：UKUI(X11) 会话启动后经 XDG autostart 全屏播放 mpv"
fi

# ---------------------------------------------------------------------------
# 7.6 音频友好命名 + PulseAudio profile 固化（仅桌面镜像）
# 参照姊妹仓 armbian-custom-builds/docs/cm3588-nas-hdmi-audio-guide.md §7，栈换成
# openEuler 的 PulseAudio + UKUI 等价实现：
#   · 友好命名：udev ENV{SOUND_DESCRIPTION} 正是 PA module-udev-detect 读取的属性
#     （Armbian 扩展注释实测确认：PipeWire/WirePlumber 不读它，PA 读它）。
#     开机 oneshot 按 /sys/class/sound/card* 的 ID_PATH 现场枚举生成规则，换板/换内核
#     卡号变化都不受影响；USB 声卡按 VID + ID_MODEL 命名。
#   · profile 固化：rt5616 双工 codec 钉含输出 profile（防插孔检测退化成「仅输入」），
#     HDMI/DP 数字口钉 output:stereo-fallback（防空闲口掉 off），默认设备只纠 dp0 错挂、
#     不抢用户正在用的口。
#   · RT5616 耳机通路初始化：vendor 6.1 下 RT5616 复位后 HPO 输入源开关全 off，
#     PA 默认 sink 已指向 3.5mm、Sink 进 RUNNING 仍完全无声；开机 oneshot 在
#     alsa-restore.service 之后按声卡 id 现算卡号打开 DAC→HPO 通路（2027-01-02
#     在 .241 实测 14 项全应用、左右声道出声）。
#   · UKUI 自带音量 applet，无需 Armbian §7.3 的 XFCE/xfconf 注入；补装 pavucontrol
#     供图形化切换输出。
# ---------------------------------------------------------------------------
if [ "$MEDIA_ONLY" = 0 ]; then
log "音频友好命名 + profile 固化（PulseAudio）"
mkdir -p "$R/usr/local/sbin" "$R/usr/local/bin" "$R/etc/systemd/system/multi-user.target.wants"

cat > "$R/usr/local/sbin/rk-audio-names.sh" <<'AUDIONAMES'
#!/usr/bin/env bash
# rk-audio-names —— 按 ID_PATH 给 RK35xx 声卡起友好名字（由 rk-audio-names.service 调用）
# 生成 /etc/udev/rules.d/90-rk-audio-names.rules：ENV{SOUND_DESCRIPTION} 由
# PulseAudio 的 module-udev-detect 消费，桌面音量面板据此显示中文名。
# 识别不了的声卡原样保留；任何一步失败都只记日志并成功退出，绝不阻断开机。
set -u
UDEV_RULES=/etc/udev/rules.d/90-rk-audio-names.rules
WAIT_CARD=${WAIT_CARD:-15}

log() {
    printf 'rk-audio-names: %s\n' "$*"
    logger -t rk-audio-names -- "$*" 2>/dev/null || true
}

# 关键字 → 友好名，顺序有意义：hdmiin 必须先于 hdmi0/hdmi1/hdmi 命中。
# 3.5mm 字样必须保留（面板里一屏 HDMI/DP 时靠它认出绿色耳机口）。
# 与 audio-switch 的 label_of 措辞一致。
friendly_name() {
    case "$1" in
        *hdmiin*|*hdmirx*|*hdmi-rx*|*hdmi_rx*)          echo "HDMI-IN 音频输入" ;;
        *hdmi0*)                                        echo "HDMI-0 音频输出" ;;
        *hdmi1*)                                        echo "HDMI-1 音频输出" ;;
        *it6621*)                                       echo "HDMI(IT6621 桥) 音频输出" ;;
        *hdmi*)                                         echo "HDMI 音频输出" ;;
        *dp0*|*dp1*|*dp2*|*usbdp*)                      echo "DP(USB-C) 音频输出" ;;
        *edp*)                                          echo "eDP 音频输出" ;;
        *spdif*)                                        echo "S/PDIF 音频输出" ;;
        *es7243*|*linein*|*line-in*|*pdm-mic*)          echo "线路/麦克风输入（采集）" ;;
        *ms4344*)                                       echo "3.5mm 耳机输出（占位无声）" ;;
        *ht5010*)                                       echo "3.5mm 耳机输出" ;;
        *rt5616*|*es8388*|*es8328*|*es8316*|*es8323*|*wm8960*) echo "3.5mm 耳机输出/麦克风输入" ;;
        *rk809*|*rk817*|*rk816*)                        echo "3.5mm 耳机输出/麦克风输入（PMIC codec）" ;;
        *codec*|*headphone*)                            echo "3.5mm 耳机输出/麦克风输入" ;;
        *)                                              echo "" ;;
    esac
}

is_dual_codec() {
    case "$1" in
        *rt5616*|*es8388*|*es8328*|*es8316*|*es8323*|*wm8960*) return 0 ;;
        *rk809*|*rk817*|*rk816*)                     return 0 ;;
        *codec*|*headphone*)                         return 0 ;;
        *)                                           return 1 ;;
    esac
}

# 纯数字输出口（排除 hdmiin 采集卡）
is_digital_out() {
    case "$1" in
        *hdmiin*|*hdmirx*|*hdmi-rx*|*hdmi_rx*) return 1 ;;
        *hdmi*)                                return 0 ;;
        *it6621*)                              return 0 ;;
        *dp0*|*dp1*|*dp2*|*usbdp*|*edp*)       return 0 ;;
        *spdif*)                               return 0 ;;
        *)                                     return 1 ;;
    esac
}

# 声卡由内核注册，可能晚于本服务
for _ in $(seq 1 "$WAIT_CARD"); do
    [ -n "$(ls -d /sys/class/sound/card[0-9]* 2>/dev/null)" ] && break
    sleep 1
done

UDEV_LINES=(); PROFILES=(); found=0
for card in /sys/class/sound/card[0-9]*; do
    [ -e "$card" ] || continue
    props=$(udevadm info --query=property --path="$card" 2>/dev/null)
    idpath=$(printf '%s\n' "$props" | sed -n 's/^ID_PATH=//p' | head -1)
    [ -n "$idpath" ] || continue
    desc=$(friendly_name "$idpath")
    [ -n "$desc" ] || continue
    found=1
    log "  $(basename "$card") ID_PATH=$idpath → $desc"
    UDEV_LINES+=("SUBSYSTEM==\"sound\", ENV{ID_PATH}==\"$idpath\", ENV{SOUND_DESCRIPTION}=\"$desc\"")
    if is_dual_codec "$idpath" || is_digital_out "$idpath"; then
        PROFILES+=("$idpath")
    fi
done

# USB 声卡（扩展坞 DAC / USB 耳机）：PipeWire 与 PA 都按 ID_BUS=usb 识别，
# 用 ID_MODEL 作描述；去掉会破坏 udev 引号结构的字符。
for card in /sys/class/sound/card[0-9]*; do
    [ -e "$card" ] || continue
    props=$(udevadm info --query=property --path="$card" -a 2>/dev/null)
    bus=$(printf '%s\n' "$props" | sed -n 's/^ID_BUS=//p' | head -1)
    [ "$bus" = "usb" ] || continue
    model=$(printf '%s\n' "$props" | sed -n 's/^ID_MODEL=//p' | head -1)
    [ -n "$model" ] || model="USB 音频设备"
    model=$(printf '%s' "$model" | tr -d '"\\\n\r')
    desc="USB 音频：$model"
    idpath=$(printf '%s\n' "$props" | sed -n 's/^ID_PATH=//p' | head -1)
    found=1
    log "  $(basename "$card") USB → $desc"
    [ -n "$idpath" ] && UDEV_LINES+=("SUBSYSTEM==\"sound\", ENV{ID_PATH}==\"$idpath\", ENV{SOUND_DESCRIPTION}=\"$desc\"")
done

if [ "$found" != 1 ]; then
    log "没有识别到可命名的声卡，保持原样"
    exit 0
fi

# profile 固化表：开机时 PulseAudio 还没起，落盘给 rk-audio-fix.sh 读取
if [ ${#PROFILES[@]} -gt 0 ]; then
    printf '%s\n' "${PROFILES[@]}" > /etc/rk-audio-output-profiles.list
    chmod 644 /etc/rk-audio-output-profiles.list
else
    rm -f /etc/rk-audio-output-profiles.list
fi

# 内容一致就不回写：重复开机是 no-op，也不会无谓重载 udev / 重启音频栈
tmp=$(mktemp) || exit 0
{
    echo "# 由 rk-audio-names 生成：RK35xx 声卡友好命名（PulseAudio 读 SOUND_DESCRIPTION）"
    printf '%s\n' "${UDEV_LINES[@]}"
} > "$tmp"
mkdir -p "$(dirname "$UDEV_RULES")"
if [ -f "$UDEV_RULES" ] && cmp -s "$tmp" "$UDEV_RULES"; then
    rm -f "$tmp"
    log "声卡命名无变化"
    exit 0
fi
cat "$tmp" > "$UDEV_RULES" && chmod 644 "$UDEV_RULES"
rm -f "$tmp"
udevadm control --reload 2>/dev/null || true
udevadm trigger --subsystem-match=sound 2>/dev/null || true
log "声卡友好命名已更新（${UDEV_RULES}）"
exit 0
AUDIONAMES
chmod 755 "$R/usr/local/sbin/rk-audio-names.sh"

cat > "$R/etc/systemd/system/rk-audio-names.service" <<'AUDIONAMESUNIT'
[Unit]
Description=Friendly names for RK35xx sound cards (PulseAudio udev rules)
Documentation=https://github.com/xiaobao1980/armbian-custom-builds/blob/main/docs/cm3588-nas-hdmi-audio-guide.md
After=systemd-udev-trigger.service local-fs.target
Before=graphical.target display-manager.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/rk-audio-names.sh
TimeoutStartSec=60
Nice=5

[Install]
WantedBy=multi-user.target
AUDIONAMESUNIT
chmod 644 "$R/etc/systemd/system/rk-audio-names.service"
# chroot 里没有 PID 1，systemctl enable 不可用 → 直接建 wants 软链
ln -sfn "/etc/systemd/system/rk-audio-names.service" \
    "$R/etc/systemd/system/multi-user.target.wants/rk-audio-names.service"

# 会话内纠偏（PulseAudio 起来后才能 pactl）：profile 固化 + dp0 错挂重定向
cat > "$R/usr/local/bin/rk-audio-fix.sh" <<'AUDEOF'
#!/bin/bash
# CM3588/RK35xx 音频默认项纠偏（PulseAudio 版，参照 cm3588-nas-hdmi-audio-guide.md §7.1）
# 1) 按 /etc/rk-audio-output-profiles.list 把 3.5mm 双工 codec 与 HDMI/DP 数字口
#    钉在含输出的 profile，杜绝 rt5616 退化成「仅输入」或数字口掉 off；
# 2) 默认 sink 落在无头的 dp0 时，按 DRM 实际连接重定向到插了线的 HDMI 座。
# 只纠偏、不抢用户正在用的其它口。
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
n=0
while [ ! -S "$XDG_RUNTIME_DIR/pulse/native" ] && [ "$n" -lt 60 ]; do n=$((n+1)); sleep 1; done
[ -S "$XDG_RUNTIME_DIR/pulse/native" ] || exit 0

# 从 pactl list cards short 按 ID_PATH 片段取真实卡名（避免写死卡号）
pa_card_of() {
    # 实测格式：<index>\t<alsa_card.<ID_PATH>>\t<driver>；卡名是第 2 列，末列是驱动名
    pactl list cards short 2>/dev/null | awk -F'\t' -v k="$1" 'index($2,k){print $2; exit}'
}

if [ -f /etc/rk-audio-output-profiles.list ]; then
    while IFS= read -r idpath; do
        [ -n "$idpath" ] || continue
        cname=$(pa_card_of "$idpath") || continue
        [ -n "$cname" ] || continue
        pactl set-card-profile "$cname" output:stereo-fallback 2>/dev/null || true
    done < /etc/rk-audio-output-profiles.list
fi

def="$(pactl info | awk -F': ' '/Default Sink/{print $2}')"

# 3) HDMI 口 ↔ sink 对齐（换线/热插后默认 sink 可能仍指未插线的口 → 无声）：
#    A-1 = platform-hdmi0-sound，A-2 = platform-hdmi1-sound。
#    只纠偏「默认 sink 是数字口（dp0/hdmi0/hdmi1）但当前没接线的 HDMI 口」，
#    用户主动选的 3.5mm（rt5616）不动。
#    EDID 音频能力校验：内核 dw-hdmi-qp 不导出 ELD/Jack，PulseAudio 侧 port
#    availability 恒为 unknown，无法自己判断显示器是否带音频；这里直接读
#    /sys/class/drm/card0-HDMI-A-N/edid，看 CEA-861 扩展块的 Basic Audio 位
#    （flags bit6）或 Audio Data Block（tag=1）。屏明确不支持音频（DVI 转接 /
#    纯显示屏）时不把默认 sink 切到该 HDMI 口；EDID 读不到/无 CEA 块时返回
#    未知，按原逻辑（connected 即可切）保守处理。
edid_has_audio() {
  local f="/sys/class/drm/card0-HDMI-A-$1/edid"
  [ -r "$f" ] || return 2
  local b=() line x
  while read -r line; do
    for x in $line; do b+=("$((16#$x))"); done
  done < <(od -An -tx1 -v "$f" 2>/dev/null)
  [ "${#b[@]}" -ge 128 ] || return 2
  [ "${b[0]}" -eq 0 ] && [ "${b[1]}" -eq 255 ] && [ "${b[7]}" -eq 0 ] || return 2
  local off=128 h tag len i end
  while [ "$off" -lt "${#b[@]}" ]; do
    if [ "${b[$off]}" -eq 2 ]; then
      [ $(( (${b[$((off+3))]} >> 6) & 1 )) -eq 1 ] && return 0
      end=$(( off + b[off+2] )); [ "$end" -gt "${#b[@]}" ] && end=${#b[@]}
      i=$(( off + 4 ))
      while [ "$i" -lt "$end" ]; do
        h=${b[$i]}; tag=$(( (h >> 5) & 7 )); len=$(( h & 31 ))
        [ "$tag" -eq 1 ] && [ "$len" -gt 0 ] && return 0
        i=$(( i + 1 + len ))
      done
    fi
    off=$(( off + 128 ))
  done
  return 1
}

hdmi_sink_for() {
  [ "$(cat "/sys/class/drm/card0-HDMI-A-$1/status" 2>/dev/null)" = connected ] || return 1
  edid_has_audio "$1"; [ $? -eq 1 ] && return 1
  case "$1" in
    1) echo alsa_output.platform-hdmi0-sound.stereo-fallback ;;
    2) echo alsa_output.platform-hdmi1-sound.stereo-fallback ;;
  esac
}
want="$(hdmi_sink_for 1 || true)"
[ -n "$want" ] || want="$(hdmi_sink_for 2 || true)"
if [ -n "$want" ]; then
  case "$def" in
    alsa_output.platform-dp0-sound*|alsa_output.platform-hdmi0-sound*|alsa_output.platform-hdmi1-sound*)
      if [ "$def" != "$want" ]; then
        pactl set-default-sink "$want" 2>/dev/null || true
        logger -t rk-audio-fix "默认 sink $def → $want（按 DRM 实际连接纠正）" 2>/dev/null || true
      fi
      pactl set-sink-mute "$want" 0 2>/dev/null || true
      ;;
  esac
fi
AUDEOF
chmod 755 "$R/usr/local/bin/rk-audio-fix.sh"
mkdir -p "$R/etc/xdg/autostart"
cat > "$R/etc/xdg/autostart/rk-audio-fix.desktop" <<'ADSK'
[Desktop Entry]
Type=Application
Name=RK Audio Fix
Comment=固化 PulseAudio 含输出 profile 与默认出口纠偏（幂等）
Exec=/usr/local/bin/rk-audio-fix.sh
Terminal=false
NoDisplay=true
X-GNOME-Autostart-Phase=Applications
ADSK
chmod 644 "$R/etc/xdg/autostart/rk-audio-fix.desktop"

# RT5616 3.5mm 耳机通路初始化（开机 oneshot，在 alsa-restore 之后补 codec 内部路由）
# 参照姊妹仓 armbian-custom-builds/common/extensions/rt5616-audio-route.sh；
# 只动 amixer 控件名，按 /sys/class/sound/card*/id=realtekrt5616co 现算卡号，
# 没贴 RT5616 的板子自动跳过（不误报成功）；HP Playback Switch 空闲时 off 属 ACP 正常行为。
cat > "$R/usr/local/sbin/rt5616-audio-init.sh" <<'RT5616INIT'
#!/usr/bin/env bash
# rt5616-audio-init —— 打开 RT5616 的 DAC→HPO 通路（由 rt5616-audio-init.service 调用）
# 只动 codec 内部路由与音量，不抢 PCM、不碰 PulseAudio；任何一步失败都只记日志并成功退出。
set -u
CARD_ID_NAME=${CARD_ID_NAME:-realtekrt5616co}
WAIT_CARD=${WAIT_CARD:-15}
CONTROLS=(
    "DAC MIXL INF1 Switch=on"
    "DAC MIXR INF1 Switch=on"
    "Stereo DAC MIXL DAC L1 Switch=on"
    "Stereo DAC MIXR DAC R1 Switch=on"
    "DAC1 Playback Volume=175,175"
    "HPO MIX DAC1 Switch=on"
    "HPO MIX HPVOL Switch=on"
    "HPVOL Playback Switch=on,on"
    "HP Playback Switch=on,on"
    "HP Playback Volume=31,31"
    "OUT MIXL DAC L1 Switch=on"
    "OUT MIXR DAC R1 Switch=on"
    "OUT Playback Switch=on,on"
    "OUT Playback Volume=31,31"
)

log() {
    printf 'rt5616-audio-init: %s\n' "$*"
    logger -t rt5616-audio-init -- "$*" 2>/dev/null || true
}

for _ in $(seq 1 "$WAIT_CARD"); do
    [ -n "$(grep -lx "$CARD_ID_NAME" /sys/class/sound/card[0-9]*/id 2>/dev/null)" ] && break
    sleep 1
done

CARD=""
for c in /sys/class/sound/card[0-9]*; do
    [ "$(cat "$c/id" 2>/dev/null)" = "$CARD_ID_NAME" ] || continue
    CARD=${c##*/card}
    break
done
if [ -z "$CARD" ]; then
    log "没有 $CARD_ID_NAME 声卡（本板没贴 RT5616 或驱动没起来），不做任何事"
    exit 0
fi
log "使用 card$CARD ($CARD_ID_NAME)"

applied=0 skipped=0
for kv in "${CONTROLS[@]}"; do
    name=${kv%%=*}
    value=${kv#*=}
    if ! amixer -c "$CARD" cget name="$name" >/dev/null 2>&1; then
        skipped=$((skipped + 1))
        continue
    fi
    if amixer -c "$CARD" cset name="$name" "$value" >/dev/null 2>&1; then
        applied=$((applied + 1))
    else
        log "  cset 失败：$name=$value（声卡可能被独占）"
        skipped=$((skipped + 1))
    fi
done

hpodac=$(amixer -c "$CARD" cget name='HPO MIX DAC1 Switch' 2>/dev/null | sed -n 's/.*: values=//p')
hpvolmix=$(amixer -c "$CARD" cget name='HPO MIX HPVOL Switch' 2>/dev/null | sed -n 's/.*: values=//p')
if [ "$hpodac" != on ] && [ "$hpvolmix" != on ]; then
    log "警告：HPO 的两个输入源都还是 off（DAC1=$hpodac HPVOL=$hpvolmix），3.5 大概率仍无声"
else
    log "耳机通路已开启（HPO MIX DAC1=$hpodac HPO MIX HPVOL=$hpvolmix；设置 $applied 项、跳过 $skipped 项）"
fi
exit 0
RT5616INIT
chmod 755 "$R/usr/local/sbin/rt5616-audio-init.sh"

cat > "$R/etc/systemd/system/rt5616-audio-init.service" <<'RT5616UNIT'
[Unit]
Description=RT5616 3.5mm headphone route init
After=sound.target local-fs.target alsa-restore.service
Wants=sound.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/rt5616-audio-init.sh
TimeoutStartSec=60
Nice=5

[Install]
WantedBy=multi-user.target
RT5616UNIT
chmod 644 "$R/etc/systemd/system/rt5616-audio-init.service"
ln -sfn "/etc/systemd/system/rt5616-audio-init.service" \
    "$R/etc/systemd/system/multi-user.target.wants/rt5616-audio-init.service"

# UKUI 自带音量 applet；pavucontrol 提供图形化输出设备切换，装不上不阻断构建
dnf_install_loose pavucontrol
info "rk-audio-names.service + rt5616-audio-init.service + rk-audio-fix.sh + autostart 已写（友好命名 + 3.5 通路 + profile 固化）"
fi

# 7.7 双 HDMI 并排扩展布局（X11/UKUI 会话 autostart，幂等 + 热插拔监听）
# CM3588-NAS 双 HDMI 热插时，UKUI 会把后接入屏设为 primary 并放到 y=1080，
# 但 Screen 0 仍停在 1920x1080，副屏落在虚拟屏之外 → 内核 vp0/vp1 都已 enable 却黑屏。
# 两屏都 connected 时显式并排 3840x1080（各 1920x1080）。
# 单屏热插/换口时 Xorg modesetting 不会把 primary 迁到新接入的 output，旧口已 disconnected
# 仍占 CRTC → 新屏无信号（2027-01-02 .241 热换口实测），显式切到唯一 connected 的口 4K60。
if [ "$MEDIA_ONLY" = 0 ]; then
cat > "$R/usr/local/bin/rk-dual-display.sh" <<'DDAEOF'
#!/usr/bin/env bash
# rk-dual-display —— 双 HDMI 并排扩展 + 单屏换口热切（XDG autostart，幂等 + 热插监听）
set -u
command -v xrandr >/dev/null 2>&1 || exit 0
[ -n "${DISPLAY:-}" ] || exit 0

sig() { cat /sys/class/drm/card0-HDMI-A-1/status /sys/class/drm/card0-HDMI-A-2/status 2>/dev/null | tr '\n' ':'; }

apply() {
  local q c1 c2 on off
  q="$(xrandr --query 2>/dev/null)" || return 0
  printf '%s\n' "$q" | grep -qE '^HDMI-1[[:space:]]+connected' && c1=1 || c1=0
  printf '%s\n' "$q" | grep -qE '^HDMI-2[[:space:]]+connected' && c2=1 || c2=0
  if [ "$c1" = 1 ] && [ "$c2" = 1 ]; then
    printf '%s\n' "$q" | grep -qE '^Screen 0: .*current 3840 x 1080' &&
      printf '%s\n' "$q" | grep -qE '^HDMI-1 connected primary 1920x1080\+0\+0' &&
      printf '%s\n' "$q" | grep -qE '^HDMI-2 connected 1920x1080\+1920\+0' && return 0
    xrandr --output HDMI-1 --mode 1920x1080 --pos 0x0 --primary 2>/dev/null || :
    xrandr --output HDMI-2 --mode 1920x1080 --pos 1920x0 2>/dev/null || :
    logger -t rk-dual-display '双 HDMI 并排：HDMI-1 primary +0+0，HDMI-2 +1920+0' 2>/dev/null || :
    return 0
  fi
  # 单屏：只在一个口 connected 时处理；两屏都断直接返回
  if [ "$c1" = 1 ]; then on=HDMI-1; off=HDMI-2
  elif [ "$c2" = 1 ]; then on=HDMI-2; off=HDMI-1
  else return 0; fi
  # 唯一 connected 的口已是 primary → 视为已就绪（尊重用户手动选的分辨率，不反复拉回 4K）
  printf '%s\n' "$q" | grep -qE "^$on connected primary" && return 0
  xrandr --output "$off" --off 2>/dev/null || :
  xrandr --output "$on" --mode 3840x2160 --rate 60 --primary 2>/dev/null ||
    xrandr --output "$on" --auto --primary 2>/dev/null ||
    xrandr --output "$on" --mode 1920x1080 --primary 2>/dev/null || :
  logger -t rk-dual-display "单屏换口：$on 启用 3840x2160@60 primary，$off 关闭" 2>/dev/null || :
}

audio_fix() {
  [ -x /usr/local/bin/rk-audio-fix.sh ] || return 0
  /usr/local/bin/rk-audio-fix.sh >/dev/null 2>&1 || :
}

# 会话启动兜底：Xorg 新会话在 4K 屏上默认选 30Hz，若用户没有手动改过（还是 30Hz 默认值）
# 就抬到 60Hz；已经是 50/59.94/60 等其它刷新率时不动（尊重手动/内容选择）。
ensure_60hz() {
  local q on mode rate
  q="$(xrandr --query 2>/dev/null)" || return 0
  on="$(printf '%s\n' "$q" | awk '/ connected primary /{print $1; exit}')"
  [ -n "$on" ] || return 0
  read -r mode rate < <(printf '%s\n' "$q" | awk -v o="$on" '$1==o{f=1;next} f&&/^[^ ]/{exit} f&&/\*/{for(i=1;i<=NF;i++) if($i ~ /\*/){x=$i; gsub(/[*+]/,"",x); print $1, x; exit}}')
  [ -n "${mode:-}" ] || return 0
  case "$rate" in
    30|30.*)
      # 注意：只给 --rate 60 不带 --mode 时 xrandr 会返回成功但不切（实测），必须带 --mode
      xrandr --output "$on" --mode "$mode" --rate 60 --primary 2>/dev/null &&
        logger -t rk-dual-display "会话默认 30Hz → 抬到 60Hz：$on ($mode)" 2>/dev/null || : ;;
  esac
}

apply
audio_fix
ensure_60hz
# 轻量热插监听（单实例，每 3 秒比对 connector 状态签名，变化时延迟 2s 重排 + 复置音频；
# 另每 ~21 秒幂等兜底一次，防 DRM 已更新而 X 侧 query 晚一步导致漏判）
(
  LOCK="${XDG_RUNTIME_DIR:-/tmp}/rk-dual-display.lock"
  exec 9>"$LOCK" 2>/dev/null || exit 0
  flock -n 9 || exit 0
  last="$(sig)"
  n=0
  while sleep 3; do
    now="$(sig)"
    if [ "$now" != "$last" ]; then
      last="$now"
      sleep 2
      apply
      audio_fix
      n=0
      continue
    fi
    n=$((n + 1))
    if [ "$n" -ge 7 ]; then n=0; apply; fi
  done
) </dev/null >/dev/null 2>&1 &
DDAEOF
chmod 755 "$R/usr/local/bin/rk-dual-display.sh"
mkdir -p "$R/etc/xdg/autostart"
cat > "$R/etc/xdg/autostart/rk-dual-display.desktop" <<'DDD'
[Desktop Entry]
Type=Application
Name=RK Dual Display
Comment=双 HDMI 并排扩展布局（幂等 + 热插监听）
Exec=/usr/local/bin/rk-dual-display.sh
Terminal=false
NoDisplay=true
X-GNOME-Autostart-Phase=Applications
DDD
chmod 644 "$R/etc/xdg/autostart/rk-dual-display.desktop"
info "rk-dual-display.sh + autostart 已写（双 HDMI 并排 3840x1080 + 单屏换口自动切 4K60 + 热插监听）"
fi

# ---------------------------------------------------------------------------
# 8. 设为图形界面默认启动 + 启用 lightdm —— media-only 跳过（headless 保持 multi-user.target）
# ---------------------------------------------------------------------------
if [ "$MEDIA_ONLY" = 0 ]; then
log "设置 graphical.target 默认 + 启用 lightdm"
# default.target -> graphical.target（chroot 内 systemctl set-default 不可靠，直接建软链）
ln -sf /usr/lib/systemd/system/graphical.target "$R/etc/systemd/system/default.target" 2>/dev/null || true
mkdir -p "$R/etc/systemd/system/graphical.target.wants"
if [ -f "$R/usr/lib/systemd/system/lightdm.service" ]; then
  ln -sf /usr/lib/systemd/system/lightdm.service "$R/etc/systemd/system/graphical.target.wants/lightdm.service"
  info "lightdm.service 已启用（graphical.target）"
else
  warn "找不到 lightdm.service，未启用显示管理器"
fi
fi

# ---------------------------------------------------------------------------
# 9. 清理
# ---------------------------------------------------------------------------
log "清理 dnf 缓存"
cr "dnf clean all" >/dev/null 2>&1 || true
rm -rf "$R/var/cache/dnf"/* "$R/var/cache/yum"/* 2>/dev/null || true
rm -rf "$R/tmp"/* 2>/dev/null || true

info "集成后 rootfs: $(du -sh "$R" | cut -f1)"
if [ "$MEDIA_ONLY" = 1 ]; then
  log "无桌面媒体栈集成完成（media-only）"
  info "模式: headless / mpv 后端: drm / 播放器入口: /usr/local/bin/mpv-auto（KMS 直控 + rkmpp）"
  info "ffmpeg-rockchip: $FFMPEG_TAG (libavcodec $FF_MAJ) / mpv: $MPV_TAG / 10bit 拷回 P010 补丁 + 零拷贝（无 pitch 补丁）"
else
  log "桌面集成安装完成"
  _KIOSK_TAG=""
  [ "$KIOSK" = "1" ] && _KIOSK_TAG=" / kiosk=开"
  info "桌面环境: X11 → UKUI / autologin: $ADMIN_USER / 会话: ${DEF_SESSION:-无}$_KIOSK_TAG"
  info "mpv 后端: x11egl + drm（rkmpp 硬解，wayland 已移除）"
  info "ffmpeg-rockchip: $FFMPEG_TAG (libavcodec $FF_MAJ) / mpv: $MPV_TAG / 10bit 拷回 P010 补丁 + 零拷贝（无 pitch 补丁）"
fi
