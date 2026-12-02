#!/usr/bin/env bash
# ============================================================================
# 把 openEuler 的 dnf 源换成国内镜像（板上直接跑 / 对 rootfs 离线改 / 构建期烘焙）
#
# 为什么需要它：出厂镜像自带的 repo 指向 license.coscl.org.cn / repo.openeuler.org，
# 板子在网口 link up 的情况下实测 30s 连不上（integrate-iot.sh 的 EPOL 选源逻辑
# 就是为这个坑写的）。构建期同理：chroot 里的 dnf 用的就是 rootfs 自带那份 repo，
# 换源既能加速构建，也让烧出去的镜像开箱即可 dnf。
#
# 用法：
#   板上：              sudo ./switch-cn-repo.sh
#   给 rootfs 离线改：   ./switch-cn-repo.sh /path/to/rootfs --soft
#   撤销：              sudo ./switch-cn-repo.sh --restore
#
# 选项：
#   --base=https://mirrors.aliyun.com/openeuler
#                               指定源前缀（默认按候选顺序实测取第一个可达的）
#   --host=mirrors.aliyun.com   只给主机名，等价于 --base=https://<host>/openeuler
#   --version=openEuler-24.03-LTS-SP4
#                               指定发行版目录名（默认从现有 repo 反推，推不到再读
#                               /etc/os-release；换 SP 不用改脚本）
#   --arch=aarch64              目标架构（默认按 rootfs 内 ELF 判，判不到才用 uname -m）
#   --keep-others               不把原有 .repo 挪走（默认禁用并备份，避免死源拖慢 dnf）
#   --gpgcheck=auto|1|0         默认 auto：rootfs 里有 openEuler 公钥就开校验，没有就 0
#   --sections=OS,update,everything,EPOL   要写入的仓（EPOL 路径是 EPOL/main/<arch>）
#   --check=lightdm,xorg-x11-server        本机模式下换完逐个报告是否可见
#   --no-apply                  只探测+打印将要写入的内容，不落盘
#   --soft                      候选全部不可达时只告警退出 0（构建链用，别把能过的构建弄挂）
#   --restore                   从最近一次备份目录还原并删除生成的源
#
# 三个实测结论固化在里面，别改回去：
#   ① EPOL 的层级是 <base>/<ver>/EPOL/main/<arch>，和 OS/update/everything 不同；
#      lightdm 只在 EPOL，漏掉等于没换源。
#   ② 各站点的路径前缀不统一：mirrors.* 系带 /openeuler，license.coscl.org.cn 带
#      /repository —— 所以候选是「完整前缀」而不是主机名，并额外把镜像自带 repo
#      里的前缀反推出来当兜底候选。
#   ③ 2026-11-27 实测 aliyun/ustc/tuna/nju 四站的 openEuler-24.03-LTS-SP4
#      OS/update/everything/EPOL 全部 200。
# ============================================================================
set -euo pipefail

ROOT=""
BASE=""
VER=""
ARCH=""
KEEP_OTHERS=0
GPGCHECK=auto
SECTIONS="OS,update,everything,EPOL"
CHECK="lightdm,xorg-x11-server,ukui-greeter"
APPLY=1
RESTORE=0
SOFT=0

# 候选源前缀：国内站优先，官方 CDN 兜底；镜像自带 repo 的前缀会追加到最后
CANDIDATES="https://mirrors.aliyun.com/openeuler \
https://mirrors.ustc.edu.cn/openeuler \
https://mirrors.tuna.tsinghua.edu.cn/openeuler \
https://mirror.nju.edu.cn/openeuler \
https://repo.openeuler.org \
https://repo.openeuler.openatom.cn \
https://dl-cdn.openeuler.openatom.cn"

log() { printf '\033[1;36m[REPO]\033[0m %s\n' "$*"; }
info() { printf '       %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

for a in "$@"; do
  case "$a" in
    --root=*)      ROOT="${a#*=}" ;;
    --base=*)      BASE="${a#*=}" ;;
    --host=*)      BASE="https://${a#*=}/openeuler" ;;
    --version=*)   VER="${a#*=}" ;;
    --arch=*)      ARCH="${a#*=}" ;;
    --keep-others) KEEP_OTHERS=1 ;;
    --gpgcheck=*)  GPGCHECK="${a#*=}" ;;
    --sections=*)  SECTIONS="${a#*=}" ;;
    --check=*)     CHECK="${a#*=}" ;;
    --no-apply)    APPLY=0 ;;
    --soft)        SOFT=1 ;;
    --restore)     RESTORE=1 ;;
    -h|--help)     sed -n '2,45p' "$0"; exit 0 ;;
    --*)           die "未知选项：$a" ;;
    *)             ROOT="$a" ;;
  esac
