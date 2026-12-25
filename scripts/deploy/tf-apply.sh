#!/usr/bin/env bash
# 步骤 4（续）：应用 tf-prepare.sh 保存的 plan，等实例运行起来，核对结果并打印私网 IP。
# 只有 deploy.sh --apply 才会走到这里。apply 之前把每个节点的变更概要摆出来并要求确认；
# plan 里只要有「新建」以外的动作（修改、重建、删除），就要输入完整的 yes。
#
# 用法: tf-apply.sh -c CONFIG
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: tf-apply.sh -c CONFIG\n'; }
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done
cfg_load "${CONFIG:-$(default_config)}"
for c in aws terraform jq; do need_cmd "$c" "check-aws-env 步骤会装"; done

NETWORK="$(cfg network)"
ARCH="$(cfg arch)"
ARCH_WANT=x86_64
if [ "$ARCH" = aarch64 ]; then ARCH_WANT=arm64; fi
N="$(cfg_count node_keys)"
ADMIN_ROLE_ARN="$(aws_admin_role_arn)"
ACCT_PREFIX="${ADMIN_ROLE_ARN%%:role/*}"

# ---- 先看每个节点的 plan，再决定要不要确认 ----
declare -a PLANS=() CHANGED=()
DESTROYED_NODES=()
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  dir="$(cfg_at tf_dir "$i")"
  plan="$(ls -1d "$dir"/tfplan-[0-9]* 2>/dev/null | sort | tail -n 1 || true)"
  [ -n "$plan" ] || die "节点 $nk 的目录里没有 tfplan-*（$dir）"$'\n'"  → 先运行: $SCRIPT_DIR/tf-prepare.sh -c $CONFIG"
  [ "$plan" -nt "$dir/terraform.tfvars" ] ||
    die "节点 $nk 的 plan（$plan）比 terraform.tfvars 旧，apply 它会应用过时的配置"$'\n'"  → 重新运行: $SCRIPT_DIR/deploy.sh -c $CONFIG --from tf-prepare --apply"
  if [ -e "$dir/terraform.tfstate" ] && [ "$dir/terraform.tfstate" -nt "$plan" ]; then
    die "节点 $nk 的 plan（$plan）比 terraform.tfstate 旧（state 在生成 plan 之后已变动，Terraform 会拒绝 apply 旧 plan）"$'\n'"  → 重新从 tf-prepare 运行以生成新的 plan: $SCRIPT_DIR/deploy.sh -c $CONFIG --from tf-prepare --apply"
  fi
  actions="$(terraform -chdir="$dir" show -json "$plan")" || die "terraform show -json 失败: $plan"
  PLANS+=("$plan")
  CHANGED+=(no)
  if jq -e '[(.resource_changes // [])[] | .change.actions[]] | any(. != "no-op")' <<<"$actions" >/dev/null; then
    CHANGED[$i]=yes
  fi
  if jq -e '[(.resource_changes // [])[] | .change.actions[]] | any(. != "no-op" and . != "create")' <<<"$actions" >/dev/null; then
    DESTROYED_NODES+=("$nk")
  fi
  log_info "节点 $nk（$dir）: $(jq -r '(.resource_changes // [])[] | .change.actions | join("+")' <<<"$actions" | sort | uniq -c | sed -E 's/^ +//' | tr '\n' ';' | sed 's/;$//; s/^$/没有变更/')"
done

NEED_APPLY=0
for ((i = 0; i < N; i++)); do [ "${CHANGED[$i]}" = yes ] && NEED_APPLY=1; done

if [ "$NEED_APPLY" -eq 1 ]; then
  printf '\n'
  for ((i = 0; i < N; i++)); do
    [ "${CHANGED[$i]}" = yes ] || continue
    log_note "将 apply: 节点 $(cfg_at node_keys "$i")（${PLANS[$i]}）"
  done
  if [ "$NETWORK" = mainnet ]; then
    log_warn "mainnet：key_policy_locked = true。apply 创建的 KMS 密钥的策略之后永久不能修改，这把密钥也删除不了。"
    log_warn "apply 之前确认 plan 里的 pcr0–pcr3、admin_role_arn、mark_bucket 都是对的。"
  fi
  if [ "${#DESTROYED_NODES[@]}" -gt 0 ]; then
    confirm_typed "上面的 plan 里有新建以外的动作（修改、重建或删除），涉及节点: ${DESTROYED_NODES[*]}。对它们执行 terraform apply ？" ||
      die "已取消，没有 apply。要改配置就改 config.yml 后重跑 tf-prepare"
  else
    confirm "对以上 $(printf '%s\n' "${CHANGED[@]}" | grep -c yes) 个节点执行 terraform apply ？" ||
      die "已取消，没有 apply"
  fi
  for ((i = 0; i < N; i++)); do
    [ "${CHANGED[$i]}" = yes ] || continue
    nk="$(cfg_at node_keys "$i")"
    dir="$(cfg_at tf_dir "$i")"
    log_info "terraform apply（节点 $nk）"
    if ! out="$(terraform -chdir="$dir" apply -input=false -no-color -auto-approve "${PLANS[$i]}" 2>&1)"; then
      printf '%s\n' "$out" | tail -n 40 >&2
      die "terraform apply 失败（节点 $nk）"$'\n'"  → 修复原因后请从 tf-prepare 重跑（生成新的 plan）再 apply: $SCRIPT_DIR/deploy.sh -c $CONFIG --from tf-prepare --apply"$'\n'"  → mainnet 上 CreateKey 被拒时: 确认角色有 kms:CreateKey、kms:PutKeyPolicy 权限，且未被 SCP/策略用条件键 kms:BypassPolicyLockoutSafetyCheck 禁止。"
    fi
    printf '%s\n' "$out" | tail -n 15
  done
