#!/usr/bin/env bash
#
# image-cri-shim 集群一键卸载 / 回滚
#   · 与 install.sh 相同的节点范围（kubectl get nodes 或 --nodes）
#   · 交互输入一次机器密码，逐台执行 uninstall-node.sh
#
# 用法： ./uninstall.sh [-y] [--purge] [--nodes ...] [--only ...] [--ssh-pass ...]
#
set -Eeuo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_PASS="${SSH_PASS:-Edu@9527}"   # 集群固定密码
SSH_KEY="${SSH_KEY:-}"
NODES_OPT=""
ONLY=""
ASSUME_YES=0
PURGE=0
REMOTE_BASE="/tmp/image-cri-shim-offline"

if [ -t 1 ]; then C_G=$'\033[32m'; C_R=$'\033[31m'; C_B=$'\033[36m'; C_Y=$'\033[33m'; C_0=$'\033[0m'
else C_G=; C_R=; C_B=; C_Y=; C_0=; fi
log(){ printf '%s[%s]%s %s\n' "$C_B" "$(date +%H:%M:%S)" "$C_0" "$*"; }
ok(){ printf '%s  ✔%s %s\n' "$C_G" "$C_0" "$*"; }
warn(){ printf '%s  ! %s%s\n' "$C_Y" "$C_0" "$*" >&2; }
err(){ printf '%s  ✘ %s%s\n' "$C_R" "$C_0" "$*" >&2; }
die(){ err "$*"; exit 1; }

on_err() {
  local rc=$?
  err "第 ${LINENO} 行失败 (rc=$rc): ${BASH_COMMAND}"
  exit "$rc"
}
trap on_err ERR

while [ $# -gt 0 ]; do
  case "$1" in
    --nodes)    NODES_OPT="${2:?}"; shift 2 ;;
    --only)     ONLY="${2:?}"; shift 2 ;;
    --ssh-user) SSH_USER="${2:?}"; shift 2 ;;
    --ssh-port) SSH_PORT="${2:?}"; shift 2 ;;
    --ssh-pass) SSH_PASS="${2:?}"; shift 2 ;;
    --ssh-key)  SSH_KEY="${2:?}"; shift 2 ;;
    -y|--yes)   ASSUME_YES=1; shift ;;
    --purge)    PURGE=1; shift ;;
    -h|--help)  sed -n '2,10p' "$0"; exit 0 ;;
    *)          die "未知参数: $1" ;;
  esac
done

[ "$(id -u)" = "0" ] || die "请用 root 运行"
[ -f "$SELF_DIR/uninstall-node.sh" ] || die "缺少 uninstall-node.sh"

declare -a NAMES=() IPS=()
if [ -n "$NODES_OPT" ]; then
  IFS=',' read -r -a _l <<< "$NODES_OPT"
  for ip in "${_l[@]}"; do ip="$(echo "$ip"|tr -d ' ')"; [ -n "$ip" ] && { NAMES+=("$ip"); IPS+=("$ip"); }; done
else
  command -v kubectl >/dev/null 2>&1 || die "本机没有 kubectl，请用 --nodes IP1,IP2"
  _raw="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null || true)"
  [ -n "$_raw" ] || _raw="$(kubectl get nodes -o wide 2>/dev/null | awk 'NR>1 && NF>5 {print $1"\t"$6}' || true)"
  while IFS=$'\t' read -r n ip; do [ -n "${ip:-}" ] && { NAMES+=("$n"); IPS+=("$ip"); }; done <<< "$_raw"
fi

if [ -n "$ONLY" ]; then
  declare -a N2=() I2=()
  IFS=',' read -r -a _o <<< "$ONLY"
  for i in "${!IPS[@]}"; do for o in "${_o[@]}"; do o="$(echo "$o"|tr -d ' ')"
    if [ "${IPS[$i]}" = "$o" ] || [ "${NAMES[$i]}" = "$o" ]; then N2+=("${NAMES[$i]}"); I2+=("${IPS[$i]}"); fi
  done; done
  NAMES=("${N2[@]}"); IPS=("${I2[@]}")
fi
[ "${#IPS[@]}" -gt 0 ] || die "没有可处理的节点"

printf '\n%s================ 将卸载的节点 (%d 台) ================%s\n' "$C_B" "${#IPS[@]}" "$C_0"
for i in "${!IPS[@]}"; do printf '  %-22s %-16s\n' "${NAMES[$i]}" "${IPS[$i]}"; done
printf '  动作: 停止并删除 image-cri-shim，删除 kubelet dropin，还原 config.yaml，重启 kubelet\n'
[ "$PURGE" = 1 ] && printf '  %s并删除 /var/lib/image-cri-shim 备份%s\n' "$C_Y" "$C_0"
echo

