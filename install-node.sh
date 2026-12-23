#!/usr/bin/env bash
#
# image-cri-shim 离线安装脚本（单节点 / 被 install.sh 调用）
# ---------------------------------------------------------------
# 适用：自建 Kubernetes（kubeadm / kubeasz / kubespray / 二进制 / k3s 等），
#       节点上没有 sealos，因此没有 image-cri-shim 服务。
# 作用：把 kubelet 的 --image-service-endpoint 指向本 shim，
#       由 shim 把 yaml 里的短镜像名自动补全为私有仓库地址。
#
# 用法： ./install.sh                 # 交互式安装
#        ./install.sh -y              # 全默认值，无人值守
#        ./install.sh --dry-run       # 只打印将要做什么
#        ./install.sh --rollback      # 回滚到安装前
#        ./install.sh -h              # 帮助
#
# 作者：打包脚本，二进制来自 labring/image-cri-shim (Apache-2.0)
# ---------------------------------------------------------------
set -Eeuo pipefail

VERSION="1.0.0"
SHIM_BIN_VERSION="5.0.1-2b74a1281"

# ---------------- 默认值（都可用参数或环境变量覆盖） ----------------
ADDRESS="${ADDRESS:-http://sealos.hub:5000}"   # 私有仓库地址
AUTH="${AUTH:-admin:passw0rd}"                     # user:password
CRI_SOCK="${CRI_SOCK:-}"                        # containerd/crio socket，留空自动探测
SHIM_SOCK="${SHIM_SOCK:-/var/run/image-cri-shim.sock}"
TIMEOUT="${TIMEOUT:-15m}"
FORCE="${FORCE:-true}"
DEBUG="${DEBUG:-false}"
METHOD="${METHOD:-auto}"                        # auto|flag|config|both
REGISTRY_TLS="${REGISTRY_TLS:-auto}"            # auto|http|ca|skip|off  仓库不通时的自动修复
REGISTRY_IP="${REGISTRY_IP:-}"                  # 仓库 IP（解析不到时写入 /etc/hosts）
ASSUME_YES=0
DRYRUN=0
DO_ROLLBACK=0
RESTART_KUBELET=1

