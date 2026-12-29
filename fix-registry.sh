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

on_err() {
  local rc=$?
  err "第 ${LINENO} 行失败 (rc=$rc): ${BASH_COMMAND}"
  exit "$rc"
}
trap on_err ERR

usage() {
  cat <<'EOF'
用法: fix-registry.sh [选项]

      --registry HOST:PORT   仓库地址              (默认 sealos.hub:5000)
      --mode M               auto|http|ca|skip|off  (默认 auto)
      --ca PATH              指定 CA 文件（HTTPS 自签名时）
      --auth USER:PASS       同时把仓库凭据写进 containerd
      --host-ip IP           仓库 IP（默认自动从 /etc/hosts 的 registry/git/master/nfs 推断）
      --certs-d DIR          certs.d 目录           (默认 /etc/containerd/certs.d)
      --no-restart           不重启 containerd（默认按需重启）
      --quiet                安静模式
      --dry-run              只打印，不改系统
  -h, --help                 显示帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --registry) REGISTRY="${2:?}"; shift 2 ;;
    --mode)     MODE="${2:?}"; shift 2 ;;
    --ca)       CA_FILE="${2:?}"; shift 2 ;;
    --certs-d)  CERTS_D="${2:?}"; shift 2 ;;
    --auth)     REGISTRY_AUTH="${2:?}"; shift 2 ;;
    --host-ip)  REGISTRY_IP="${2:?}"; shift 2 ;;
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
REGISTRY_AUTH="${REGISTRY_AUTH:-}"
REGISTRY_IP="${REGISTRY_IP:-}"
CONTAINERD_CFG="${CONTAINERD_CFG:-/etc/containerd/config.toml}"
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
NEED_RESTART=0

# ---------- 前置：域名 / certs.d / 凭据 ----------
# 从 /etc/hosts 推断仓库 IP：优先 registry，其次 git、master*、nfs
detect_registry_ip() {
  [ -n "$REGISTRY_IP" ] && { printf '%s' "$REGISTRY_IP"; return 0; }
  case "$HOST" in
    *[!0-9.]*) : ;;          # 不是纯 IP，才需要推断
    *) return 0 ;;
  esac
  local key ip
  for key in registry git master nfs; do
    ip="$(awk -v k="$key" '
      /^[[:space:]]*#/ { next }
      NF >= 2 {
        for (i = 2; i <= NF; i++) {
          if ($i == k || (k == "master" && $i ~ /^master[0-9]*$/)) { print $1; exit }
        }
      }' "$HOSTS_FILE" 2>/dev/null)"
    [ -n "$ip" ] && { printf '%s' "$ip"; return 0; }
  done
  return 0
}

ensure_hosts() {
  case "$HOST" in
    *[!0-9.]*) : ;;                       # 域名，需要能解析
    *) return 0 ;;                        # 直接用的 IP，跳过
  esac

  local cur ip
  cur="$(getent hosts "$HOST" 2>/dev/null | awk '{print $1}' | head -1 || true)"
  ip="$(detect_registry_ip)"

  if [ -n "$cur" ]; then
    if [ -n "$ip" ] && [ "$cur" != "$ip" ]; then
      warn "$HOST 解析到 $cur，但 $HOSTS_FILE 里 registry/git/master/nfs 是 $ip，请确认是否指错"
    fi
    ok "$HOST 已可解析: $cur"
    return 0
  fi

  if [ -z "$ip" ]; then
    warn "$HOST 解析不到，且 $HOSTS_FILE 里找不到 registry/git/master/nfs 的 IP；请用 --host-ip 指定"
    return 1
  fi

  log "$HOST 解析不到，按 $HOSTS_FILE 的 registry/git/master/nfs 推断 IP=$ip，写入"
  if [ "$DRYRUN" = 1 ]; then
    printf '  [dry-run] 追加一行: %s\t%s\n' "$ip" "$HOST"
    return 0
  fi
  cp -a "$HOSTS_FILE" "$HOSTS_FILE.bak-$(date +%s)"
  printf '%s\t%s\n' "$ip" "$HOST" >>"$HOSTS_FILE"
  cur="$(getent hosts "$HOST" 2>/dev/null | awk '{print $1}' | head -1 || true)"
  [ -n "$cur" ] && ok "$HOST -> $cur" || warn "写入后仍解析不到，请检查 $HOSTS_FILE"
}

