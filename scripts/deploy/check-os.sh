#!/usr/bin/env bash
# 步骤 1：这台工作机能不能跑部署——Ubuntu 24.04、x86_64 或 aarch64、root 或免密 sudo。
# 不是 Ubuntu 24 就报错退出（plan.md 第 1 条）。
#
# 用法: check-os.sh [-c CONFIG]      -c 只是为了和其它步骤一致，这里不读配置
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: check-os.sh [-c CONFIG]\n'; }

while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done

[ -r /etc/os-release ] || die "读不了 /etc/os-release，无法判断系统"
OS_ID="$(. /etc/os-release && printf '%s' "${ID:-}")"
OS_VERSION="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
OS_NAME="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-${NAME:-未知}}")"
if [ "$OS_ID" != ubuntu ] || { [ "$OS_VERSION" != 24 ] && [[ "$OS_VERSION" != 24.* ]]; }; then
  die "只支持 Ubuntu 24.04，这台机器是: $OS_NAME（ID=$OS_ID，VERSION_ID=$OS_VERSION）"
fi

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  x86_64|aarch64) ;;
  *) die "只支持 x86_64 或 aarch64，这台机器是 $HOST_ARCH" ;;
esac

if [ "$(id -u)" -ne 0 ] && ! sudo -n true 2>/dev/null; then
  die "请用 root 运行，或者给 $(id -un) 配免密 sudo（脚本要装软件包、写 /usr/local、管理 ssh 密钥）"
fi

log_ok "工作机检查通过: $OS_NAME，$HOST_ARCH，当前用户 $(id -un)"
