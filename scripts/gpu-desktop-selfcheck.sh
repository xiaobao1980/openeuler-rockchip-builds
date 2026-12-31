#!/usr/bin/env bash
# ============================================================================
# GPU / 桌面首启自检 —— openEuler RK35xx 桌面镜像
#   §3.3 GL 实际后端是否走硬件驱动（非静默回落 swrast）
#   §3.4 UKUI 合成器（ukui-kwin_x11）开机后是否存活
#
# 设计：只诊断、不拦启动。结果同时写 journal（stdout）与 /dev/console（串口），
# 恒 exit 0；unit 侧再配 SuccessExitStatus 兜底，任何异常都不把 boot 拖成 degraded。
# 期望 GL 驱动名由 unit 的 Environment=EXPECTED_GL_DRIVER 注入（build 期按 SoC 家族定）：
#   rk3588/rk3588s=panthor，rk3528=lima，其余 Bifrost=panfrost。
# ============================================================================
set -uo pipefail

EXP="${EXPECTED_GL_DRIVER:-panthor}"

# 双写：stdout（→journal）+ 串口（无显示器时靠串口看结论）
log()  { printf '%s\n' "$*"; printf '%s\n' "$*" > /dev/console 2>/dev/null || true; }
warn() { log "WARN: $*"; }

log "== GPU/桌面首启自检（期望 GL 驱动: $EXP）=="

# --- §3.3 GL 实际后端 -------------------------------------------------------
if command -v eglinfo >/dev/null 2>&1; then
  # eglinfo -B 的 OpenGL/OpenGL ES 段各有 "driver name: xxx"；取第一条
  drv=$(eglinfo -B 2>/dev/null | grep -m1 -oE 'driver name:[[:space:]]*[a-z0-9_]+' \
        | awk '{print $3}')
  case "$drv" in
    "$EXP")     log "OK: EGL/GL 走 $drv（硬件加速）" ;;
    swrast|"")  warn "GL 回落到 ${drv:-swrast} 而非 $EXP —— 桌面/播放会纯软渲染，查 panthor UMD 入口与 Mesa 版本（见修复说明 §1）" ;;
    *)          log "NOTE: EGL driver=$drv（非期望 $EXP，按板型核对）" ;;
  esac
else
  # 无 eglinfo：退查内核驱动绑定（弱一档——验的是 KMD 绑定，不是 GL UMD 回落）
  bound=$(for d in /sys/class/drm/card*/device/driver; do
            [ -e "$d" ] && basename "$(readlink -f "$d")"
          done 2>/dev/null | sort -u | tr '\n' ',')
  case ",$bound" in
    *",$EXP,"*) log "OK(弱): KMD 绑定含 $EXP（eglinfo 不在，未验 GL UMD 层）" ;;
    *)         warn "KMD 未绑定 $EXP（当前: ${bound:-无}）；且缺 eglinfo 无法验 GL 后端" ;;
  esac
fi

# --- §3.4 UKUI 合成器存活（最多等 60s）-------------------------------------
# UKUI 崩溃风暴（issue#2）未根治，故只告警不拦：合成器没起也只是记日志 + 打 core 摘要。
alive=0
for _ in $(seq 1 12); do
  pgrep -x ukui-kwin_x11 >/dev/null 2>&1 && { alive=1; break; }
  sleep 5
done
if [ "$alive" = 1 ]; then
  log "OK: ukui-kwin_x11 存活"
else
  warn "ukui-kwin_x11 60s 内未存活 —— 疑 UKUI 开机崩溃风暴（见 issue#2）"
  if command -v coredumpctl >/dev/null 2>&1; then
    log "-- coredumpctl 摘要（近 15 条）--"
    coredumpctl list --no-pager 2>/dev/null | tail -15 | while IFS= read -r l; do log "$l"; done
  fi
fi

log "== 自检结束 =="
exit 0
