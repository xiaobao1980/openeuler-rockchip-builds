#!/usr/bin/env bash
# ============================================================================
# 集成安装：Mesa(panfrost) 用户态 GPU 驱动 + GBM/EGL 后端烘焙进「离线 rootfs」
#
# 背景（2026-11-17 板端 .102 实测）：
#   - 内核层 OK：vendor 内核自带 panfrost.ko（CONFIG_DRM_PANFROST=m），已自动加载，
#     renderD130 即 Mali-G52 渲染节点 —— 问题从来不在内核。
#   - 用户态缺口：openEuler 24.03 SP4 仓库的 mesa 24.0.3-6 **编译时未启用 panfrost**，
#     mesa-dri-drivers 里只有 swrast/kms_swrast，全盘找不到 panfrost_dri.so
#     → mpv --vo=gpu 初始化 GPU 上下文失败，桌面 GL 只能软渲染。
#   - 正解（真机已验证：GL_RENDERER='Mali-G52 r1 (Panfrost)'，4K60 稳定）：
#     自编 Mesa（gallium=panfrost，llvm=disabled），装 /usr/local，
#     靠 LIBGL_DRIVERS_PATH 让系统 libGL/libEGL/libgbm 加载 *_dri.so。
#
# ----------------------------------------------------------------------------
# 版本门：Mesa 用户态必须跟 SoC 的 GPU 架构匹配（2026-12-01 逐 tag 源码取证）
#
#   Bifrost（rk3566/3568/3562/3528 = Mali-G52，rk3576 = Mali-G52 MC3）走 panfrost
#   的 Job Manager 路径，mesa-24.0.3 已在板端 .102 实测 → 沿用，不做无谓升级。
#
#   Valhall/CSF（rk3588/3588s = Mali-G610）必须由 panthor 内核驱动 + CSF 前端接管。
#   Mesa 里没有独立的 panthor gallium 驱动（src/gallium/drivers 下只有 panfrost），
#   CSF 前端在 src/gallium/drivers/panfrost/pan_csf.c：
#     mesa-24.0.3  该文件不存在（404）→ 只有 swrast，桌面纯软渲染
#     mesa-24.1.7  37,705 字节 / 38 处 panthor 引用；targets/dri/target.c 里
#                  #if defined(GALLIUM_PANFROST) 同时 DEFINE_LOADER_DRM_ENTRYPOINT(panfrost) 和 (panthor)
#     mesa-24.2.8 起改成 targets/dril/meson.build 一行
#                  [with_gallium_panfrost, ['panfrost_dri.so', 'panthor_dri.so']]
#                  —— 只开 gallium=panfrost 就会同时装出 panthor_dri.so（libdril_dri.so 的符号链接）
#   所以 panthor 用户态的硬门槛是 **Mesa >= 24.1**，本脚本对 rk3588/rk3588s 取
#   mesa-25.0.7（与板卡那份 Armbian 同代，pan_csf.c 已增长到 54,460 字节）。
#
#   编译期不需要新 libdrm：panthor 的 UAPI 头 Mesa 自带（include/drm-uapi/panthor_drm.h，
#   25.0.7 = 29,420 字节），且 pan_csf.c 一律走裸 drmIoctl(DRM_IOCTL_PANTHOR_*)，
#   不调用 libdrm 的 panthor 包装函数。openEuler 24.03-LTS-SP4 仓库实测：
#   libdrm 2.4.124 / meson 1.5.2 / ninja 1.11.1 / python3-mako 1.3.5 —— 全部够用，
#   25.0.7 用到的 -D 选项（gallium-drivers/llvm/glx/platforms/egl/gbm/opengl/gles1/
#   gles2/glvnd/libunwind/lmsensors/valgrind）在 25.0.7 的 meson_options.txt 里都还在。
#
#   但 25.0.7 多了一个**配置期硬依赖 PyYAML**（meson.build:957-963 直接
#   `import yaml` 失败即 error）；24.0.3 的同一处只 import mako。所以 toolchain
#   清单里必须带 python3-pyyaml（SP4 update 仓有 python3-pyyaml / python3-yaml 两个名）。
#   2026-12-02 CI 首次踩到：meson 报 "PyYAML required to build mesa" 后整个 mesa 步骤退出。
#
#   同一天 CI 第二次踩到的另一个 25.x 差异：`swrast` 在 25.0.7 里只是
#   softpipe,llvmpipe 的别名，会把 llvmpipe 一并打开 → 与 -Dllvm=disabled 冲突报错。
#   25.x 必须传 `softpipe`（产物名仍是 swrast_dri.so），24.0.3 传 `swrast`。
#   25.0.7 的 [with_gallium_panfrost, ['panfrost_dri.so', 'panthor_dri.so']] 也在
#   CI 里得到实证：rk3588 只开 panfrost 就同时出 panthor_dri.so。
# ----------------------------------------------------------------------------

