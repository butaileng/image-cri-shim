#!/usr/bin/env bash
#
# fix-registry.sh —— 让 containerd/kubelet 能拉取私有仓库镜像
#
# 背景：
#   nerdctl pull --insecure-registry 只对 nerdctl 自己生效；
#   kubelet 走 CRI 调 containerd，没有这个开关，只能读 containerd 的配置。
#   本脚本自动探测仓库是 HTTP 还是 自签名 HTTPS，并写好 certs.d 配置。
#
# 用法：
#   ./fix-registry.sh                          # 自动探测 sealos.hub:5000
#   ./fix-registry.sh --registry 10.0.0.1:5000
#   ./fix-registry.sh --mode http|ca|skip|auto
#   ./fix-registry.sh --ca /path/to/ca.crt     # 指定 CA（HTTPS 自签名时）
#   ./fix-registry.sh --dry-run                # 只看结论，不改文件
#   ./fix-registry.sh --no-restart             # 写完不重启 containerd
#
set -Eeuo pipefail

REGISTRY="${REGISTRY:-sealos.hub:5000}"
MODE="auto"           # auto | http | ca | skip | off
CA_FILE=""
DO_RESTART=1
DRYRUN=0
CERTS_D="${CERTS_D:-/etc/containerd/certs.d}"
QUIET=0

if [ -t 1 ]; then C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_0=$'\033[0m'
else C_R=; C_G=; C_Y=; C_B=; C_0=; fi
log(){ [ "$QUIET" = 1 ] || printf '%s[%s]%s %s\n' "$C_B" "$(date +%H:%M:%S)" "$C_0" "$*"; }
ok(){ printf '%s  ✔%s %s\n' "$C_G" "$C_0" "$*"; }
warn(){ printf '%s  ! %s%s\n' "$C_Y" "$C_0" "$*" >&2; }
err(){ printf '%s  ✘ %s%s\n' "$C_R" "$C_0" "$*" >&2; }
die(){ err "$*"; exit 1; }
run(){ if [ "$DRYRUN" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else "$@"; fi; }

usage(){ sed -n '2,20p' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --registry) REGISTRY="${2:?}"; shift 2 ;;
    --mode)     MODE="${2:?}"; shift 2 ;;
    --ca)       CA_FILE="${2:?}"; shift 2 ;;
    --certs-d)  CERTS_D="${2:?}"; shift 2 ;;
    --no-restart) DO_RESTART=0; shift ;;
    --quiet)    QUIET=1; shift ;;
    --dry-run)  DRYRUN=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *)          die "未知参数: $1" ;;
  esac
done

[ "$(id -u)" = "0" ] || die "请用 root 运行"
case "$MODE" in auto|http|ca|skip|off) ;; *) die "--mode 只能是 auto|http|ca|skip|off" ;; esac

HOST="${REGISTRY%%:*}"
PORT="${REGISTRY##*:}"; [ "$PORT" = "$REGISTRY" ] && PORT=443

DIR="$CERTS_D/$REGISTRY"
TOML="$DIR/hosts.toml"

# ---------- 探测 ----------
http_ok()  { curl -s -o /dev/null -m 6 "http://$REGISTRY/v2/" 2>/dev/null; }
https_ok() { curl -s -o /dev/null -m 6 "https://$REGISTRY/v2/" 2>/dev/null; }          # 证书可信
https_any(){ curl -sk -o /dev/null -m 6 "https://$REGISTRY/v2/" 2>/dev/null; }         # 忽略证书

probe() {
  if https_ok; then echo trusted
  elif https_any; then echo selfsigned
  elif http_ok; then echo plainhttp
  else echo dead
  fi
}

# 从服务端抓证书链，取最后一张当 CA
grab_ca() {
  local out
  out="$(mktemp)"
  timeout 10 openssl s_client -connect "$REGISTRY" -servername "$HOST" -showcerts </dev/null >"$out" 2>/dev/null || true
  awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' "$out" \
    | awk 'BEGIN{n=0} /BEGIN CERT/{n++} {buf[n]=buf[n] $0 "\n"} END{if(n>0) printf "%s", buf[n]}' >"$DIR/ca.crt"
  rm -f "$out"
  [ -s "$DIR/ca.crt" ]
}

emit() { # emit <hosts.toml 内容>
  if [ "$DRYRUN" = 1 ]; then printf '  [dry-run] 将写入 %s：\n' "$TOML"; printf '%s\n' "$1" | sed 's/^/      /'
  else printf '%s\n' "$1" >"$TOML"; chmod 0644 "$TOML"; fi
}

