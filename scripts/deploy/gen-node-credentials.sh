#!/usr/bin/env bash
# 步骤 6：一个节点的 writer credentials——enclave 写 S3 mark 日志用的 access key，
# 用这个节点的 KMS 密钥以 encryption context purpose=record-creds 加密后的密文。
# plan.md 第 6 条；做法沿用 scripts/deploy/gen-writer-credentials.sh，每次只处理一个 Terraform 目录。
#
#   输出: $out_dir/credentials/<node_key>.kms               密文，安装步骤把它放到实例的
#                                                            /var/lib/signer-runner/record/writer-credentials.kms
#         $out_dir/credentials/<node_key>.access-key-id.txt  对应 access key 的 ID（不是秘密）
#
# 当前 AWS 身份必须是 KMS 密钥的管理员角色（admin_role_arn）：只有它能做 purpose=record-creds 的加密。
# 已经有 <node_key>.kms 时直接跳过：再跑一次会多建一把 access key（IAM 每个用户最多两把）。
#
# 用法: gen-node-credentials.sh -c CONFIG TERRAFORM_DIR
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: gen-node-credentials.sh -c CONFIG TERRAFORM_DIR\n'; }
TF_DIR_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "未知参数: $1"$'\n'"  → $(usage)" ;;
    *) [ -z "$TF_DIR_ARG" ] || die "只能给一个 Terraform 目录"$'\n'"  → $(usage)"; TF_DIR_ARG="$1"; shift ;;
  esac
done
[ -n "$TF_DIR_ARG" ] || die "要给出节点的 Terraform 目录"$'\n'"  → $(usage)"
# set -x 会把 access key 的私钥打进日志。
if [[ $- == *x* ]]; then die "不要在 set -x 下运行这个脚本：它会打印 access key 的私钥"; fi
umask 077
cfg_load "${CONFIG:-$(default_config)}"
for c in aws jq base64 shred terraform; do need_cmd "$c"; done

dir="$(readlink -f "$TF_DIR_ARG")"
[ -d "$dir" ] || die "目录不存在: $TF_DIR_ARG"
nk=""
n_region=""
for ((i = 0; i < $(cfg_count node_keys); i++)); do
  if [ "$(cfg_at tf_dir "$i")" = "$dir" ]; then
    nk="$(cfg_at node_keys "$i")"
    n_region="$(cfg_at node_region "$i")"
  fi
done
[ -n "$nk" ] || die "$dir 不是这份配置里任何一个节点的 Terraform 目录（应当是 <out_dir>/deploy-<node_key>）"

CRED_DIR="$(cfg credentials_dir)"
kms_out="$CRED_DIR/$nk.kms"
id_out="$CRED_DIR/$nk.access-key-id.txt"
if [ -e "$kms_out" ] || [ -e "$id_out" ]; then
  if [ -s "$kms_out" ] && [ -s "$id_out" ]; then
    log_ok "已存在，跳过: $kms_out（不重复创建 access key。要换新的，先把它移走）"
    exit 0
  fi
  die "$kms_out 和 $id_out 只存在其中一个，状态不一致。"$'\n'"  → 把它们移走后重跑（重跑会新建一把 access key）"
fi

outputs="$(tf_outputs "$dir")"
kms_arn="$(tf_req "$outputs" kms_key_arn)"
user="$(tf_req "$outputs" record_writer_user)"
[ "$user" = "signer-record-writer-$nk" ] || die "节点 $nk 的 record writer 是 $user，预期 signer-record-writer-$nk"
case "$kms_arn" in
  "arn:aws:kms:$n_region:"[0-9]*":key/"*) ;;
  *) die "节点 $nk 的 kms_key_arn 不在区域 $n_region: $kms_arn" ;;
esac
region="${kms_arn#arn:aws:kms:}"
region="${region%%:*}"

# 先确认当前凭证能读到这把密钥（也就是密钥的管理员）。
aws kms describe-key --region "$region" --key-id "$kms_arn" --output text --query 'KeyMetadata.KeyArn' >/dev/null ||
  die "读不了 KMS 密钥 $kms_arn"$'\n'"  → 当前 AWS 身份必须是这把密钥的管理员角色（admin_role_arn）"

n="$(aws iam list-access-keys --user-name "$user" --output json | jq -r '.AccessKeyMetadata | length')"
if [ "$n" -ge 2 ]; then
  die "IAM 用户 $user 已经有 $n 把 access key（上限 2），没法再建"$'\n'"  → 确认哪一把不再用后删掉它: aws iam delete-access-key --user-name $user --access-key-id <ID>"
fi
if [ "$n" -eq 1 ]; then
  log_info "$user 已有 1 把 access key，这次再建一把（旧的留着，不自动删除）"
fi

mkdir -p "$CRED_DIR"
chmod 700 "$CRED_DIR"
work="$(mktemp -d "${TMPDIR:-/tmp}/writer-creds.XXXXXX")"
chmod 700 "$work"
# shred_work：明文只存在于这个临时目录里，用完立刻抹掉（退出时也会再调用一次）。
shred_work() {
  local f
  [ -n "${work:-}" ] && [ -d "$work" ] || return 0
  for f in "$work"/* "$work"/.[!.]*; do
    [ -e "$f" ] && shred -u "$f" 2>/dev/null
  done
  rm -rf "$work"
  work=""
}
on_exit shred_work

log_info "为 $user 创建 access key（私钥不打印）"
aws iam create-access-key --user-name "$user" --output json >"$work/ck.json" || die "aws iam create-access-key 失败"
key_id="$(jq -er '.AccessKey.AccessKeyId' "$work/ck.json")" || die "aws 的返回里没有 AccessKeyId"
jq -ec '{access_key_id: .AccessKey.AccessKeyId, secret_access_key: .AccessKey.SecretAccessKey}' "$work/ck.json" >"$work/creds.json" ||
  die "aws 的返回里没有 SecretAccessKey"

if ! aws kms encrypt --region "$region" --key-id "$kms_arn" --encryption-context purpose=record-creds \
  --plaintext "fileb://$work/creds.json" --query CiphertextBlob --output text | base64 -d >"$work/blob"; then
  shred_work
  die "kms encrypt 失败。刚建的 access key 还没用上，把它删掉:"$'\n'"      aws iam delete-access-key --user-name $user --access-key-id $key_id"$'\n'"  → 只有 admin_role_arn 这个角色能做 purpose=record-creds 的加密"
fi
[ -s "$work/blob" ] || { shred_work; die "kms encrypt 返回了空的密文（access key $key_id 没有用上，请删除它）"; }

# 落盘：noclobber 保证不会盖掉已有的文件。
set -o noclobber
cat "$work/blob" >"$kms_out"
printf '%s\n' "$key_id" >"$id_out" || { rm -f "$kms_out"; set +o noclobber; die "写入 $id_out 失败"; }
set +o noclobber
chmod 600 "$kms_out" "$id_out"
shred_work

log_ok "节点 $nk 的 writer credentials 已生成"
log_note "密文: $kms_out"
log_note "access key: $key_id（ID 记录在 $id_out）"
