#!/usr/bin/env bash
# 步骤 4.4：为每个节点准备 Terraform 目录——复制 platform-aws/deploy、生成 terraform.tfvars
# （pcr3 由 kms-policy.sh 算出）——然后 terraform init 和 plan。plan.md 第 4.4 条。
# 只做到 plan 为止；apply 在 tf-apply.sh（deploy.sh --apply）。
#
# apply 之前先用只读的 AWS 查询挡住几类改不回来的错误：AMI 的架构、机型是否支持 enclave、子网；
# plan 里若会改动、重建或删除已有的 KMS 密钥或实例，也停下。
# mark 桶本身在 Terraform 之外管理（main.tf 只写桶策略），这里不额外调用 s3api 检查或修改桶配置。
#
# 用法: tf-prepare.sh -c CONFIG [--pcrs-file FILE]
#      --pcrs-file：用指定的 image_pcrs_<arch>_<时间>.txt（默认取 $out_dir 里最新的一份）
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: tf-prepare.sh -c CONFIG [--pcrs-file FILE]\n'; }
PCRS_FILE_OPT=""
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    --pcrs-file) PCRS_FILE_OPT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done
cfg_load "${CONFIG:-$(default_config)}"

for c in aws terraform jq "$PYTHON"; do need_cmd "$c" "check-aws-env / check-build-env 步骤会装"; done
SRC="$(cfg src_dir)"
DEPLOY_SRC="$SRC/platform-aws/deploy"
[ -f "$DEPLOY_SRC/main.tf" ] && [ -f "$SRC/scripts/kms-policy.sh" ] ||
  die "源码目录里没有 platform-aws/deploy/main.tf: $SRC"$'\n'"  → 先运行 build 步骤: $SCRIPT_DIR/build.sh -c $CONFIG"
SSH_PUB="$(ssh_pub_path)"
[ -s "$SSH_PUB" ] || die "找不到 SSH 公钥 $SSH_PUB"$'\n'"  → 先运行 check-aws-env 步骤"

ARCH="$(cfg arch)"
NETWORK="$(cfg network)"
N="$(cfg_count node_keys)"
PCRS="$(resolve_pcrs_file "$ARCH")"
ARCH_WANT=x86_64
if [ "$ARCH" = aarch64 ]; then ARCH_WANT=arm64; fi

# 当前调用者扮演的角色管理 KMS 密钥；节点自己的父进程角色与它在同一个账户下。
ADMIN_ROLE_ARN="$(aws_admin_role_arn)"
[[ "$ADMIN_ROLE_ARN" =~ ^arn:[a-z0-9-]+:iam::[0-9]{12}:role/.+$ ]] ||
  die "admin_role_arn 的形式不对: $ADMIN_ROLE_ARN"
ACCT_PREFIX="${ADMIN_ROLE_ARN%%:role/*}"
log_info "PCR 记录: $PCRS（PCR0 $(read_pcr "$PCRS" PCR0 | cut -c1-16)…）"

# tf_pcrs tfvars文件：里面 pcr0、pcr1、pcr2 的值，用来比较新旧 tfvars 是不是同一个镜像。
tf_pcrs() { sed -n -E 's/^pcr[0-2] = "([0-9a-f]{96})".*/\1/p' "$1" | tr '\n' ' '; }

# ---- 只读预检 ----
log_info "预检 1/4：本机地址与安全组网段"
IPS="$(hostname -I 2>/dev/null || true)"
[ -n "$IPS" ] || die "取不到本机的 IP（hostname -I），无法核对本机是否在 ssh_cidr 里"
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  # cfg_node_list 的输出末尾没有换行，两段之间要补一个。
  mapfile -t CIDRS < <({ cfg_node_list ssh_cidr "$i" | sed 's/^/ssh /'; echo; cfg_node_list entry_cidr "$i" | sed 's/^/entry /'; echo; })
  if ! "$PYTHON" - "$IPS" "$nk" "${CIDRS[@]}" <<'PY'
import ipaddress, sys
ips = sys.argv[1].split()
nk = sys.argv[2]
try:
    ssh = [ipaddress.ip_network(a.split()[1]) for a in sys.argv[3:] if a.startswith("ssh ")]
    entry = [ipaddress.ip_network(a.split()[1]) for a in sys.argv[3:] if a.startswith("entry ")]
