#!/usr/bin/env bash
#
# image-cri-shim 集群一键离线安装
# ---------------------------------------------------------------
# 1) 用 kubectl 列出集群所有节点的 IP（也可 --nodes 手工指定）
# 2) 交互输入一次机器密码（所有节点相同；也可 --ssh-key 走免密）
# 3) 逐台分发离线包并安装，最后打印汇总
#
# 不变更任何 kubelet 之外的组件；仓库地址/凭据已内置为
#   http://sealos.hub:5000  admin:passw0rd
#
# 用法： ./install.sh                 # 装到所有 Ready 节点
#        ./install.sh --dry-run       # 全流程演练，不改系统
#        ./install.sh --nodes 10.0.0.1,10.0.0.2
#        ./install.sh --ssh-key /root/.ssh/id_rsa
#
set -Eeuo pipefail

VERSION="$(tr -d ' \n' < "$(dirname "${BASH_SOURCE[0]}")/VERSION" 2>/dev/null || echo 1.0.0)"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ADDRESS="${ADDRESS:-http://sealos.hub:5000}"
AUTH="${AUTH:-admin:passw0rd}"

SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_PASS="${SSH_PASS:-Edu@9527}"   # 集群固定密码，默认直接可用，无需交互
SSH_KEY="${SSH_KEY:-}"
NODES_OPT=""
ONLY=""
DRYRUN=0
REGISTRY_TLS="${REGISTRY_TLS:-auto}"
REGISTRY_IP="${REGISTRY_IP:-}"
REMOTE_BASE="/tmp/image-cri-shim-offline"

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

# 任何非预期失败都打印出来；没有这段时 set -e 会静默退出（排查很痛苦）
on_err() {
  local rc=$?
  err "第 ${LINENO} 行失败 (rc=$rc): ${BASH_COMMAND}"
  exit "$rc"
}
trap on_err ERR

usage() {
  cat <<EOF
image-cri-shim 集群一键安装器 v${VERSION}

用法: ./install.sh [选项]

选项:
      --nodes IP1,IP2     手工指定节点 IP（默认从 kubectl get nodes 获取）
      --only  IP1,IP2     只在指定节点上装（与 --nodes 二选一）
      --ssh-user USER     SSH 用户                      (默认 root)
      --ssh-port PORT     SSH 端口                      (默认 22)
      --ssh-pass PASS     SSH 密码（默认 Edu@9527，所有节点相同）
      --ssh-key  PATH     用密钥免密登录（给了就不再问密码）
      --registry-tls M    节点上仓库连通修复: auto|http|ca|skip|off (默认 auto)
      --registry-ip IP    仓库 IP（域名解析不到时各节点自动写 /etc/hosts）
  -a, --address URL       镜像仓库地址                  (默认 ${ADDRESS})
  -u, --auth USER:PASS    仓库凭据                      (默认 admin:passw0rd)
      --dry-run           演练模式，节点上只打印不落盘
  -h, --help              显示帮助

说明:
  · 仓库地址与凭据已内置为 ${ADDRESS} / admin:passw0rd，一般直接用 ./install.sh
  · 每个节点会重启一次 kubelet（约 10~30 秒），建议避开业务高峰
  · 需要节点上已装 kubectl 的机器执行；或直接 --nodes 指定 IP
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --nodes)     NODES_OPT="${2:?}"; shift 2 ;;
    --only)      ONLY="${2:?}"; shift 2 ;;
    --ssh-user)  SSH_USER="${2:?}"; shift 2 ;;
    --ssh-port)  SSH_PORT="${2:?}"; shift 2 ;;
    --ssh-pass)  SSH_PASS="${2:?}"; shift 2 ;;
    --ssh-key)   SSH_KEY="${2:?}"; shift 2 ;;
    --registry-tls) REGISTRY_TLS="${2:?}"; shift 2 ;;
    --registry-ip)  REGISTRY_IP="${2:?}"; shift 2 ;;
    --no-registry-fix) REGISTRY_TLS=off; shift ;;
    -a|--address) ADDRESS="${2:?}"; shift 2 ;;
    -u|--auth)   AUTH="${2:?}"; shift 2 ;;
    --dry-run)   DRYRUN=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           die "未知参数: $1 （-h 看帮助）" ;;
  esac
done

[ "$(id -u)" = "0" ] || die "请用 root 运行"
[ -f "$SELF_DIR/install-node.sh" ] || die "缺少 install-node.sh，包不完整"
[ -f "$SELF_DIR/bin/image-cri-shim" ] || die "缺少 bin/image-cri-shim，包不完整"

# ---------------- 1. 取节点 ----------------
declare -a NAMES=() IPS=() STATES=()