done
[ -n "$ROOT" ] || ROOT=""
RD="${ROOT}/etc/yum.repos.d"
[ -d "$RD" ] || die "找不到 repo 目录：$RD（板上用 $0，离线改镜像传 rootfs 路径）"

# ---------------------------------------------------------------------------
# 还原
# ---------------------------------------------------------------------------
if [ "$RESTORE" = "1" ]; then
  # 取「最早」那次备份：重跑换源时后续备份里可能已无原始 .repo（都变成 .disabled 了）
  bak=$(ls -1d "${ROOT}"/etc/yum.repos.d.bak-* 2>/dev/null | sort | head -1 || true)
  [ -n "$bak" ] || die "没有备份目录可还原（${ROOT}/etc/yum.repos.d.bak-* 不存在）"
  rm -f "$RD/openEuler-cn.repo"
  n=0
  for f in "$bak"/*.repo; do
    [ -e "$f" ] || continue
    mv "$f" "$RD/"
    n=$((n+1))
    log "还原 $(basename "$f")"
  done
  # 清掉历次重跑留下的禁用副本
  for f in "$RD"/*.repo.disabled; do
    [ -e "$f" ] || continue
    rm -f "$f"
  done
  [ "$n" -gt 0 ] || warn "备份目录里没有 .repo 可还原，仅删除了生成的国内源"
  log "已从 $bak 还原；执行 dnf clean all 生效"
  exit 0
fi

# ---------------------------------------------------------------------------
# 1) 目标架构：离线改 rootfs 时必须按 rootfs 里的 ELF 判，不能拿宿主机的 uname
#    （写错架构的站点探测照样 200，属于静默错）
# ---------------------------------------------------------------------------
detect_arch() {
  local f m
  for f in "$ROOT/usr/bin/bash" "$ROOT/bin/bash" "$ROOT/usr/bin/dnf" "$ROOT/sbin/init"; do
    [ -f "$f" ] || continue
    m=$(od -An -tu1 -j18 -N1 "$f" 2>/dev/null | tr -d ' ')   # ELF e_machine（小端）
    case "$m" in
      183) echo aarch64; return ;;   # EM_AARCH64
      62)  echo x86_64; return ;;    # EM_X86_64
    esac
  done
  echo ""
}

[ -n "$ARCH" ] || ARCH=$(detect_arch)
[ -n "$ARCH" ] || ARCH=$(uname -m 2>/dev/null || echo aarch64)
info "架构 = $ARCH"

# ---------------------------------------------------------------------------
# 2) 发行版目录名：优先从现有 repo 反推（不硬编码，换 SP 不用改脚本）
# ---------------------------------------------------------------------------
if [ -z "$VER" ]; then
  VER=$(grep -hoE 'openEuler-[0-9]+(\.[0-9]+)*-LTS(-SP[0-9]+)?' "$RD"/*.repo 2>/dev/null | head -1 || true)
  [ -n "$VER" ] && info "版本号取自现有 repo: $VER"
fi
if [ -z "$VER" ] && [ -f "${ROOT}/etc/os-release" ]; then
  # PRETTY_NAME="openEuler 24.03 (LTS-SP4)"  ->  openEuler-24.03-LTS-SP4
  VER=$(sed -n 's/.*openEuler \([0-9][0-9.]*\) (\(LTS\(-SP[0-9]*\)\?\)).*/openEuler-\1-\2/p' \
        "${ROOT}/etc/os-release" | head -1)
  [ -n "$VER" ] && info "版本号取自 /etc/os-release: $VER"
fi
[ -n "$VER" ] || die "推不出 openEuler 版本目录名，请用 --version=openEuler-24.03-LTS-SP4 指定"

# ---------------------------------------------------------------------------
# 3) 选可达源（关键是「实测」：写死一个不通的站等于把源换死）
# ---------------------------------------------------------------------------
sec_url() { # $1=仓名 $2=源前缀；EPOL 的层级和其它仓不同
  case "$1" in
    EPOL) echo "$2/$VER/EPOL/main/$ARCH" ;;
    *)    echo "$2/$VER/$1/$ARCH" ;;
  esac
}

probe() {
  curl -fsS -o /dev/null --max-time "${REPO_PROBE_TIMEOUT:-15}" "$1/repodata/repomd.xml" 2>/dev/null
}