# 与 integrate-iot.sh / integrate-desktop.sh 同接口：
#   sudo bash integrate-mesa.sh <rootfs目录>
#   由 build-image.sh 在 chroot 已挂载的前提下调用（INTEGRATE=mesa）；
#   本脚本自身再做幂等挂载 + resolv 修复，独立跑也行。
#
# 前置：openEuler aarch64 rootfs、arm runner（chroot 原生编译）、root、网络。
#
# 产物：
#   /usr/local/lib64/dri/panfrost_dri.so   GPU 硬件 GL（Mali-G52 MC3 / Bifrost）
#   /usr/local/lib64/dri/panthor_dri.so    仅 Mesa >= 24.1：RK3588 的 Mali-G610 / CSF
#   /usr/local/lib64/dri/swrast_dri.so     软渲染兜底（softpipe，无 llvm 依赖）
#   /usr/local/lib64/libGL|libEGL|libgbm|libgallium ...
#   /etc/environment + /etc/profile.d/mesa-panfrost.sh   预置 LIBGL_DRIVERS_PATH
#   /etc/ld.so.conf.d/000-mesa-local.conf                /usr/local 运行库入链接搜索路径
# ============================================================================
set -euo pipefail

R="${1:?用法: $0 <rootfs目录>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# FAMILY 由 build-image.sh 注入（board-resolve.sh 的 SoC 家族）；手工单跑时可自行 export。
FAMILY="${FAMILY:-}"

# 日志/退出函数必须先于下面的版本门定义：set -e 下「die: 未找到命令」会让脚本以 127
# 退出，报错信息全丢，只剩一条看不懂的失败
log()  { printf '\n\033[1;35m[MESA] %s\033[0m\n' "$*"; }
info() { printf '      %s\n' "$*"; }
warn() { printf '\033[1;33m[MESA-WARN] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[MESA-ERR] %s\033[0m\n' "$*" >&2; exit 1; }

# 版本比较只用整数，别引外部工具：mesa-24.10 这类两位数 minor 用字符串比较会判错
panthor_capable() {
  local v="${1#mesa-}" M m
  M="${v%%.*}"; v="${v#*.}"; m="${v%%.*}"
  case "$M$m" in *[!0-9]*) return 2 ;; esac
  [ "$M" -gt 24 ] || { [ "$M" -eq 24 ] && [ "$m" -ge 1 ]; }
}

# 显式 MESA_TAG 优先（回归验证/临时回退用），否则按 SoC 家族选
if [ -z "${MESA_TAG:-}" ]; then
  case "$FAMILY" in
    rk3588|rk3588s) MESA_TAG="mesa-25.0.7" ;;   # 需要 panthor 用户态
    *)              MESA_TAG="mesa-24.0.3" ;;   # Bifrost：板端已实测的组合
  esac
fi

PANTHOR_WANT=0
case "$FAMILY" in rk3588|rk3588s) PANTHOR_WANT=1 ;; esac
# 3588 上配一个不带 CSF 前端的 Mesa = 桌面纯软渲染，与其静默出厂不如当场失败
if [ "$PANTHOR_WANT" = 1 ]; then
  if ! panthor_capable "$MESA_TAG"; then
    die "FAMILY=$FAMILY 需要 panthor 用户态，但 MESA_TAG=$MESA_TAG 不带 CSF 前端（早于 mesa-24.1 或版本号无法判定；24.0.3 没有 src/gallium/drivers/panfrost/pan_csf.c，装不出 panthor_dri.so）。用 mesa-25.0.7 或更高的 mesa-<maj.min>。"
  fi
elif [ "$FAMILY" = "" ]; then
  warn "未注入 FAMILY：按 Bifrost 处理（$MESA_TAG）。RK3588 必须让 build-image.sh 传 FAMILY=rk3588*，否则不会有 panthor_dri.so"