BIN_DIR="/usr/bin"
CONF="/etc/image-cri-shim.yaml"
UNIT="/etc/systemd/system/image-cri-shim.service"
STATE_DIR="/var/lib/image-cri-shim"
DROPIN="/etc/systemd/system/kubelet.service.d/99-image-cri-shim.conf"
KUBELET_CONFIG="/var/lib/kubelet/config.yaml"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------- 输出 ----------------
if [ -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_0=$'\033[0m'
else
  C_R=; C_G=; C_Y=; C_B=; C_0=
fi
log()  { printf '%s[%s]%s %s\n' "$C_B" "$(date +%H:%M:%S)" "$C_0" "$*"; }
ok()   { printf '%s  ✔%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s  ! %s%s\n' "$C_Y" "$C_0" "$*" >&2; }
err()  { printf '%s  ✘ %s%s\n' "$C_R" "$C_0" "$*" >&2; }
die()  { err "$*"; exit 1; }
run()  { if [ "$DRYRUN" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else "$@"; fi; }

on_err() {
  local rc=$?
  err "第 ${LINENO} 行失败 (rc=$rc): ${BASH_COMMAND}"
  exit "$rc"
}
trap on_err ERR

usage() {
  cat <<EOF
image-cri-shim 单节点安装器 v${VERSION}  (shim 版本 ${SHIM_BIN_VERSION})

用法:
  ./install.sh [选项]

选项:
  -a, --address URL     私有镜像仓库地址          (默认 ${ADDRESS})
  -u, --auth USER:PASS  仓库账号密码            (默认 admin:passw0rd)
      --cri PATH        容器运行时 socket          (默认 自动探测)
      --shim-sock PATH  shim 监听 socket           (默认 ${SHIM_SOCK})
      --timeout DUR     镜像操作超时               (默认 ${TIMEOUT})
      --debug BOOL      shim 调试日志 true/false   (默认 ${DEBUG})
      --method M        如何挂到 kubelet: flag|config|both|auto (默认 auto)
      --no-restart-kubelet  改完不重启 kubelet（维护窗口用）
  -y, --yes             全部使用默认值，不交互
      --dry-run         只演示，不落盘
      --rollback        回滚（等价于 uninstall.sh）
  -h, --help            显示帮助

示例:
  ./install.sh -a http://sealos.hub:5000 -u admin:passw0rd -y
  ./install.sh --method both -y
EOF
}

# ---------------- 参数解析 ----------------
while [ $# -gt 0 ]; do
  case "$1" in
    -a|--address)  ADDRESS="${2:?}"; shift 2 ;;
    -u|--auth)     AUTH="${2-}"; shift 2 ;;
    --cri)         CRI_SOCK="${2:?}"; shift 2 ;;
    --shim-sock)   SHIM_SOCK="${2:?}"; shift 2 ;;
    --timeout)     TIMEOUT="${2:?}"; shift 2 ;;
    --debug)       DEBUG="${2:?}"; shift 2 ;;
    --method)      METHOD="${2:?}"; shift 2 ;;
    --registry-tls) REGISTRY_TLS="${2:?}"; shift 2 ;;
    --registry-ip)  REGISTRY_IP="${2:?}"; shift 2 ;;
    --no-registry-fix) REGISTRY_TLS=off; shift ;;
    --no-restart-kubelet) RESTART_KUBELET=0; shift ;;
    -y|--yes)      ASSUME_YES=1; shift ;;
    --dry-run)     DRYRUN=1; shift ;;
    --rollback)    DO_ROLLBACK=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die "未知参数: $1 （-h 看帮助）" ;;
  esac
done

case "$METHOD" in auto|flag|config|both) ;; *) die "--method 只能是 auto|flag|config|both" ;; esac

# ---------------- 基础检查 ----------------
[ "$(id -u)" = "0" ] || die "请用 root 运行"
[ "$(uname -s)" = "Linux" ] || die "只支持 Linux"

if [ "$DO_ROLLBACK" = 1 ]; then
  exec "$SELF_DIR/uninstall.sh" ${ASSUME_YES:+-y}
fi

EXPECT_ARCH="$(tr -d ' \n' < "$SELF_DIR/ARCH" 2>/dev/null || echo amd64)"
case "$(uname -m)" in
  x86_64|amd64)  MY_ARCH=amd64 ;;
  aarch64|arm64) MY_ARCH=arm64 ;;
  *)             MY_ARCH="$(uname -m)" ;;
esac
[ "$MY_ARCH" = "$EXPECT_ARCH" ] || die "本离线包是 ${EXPECT_ARCH} 版，当前机器是 ${MY_ARCH}（$(uname -m)）。请改用 ${EXPECT_ARCH} 分支的包。"

command -v systemctl >/dev/null || die "没有 systemd，本脚本不适用"

SRC_BIN="$SELF_DIR/bin/image-cri-shim"
[ -f "$SRC_BIN" ] || die "缺少 bin/image-cri-shim"

# ---------------- 交互 ----------------
ask() { # ask <提示> <默认值> -> echo 结果
  local prompt="$1" def="${2-}" ans=""
  if [ "$ASSUME_YES" = 1 ] || [ ! -t 0 ]; then printf '%s' "$def"; return; fi
  if [ -n "$def" ]; then
    read -r -p "  ${prompt} [${def}]: " ans || true
    printf '%s' "${ans:-$def}"
  else
    read -r -p "  ${prompt}: " ans || true
    printf '%s' "$ans"
  fi
}

