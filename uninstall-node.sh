#!/usr/bin/env bash
#
# image-cri-shim 卸载 / 回滚脚本
#   - 停止并删除 image-cri-shim 服务、二进制、配置
#   - 删除 install.sh 写入的 kubelet dropin
#   - 若曾修改 /var/lib/kubelet/config.yaml，则从备份还原
#   - 重启 kubelet
#
# 用法： ./uninstall.sh [-y] [--purge]
#        -y       不确认
#        --purge  连备份目录 /var/lib/image-cri-shim 一起删掉
#
set -Eeuo pipefail

ASSUME_YES=0
PURGE=0

on_err() {
  local rc=$?
  echo "  ✘ 第 ${LINENO} 行失败 (rc=$rc): ${BASH_COMMAND}" >&2
  exit "$rc"
}
trap on_err ERR
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1; shift ;;
    --purge)  PURGE=1; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 1 ;;
  esac
done

[ "$(id -u)" = "0" ] || { echo "请用 root 运行"; exit 1; }

STATE_DIR="/var/lib/image-cri-shim"
STATE="$STATE_DIR/install.state"
DROPIN="/etc/systemd/system/kubelet.service.d/99-image-cri-shim.conf"
UNIT="/etc/systemd/system/image-cri-shim.service"
CONF="/etc/image-cri-shim.yaml"
BIN="/usr/bin/image-cri-shim"
KUBELET_CONFIG="/var/lib/kubelet/config.yaml"

BK=""; METHOD=""; KUBELET_UNIT="kubelet.service"
if [ -f "$STATE" ]; then
  # shellcheck disable=SC1090
  . "$STATE"
  KUBELET_UNIT="${KUBELET_UNIT:-kubelet.service}"
fi

echo "将要执行："
echo "  1) 停止并禁用 image-cri-shim，删除 $UNIT / $BIN / $CONF"
echo "  2) 删除 $DROPIN"
[ -f "${BK:-/nonexistent}/config.yaml" ] && echo "  3) 从 $BK/config.yaml 还原 $KUBELET_CONFIG"
echo "  4) systemctl daemon-reload && systemctl restart $KUBELET_UNIT"

if [ "$ASSUME_YES" = 0 ] && [ -t 0 ]; then
  read -r -p "确认继续? [y/N]: " a
  case "$a" in y|Y|yes|YES) ;; *) echo "已取消"; exit 0 ;; esac
fi

echo "==> 停止服务"
systemctl stop image-cri-shim 2>/dev/null || true
systemctl disable image-cri-shim 2>/dev/null || true

echo "==> 删除单元/二进制/配置"
rm -f "$UNIT" "$BIN" "$CONF" /var/lib/image-cri-shim.sock 2>/dev/null || true
systemctl daemon-reload

echo "==> 清理 kubelet dropin"
rm -f "$DROPIN"

echo "==> 还原 kubelet 配置"
if [ -n "${BK:-}" ] && [ -f "$BK/config.yaml" ]; then
  cp -a "$BK/config.yaml" "$KUBELET_CONFIG"
  echo "    已还原 $KUBELET_CONFIG"
else
  # 没有备份时，尽力把 imageServiceEndpoint 去掉
  if [ -f "$KUBELET_CONFIG" ] && grep -qE '^[[:space:]]*imageServiceEndpoint[[:space:]]*:' "$KUBELET_CONFIG"; then
    sed -i -E '/^[[:space:]]*imageServiceEndpoint[[:space:]]*:/d' "$KUBELET_CONFIG"
    echo "    已移除 $KUBELET_CONFIG 中的 imageServiceEndpoint"
  fi
fi

echo "==> 重启 kubelet"
systemctl daemon-reload
systemctl restart "$KUBELET_UNIT" 2>/dev/null || echo "    ! 重启 $KUBELET_UNIT 失败，请手动检查"

sleep 3
if systemctl is-active --quiet "$KUBELET_UNIT"; then
  echo "    kubelet 已恢复运行"
else
  echo "    ! kubelet 未 active，请立刻检查: journalctl -u $KUBELET_UNIT -n 100"
fi

if [ "$PURGE" = 1 ]; then
  echo "==> 删除备份目录 $STATE_DIR"
  rm -rf "$STATE_DIR"
else
  [ -n "${BK:-}" ] && echo "==> 备份保留在 $BK（--purge 可一起删）"
fi

echo "完成。"