fi

# gallium 驱动清单按 SoC 的 GPU 架构选（compatible 逐块 dtb 实测自卡上 boot 分区）：
#   arm,mali-bifrost     → panfrost  3566/3568/3576/3562（Mali-G52/G31/G57）
#   arm,mali-valhall-csf → panfrost  3588/3588s —— 同一个驱动带 CSF 前端，
#                          24.2+ 的 targets/dril 会把 panthor_dri.so 一起装出来
#   arm,mali-450         → lima      3528（Mali-450 MP2，比 Bifrost 早一代，panfrost 不认；
#                          vendor 内核带 lima.ko，缺 lima_dri.so 就永远只有 swrast）
#
# 软渲染那一项的名字必须跟 Mesa 版本匹配（2026-12-02 CI 实测）：
#   24.0.3：choices 里只有 'swrast'，它就是软渲染驱动名 → 传 swrast（板端实测组合）。
#   25.0.7：'swrast' 降级成 'softpipe,llvmpipe' 的别名（meson.build:177-180），
#           而 meson.build:191 因此把 with_gallium_llvmpipe 也打开，
#           于是 -Dllvm=disabled 时 meson.build:1845 直接
#           error("llvmpipe requires LLVM and is enabled, but LLVM is disabled")。
#           改传 'softpipe' 即可：meson.build:211 是
#           with_gallium_swrast = with_gallium_softpipe or with_gallium_llvmpipe，
#           而 targets/dril/meson.build:106 用它决定产物名 —— 出来的还是 swrast_dri.so，
#           所以下面的 DRI_EXPECT 两种版本都写 swrast，别改成 softpipe。
swr_name() { # $1=MESA_TAG → 该版本应传的软件渲染驱动名
  local v="${1#mesa-}" M m
  M="${v%%.*}"; v="${v#*.}"; m="${v%%.*}"
  case "$M$m" in *[!0-9]*) echo swrast; return ;; esac   # 判不了就沿用旧写法，别自作主张
  if [ "$M" -gt 24 ] || { [ "$M" -eq 24 ] && [ "$m" -ge 2 ]; }; then echo softpipe; else echo swrast; fi
}
_SWR="$(swr_name "$MESA_TAG")"
GALLIUM="${GALLIUM:-panfrost,$_SWR}"
DRI_EXPECT=(panfrost swrast)
case "$FAMILY" in
  rk3528) GALLIUM="lima,$_SWR"; DRI_EXPECT=(lima swrast) ;;
esac
info "软渲染驱动名: $_SWR（Mesa $MESA_TAG；产物统一是 swrast_dri.so）"

SRC="$R/opt/rk-src"
mkdir -p "$SRC"

[ "$(id -u)" = 0 ] || die "需要 root（要 chroot + mount）"
[ -d "$R/etc" ] || die "$R 不像 rootfs"
[ "$(uname -m)" = aarch64 ] || die "必须 aarch64（chroot 原生编译），当前 $(uname -m)"
grep -qs '^ID="*openEuler' "$R/etc/os-release" || die "$R/etc/os-release 不是 openEuler"

# ---------------------------------------------------------------------------
# chroot 挂载 + resolv 修复（幂等，与 integrate-desktop.sh 同款）
# ---------------------------------------------------------------------------
mountpoint -q "$R/proc" || { mount -t proc proc "$R/proc"; }
mountpoint -q "$R/sys"  || { mount -t sysfs sys "$R/sys"; }
mkdir -p "$R/dev" "$R/dev/pts" "$R/run"
mountpoint -q "$R/dev"     || { mount --bind /dev "$R/dev"; }
mountpoint -q "$R/dev/pts" || { mount --bind /dev/pts "$R/dev/pts"; }

SAVED_RESOLV=""
if [ -e "$R/etc/resolv.conf" ] && [ ! -L "$R/etc/resolv.conf" ]; then
  SAVED_RESOLV="$R/etc/resolv.conf.mesabak"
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

# chroot 内执行命令（与 integrate-desktop.sh 同款：PKG_CONFIG_PATH 覆盖 /usr/local 三处）
cr() {
  chroot "$R" /usr/bin/env -i \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    PKG_CONFIG_PATH="/usr/local/lib64/pkgconfig:/usr/local/lib/pkgconfig:/usr/local/share/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig" \
    HOME=/root LANG=C.UTF-8 \
    bash -c "$*"
}