interactive() {
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -t 0 ] || return 0
  printf '\n%s================ image-cri-shim 安装向导（直接执行，不做二次确认）================%s\n' "$C_B" "$C_0"
  ADDRESS="$(ask "私有仓库地址" "$ADDRESS")"
  AUTH="$(ask "仓库账号密码 user:pass（留空不注入）" "$AUTH")"
  CRI_SOCK="$(ask "容器运行时 socket（留空自动探测）" "$CRI_SOCK")"
  METHOD="$(ask "挂载方式 flag|config|both|auto" "$METHOD")"
  printf '\n  仓库地址 : %s\n  凭据     : %s\n  CRI sock : %s\n  挂载方式 : %s\n  shim sock: %s\n' \
    "$ADDRESS" "${AUTH:-<无>}" "${CRI_SOCK:-<自动>}" "$METHOD" "$SHIM_SOCK"
  if [ "$DRYRUN" = 1 ]; then printf '  %s(dry-run)%s\n' "$C_Y" "$C_0"; fi
}

# ---------------- 探测 ----------------
detect_cri() {
  [ -n "$CRI_SOCK" ] && { [ -S "$CRI_SOCK" ] || die "指定的 CRI socket 不存在: $CRI_SOCK"; return; }
  local c
  for c in \
    /run/containerd/containerd.sock \
    /var/run/containerd/containerd.sock \
    /run/k3s/containerd/containerd.sock \
    /var/run/k3s/containerd/containerd.sock \
    /run/rke2/containerd/containerd.sock \
    /var/run/crio/crio.sock \
    /run/crio/crio.sock
  do
    if [ -S "$c" ]; then CRI_SOCK="$c"; return; fi
  done
  die "找不到容器运行时 socket：containerd 可能没起来（systemctl status containerd），或用 --cri 指定（如 --cri /run/containerd/containerd.sock）"
}

KUBELET_UNIT=""
unit_exists() { # unit_exists <name>  —— 不用 grep -q，避免 pipefail 下 SIGPIPE 误判
  systemctl list-unit-files 2>/dev/null | awk -v u="$1" '$1==u{f=1} END{exit !f}'
}
detect_kubelet() {
  local u
  for u in kubelet.service kubelet; do
    if unit_exists "$u"; then KUBELET_UNIT="$u"; break; fi
  done
  [ -n "$KUBELET_UNIT" ] || die "没找到 kubelet.service，确认 kubelet 由 systemd 托管"
  systemctl cat "$KUBELET_UNIT" >/dev/null 2>&1 || die "读取 $KUBELET_UNIT 失败"
}

kubelet_version() {
  local v
  v="$(kubelet --version 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)" || true
  [ -n "$v" ] || v="$(kubectl version 2>/dev/null | grep -oE 'v1\.[0-9]+\.[0-9]+' | head -1)" || true
  printf '%s' "${v:-v0.0.0}"
}

# 取 kubelet 当前生效的 ExecStart（最后一条非空）
kubelet_execstart() {
  systemctl cat "$KUBELET_UNIT" 2>/dev/null \
    | sed -n 's/^ExecStart=//p' \
    | sed 's/^[[:space:]]*//' \
    | grep -v '^$' | tail -1
}

# ---------------- 备份 ----------------
BK=""
backup_all() {
  BK="$STATE_DIR/backup/$(date +%Y%m%d-%H%M%S)"
  log "备份到 $BK"
  run mkdir -p "$BK/kubelet.d"
  [ -f "$CONF" ] && { run cp -a "$CONF" "$BK/image-cri-shim.yaml"; ok "备份 $CONF"; } || true
  [ -f "$UNIT" ] && { run cp -a "$UNIT" "$BK/image-cri-shim.service"; ok "备份 $UNIT"; } || true
  if [ -d /etc/systemd/system/kubelet.service.d ]; then
    run cp -a /etc/systemd/system/kubelet.service.d/. "$BK/kubelet.d/" 2>/dev/null || true
  fi
  [ -f "$KUBELET_CONFIG" ] && { run cp -a "$KUBELET_CONFIG" "$BK/config.yaml"; ok "备份 $KUBELET_CONFIG"; } || true
  [ -f "$SELF_DIR/bin/image-cri-shim" ] && [ -f "$BIN_DIR/image-cri-shim" ] \
    && run cp -a "$BIN_DIR/image-cri-shim" "$BK/image-cri-shim.bin" || true

  run mkdir -p "$STATE_DIR"
  run bash -c "cat > '$STATE_DIR/install.state'" <<EOF
BK=$BK
METHOD=$METHOD
CRI_SOCK=$CRI_SOCK
SHIM_SOCK=$SHIM_SOCK
ADDRESS=$ADDRESS
DROPIN=$DROPIN
KUBELET_UNIT=$KUBELET_UNIT
KUBELET_CONFIG=$KUBELET_CONFIG
TS=$(date -Is)
EOF
  ok "状态写入 $STATE_DIR/install.state"
}

