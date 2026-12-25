#!/usr/bin/env bash
# 步骤 4.1–4.3：AWS 侧的工具。aws cli 没有就装，并确认凭证可用、得到 admin_role_arn；
# terraform 没有就通过官方 apt 源安装；~/.ssh/id_ed25519.pub 没有就用 ssh-keygen 创建。
# plan.md 第 4.1–4.3 条。
#
# 用法: check-aws-env.sh [-c CONFIG]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: check-aws-env.sh [-c CONFIG]\n'; }

while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done
cfg_load "${CONFIG:-$(default_config)}"

# ---- 4.1 aws cli ----
# 官方安装脚本会校验下载包的签名，装到 /usr/local/aws-cli，并在 /usr/local/bin 建 aws。
if ! command -v aws >/dev/null 2>&1 && [ ! -x /usr/local/bin/aws ]; then
  apt_ensure curl unzip ca-certificates
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/deploy-awscli.XXXXXX")"
  on_exit "rm -rf '$tmp'"
  log_info "安装 AWS CLI v2（awscli.amazonaws.com 的官方安装脚本）"
  curl -fsSL https://awscli.amazonaws.com/v2/install.sh -o "$tmp/install.sh" ||
    die "下载 AWS CLI 安装脚本失败"$'\n'"  → 检查网络后重试，或按 AWS 文档自己安装 aws cli"
  as_root bash "$tmp/install.sh" --system || die "AWS CLI 安装脚本运行失败（输出见上）"
  hash -r
fi
command -v aws >/dev/null 2>&1 || die "找不到 aws 命令（安装后应在新终端里可见）"
log_info "AWS CLI: $(aws --version 2>&1)"

# 凭证可用，而且调用者是一个 IAM 角色：KMS 密钥的管理员角色就是它。
ADMIN_ROLE_ARN="$(aws_admin_role_arn)"
case "$ADMIN_ROLE_ARN" in
  arn:*:iam::*:role/*) ;;
  *) die "aws iam get-role 返回的不是 IAM 角色的 ARN: $ADMIN_ROLE_ARN" ;;
esac
log_ok "AWS 凭证可用，admin_role_arn: $ADMIN_ROLE_ARN"

# ---- 4.2 terraform（官方 apt 源）----
# main.tf 要求 terraform >= 1.9。
install_terraform() {
  local tmp keyring list codename fp_old fp_new arch
  apt_ensure gnupg wget curl ca-certificates
  keyring=/usr/share/keyrings/hashicorp-archive-keyring.gpg
  list=/etc/apt/sources.list.d/hashicorp.list
  codename="$(. /etc/os-release && printf '%s' "${UBUNTU_CODENAME:-}")"
  [ -n "$codename" ] || die "/etc/os-release 里没有 UBUNTU_CODENAME，写不出 HashiCorp apt 源"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/deploy-terraform.XXXXXX")"
  on_exit "rm -rf '$tmp'"
  fingerprint() {
    gpg --no-default-keyring --keyring "$1" --with-colons --fingerprint 2>/dev/null |
      awk -F: '$1 == "fpr" { print $10; exit }'
  }
  wget -qO- https://apt.releases.hashicorp.com/gpg | gpg --dearmor --yes -o "$tmp/keyring.gpg" 2>/dev/null ||
    die "取不到 HashiCorp 的 GPG 公钥（apt.releases.hashicorp.com/gpg）"
  fp_new="$(fingerprint "$tmp/keyring.gpg")"
  [ -n "$fp_new" ] || die "下载到的 HashiCorp 公钥读不出指纹"
  fp_old=""
  [ ! -s "$keyring" ] || fp_old="$(fingerprint "$keyring")"
  if [ -n "$fp_old" ] && [ "$fp_old" != "$fp_new" ]; then
    log_warn "系统里已有的 HashiCorp 公钥（指纹 $fp_old）与官网现在的（$fp_new）不同，可能是换了签名密钥"
    log_warn "请对照 https://developer.hashicorp.com/terraform/install 核对后，在接下来的提示里决定是否替换"
  fi
  if [ "$fp_old" = "$fp_new" ]; then
    log_info "HashiCorp apt 源的公钥已是现状: $keyring"
  else
    put_root_file 0644 "$keyring" <"$tmp/keyring.gpg"
    log_info "HashiCorp 公钥指纹: $fp_new"
  fi
  arch="$(dpkg --print-architecture)"
  printf 'deb [arch=%s signed-by=%s] https://apt.releases.hashicorp.com %s main\n' "$arch" "$keyring" "$codename" |
    put_root_file 0644 "$list"
  apt_ensure terraform
}

if ! command -v terraform >/dev/null 2>&1; then
  install_terraform
fi
command -v terraform >/dev/null 2>&1 || die "找不到 terraform 命令"
TF_VERSION="$(terraform version -json | jq -r '.terraform_version')"
if [ "$(printf '%s\n1.9\n' "$TF_VERSION" | sort -V | head -n 1)" != 1.9 ]; then
  die "terraform $TF_VERSION 太旧，main.tf 要求 >= 1.9"$'\n'"  → 升级: apt-get install --only-upgrade terraform"
fi
log_ok "Terraform 可用: $TF_VERSION"

# ---- 4.3 ssh 密钥 ----
SSH_KEY="$(ssh_key_path)"
SSH_PUB="$(ssh_pub_path)"
mkdir -p "$(dirname "$SSH_KEY")"
chmod 700 "$(dirname "$SSH_KEY")"
if [ -s "$SSH_PUB" ]; then
  if [ ! -s "$SSH_KEY" ]; then
    die "有 $SSH_PUB，但私钥 $SSH_KEY 不在。terraform 会用这个公钥，之后却没有私钥能登录实例"$'\n'"  → 把私钥放回原处，或把公钥移走后重跑（会生成新密钥）"
  fi
elif [ -s "$SSH_KEY" ]; then
  # 私钥在而公钥丢了：从私钥恢复，不生成新密钥。
  ssh-keygen -y -P "" -f "$SSH_KEY" >"$SSH_PUB"
  log_info "从已有的私钥恢复了公钥: $SSH_PUB"
else
  need_cmd ssh-keygen "apt 包 openssh-client"
  ssh-keygen -t ed25519 -N "" -C "tee-signer-deploy $(id -un)@$(hostname -s 2>/dev/null || hostname)" -f "$SSH_KEY" >/dev/null
  log_info "已生成 ssh 密钥: $SSH_KEY"
fi
log_ok "SSH 密钥就绪: $(ssh-keygen -lf "$SSH_PUB")"