if [ "$ASSUME_YES" = 0 ] && [ -t 0 ]; then
  read -r -p "  确认卸载? [y/N]: " a
  case "$a" in y|Y|yes|YES) ;; *) echo "已取消"; exit 0 ;; esac
fi

LOCAL_IPS=" $(hostname -I 2>/dev/null || true) "
NEED_SSH=0
for _ip in "${IPS[@]}"; do
  [[ "$LOCAL_IPS" == *" $_ip "* ]] || NEED_SSH=1
done

USE_SSHPASS=0
if [ "$NEED_SSH" = 0 ]; then
  ok "全部节点都是本机，无需 SSH 登录"
elif [ -n "$SSH_KEY" ]; then
  [ -f "$SSH_KEY" ] || die "密钥不存在: $SSH_KEY"
else
  if [ -z "$SSH_PASS" ]; then
    [ -t 0 ] || die "非交互环境请用 --ssh-pass 或 --ssh-key"
    printf '  请输入所有节点的 %s 密码: ' "$SSH_USER"; read -r -s SSH_PASS; echo
    [ -n "$SSH_PASS" ] || die "密码为空"
  fi
  command -v sshpass >/dev/null 2>&1 || die "缺少 sshpass"
  USE_SSHPASS=1
fi

SSH_OPTS=(-p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR)
SCP_OPTS=(-P "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR)
[ -n "$SSH_KEY" ] && { SSH_OPTS+=(-i "$SSH_KEY"); SCP_OPTS+=(-i "$SSH_KEY"); }
[ "$USE_SSHPASS" = 1 ] && SSH_OPTS+=(-o PreferredAuthentications=password -o PubkeyAuthentication=no)
[ "$USE_SSHPASS" = 0 ] && SSH_OPTS+=(-o BatchMode=yes)

do_ssh(){ local ip="$1"; shift; if [ "$USE_SSHPASS" = 1 ]; then sshpass -p "$SSH_PASS" ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"; else ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"; fi; }
do_scp(){ if [ "$USE_SSHPASS" = 1 ]; then sshpass -p "$SSH_PASS" scp "${SCP_OPTS[@]}" "$1" "${SSH_USER}@$2:$3"; else scp "${SCP_OPTS[@]}" "$1" "${SSH_USER}@$2:$3"; fi; }

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
PKG="$TMPD/pkg.tgz"
tar --exclude='./.git' --exclude='./dist' -czf "$PKG" -C "$SELF_DIR" . || die "打包失败"

NODE_ARGS="-y"; [ "$PURGE" = 1 ] && NODE_ARGS="$NODE_ARGS --purge"

FAILED=0
for i in "${!IPS[@]}"; do
  name="${NAMES[$i]}"; ip="${IPS[$i]}"
  echo; printf '%s──── [%d/%d] %s (%s) ────%s\n' "$C_B" "$((i+1))" "${#IPS[@]}" "$name" "$ip" "$C_0"
  rc=1
  if [[ "$LOCAL_IPS" == *" $ip "* ]]; then
    ( cd "$SELF_DIR" && ./uninstall-node.sh ${NODE_ARGS} ) 2>&1 | sed 's/^/    /'; rc=${PIPESTATUS[0]}
  else
    do_ssh "$ip" "mkdir -p $REMOTE_BASE" >/dev/null 2>&1 || true
    if do_scp "$PKG" "$ip" "$REMOTE_BASE/pkg.tgz" 2>&1 | sed 's/^/    /'; then
      do_ssh "$ip" "set -e; rm -rf $REMOTE_BASE/x; mkdir -p $REMOTE_BASE/x; tar xzf $REMOTE_BASE/pkg.tgz -C $REMOTE_BASE/x; cd $REMOTE_BASE/x; chmod +x *.sh; ./uninstall-node.sh ${NODE_ARGS}" 2>&1 | sed 's/^/    /'
      rc=${PIPESTATUS[0]}
      do_ssh "$ip" "rm -rf $REMOTE_BASE" >/dev/null 2>&1 || true
    else
      err "scp 失败"; rc=1
    fi
  fi
  if [ "$rc" = 0 ]; then ok "$ip 已回滚"; else err "$ip 回滚失败 (rc=$rc)"; FAILED=$((FAILED+1)); fi
done

echo
if [ "$FAILED" = 0 ]; then
  printf '%s全部 %d 台已回滚%s\n' "$C_G" "${#IPS[@]}" "$C_0"
else
  printf '%s%d 台失败%s\n' "$C_R" "$FAILED" "$C_0"; exit 1
fi