# ---------------- 安装文件 ----------------
install_bin() {
  log "安装二进制 -> $BIN_DIR/image-cri-shim"
  if [ "$DRYRUN" = 0 ]; then
    install -m 0755 "$SRC_BIN" "$BIN_DIR/image-cri-shim"
    if command -v restorecon >/dev/null 2>&1; then restorecon -F "$BIN_DIR/image-cri-shim" >/dev/null 2>&1 || true; fi
  else
    printf '  [dry-run] install -m 0755 %s %s/image-cri-shim\n' "$SRC_BIN" "$BIN_DIR"
  fi
  local got
  got="$("$SRC_BIN" -v 2>&1 | head -1)" || true
  case "$got" in *image-cri-shim*) ok "包内二进制自检: $got" ;; *) die "包内二进制无法运行: ${got:-<空>}" ;; esac
}

write_config() {
  log "写配置 -> $CONF"
  local tmp
  tmp="$(mktemp)"
  cat >"$tmp" <<EOF
# image-cri-shim config (generated by install.sh v${VERSION} at $(date -Is))
shim: ${SHIM_SOCK}
cri: ${CRI_SOCK}
address: ${ADDRESS}
force: ${FORCE}
debug: ${DEBUG}
timeout: ${TIMEOUT}
EOF
  if [ -n "$AUTH" ]; then printf 'auth: %s\n' "$AUTH" >>"$tmp"; fi
  if [ "$DRYRUN" = 0 ]; then
    install -m 0600 "$tmp" "$CONF"
  else
    printf '  [dry-run] 写入 %s:\n' "$CONF"; sed 's/^/      /' "$tmp"
  fi
  rm -f "$tmp"
}

write_unit() {
  log "写 systemd unit -> $UNIT"
  local tmp; tmp="$(mktemp)"
  cat >"$tmp" <<EOF
[Unit]
Description=image-cri-shim (CRI image name rewrite proxy)
Documentation=https://github.com/butaileng/image-cri-shim
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_DIR}/image-cri-shim -f ${CONF}
Restart=always
RestartSec=10
StartLimitInterval=0
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity

[Install]
WantedBy=multi-user.target
EOF
  if [ "$DRYRUN" = 0 ]; then install -m 0644 "$tmp" "$UNIT"; fi
  rm -f "$tmp"
}

# ---------------- kubelet 接线 ----------------
wire_flag() {
  local ep="unix://${SHIM_SOCK}"
  local cur; cur="$(kubelet_execstart || true)"
  [ -n "$cur" ] || die "读不到 kubelet 的 ExecStart，请改用 --method config"

  if systemctl cat "$KUBELET_UNIT" 2>/dev/null | grep -F -- "--image-service-endpoint=${ep}" >/dev/null; then
    ok "kubelet 已经指向 $ep，跳过"
    return
  fi

  # 去掉可能存在的旧 --image-service-endpoint
  cur="$(printf '%s' "$cur" | sed -E 's#--image-service-endpoint=[^ ]*##g' | sed -E 's/[[:space:]]+/ /g; s/ $//')"

  log "写 kubelet dropin -> $DROPIN"
  local tmp; tmp="$(mktemp)"
  cat >"$tmp" <<EOF
# 由 image-cri-shim install.sh 生成；卸载请运行 uninstall.sh
[Service]
ExecStart=
ExecStart=${cur} --image-service-endpoint=${ep}
EOF
  if [ "$DRYRUN" = 0 ]; then
    mkdir -p "$(dirname "$DROPIN")"
    install -m 0644 "$tmp" "$DROPIN"
  else
    printf '  [dry-run] 写入 %s:\n' "$DROPIN"; sed 's/^/      /' "$tmp"
  fi
  rm -f "$tmp"
}