add_node() { # name ip state
  NAMES+=("$1"); IPS+=("$2"); STATES+=("$3")
}

if [ -n "$NODES_OPT" ]; then
  IFS=',' read -r -a _list <<< "$NODES_OPT"
  for ip in "${_list[@]}"; do
    ip="$(echo "$ip" | tr -d ' ')"
    [ -n "$ip" ] && add_node "$ip" "$ip" "Unknown"
  done
else
  command -v kubectl >/dev/null 2>&1 || die "本机没有 kubectl，请用 --nodes IP1,IP2 指定节点"
  log "从集群读取节点列表: kubectl get nodes"
  _raw="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.addresses[?(@.type=="InternalIP")].address}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null || true)"
  if [ -z "$_raw" ]; then
    _raw="$(kubectl get nodes -o wide 2>/dev/null | awk 'NR>1 && NF>5 {print $1"\t"$6"\t"$2}' || true)"
  fi
  [ -n "$_raw" ] || die "kubectl get nodes 无输出，检查集群状态或改用 --nodes"
  while IFS=$'\t' read -r n ip st; do
    [ -z "${ip:-}" ] && continue
    add_node "$n" "$ip" "${st:-Unknown}"
  done <<< "$_raw"
fi

# --only 过滤
if [ -n "$ONLY" ]; then
  declare -a N2=() I2=() S2=()
  IFS=',' read -r -a _only <<< "$ONLY"
  for i in "${!IPS[@]}"; do
    for o in "${_only[@]}"; do
      o="$(echo "$o" | tr -d ' ')"
      if [ "${IPS[$i]}" = "$o" ] || [ "${NAMES[$i]}" = "$o" ]; then
        N2+=("${NAMES[$i]}"); I2+=("${IPS[$i]}"); S2+=("${STATES[$i]}")
      fi
    done
  done
  NAMES=("${N2[@]}"); IPS=("${I2[@]}"); STATES=("${S2[@]}")
fi

[ "${#IPS[@]}" -gt 0 ] || die "没有可安装的节点"

# ---------------- 2. 展示节点 ----------------
printf '\n%s================ 待安装节点 (%d 台) ================%s\n' "$C_B" "${#IPS[@]}" "$C_0"
printf '  %-22s %-16s %-8s\n' "NAME" "INTERNAL-IP" "READY"
for i in "${!IPS[@]}"; do
  printf '  %-22s %-16s %-8s\n' "${NAMES[$i]}" "${IPS[$i]}" "${STATES[$i]}"
done
printf '  仓库地址 : %s\n  仓库凭据 : %s\n  SSH 用户 : %s@%s\n' "$ADDRESS" "$AUTH" "$SSH_USER" "$SSH_PORT"
[ "$DRYRUN" = 1 ] && printf '  %s模式: dry-run（节点上不改任何东西）%s\n' "$C_Y" "$C_0"
echo

# ---------------- 3. 登录方式 ----------------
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
  ok "使用密钥登录: $SSH_KEY"
else
  if [ -z "$SSH_PASS" ]; then
    [ -t 0 ] || die "非交互环境请用 --ssh-pass 或 --ssh-key"
    printf '  请输入所有节点的 %s 密码: ' "$SSH_USER"
    read -r -s SSH_PASS
    echo
    [ -n "$SSH_PASS" ] || die "密码为空"
  fi
  command -v sshpass >/dev/null 2>&1 || die "缺少 sshpass（离线源: yum install -y sshpass / apt install -y sshpass）"
  USE_SSHPASS=1
  ok "使用密码登录（sshpass）"
fi