except (IndexError, ValueError) as e:
    print("[错误] 内部错误：读到的 ssh_cidr / entry_cidr 不对（脚本缺陷，请报告）: %s" % sys.argv[3:], file=sys.stderr)
    sys.exit(2)
if not ssh or not entry:
    print("[错误] 内部错误：没有读到节点 %s 的 ssh_cidr / entry_cidr（脚本缺陷，请报告）" % nk, file=sys.stderr)
    sys.exit(2)
def covered(nets):
    return [ip for ip in ips if any(ipaddress.ip_address(ip) in n for n in nets)]
if not covered(ssh):
    print("[错误] 节点 %s：本机的地址（%s）都不在 ssh_cidr 里：apply 之后安装步骤没法 ssh 到实例" % (nk, " ".join(ips)))
    print("  → 在 config.yml 节点 %s 的 ssh_cidr 里加上本机的私网 IP 或所在网段" % nk)
    sys.exit(1)
print("[信息] 节点 %s：本机地址 %s，其中 %s 可以 ssh 到实例" % (nk, " ".join(ips), " ".join(covered(ssh))))
if not covered(entry):
    print("[警告] 节点 %s：本机地址不在 entry_cidr 里：gateway 如果跑在本机，连不上实例的 7100 端口" % nk)
PY
  then
    exit 1
  fi
done

log_info "预检 2/4：AMI 与机型"
declare -A SEEN_AMI=() SEEN_ITYPE=()
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  n_region="$(cfg_at node_region "$i")"
  n_ami="$(cfg_at node_ami_id "$i")"
  n_itype="$(cfg_at node_instance_type "$i")"
  if [ -z "${SEEN_AMI[$n_region|$n_ami]:-}" ]; then
    AMI_JSON="$(aws ec2 describe-images --region "$n_region" --image-ids "$n_ami" --output json)" ||
      die "节点 $nk：查不到 AMI $n_ami（见上面的 aws 报错）"$'\n'"  → 检查 config.yml 中节点 $nk 的 ami_id 和 region"
    [ "$(jq -r '.Images | length' <<<"$AMI_JSON")" -ge 1 ] || die "节点 $nk：区域 $n_region 里没有 AMI $n_ami"
    AMI_ARCH="$(jq -r '.Images[0].Architecture' <<<"$AMI_JSON")"
    [ "$AMI_ARCH" = "$ARCH_WANT" ] ||
      die "节点 $nk：AMI $n_ami 的架构是 $AMI_ARCH，配置的 arch 是 $ARCH（$ARCH_WANT）"$'\n'"  → 换一个与 arch 一致的 AMI"
    [ "$(jq -r '.Images[0].State' <<<"$AMI_JSON")" = available ] ||
      die "节点 $nk：AMI $n_ami 的状态是 $(jq -r '.Images[0].State' <<<"$AMI_JSON")，不是 available"
    case "$(jq -r '.Images[0].Name' <<<"$AMI_JSON")" in
      *al2023*) ;;
      *) log_warn "节点 $nk：AMI 的名字里没有 al2023（$(jq -r '.Images[0].Name' <<<"$AMI_JSON")）。实例需要 Amazon Linux 2023（用户 ec2-user，包管理是 dnf）" ;;
    esac
    SEEN_AMI["$n_region|$n_ami"]=1
  fi
  if [ -z "${SEEN_ITYPE[$n_region|$n_itype]:-}" ]; then
    ITYPE_JSON="$(aws ec2 describe-instance-types --region "$n_region" --instance-types "$n_itype" --output json)" ||
      die "节点 $nk：查不到机型 $n_itype（见上面的 aws 报错）"$'\n'"  → 检查 config.yml 中节点 $nk 的 instance_type"
    [ "$(jq -r '.InstanceTypes | length' <<<"$ITYPE_JSON")" -ge 1 ] || die "节点 $nk：区域 $n_region 里没有机型 $n_itype"
    ITYPE_ARCHES="$(jq -r '(.InstanceTypes[0].ProcessorInfo.SupportedArchitectures // []) | join(",")' <<<"$ITYPE_JSON")"
    case ",$ITYPE_ARCHES," in
      *",$ARCH_WANT,"*) ;;
      *) die "节点 $nk：机型 $n_itype 支持 $ITYPE_ARCHES，不支持 $ARCH_WANT（配置的 arch 是 $ARCH）" ;;
    esac
    ITYPE_NITRO="$(jq -r '.InstanceTypes[0].NitroEnclavesSupport // "unsupported"' <<<"$ITYPE_JSON")"
    case "$ITYPE_NITRO" in
      supported|required) ;;
      *) die "节点 $nk：机型 $n_itype 不支持 Nitro Enclaves（NitroEnclavesSupport: $ITYPE_NITRO）"$'\n'"  → 换一个支持的机型，例如 c6g.large（arm64）或 c5a.xlarge（x86_64）" ;;
    esac
    log_info "$n_itype（$n_region）：$ITYPE_ARCHES，$ITYPE_NITRO，$(jq -r '.InstanceTypes[0].VCpuInfo.DefaultVCpus' <<<"$ITYPE_JSON") 个 vCPU"
    SEEN_ITYPE["$n_region|$n_itype"]=1
  fi