# 逐个安装，容忍单包缺失（教训：个别坏包名会让整笔 dnf 事务全部回滚）
dnf_install_loose() {
  local p
  for p in "$@"; do
    if cr "dnf -y --setopt=install_weak_deps=False --setopt=timeout=30 --setopt=retries=2 install $p" \
        >"/tmp/dnf-mesa-$p.log" 2>&1; then
      log "dnf ok: $p"
    else
      warn "dnf 未安装(若非必需可忽略): $p"
    fi
  done
}

log "目标系统: $(grep -E '^(PRETTY_NAME)=' "$R/etc/os-release" | cut -d= -f2- | tr -d '"')"
log "SoC 家族: ${FAMILY:-未注入} → gallium=$GALLIUM$([ "$PANTHOR_WANT" = 1 ] && echo '（含 panthor/CSF 入口）')"
log "Mesa 版本: $MESA_TAG（llvm=disabled）"

# ---------------------------------------------------------------------------
# 0. dnf 源修复（必须先于任何 dnf install）
#    2026-11-27 CI 第三次网络故障：repomd checksum 不匹配，4 个 calculated
#    sha512 全相同（缓存中毒 + 多镜像校验）。--retry 无效，必须清缓存 + 固定单源。
# ---------------------------------------------------------------------------
# shellcheck source=lib-dnf-repair.sh
. "$HERE/lib-dnf-repair.sh"
dnf_repair_sources || die "dnf 源修复失败，构建依赖必然装不上，提前中止"

# ---------------------------------------------------------------------------
# 1. 构建依赖（工具链必须齐，缺一项直接死，别拖到 meson 才爆）
# ---------------------------------------------------------------------------
log "安装构建依赖（dnf）"
# python3-pyyaml：25.0.7 的 meson.build:963 硬性 import yaml（24.0.3 只要 mako）——
# RK3588 走 25.0.7，漏装就是在 meson 配置期爆 "PyYAML required to build mesa"。
cr "dnf -y --setopt=install_weak_deps=False --setopt=timeout=30 --setopt=retries=2 install \
  meson ninja-build gcc gcc-c++ make bison flex pkgconf-pkg-config \
  python3 python3-mako python3-pyyaml" >/tmp/mesa-dnf-tools.log 2>&1 \
  || { tail -30 /tmp/mesa-dnf-tools.log >&2; die "Mesa 构建工具链安装失败（meson/ninja/python3-mako/python3-pyyaml 缺失）"; }

# 开发库：逐个装、容忍缺失。llvm 故意不装（panfrost/swrast(softpipe) 都不需要）。
dnf_install_loose \
  expat-devel zlib-devel libdrm-devel \
  wayland-devel wayland-protocols-devel \
  libX11-devel libxcb-devel libXext-devel libXfixes-devel \
  libXrandr-devel libXxf86vm-devel libxshmfence-devel

_LDRM=$(cr 'pkg-config --modversion libdrm' 2>/dev/null | tail -1 || echo '?')
_MSN=$(cr 'meson --version' 2>/dev/null | tail -1 || echo '?')
# 顶层 meson.build 里 _drm_ver 三个 tag（24.1.7/24.2.8/25.0.7）都是 2.4.109，
# SP4 rootfs 实测 2.4.119（2026-12-02 CI）；panthor 的 UAPI 头由 Mesa 自带，libdrm 不是瓶颈。
info "libdrm(系统): ${_LDRM}（Mesa 侧门槛 2.4.109；panthor 走裸 ioctl + Mesa 自带 drm-uapi 头）"
info "meson: ${_MSN}（Mesa 25.x 需 >= 1.0；SP4 everything 仓 1.5.2、update 仓给到 1.11.1）"
# 配置期硬依赖：meson 在跑任何 probe 之前就把 mako/yaml 缺失误报成「libdrm 版本不足」
# 那类含糊错误，所以这里显式 import 一次（yaml 仅 25.0.7+ 需要）
cr 'python3 -c "import mako, yaml"' \
  || die "chroot 内 python3 缺 mako 或 yaml（python3-mako / python3-pyyaml 未装上）—— Mesa 25.x 的 meson.build 会直接 error 退出"