SSH_OPTS=(-p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR)
SCP_OPTS=(-P "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR)
[ -n "$SSH_KEY" ] && { SSH_OPTS+=(-i "$SSH_KEY"); SCP_OPTS+=(-i "$SSH_KEY"); }
[ "$USE_SSHPASS" = 1 ] && SSH_OPTS+=(-o PreferredAuthentications=password -o PubkeyAuthentication=no)
[ "$USE_SSHPASS" = 0 ] && SSH_OPTS+=(-o BatchMode=yes)

do_ssh() { # do_ssh <ip> <remote-cmd...>
  local ip="$1"; shift
  if [ "$USE_SSHPASS" = 1 ]; then
    sshpass -p "$SSH_PASS" ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"
  else
    ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"
  fi
}
do_scp() { # do_scp <local> <ip> <remote>
  if [ "$USE_SSHPASS" = 1 ]; then
    sshpass -p "$SSH_PASS" scp "${SCP_OPTS[@]}" "$1" "${SSH_USER}@$2:$3"
  else
    scp "${SCP_OPTS[@]}" "$1" "${SSH_USER}@$2:$3"
  fi
}

# ---------------- 4. 打包 ----------------
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
PKG="$TMPD/pkg.tgz"
log "打包离线包"
tar --exclude='./.git' --exclude='./dist' --exclude='./*.tar.gz' \
    -czf "$PKG" -C "$SELF_DIR" . 2>/dev/null || die "打包失败"
ok "包大小: $(du -h "$PKG" | cut -f1)"

NODE_ARGS="-y -a $(printf '%q' "$ADDRESS") -u $(printf '%q' "$AUTH") --registry-tls $(printf '%q' "$REGISTRY_TLS")"
# 注意：不能写成 $( [ -n ... ] && printf ... )，条件不成立时命令替换返回 1，
# 在 set -e 下会让整个赋值失败并静默退出（v1.3.0/1.3.1 的 bug）
if [ -n "$REGISTRY_IP" ]; then NODE_ARGS="$NODE_ARGS --registry-ip $(printf '%q' "$REGISTRY_IP")"; fi
if [ "$DRYRUN" = 1 ]; then NODE_ARGS="$NODE_ARGS --dry-run"; fi

# ---------------- 5. 逐台安装 ----------------
declare -a RES=()
FAILED=0
for i in "${!IPS[@]}"; do
  name="${NAMES[$i]}"; ip="${IPS[$i]}"; st="${STATES[$i]}"
  echo
  printf '%s──────── [%d/%d] %s (%s) %s────────%s\n' "$C_B" "$((i+1))" "${#IPS[@]}" "$name" "$ip" "$C_0" ""
  if [ "$st" != "True" ] && [ "$st" != "Unknown" ]; then
    warn "节点状态是 ${st}，仍尝试安装"
  fi

  rc=1
  if [[ "$LOCAL_IPS" == *" $ip "* ]]; then
    log "本机节点，直接本地执行"
    ( cd "$SELF_DIR" && ./install-node.sh ${NODE_ARGS} ) 2>&1 | sed 's/^/    /'
    rc=${PIPESTATUS[0]}
  else
    log "分发到 $ip:$REMOTE_BASE"
    do_ssh "$ip" "mkdir -p $REMOTE_BASE" >/dev/null 2>&1 || true
    if do_scp "$PKG" "$ip" "$REMOTE_BASE/pkg.tgz" 2>&1 | sed 's/^/    /'; then
      log "远程安装"
      do_ssh "$ip" "set -e; rm -rf $REMOTE_BASE/x; mkdir -p $REMOTE_BASE/x; tar xzf $REMOTE_BASE/pkg.tgz -C $REMOTE_BASE/x; cd $REMOTE_BASE/x; chmod +x *.sh; ./install-node.sh ${NODE_ARGS}" 2>&1 | sed 's/^/    /'
      rc=${PIPESTATUS[0]}
      do_ssh "$ip" "rm -rf $REMOTE_BASE" >/dev/null 2>&1 || true
    else
      err "scp 失败，跳过 $ip"
      rc=1
    fi
  fi

  if [ "$rc" = 0 ]; then
    ok "$ip 安装成功"; RES+=("$name|$ip|OK")
  else
    err "$ip 安装失败 (rc=$rc)"; RES+=("$name|$ip|FAIL"); FAILED=$((FAILED+1))
  fi
done

# ---------------- 6. 汇总 ----------------
printf '\n%s==================== 安装汇总 ====================%s\n' "$C_B" "$C_0"
printf '  %-22s %-16s %s\n' "NAME" "IP" "RESULT"
for r in "${RES[@]}"; do
  IFS='|' read -r n ip rs <<< "$r"
  if [ "$rs" = "OK" ]; then
    printf '  %-22s %-16s %s✔%s\n' "$n" "$ip" "$C_G" "$C_0"
  else
    printf '  %-22s %-16s %s✘%s\n' "$n" "$ip" "$C_R" "$C_0"
  fi
done

if [ "$FAILED" -gt 0 ]; then
  printf '\n%s有 %d 台失败%s，登录对应机器看: journalctl -u image-cri-shim -n 80 --no-pager\n' "$C_R" "$FAILED" "$C_0"
  exit 1
fi

cat <<EOF

${C_G}全部 ${#IPS[@]} 台节点安装完成${C_0}
  仓库: ${ADDRESS}  (${AUTH})
  验证: ./check.sh                       # 当前机器体检
        kubectl get pods -A -o wide      # 观察新 Pod 是否正常拉镜像
  卸载: ./uninstall.sh                   # 同样的节点范围，逐台回滚

  提示: kubeadm upgrade 之后重跑一次 ./install.sh 即可（幂等）。
EOF