write_http() {
  run mkdir -p "$DIR"
  emit "# 由 fix-registry.sh 生成 $(date -Is)：仓库为明文 HTTP
server = \"http://${REGISTRY}\"

[host.\"http://${REGISTRY}\"]
  capabilities = [\"pull\", \"resolve\", \"push\"]"
}

write_https() { # $1 = ca | skip
  run mkdir -p "$DIR"
  if [ "$1" = "ca" ]; then
    emit "# 由 fix-registry.sh 生成 $(date -Is)：HTTPS + 私有 CA
server = \"https://${REGISTRY}\"

[host.\"https://${REGISTRY}\"]
  capabilities = [\"pull\", \"resolve\", \"push\"]
  ca = \"${DIR}/ca.crt\""
  else
    emit "# 由 fix-registry.sh 生成 $(date -Is)：HTTPS 自签名，跳过校验
server = \"https://${REGISTRY}\"

[host.\"https://${REGISTRY}\"]
  capabilities = [\"pull\", \"resolve\", \"push\"]
  skip_verify = true"
  fi
}

restart_containerd() {
  [ "$DO_RESTART" = 1 ] || { warn "未重启 containerd，改动需手动生效"; return; }
  run systemctl restart containerd
  [ "$DRYRUN" = 1 ] && return 0
  local i
  for i in $(seq 1 20); do
    systemctl is-active --quiet containerd && { ok "containerd 已重启"; return; }
    sleep 1
  done
  warn "containerd 20s 内未 active，检查: journalctl -u containerd -n 50"
}

# 用“拉一个不存在的镜像”来判定传输层是否通：
# 只要报的是 not found / manifest unknown / unauthorized 就说明 TLS/HTTP 已通
transport_ok() {
  local out
  out="$(timeout 60 nerdctl -n k8s.io pull "${REGISTRY}/probe-nonexistent:v0" 2>&1 || true)"
  case "$out" in
    *x509*|*"tls:"*|*"server gave HTTP response to HTTPS"*|*"connection refused"*|*"i/o timeout"*|*"no such host"*)
      echo "$out" | tail -2 >&2; return 1 ;;
    *) return 0 ;;
  esac
}

# ---------- 主流程 ----------
log "仓库: $REGISTRY   当前探测: $(probe)"

if [ "$MODE" = "off" ]; then
  ok "按 --mode off 跳过"
  exit 0
fi

DETECTED="$(probe)"
case "$MODE" in
  auto) : ;;
  http) DETECTED=plainhttp ;;
  ca)   DETECTED=selfsigned ;;   # 走下面的 CA 分支
  skip) DETECTED=skip ;;
esac

case "$DETECTED" in
  trusted)
    ok "仓库是 HTTPS 且证书已被系统信任，无需修改"
    ;;
  plainhttp)
    log "仓库是明文 HTTP，写 certs.d 配置"
    write_http
    ;;
  selfsigned|skip)
    if [ "$MODE" = "skip" ]; then
      log "按要求写 HTTPS + skip_verify"
      write_https skip
    else
      log "仓库是 HTTPS 自签名，尝试安装 CA"
      if [ -n "$CA_FILE" ]; then
        [ -f "$CA_FILE" ] || die "CA 文件不存在: $CA_FILE"
        [ "$DRYRUN" = 0 ] && { cp -f "$CA_FILE" "$DIR/ca.crt"; chmod 0644 "$DIR/ca.crt"; }
        ok "使用指定 CA: $CA_FILE"
      else
        [ "$DRYRUN" = 0 ] && { if grab_ca; then ok "已从服务端抓取 CA: $DIR/ca.crt"; else warn "未能抓取证书链"; fi; }
      fi
      write_https ca
    fi
    ;;
  dead)
    die "无法连通 $REGISTRY（http/https 都失败）。检查地址、端口、防火墙、DNS/hosts"
    ;;
esac

# ---------- 最终验证（certs.d 是拉取时动态读取的，通常无需重启 containerd） ----------
if [ "$DRYRUN" = 1 ]; then exit 0; fi

if ! command -v nerdctl >/dev/null 2>&1; then
  warn "没有 nerdctl，跳过拉取验证（可用 crictl pull 自行验证）"
else
  if transport_ok; then
    ok "验证通过：containerd 已能与该仓库正常握手（未重启 containerd）"
  else
    warn "当前还没生效，重启 containerd 再试"
    restart_containerd
    if transport_ok; then
      ok "验证通过：重启 containerd 后握手正常"
    else
      if grep -q 'skip_verify' "$TOML" 2>/dev/null; then
        err "验证失败：即使跳过证书校验仍拉不通，请检查仓库地址/网络/认证"
      else
        warn "装 CA 仍失败（可能证书缺少 IP SAN 或链不全），回退为 skip_verify"
        write_https skip
        restart_containerd
        if transport_ok; then ok "已回退 skip_verify，验证通过"; else err "仍然失败，请检查仓库与网络"; exit 1; fi
      fi
    fi
  fi
fi

cat <<EOF

  当前配置: $TOML
EOF
[ -f "$TOML" ] && sed 's/^/    /' "$TOML"
cat <<EOF

  提示:
    · 这是**每台 node** 都要做的；kubelet 直连 containerd 拉镜像，不受 nerdctl 参数影响
    · 若想全局信任该 CA（对 nerdctl/crictl/docker 都生效），可改用系统信任库：
        RHEL 系: cp ca.crt /etc/pki/ca-trust/source/anchors/ && update-ca-trust
        Debian 系: cp ca.crt /usr/local/share/ca-certificates/ && update-ca-certificates
    · 关掉本脚本的自动修复：install-node.sh --registry-tls off
EOF