# X11 头是 glx=dri + platforms=x11 的硬依赖，缺失时 meson 报得含糊，这里提前拦下
cr 'pkg-config --exists x11 && pkg-config --exists xcb && pkg-config --exists xcb-dri3 && pkg-config --exists xrandr' \
  || die "X11/XCB 开发头缺失（libX11-devel/libxcb-devel/libXrandr-devel 未装上），meson 无法配置 glx=dri"

# ---------------------------------------------------------------------------
# 2. 源码（宿主机 clone，网络稳；-b 直接落地钉死标签，杜绝误编 master）
# ---------------------------------------------------------------------------
git_clone_retry() {
  local branch="${1:-}"; local dest="$2"; shift 2
  local bflag=""; [ -n "$branch" ] && bflag="-b $branch"
  for url in "$@"; do
    for attempt in 1 2 3 4 5; do
      log "[clone] 尝试 $attempt/5: $url"
      rm -rf "$dest"
      if git clone --depth=1 $bflag "$url" "$dest" >"/tmp/clone-mesa-$$.log" 2>&1 && [ -d "$dest" ]; then
        log "[clone] 成功: $url"; return 0
      fi
      sleep 8
    done
  done
  die "所有源/重试均失败: $*"
}
assert_src_tag() {
  local d="$1" want="$2" got
  got="$(git -C "$d" describe --tags --exact-match 2>/dev/null || true)"
  [ "$got" = "$want" ] || die "源码版本校验失败：$d 期望 $want，实际 ${got:-无标签/HEAD}（浅克隆未落在标签会误编 master，铁律）"
}

git_clone_retry "$MESA_TAG" "$SRC/mesa-src" \
  https://gitlab.freedesktop.org/mesa/mesa.git \
  https://github.com/Mesa3D/mesa.git
assert_src_tag "$SRC/mesa-src" "$MESA_TAG"

# ---------------------------------------------------------------------------
# 3. 编译安装（chroot 内，prefix=/usr/local）
#    gallium 只选 panfrost + swrast（softpipe 兜底），llvm 关闭 —— 两者都不需要 llvm；
#    EGL/GBM 全开，glx=dri（UKUI/Xwayland 需要），平台 x11+wayland。
# ---------------------------------------------------------------------------
log "== 编译 Mesa（panfrost 用户态 + GBM/EGL 后端）=="
( cr "cd /opt/rk-src/mesa-src && rm -rf build && meson setup build --prefix=/usr/local \
    -Dgallium-drivers=$GALLIUM \
    -Dvulkan-drivers= -Dllvm=disabled \
    -Dglx=dri -Dplatforms=x11,wayland \
    -Degl=enabled -Dgbm=enabled \
    -Dopengl=true -Dgles1=disabled -Dgles2=enabled \
    -Dglvnd=false \
    -Dlibunwind=disabled -Dlmsensors=disabled -Dvalgrind=disabled \
    --buildtype=release -Doptimization=2 \
    && ninja -C build install && ldconfig" ) \
  || die "Mesa 编译失败（查上方 meson 输出：常见为缺 python3-mako/python3-pyyaml、缺 X11 开发头、libdrm 版本不足）"

# ---------------------------------------------------------------------------
# 4. 产物断言（编译"成功"但驱动没出来 = 白干，当场拦下）
#    Mesa 24.2+ 走 dril megadriver：dri/ 下只有一个 libdril_dri.so，各驱动名是它的
#    符号链接（卡上那份就是 panthor_dri.so -> libdril_dri.so）；24.0.3/24.1.x 则是
#    每驱动一个实体 .so。两种形态都用 -e 判存在，别用 -f（软链目标在 chroot 视角外
#    也可能被判假），也别信文件 size。
# ---------------------------------------------------------------------------
DRI="$R/usr/local/lib64/dri"
for _d in "${DRI_EXPECT[@]}"; do
  [ -e "$DRI/${_d}_dri.so" ] || die "${_d}_dri.so 未产出（-Dgallium-drivers=$GALLIUM 没生效？）"
  info "${_d}_dri.so: $(ls -l "$DRI/${_d}_dri.so" | sed "s|$R||")"
done

