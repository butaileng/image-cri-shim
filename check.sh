#!/usr/bin/env bash
#
# image-cri-shim 体检脚本（只读，不修改任何东西）
# 用法: ./check.sh [-v]
#
set -uo pipefail

V=0
[ "${1:-}" = "-v" ] && V=1

CONF="/etc/image-cri-shim.yaml"
UNIT="/etc/systemd/system/image-cri-shim.service"
BIN="/usr/bin/image-cri-shim"
KUBELET_CONFIG="/var/lib/kubelet/config.yaml"

hr() { printf '%s\n' "------------------------------------------------------------"; }
ok() { printf '  \033[32m✔\033[0m %s\n' "$*"; }
no() { printf '  \033[31m✘\033[0m %s\n' "$*"; }
inf(){ printf '    %s\n' "$*"; }
unit_exists() { systemctl list-unit-files 2>/dev/null | awk -v u="$1" '$1==u{f=1} END{exit !f}'; }

echo "==================== image-cri-shim 体检 ===================="
printf '  主机   : %s\n' "$(hostname)"
printf '  时间   : %s\n' "$(date -Is)"
printf '  架构   : %s\n' "$(uname -m)"

hr
echo "[1] 二进制"
if [ -x "$BIN" ]; then
  ok "$BIN"
  inf "$("$BIN" -v 2>&1 | head -1)"
else
  no "未安装 $BIN"
fi

hr
echo "[2] 服务"
if unit_exists image-cri-shim.service; then
  if systemctl is-active --quiet image-cri-shim; then
    ok "active"
  else
    no "inactive / failed"
  fi
  inf "$(systemctl show -p MainPID --value image-cri-shim 2>/dev/null | sed 's/^/MainPID=/')"
  inf "$(systemctl show -p NRestarts --value image-cri-shim 2>/dev/null | sed 's/^/重启次数=/')"
  [ "$V" = 1 ] && systemctl status image-cri-shim --no-pager -l 2>/dev/null | sed 's/^/    /'
else
  no "没有 image-cri-shim.service"
fi

hr
echo "[3] 配置"
if [ -f "$CONF" ]; then
  ok "$CONF"
  sed -E 's/^(auth:[[:space:]]*).*/\1******(已隐藏)/' "$CONF" | sed 's/^/    /'
  SHIM_SOCK="$(awk -F': *' '/^shim:/{print $2}' "$CONF")"
  CRI_SOCK="$(awk -F': *' '/^cri:/{print $2}' "$CONF")"
else
  no "缺少 $CONF"
  SHIM_SOCK=""; CRI_SOCK=""
fi

hr
echo "[4] socket"
for s in "${SHIM_SOCK:-/var/run/image-cri-shim.sock}" "${CRI_SOCK:-/run/containerd/containerd.sock}"; do
  if [ -S "$s" ]; then ok "$s"; else no "$s 不存在"; fi
done

hr
echo "[5] kubelet 接线"
KU="$(systemctl list-unit-files 2>/dev/null | awk '$1=="kubelet.service"||$1=="kubelet"{print $1; exit}')"
[ -z "$KU" ] && KU="kubelet.service"
inf "单元: $KU  ($(systemctl is-active "$KU" 2>/dev/null))"
EP="$(systemctl cat "$KU" 2>/dev/null | grep -o -- '--image-service-endpoint=[^ "]*' | sort -u | tail -1)"
if [ -n "$EP" ]; then
  case "$EP" in
    *image-cri-shim*) ok "flag: $EP" ;;
    *) no "flag 指向别处: $EP" ;;
  esac
else
  no "kubelet 命令行里没有 --image-service-endpoint"
fi
if [ -f "$KUBELET_CONFIG" ]; then
  L="$(grep -nE '^[[:space:]]*imageServiceEndpoint[[:space:]]*:' "$KUBELET_CONFIG" || true)"
  if [ -n "$L" ]; then
    case "$L" in
      *image-cri-shim*) ok "config: ${L}" ;;
      *) no "config 指向别处: ${L}" ;;
    esac
  else
    inf "config 里未设置 imageServiceEndpoint（用 flag 方式即可）"
  fi
fi

hr
echo "[6] 功能验证"
if command -v crictl >/dev/null 2>&1 && [ -n "${SHIM_SOCK:-}" ] && [ -S "${SHIM_SOCK:-/nonexistent}" ]; then
  N="$(crictl -r "unix://${SHIM_SOCK}" -i "unix://${SHIM_SOCK}" --timeout 10s images 2>/dev/null | wc -l)"
  if [ "${N:-0}" -gt 1 ]; then ok "经 shim 列出镜像 $((N-1)) 个"; else no "经 shim 列镜像失败"; fi
else
  inf "跳过（无 crictl 或 socket 不存在）"
fi

hr
echo "[7] 最近日志"
if unit_exists image-cri-shim.service; then
  CNT="$(journalctl -u image-cri-shim --since '24 hours ago' --no-pager 2>/dev/null | grep -c 'newImage' || true)"
  inf "近 24h 镜像名重写次数: ${CNT:-0}"
  journalctl -u image-cri-shim -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
  ERRN="$(journalctl -u image-cri-shim --since '24 hours ago' --no-pager 2>/dev/null | grep -ciE 'error|fatal|panic' || true)"
  [ "${ERRN:-0}" -gt 0 ] && no "近 24h 有 ${ERRN} 条 error/fatal，请查看" || ok "近 24h 无 error"
fi

hr
echo "提示：卸载/回滚用 ./uninstall.sh"