# containerd 没有 config_path 时，certs.d 里的 hosts.toml 根本不会被读取
ensure_certs_d() {
  command -v containerd >/dev/null 2>&1 || { warn "没有 containerd，跳过 certs.d 检查"; return 0; }
  local cur
  cur="$(containerd config dump 2>/dev/null | awk '/io\.containerd\.grpc\.v1\.cri"\.registry\]/{f=1} f && /config_path *=/{gsub(/.*config_path *= *"|".*/,""); print; exit}')"
  if [ "$cur" = "$CERTS_D" ]; then ok "containerd 已启用 certs.d ($CERTS_D)"; return 0; fi
  log "containerd 的 config_path 是 \"${cur}\"（未启用 certs.d），hosts.toml 会被忽略"
  [ -f "$CONTAINERD_CFG" ] || { warn "找不到 $CONTAINERD_CFG，请手动设置 config_path=\"$CERTS_D\""; return 1; }
  if [ "$DRYRUN" = 1 ]; then
    printf '  [dry-run] 在 %s 设置 config_path = "%s"，然后重启 containerd\n' "$CONTAINERD_CFG" "$CERTS_D"
    NEED_RESTART=1; return 0
  fi
  local bk="$CONTAINERD_CFG.bak-$(date +%s)"
  cp -a "$CONTAINERD_CFG" "$bk"
  sed -i "/\[plugins.\"io.containerd.grpc.v1.cri\".registry\]/,/config_path/ s|config_path *= *\"[^\"]*\"|config_path = \"$CERTS_D\"|" "$CONTAINERD_CFG"
  if containerd config dump >/dev/null 2>&1; then
    ok "已设置 config_path=$CERTS_D（备份: $bk）"; NEED_RESTART=1
  else
    warn "改后配置校验失败，已回滚"; cp -a "$bk" "$CONTAINERD_CFG"; return 1
  fi
}

# 仅 hosts.toml 的 skip_verify 在部分 containerd 版本/路径下不生效，
# 同时把 CRI 的 insecure_skip_verify 写进 config.toml 做双保险
write_containerd_tls_skip() {
  [ -f "$CONTAINERD_CFG" ] || return 0
  if containerd config dump 2>/dev/null | grep -q "registry.configs.\"$REGISTRY\".tls"; then
    ok "containerd 已有 $REGISTRY 的 tls 配置"; return 0
  fi
  if [ "$DRYRUN" = 1 ]; then
    printf '  [dry-run] 在 %s 追加 registry.configs."%s".tls (insecure_skip_verify = true)\n' "$CONTAINERD_CFG" "$REGISTRY"
    return 0
  fi
  cp -a "$CONTAINERD_CFG" "$CONTAINERD_CFG.bak-$(date +%s)" 2>/dev/null || true
  cat >>"$CONTAINERD_CFG" <<EOF

[plugins."io.containerd.grpc.v1.cri".registry.configs."$REGISTRY".tls]
  insecure_skip_verify = true
EOF
  if containerd config dump >/dev/null 2>&1; then
    ok "已写入 $REGISTRY 的 insecure_skip_verify (config.toml)"; NEED_RESTART=1
  else
    warn "写入 tls 后配置校验失败，请检查 $CONTAINERD_CFG"
  fi
}

write_containerd_auth() {
  [ -n "$REGISTRY_AUTH" ] || return 0
  local u="${REGISTRY_AUTH%%:*}" p="${REGISTRY_AUTH#*:}"
  if containerd config dump 2>/dev/null | grep -q "registry.configs.\"$REGISTRY\".auth"; then
    ok "containerd 已有 $REGISTRY 的凭据"; return 0
  fi
  [ -f "$CONTAINERD_CFG" ] || return 0
  if [ "$DRYRUN" = 1 ]; then
    printf '  [dry-run] 在 %s 追加 registry.configs."%s".auth\n' "$CONTAINERD_CFG" "$REGISTRY"; return 0
  fi
  cp -a "$CONTAINERD_CFG" "$CONTAINERD_CFG.bak-$(date +%s)" 2>/dev/null || true
  cat >>"$CONTAINERD_CFG" <<EOF

[plugins."io.containerd.grpc.v1.cri".registry.configs."$REGISTRY".auth]
  username = "$u"
  password = "$p"
EOF
  if containerd config dump >/dev/null 2>&1; then ok "已写入 $REGISTRY 的仓库凭据"; NEED_RESTART=1
  else warn "写入凭据后配置校验失败，请检查 $CONTAINERD_CFG"; fi
}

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
grab_ca() { # $1 = 输出文件（默认 $DIR/ca.crt）
  local out="${1:-$DIR/ca.crt}" tmp
  tmp="$(mktemp)"
  timeout 10 openssl s_client -connect "$REGISTRY" -servername "$HOST" -showcerts </dev/null >"$tmp" 2>/dev/null || true
  mkdir -p "$(dirname "$out")"
  awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' "$tmp" \
    | awk 'BEGIN{n=0} /BEGIN CERT/{n++} {buf[n]=buf[n] $0 "\n"} END{if(n>0) printf "%s", buf[n]}' >"$out"
  rm -f "$tmp"
  [ -s "$out" ]
}