done

log_info "预检 3/4：子网"
declare -A SEEN_SUBNET=()
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  n_region="$(cfg_at node_region "$i")"
  n_subnet="$(cfg_at node_subnet_id "$i")"
  if [ -z "${SEEN_SUBNET[$n_region|$n_subnet]:-}" ]; then
    SUBNET_JSON="$(aws ec2 describe-subnets --region "$n_region" --subnet-ids "$n_subnet" --output json)" ||
      die "节点 $nk：查不到子网 $n_subnet（见上面的 aws 报错）"$'\n'"  → 检查 config.yml 中节点 $nk 的 subnet_id 和 region"
    [ "$(jq -r '.Subnets | length' <<<"$SUBNET_JSON")" -ge 1 ] || die "节点 $nk：区域 $n_region 里没有子网 $n_subnet"
    SEEN_SUBNET["$n_region|$n_subnet"]=1
  fi
done

log_info "预检 4/4：Terraform 目录、terraform.tfvars、init、plan"
declare -a HAD_STATE=()
LOCK_SRC=""
SUMMARY=""
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  dir="$(cfg_at tf_dir "$i")"
  role="$(cfg_at parent_role_name "$i")"
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir"
    (cd "$DEPLOY_SRC" && cp -a . "$dir/")
    log_info "已复制 platform-aws/deploy → $dir"
  else
    [ -f "$dir/main.tf" ] ||
      die "$dir 已经存在，但里面没有 main.tf，不是 Terraform 目录"$'\n'"  → 换一个 out_dir，或把这个目录移走"
    cmp -s "$dir/main.tf" "$DEPLOY_SRC/main.tf" ||
      log_warn "$dir/main.tf 与这次构建的源码里的不同（可能是旧版本）。脚本不会覆盖它。"
  fi
  parent_arn="$ACCT_PREFIX:role/$role"
  pcr3="$(cd "$SRC" && bash scripts/kms-policy.sh pcr3 "$parent_arn")" ||
    die "kms-policy.sh pcr3 失败（节点 $nk）"
  [[ "$pcr3" =~ ^[0-9a-f]{96}$ ]] || die "pcr3 不是 96 位十六进制: '$pcr3'"

  # terraform.tfvars：已存在且内容相同就跳过；不同会先给出 diff 并要求确认。
  new_tfvars="$(mktemp "${TMPDIR:-/tmp}/deploy-tfvars.XXXXXX")"
  _LIB_TMPFILES+=("$new_tfvars")
  "$PYTHON" "$SCRIPT_DIR/render.py" tfvars --config "$CONFIG" --node-index "$i" --pcrs-file "$PCRS" \
    --pcr3 "$pcr3" --admin-role-arn "$ADMIN_ROLE_ARN" --ssh-key "$SSH_PUB" >"$new_tfvars"

  # mainnet 上镜像换了（PCR 不同）不能用同一个已锁定的密钥：它不会放行新镜像。不改写，直接停下。
  if [ "$NETWORK" = mainnet ] && [ -s "$dir/terraform.tfstate" ] && [ -s "$dir/terraform.tfvars" ] &&
    [ "$(tf_pcrs "$dir/terraform.tfvars")" != "$(tf_pcrs "$new_tfvars")" ]; then
    die "节点 $nk 已有的 terraform.tfvars 里的 PCR 与这次构建的不同：这是一个新镜像。mainnet 上已锁定的 KMS 密钥不会放行它，换镜像要用新密钥、新 setup（docs/upgrade.md，platform-aws/deploy/target/main.tf）。脚本没有改动 $dir/terraform.tfvars"
  fi
  put_file 0644 "$dir/terraform.tfvars" <"$new_tfvars"

  HAD_STATE[$i]=no
  [ -s "$dir/terraform.tfstate" ] && HAD_STATE[$i]=yes
  if [ -n "$LOCK_SRC" ] && [ ! -f "$dir/.terraform.lock.hcl" ]; then
    # 各节点用同一个 provider 版本。
    cp "$LOCK_SRC" "$dir/.terraform.lock.hcl"
  fi
  log_info "terraform init（节点 $nk）"
  if ! out="$(terraform -chdir="$dir" init -input=false -no-color 2>&1)"; then
    printf '%s\n' "$out" | tail -n 30 >&2
    die "terraform init 失败: $dir"$'\n'"  → 多半是网络（registry.terraform.io）或 provider 缓存目录的权限问题"
  fi
  [ -n "$LOCK_SRC" ] || LOCK_SRC="$dir/.terraform.lock.hcl"

  # plan 文件按时间命名，已有的不覆盖：同一秒里再跑一次就等下一秒。
  ts="$(timestamp)"
  while [ -e "$dir/tfplan-$ts" ] || [ -e "$dir/plan-$ts.txt" ]; do
    sleep 1
    ts="$(timestamp)"
  done
  plan="$dir/tfplan-$ts"
  log_info "terraform plan（节点 $nk）→ $plan"
  if ! out="$(terraform -chdir="$dir" plan -input=false -no-color -out="$plan" 2>&1)"; then
    printf '%s\n' "$out" | write_owned 0644 "$dir/plan-$ts.txt"
    printf '%s\n' "$out" | tail -n 40 >&2
    die "terraform plan 失败（节点 $nk）: $dir"$'\n'"  → 完整输出在 $dir/plan-$ts.txt；常见原因是凭证缺权限，或 terraform.tfvars 里的值不对"
  fi
  printf '%s\n' "$out" | write_owned 0644 "$dir/plan-$ts.txt"
  printf '%s\n' "$out"

  actions="$(terraform -chdir="$dir" show -json "$plan")" || die "terraform show -json $plan 失败"
  counts="$(jq -r '(.resource_changes // [])[] | .change.actions | join("+")' <<<"$actions" | sort | uniq -c | sed -E 's/^ +//' | tr '\n' ';' | sed 's/;$//')"
  log_info "节点 $nk 的 plan 概要: ${counts:-没有资源变更}"
  if [ "${HAD_STATE[$i]}" = yes ]; then
    danger="$(jq -r '
      (.resource_changes // [])[]
      | select(.address | test("^(aws_kms_key|aws_instance)\\."))
      | select((.change.actions | all(. == "create" or . == "no-op")) | not)
      | "  \(.address): \(.change.actions | join("+"))"' <<<"$actions")"
    if [ -n "$danger" ]; then
      die "节点 $nk 的 plan 会改动、重建或删除已有的 KMS 密钥或实例，脚本停在这里:"$'\n'"$danger"$'\n'"  → 翻转 key_policy_locked 会让 Terraform 销毁并重建 KMS 密钥（mainnet 上不可恢复）；换实例会丢掉实例磁盘上的 sealing 状态。"$'\n'"  → 确实要这样做，就在 $dir 里手动 terraform apply。"
    fi
  fi
  SUMMARY+="$(printf '%-12s %s（%s）\n  pcr3        %s…\n  parent role %s\n' "$nk" "$dir" "$(cfg_at node_region "$i")" "${pcr3:0:24}" "$parent_arn")"
done

printf '\n节点与 Terraform 目录：\n%s' "$SUMMARY"
if [ "$NETWORK" = mainnet ]; then
  log_warn "mainnet：key_policy_locked = true。apply 之后 KMS 密钥策略永久不能修改，也删除不了这把密钥。"
fi
log_ok "Terraform 准备完成（$N 个节点，plan 已保存，尚未 apply）"
log_note "审阅上面的 plan 后执行 apply 并继续后面的步骤:"
log_note "  $SCRIPT_DIR/deploy.sh -c $CONFIG --apply --from tf-apply"