else
  log_info "所有节点的 plan 都没有变更，不需要 apply"
fi

# ---- 核对：实例在运行、架构和 enclave 选项对、父进程角色的 ARN 就是算 pcr3 用的那个 ----
SUMMARY=""
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  dir="$(cfg_at tf_dir "$i")"
  role="$(cfg_at parent_role_name "$i")"
  n_region="$(cfg_at node_region "$i")"
  outputs="$(tf_outputs "$dir")"
  instance_id="$(tf_req "$outputs" instance_id)"
  parent_arn="$(tf_req "$outputs" parent_role_arn)"
  kms_arn="$(tf_req "$outputs" kms_key_arn)"
  kms_date="$(tf_req "$outputs" kms_key_creation_date)"
  [ "$parent_arn" = "$ACCT_PREFIX:role/$role" ] ||
    die "节点 $nk 的父进程角色是 $parent_arn，算 pcr3 时用的是 $ACCT_PREFIX:role/$role。密钥策略里的 PCR3 因此对不上，enclave 拿不到密钥"$'\n'"  → $dir 里的 terraform.tfvars（admin_role_arn）与已有的 state 不一致，请人工检查"
  if [ "$NETWORK" = mainnet ]; then
    policy="$(aws kms get-key-policy --region "$n_region" --key-id "$kms_arn" --policy-name default --query Policy --output text)" ||
      die "读不到 KMS 密钥策略: $kms_arn"
    case "$policy" in
      *kms:PutKeyPolicy*)
        die "节点 $nk 的 KMS 密钥策略里还有 kms:PutKeyPolicy，没有锁定（mainnet 的 runner 会拒绝启动）: $kms_arn" ;;
    esac
  fi
  state="$(aws ec2 describe-instances --region "$n_region" --instance-ids "$instance_id" --output json | jq -r '.Reservations[0].Instances[0].State.Name // ""')"
  if [ "$state" != running ]; then
    log_info "等待实例 $instance_id 进入 running（节点 $nk，$n_region）…"
    aws ec2 wait instance-running --region "$n_region" --instance-ids "$instance_id" >/dev/null ||
      die "实例 $instance_id 在 10 分钟内没有进入 running（最后看到的状态: $state）"
  fi
  inst="$(aws ec2 describe-instances --region "$n_region" --instance-ids "$instance_id" --output json | jq -c '.Reservations[0].Instances[0] // empty')"
  [ -n "$inst" ] || die "找不到实例 $instance_id"
  inst_arch="$(jq -r '.Architecture' <<<"$inst")"
  [ "$inst_arch" = "$ARCH_WANT" ] || die "实例 $instance_id 的架构是 $inst_arch，配置的 arch 是 $ARCH"
  [ "$(jq -r '.EnclaveOptions.Enabled' <<<"$inst")" = true ] ||
    die "实例 $instance_id 没有启用 Nitro Enclaves（EnclaveOptions.Enabled 不为 true）"
  ip="$(jq -r '.PrivateIpAddress // ""' <<<"$inst")"
  [ -n "$ip" ] || die "实例 $instance_id 没有私网 IP"
  SUMMARY+="$(printf '%-12s %-14s %-20s %-16s %s\n' "$nk" "$n_region" "$instance_id" "$ip" "${kms_arn##*/}")"
done

REGIONS="$(cfg_list node_region | sort -u | tr '\n' ',' | sed 's/,$//')"
printf '\n节点         区域           实例                 私网 IP           KMS key\n%s' "$SUMMARY"
log_ok "Terraform 已应用，$N 个节点核对通过（$REGIONS）"