if [ "$PANTHOR_WANT" = 1 ]; then
  [ -e "$DRI/panthor_dri.so" ] || die \
    "panthor_dri.so 未产出：$MESA_TAG 没能开出 CSF 入口，RK3588 的 GPU 只剩 swrast（桌面纯软渲染）。查 src/gallium/targets/dril/meson.build 是否含 panthor_dri.so"
  # CSF 前端的真正分水岭是这一个源文件（24.0.3 没有、24.1.7 起才有）—— 直接查树，
  # 比在产物里找符号可靠：25.0.7 的 dril_target.c:591-592 把 panfrost/panthor 的
  # loader 入口**无条件** DEFINE 出来，入口符号在不在，跟 CSF 前端有没有编进去无关。
  [ -f "$SRC/mesa-src/src/gallium/drivers/panfrost/pan_csf.c" ] || die \
    "源码树里没有 src/gallium/drivers/panfrost/pan_csf.c —— $MESA_TAG 不带 CSF 前端，panthor_dri.so 只是空入口"
  # loader 入口仍要核一次：libgbm/libEGL 按 DRM 驱动名 dlopen panthor_dri.so 之后
  # dlsym("__driDriverGetExtensions_panthor")。
  # 不在 chroot 里 readelf：openEuler minimal rootfs 默认不带 binutils，readelf 缺失
  # → 空输出 → 计 0，把好产物误判成「入口没编进去」（上一版还叠加了 strip 失败把宿主机
  # 绝对路径塞给 chroot 的问题）。动态符号名在 .dynstr 里是明文，宿主机 grep -a 即可，
  # 实测与 readelf 对同一符号命中数一致。
  _tgt=$(readlink -f "$DRI/panthor_dri.so")
  [ -f "$_tgt" ] || die "panthor_dri.so 指向的文件不存在：$_tgt"
  _sym=$(grep -a -c '__driDriverGetExtensions_panthor' "$_tgt" 2>/dev/null || echo 0)
  _sym=${_sym//[!0-9]/}; _sym=${_sym:-0}
  [ "${_sym:-0}" -ge 1 ] || die \
    "megadriver（$_tgt）里没有 __driDriverGetExtensions_panthor 符号 —— panthor 驱动名打不开用户态入口"
  info "panthor OK：pan_csf.c 在树 + $_tgt（loader 入口 x$_sym）"
fi

# ---------------------------------------------------------------------------
# 5. 运行环境预置
#    5a. /usr/local 运行库入 ld 搜索路径（000- 前缀确保排在发行版条目之前）
#    5b. LIBGL_DRIVERS_PATH 三处预置：
#        /etc/environment      —— PAM 登录会话（SSH / lightdm 均经 pam_env 读入）
#        /etc/profile.d/*.sh   —— 交互式登录 shell
#        有了这两处，mpv / labwc / UKUI / Xwayland 无需手工 export 即可加载 panfrost
# ---------------------------------------------------------------------------
mkdir -p "$R/etc/ld.so.conf.d"
cat > "$R/etc/ld.so.conf.d/000-mesa-local.conf" <<'EOF'
# 自编 Mesa(panfrost) 运行库（integrate-mesa.sh 烘焙）；DRI 驱动搜索走 LIBGL_DRIVERS_PATH
/usr/local/lib64
/usr/local/lib
EOF
chroot "$R" ldconfig
info "ld.so.conf.d/000-mesa-local.conf 已写入并 ldconfig"

grep -qs 'LIBGL_DRIVERS_PATH=' "$R/etc/environment" || \
  printf '\n# Mesa panfrost：让 libGL/libEGL/libgbm 找到 /usr/local/lib64/dri 下的 panfrost_dri.so\nLIBGL_DRIVERS_PATH=/usr/local/lib64/dri:/usr/lib64/dri\n' >> "$R/etc/environment"
[ -f "$R/etc/environment" ] && info "/etc/environment 已含 LIBGL_DRIVERS_PATH"

cat > "$R/etc/profile.d/mesa-panfrost.sh" <<'EOF'
# Mesa panfrost 用户态驱动搜索路径（构建期烘焙，见 scripts/integrate-mesa.sh）
export LIBGL_DRIVERS_PATH=/usr/local/lib64/dri:/usr/lib64/dri
EOF
chmod 644 "$R/etc/profile.d/mesa-panfrost.sh"
info "/etc/profile.d/mesa-panfrost.sh 已写入"

log "完成：Mesa $MESA_TAG（panfrost + GBM/EGL）已烘焙进 $R"