# 把镜像自带 repo 的 baseurl 前缀反推出来（覆盖 license.coscl.org.cn/repository 这类
# 非 /openeuler 布局），作为最后的兜底候选
auto_base=$(grep -hoE 'baseurl=https?://[^ ]+/openEuler-' "$RD"/*.repo 2>/dev/null \
            | head -1 | sed -e 's#^baseurl=##' -e 's#openEuler-$##' || true)

if [ -n "$BASE" ]; then
  log "使用指定源 $BASE"
  probe "$(sec_url "${SECTIONS%%,*}" "$BASE")" \
    || { [ "$SOFT" = "1" ] && { warn "指定源不可达，按 --soft 保持原样"; exit 0; }
         die "指定源不可达：$BASE"; }
else
  log "探测源可达性（版本 $VER，架构 $ARCH）"
  for cand in $CANDIDATES $auto_base; do
    [ -n "$cand" ] || continue
    if probe "$(sec_url "${SECTIONS%%,*}" "$cand")"; then
      BASE="$cand"
      info "  可达: $BASE"
      break
    fi
    info "  不可达: $cand"
  done
  [ -n "$BASE" ] || { [ "$SOFT" = "1" ] && { warn "候选源全部不可达，按 --soft 保持原样"; exit 0; }
                      die "候选源全部不可达 —— 先确认能出网（DNS/网关/代理）"; }
fi

# ---------------------------------------------------------------------------
# 4) 组文件
# ---------------------------------------------------------------------------
GPG_KEY=""
case "$GPGCHECK" in
  auto|1)
    for k in RPM-GPG-Openeuler RPM-GPG-key RPM-GPG-Openeuler-embedded; do
      [ -f "${ROOT}/etc/pki/rpm-gpg/$k" ] && { GPG_KEY="file:///etc/pki/rpm-gpg/$k"; break; }
    done
    if [ -z "$GPG_KEY" ]; then
      [ "$GPGCHECK" = "1" ] && warn "rootfs 里没有 openEuler GPG 公钥，退回 gpgcheck=0"
      GPGCHECK=0
    else
      GPGCHECK=1
    fi
    ;;
  0) ;;
  *) die "--gpgcheck 只接受 auto/1/0" ;;
esac

out="# 由 openeuler-rockchip-builds/scripts/switch-cn-repo.sh 生成
# 源：$BASE · 版本：$VER · 架构：$ARCH · 生成时间：$(date '+%F %T')
# 撤销：switch-cn-repo.sh --restore"
IFS=',' read -r -a secs <<<"$SECTIONS"
for s in "${secs[@]}"; do
  u=$(sec_url "$s" "$BASE")
  probe "$u" || { warn "跳过不可达的仓：$s"; continue; }
  out="$out

[$s]
name=$VER $s
baseurl=$u/
enabled=1
gpgcheck=$GPGCHECK"
  [ -n "$GPG_KEY" ] && out="$out
gpgkey=$GPG_KEY"
  out="$out
skip_if_unavailable=1
timeout=20
retries=1"
  info "写入 $s -> $u/"
done

if [ "$APPLY" = "0" ]; then
  log "--no-apply，以下内容未落盘："
  printf '%s\n' "$out"
  exit 0
fi

# ---------------------------------------------------------------------------
# 5) 备份 + 落盘
# ---------------------------------------------------------------------------
bak="${ROOT}/etc/yum.repos.d.bak-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$bak"
if [ "$KEEP_OTHERS" = "0" ]; then
  moved=0
  for f in "$RD"/*.repo; do
    [ -e "$f" ] || continue
    case "$(basename "$f")" in openEuler-cn.repo) continue ;; esac
    cp -a "$f" "$bak/" && mv "$f" "${f%.repo}.repo.disabled" && moved=$((moved+1))
  done
  info "原有 repo 已禁用 $moved 个，副本在 $bak"
else
  for f in "$RD"/*.repo; do
    [ -e "$f" ] || continue
    cp -a "$f" "$bak/"
  done
  info "保留原有 repo，副本在 $bak"
fi
printf '%s\n' "$out" > "$RD/openEuler-cn.repo"
log "已写入 $RD/openEuler-cn.repo"

# ---------------------------------------------------------------------------
# 6) 自检：只在「本机且 rootfs 就是本机」时跑 dnf，离线改镜像时交给构建/首启
# ---------------------------------------------------------------------------
if [ -z "$ROOT" ] && command -v dnf >/dev/null 2>&1; then
  log "刷新元数据"
  dnf clean all >/dev/null 2>&1 || true
  if dnf -y makecache >/tmp/switch-cn-repo-makecache.log 2>&1; then
    info "makecache 成功"
  else
    warn "makecache 失败，见 /tmp/switch-cn-repo-makecache.log（可能这个站没同步该仓）"
  fi
  log "关键包可见性"
  IFS=',' read -r -a want <<<"$CHECK"
  for p in "${want[@]}"; do
    if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
      info "  OK   $p"
    else
      info "  缺失 $p"
    fi
  done
else
  log "离线模式：未执行 dnf，落盘即完成（chroot 内 dnf makecache 可验证）"
fi

log "完成。源 $BASE · $VER · $ARCH；回滚：$0 --restore"