wire_config() {
  local ep="unix://${SHIM_SOCK}"
  [ -f "$KUBELET_CONFIG" ] || { warn "没有 $KUBELET_CONFIG，跳过 config 方式"; return; }
  if grep -qE "^[[:space:]]*imageServiceEndpoint[[:space:]]*:[[:space:]]*${ep}[[:space:]]*$" "$KUBELET_CONFIG"; then
    ok "kubelet 配置文件已包含 imageServiceEndpoint，跳过"; return
  fi
  log "修改 kubelet 配置 -> $KUBELET_CONFIG"
  if [ "$DRYRUN" = 1 ]; then
    printf '  [dry-run] 在 %s 设置 imageServiceEndpoint: %s\n' "$KUBELET_CONFIG" "$ep"
    return
  fi
  local tmp; tmp="$(mktemp)"
  awk -v ep="$ep" '
    BEGIN{done=0}
    /^[[:space:]]*imageServiceEndpoint[[:space:]]*:/ {print "imageServiceEndpoint: " ep; done=1; next}
    {print}
    END{if(!done) print "imageServiceEndpoint: " ep}
  ' "$KUBELET_CONFIG" >"$tmp"
  cat "$tmp" >"$KUBELET_CONFIG"
  rm -f "$tmp"
  ok "已写入 imageServiceEndpoint: $ep"
}

restart_kubelet() {
  if [ "$RESTART_KUBELET" = 0 ]; then
    warn "--no-restart-kubelet：请自行 systemctl restart $KUBELET_UNIT 生效"
    return
  fi
  log "重启 kubelet"
  run systemctl daemon-reload
  run systemctl restart "$KUBELET_UNIT"
  local i
  for i in $(seq 1 30); do
    if systemctl is-active --quiet "$KUBELET_UNIT"; then ok "kubelet 已启动"; return; fi
    sleep 1
  done
  warn "kubelet 30s 内未 active，请立即检查: systemctl status $KUBELET_UNIT"
}

start_shim() {
  log "启动 image-cri-shim"
  run systemctl daemon-reload
  run systemctl enable image-cri-shim >/dev/null 2>&1 || true
  run systemctl restart image-cri-shim
  [ "$DRYRUN" = 1 ] && return 0
  local i
  for i in $(seq 1 20); do
    if [ -S "$SHIM_SOCK" ]; then ok "shim socket 已就绪: $SHIM_SOCK"; return; fi
    sleep 1
  done
  die "shim 20s 内没创建 $SHIM_SOCK，看日志: journalctl -u image-cri-shim -n 50 --no-pager"
}

fix_registry() {
  [ "$REGISTRY_TLS" = off ] && { log "按 --registry-tls off 跳过仓库连通修复"; return 0; }
  local reg="${ADDRESS#*://}"; reg="${reg%%/*}"
  local extra=""
  [ "$DRYRUN" = 1 ] && extra="--dry-run"
  if [ ! -x "$SELF_DIR/fix-registry.sh" ]; then
    warn "缺少 fix-registry.sh，跳过仓库连通修复"; return 0
  fi
  log "检查仓库连通性并自动修复: $reg (mode=$REGISTRY_TLS)"
  local hostarg=""
  [ -n "$REGISTRY_IP" ] && hostarg="--host-ip $REGISTRY_IP"
  if ! "$SELF_DIR/fix-registry.sh" --registry "$reg" --mode "$REGISTRY_TLS" \
        --auth "$AUTH" $hostarg --quiet $extra; then
    warn "仓库连通修复失败：Pod 拉镜像可能仍失败，可手动跑 ./fix-registry.sh --registry $reg -h"
  fi
}

