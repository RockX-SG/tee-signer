#!/usr/bin/env bash
# 步骤 3.1：编译环境。确保 make、docker.io、docker-buildx 已通过 apt 安装，Go 1.26 可用。
# plan.md 第 3.1 条。Python 库不在这里装：它们在 requirements.txt 里，脚本缺了会停下并提示。
#
# 用法: check-build-env.sh [-c CONFIG]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

GO_VERSION=go1.26.0
# 编译之外，后面的步骤还要用到这些命令。仓库的 make deps（scripts/deps.sh）内部自己调用 sudo，所以 sudo 也要在。
PKGS=(make docker.io docker-buildx git curl wget ca-certificates jq openssl file openssh-client sudo)

usage() { printf '用法: check-build-env.sh [-c CONFIG]\n'; }

while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done

apt_ensure "${PKGS[@]}"
command -v python3 >/dev/null 2>&1 || apt_ensure python3
command -v curl >/dev/null 2>&1 || apt_ensure curl
command -v jq >/dev/null 2>&1 || apt_ensure jq
cfg_load "${CONFIG:-$(default_config)}"

# ---- Docker ----
if ! docker info >/dev/null 2>&1; then
  as_root systemctl enable --now docker >/dev/null 2>&1 || true
  docker info >/dev/null 2>&1 ||
    die "当前用户用不了 Docker（docker info 失败）"$'\n'"  → root 以外的用户要在 docker 组里: sudo usermod -aG docker \$USER，然后重新登录"$'\n'"  → 服务状态: systemctl status docker"
fi
docker buildx version >/dev/null 2>&1 || die "docker buildx 不可用（apt 包 docker-buildx）"

# ---- Go 1.26 ----
go_ok() {
  command -v go >/dev/null 2>&1 && [[ "$(GOTOOLCHAIN=local go version 2>/dev/null || true)" == "go version go1.26"* ]]
}

# install_go：按 plan.md 的命令装 go1.26.0。下载后先比对 go.dev 公布的 sha256，再解压到 /usr/local。
# /usr/local/go 已经是别的版本时先确认，旧版本备份为 /usr/local/go.bak.<时间>。
install_go() {
  local goarch tarball tmp want old ts rc line
  case "$(cfg host_arch)" in
    x86_64) goarch=amd64 ;;
    aarch64) goarch=arm64 ;;
  esac
  tarball="$GO_VERSION.linux-$goarch.tar.gz"
  old="$(head -n 1 /usr/local/go/VERSION 2>/dev/null || true)"
  [ -x /usr/local/go/bin/go ] || old=""
  if [ -n "$old" ] || [ -e /usr/local/go ]; then
    [ -n "$old" ] || old="无法识别的内容"
    confirm "/usr/local/go 已经存在（$old）。把它备份成 /usr/local/go.bak.<时间> 后安装 $GO_VERSION ？" ||
      die "已取消，没有改动 /usr/local/go"$'\n'"  → 想保留原来的 Go，就自己把它装到 PATH 能找到的位置后重跑"
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/deploy-go.XXXXXX")"
  on_exit "rm -rf '$tmp'"
  log_info "下载 https://go.dev/dl/$tarball"
  curl -fsSL "https://go.dev/dl/?mode=json&include=all" -o "$tmp/dl.json" ||
    die "取不到 go.dev 的下载清单，无法核对 sha256，不安装未校验的文件"
  want="$(jq -r --arg v "$GO_VERSION" --arg f "$tarball" \
    '[.[] | select(.version == $v) | .files[] | select(.filename == $f) | .sha256][0] // ""' "$tmp/dl.json")"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "go.dev 的清单里找不到 $tarball 的 sha256"
  curl -fsSL "https://go.dev/dl/$tarball" -o "$tmp/$tarball" || die "下载 $tarball 失败"
  printf '%s  %s\n' "$want" "$tmp/$tarball" | sha256sum -c - >/dev/null ||
    die "$tarball 的 sha256 与 go.dev 公布的不一致，没有安装"
  ts="$(timestamp)"
  if [ -e /usr/local/go ]; then
    [ ! -e "/usr/local/go.bak.$ts" ] || die "备份目录已存在: /usr/local/go.bak.$ts"
    as_root mv /usr/local/go "/usr/local/go.bak.$ts" || die "备份 /usr/local/go 失败"
    log_info "旧的 Go 已备份: /usr/local/go.bak.$ts"
  fi
  as_root tar -C /usr/local -xzf "$tmp/$tarball" || die "解压 $tarball 到 /usr/local 失败"
  # lib.sh 是在脚本启动时把它加进 PATH 的，那时还没有这个目录；现在补上，后面的检查才找得到新装的 go。
  PATH="/usr/local/go/bin:$PATH"
  # plan.md: 把 go 的 PATH 写进 ~/.bashrc（已经有过就不重复写）。
  rc="$(invoking_home)/.bashrc"
  line='export PATH=$PATH:/usr/local/go/bin:$(go env GOPATH)/bin'
  if [ -e "$rc" ] && grep -qF '/usr/local/go/bin' "$rc"; then
    log_info "$rc 里已经有 go 的 PATH"
  else
    printf '%s\n' "$line" >>"$rc"
    log_info "已把 go 的 PATH 写入 $rc"
  fi
}

if go_ok; then
  log_info "Go 已经可用: $(GOTOOLCHAIN=local go version)"
else
  install_go
  go_ok || die "安装之后 go 仍不可用: $(GOTOOLCHAIN=local go version 2>&1 || true)"
fi

# 编译要下载依赖并构建 Docker 镜像，磁盘不够会在半路失败。
free_gb() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1048576 }'; }
for d in "$OUT_DIR" /var/lib/docker; do
  [ -d "$d" ] || continue
  if [ "$(free_gb "$d")" -lt 40 ]; then
    log_warn "$d 所在文件系统只剩 $(free_gb "$d") GB，完整编译（含 Docker 镜像）建议至少 40 GB"
  fi
done

log_ok "编译环境就绪: $(make --version | head -n 1)，$(docker --version)，$(docker buildx version | cut -d' ' -f2)，$(GOTOOLCHAIN=local go version)"
