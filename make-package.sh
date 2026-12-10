#!/usr/bin/env bash
#
# 把当前目录打成离线发布包： dist/image-cri-shim-offline-<version>-<arch>.tar.gz
# 用法: ./make-package.sh
#
set -Eeuo pipefail
cd "$(dirname "$0")"

VER="$(tr -d ' \n' < VERSION)"
NAME="image-cri-shim-offline-${VER}-$(tr -d " \n" < ARCH)"
OUT="dist/${NAME}.tar.gz"

mkdir -p dist
rm -f "$OUT"

tar --exclude='./dist' --exclude='./.git' --exclude='./.github' \
    --exclude='*.tar.gz' \
    -czf "$OUT" \
    -C . \
    --transform "s,^\.,${NAME}," \
    ./install.sh ./install-node.sh ./uninstall.sh ./uninstall-node.sh ./check.sh ./fix-registry.sh ./VERSION ./ARCH ./README.md ./LICENSE ./bin ./conf

sha256sum "$OUT" > "${OUT}.sha256" 2>/dev/null || true

echo "生成: $OUT  ($(du -h "$OUT" | cut -f1))"
[ -f "${OUT}.sha256" ] && cat "${OUT}.sha256"
echo
echo "校验内容："
tar -tzf "$OUT" | head -20