verify() {
  [ "$DRYRUN" = 1 ] && return 0
  log "验证"
  systemctl is-active --quiet image-cri-shim && ok "服务 active" || warn "服务不是 active"
  [ -S "$SHIM_SOCK" ] && ok "socket 存在" || warn "socket 不存在"

  if command -v crictl >/dev/null 2>&1; then
    local n=0
    n="$(crictl -r "unix://${SHIM_SOCK}" -i "unix://${SHIM_SOCK}" --timeout 10s images 2>/dev/null | wc -l)" || n=0
    if [ "${n:-0}" -gt 1 ]; then ok "通过 shim 能列出镜像（$((n-1)) 个）"; else warn "通过 shim 列镜像失败，检查 journalctl -u image-cri-shim"; fi
  else
    warn "没装 crictl，跳过功能验证"
  fi

  local j=0
  j="$(journalctl -u image-cri-shim -n 30 --no-pager 2>/dev/null | grep -c 'newImage')" || j=0
  [ "${j:-0}" -gt 0 ] && ok "日志里已出现镜像名重写记录" || log "日志里暂无重写记录（等有 Pod 调度后会出现）"

  echo
  log "kubelet 生效参数："
  systemctl cat "$KUBELET_UNIT" 2>/dev/null | grep -o -- '--image-service-endpoint=[^ "]*' | sort -u | sed 's/^/    /' || true
  [ -f "$KUBELET_CONFIG" ] && grep -n 'imageServiceEndpoint' "$KUBELET_CONFIG" | sed 's/^/    /' || true
}

summary() {
  cat <<EOF

${C_G}==================== 安装完成 ====================${C_0}
  shim 二进制 : $BIN_DIR/image-cri-shim  ($SHIM_BIN_VERSION)
  配置文件   : $CONF
  服务单元   : $UNIT
  kubelet 接线: $DROPIN
                ${KUBELET_CONFIG}（如使用 config 方式）
  备份/状态  : $BK
                $STATE_DIR/install.state

  常用命令：
    systemctl status image-cri-shim
    journalctl -u image-cri-shim -f
    ./check.sh            # 体检
    ./uninstall.sh        # 卸载并还原 kubelet

  注意：
    1) 之后若执行 kubeadm upgrade 之类会重写 kubelet unit 的操作，
       请重新运行 ./install.sh（幂等，会补回接线）。
    2) shim 挂掉会导致本节点镜像操作失败，建议把
       systemctl is-active image-cri-shim 加入监控。
EOF
}

# ---------------- 主流程 ----------------
main() {
  printf '\n%simage-cri-shim 单节点安装器 v%s%s（shim %s）\n' "$C_B" "$VERSION" "$C_0" "$SHIM_BIN_VERSION"
  interactive
  case "$METHOD" in auto|flag|config|both) ;; *) die "--method 只能是 auto|flag|config|both（收到: $METHOD）" ;; esac
  detect_cri
  detect_kubelet
  ok "CRI socket : $CRI_SOCK"
  ok "kubelet    : $KUBELET_UNIT  ($(kubelet_version))"
  ok "挂载方式   : $METHOD"

  case "$METHOD" in
    auto)   METHOD=flag ;;
    *) ;;
  esac

  backup_all
  install_bin
  write_config
  write_unit
  start_shim

  case "$METHOD" in
    flag)   wire_flag ;;
    config) wire_config ;;
    both)   wire_flag; wire_config ;;
  esac

  fix_registry
  restart_kubelet
  verify
  summary
}

main "$@"