emit() { # emit <hosts.toml 内容>
  if [ "$DRYRUN" = 1 ]; then printf '  [dry-run] 将写入 %s：\n' "$TOML"; printf '%s\n' "$1" | sed 's/^/      /'
  else printf '%s\n' "$1" >"$TOML"; chmod 0644 "$TOML"; fi
}

# CA 是否覆盖当前主机名（SAN / CN）。Go 要求 SAN，缺失即视为不覆盖
ca_covers_host() {
  local f="$1" san
  [ -s "$f" ] || return 1
  san="$(openssl x509 -in "$f" -noout -ext subjectAltName 2>/dev/null || true)"
  echo "$san" | grep -qiE "DNS:$HOST([, ]|$)|IP Address:$HOST([, ]|$)" && return 0
  return 1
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
  if command -v crictl >/dev/null 2>&1; then
    out="$(timeout 60 crictl pull "${REGISTRY}/probe-nonexistent:v0" 2>&1 || true)"
    # crictl 自身不可用（未配置 endpoint 等）时退回 nerdctl
    case "$out" in
      *"not found"*|*"manifest unknown"*|*"x509"*|*"tls:"*|*"HTTP response to HTTPS"*) ;;
      *) out="$(timeout 60 nerdctl -n k8s.io pull "${REGISTRY}/probe-nonexistent:v0" 2>&1 || true)" ;;
    esac
  else
    out="$(timeout 60 nerdctl -n k8s.io pull "${REGISTRY}/probe-nonexistent:v0" 2>&1 || true)"
  fi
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

ensure_hosts
ensure_certs_d
write_containerd_auth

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
      write_containerd_tls_skip
    else
      log "仓库是 HTTPS 自签名，尝试安装 CA"
      caf="$DIR/ca.crt"
      if [ -n "$CA_FILE" ]; then
        [ -f "$CA_FILE" ] || die "CA 文件不存在: $CA_FILE"
        if [ "$DRYRUN" = 0 ]; then cp -f "$CA_FILE" "$DIR/ca.crt"; chmod 0644 "$DIR/ca.crt"; fi
        caf="$CA_FILE"
        ok "使用指定 CA: $CA_FILE"
      elif [ "$DRYRUN" = 1 ]; then
        caf="$(mktemp)"
        if grab_ca "$caf"; then ok "（dry-run）已取到服务端证书"; else warn "未能取到证书"; fi
      else
        if grab_ca; then ok "已从服务端抓取证书: $DIR/ca.crt"; else warn "未能抓取证书链"; fi
      fi

      if [ -s "$caf" ] && ! ca_covers_host "$caf"; then
        warn "证书 SAN 不覆盖 $HOST（$(openssl x509 -in "$caf" -noout -ext subjectAltName 2>/dev/null | tail -1 | tr -d ' ')），只能 skip_verify"
        [ "$DRYRUN" = 0 ] && rm -f "$DIR/ca.crt"
        write_https skip
        write_containerd_tls_skip
      else
        write_https ca
      fi
      [ "$DRYRUN" = 1 ] && rm -f "$caf"
    fi
    ;;
  dead)
    die "无法连通 $REGISTRY（http/https 都失败）。检查地址、端口、防火墙、DNS/hosts"
    ;;
esac

# ---------- 最终验证（certs.d 是拉取时动态读取的，通常无需重启 containerd） ----------
if [ "$DRYRUN" = 1 ]; then exit 0; fi

if [ "$NEED_RESTART" = 1 ] && [ "$DO_RESTART" = 1 ]; then
  log "配置有变更，重启 containerd 使其生效"
  restart_containerd
fi

if ! command -v nerdctl >/dev/null 2>&1 && ! command -v crictl >/dev/null 2>&1; then
  warn "没有 nerdctl/crictl，跳过拉取验证"
else
  if transport_ok; then
    ok "验证通过：containerd 已能与该仓库正常握手"
  else
    warn "当前还没生效，重启 containerd 再试"
    restart_containerd
    if transport_ok; then
      ok "验证通过：重启 containerd 后握手正常"
    else
      if grep -q 'skip_verify' "$TOML" 2>/dev/null || containerd config dump 2>/dev/null | grep -q 'insecure_skip_verify = true'; then
        err "验证失败：即使跳过证书校验仍拉不通，请检查仓库地址/网络/认证"
      else
        warn "装 CA 仍失败（可能证书缺少 IP SAN 或链不全），回退为 skip_verify"
        write_https skip
        write_containerd_tls_skip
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
