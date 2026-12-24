#!/usr/bin/env bash
# Build one format-6 setup per enclave runner: a threshold cluster of two or
# more signers, or, with SIGNING_MODE=single, one signer that holds whole keys.
#
# Default directories are platform-aws/node1..4 when those exist, otherwise
# platform-aws/deploy-node1..4. That order is the signer order. Each
# signer's name is the directory's node_key (calvin-node1, ...). A single-mode
# signer takes its one directory as the argument; it has no default.
#
# Shared lines come from governance/chains/hoodi.json (via setup-tool
# chain-lines) and from setup-test/signer-1.conf (client CA, approvers,
# deposit policy, bare_root_domains). PCRs come from the tfvars, and each
# signer's bucket and KMS key come from that directory. signer-admin setup
# draws one cluster_id and the salts; a second run is refused.
#
#   scripts/gen-node-setups.sh
#   scripts/gen-node-setups.sh platform-aws/deploy-node1 platform-aws/deploy-node2
#   SIGNING_MODE=single scripts/gen-node-setups.sh platform-aws/deploy-node1
#
# OUT_DIR defaults to setup-test/setups-nodes. CHAIN and -build default to hoodi,
# SIGNING_MODE to threshold.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out_dir=${OUT_DIR:-"$root/setup-test/setups-nodes"}
template=${SETUP_TEMPLATE:-"$root/setup-test/signer-1.conf"}
chain=${CHAIN:-hoodi}
build=${BUILD:-hoodi}
change_delay=${CHANGE_DELAY_SECONDS:-120}
mode=${SIGNING_MODE:-threshold}
admin=$root/signer-admin/bin/signer-admin
setup_tool=$root/signer-admin/bin/setup-tool
chain_json=$root/governance/chains/$chain.json

need() {
  command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 1; }
}

tfvar() {
  local file=$1 key=$2 line val
  if ! line=$(grep -m 1 -E "^[[:space:]]*${key}[[:space:]]*=" "$file"); then
    echo "missing $key in $file" >&2
    exit 1
  fi
  val=${line#*=}
  val=${val%%#*}
  val=${val#"${val%%[![:space:]]*}"}
  val=${val%"${val##*[![:space:]]}"}
  val=${val#\"}
  val=${val%\"}
  printf '%s\n' "$val"
}

emit_key() {
  local key=$1 out_key=${2:-$1} line val n=0
  while IFS= read -r line; do
    val=${line#*=}
    val=${val%%#*}
    val=${val#"${val%%[![:space:]]*}"}
    val=${val%"${val##*[![:space:]]}"}
    printf '%s = %s\n' "$out_key" "$val"
    n=$((n + 1))
  done < <(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$template" || true)
  [[ "$n" -gt 0 ]]
}

default_dirs() {
  local n
  for n in 1 2 3 4; do
    if [[ -d "$root/platform-aws/node$n" ]]; then
      printf '%s\n' "$root/platform-aws/node$n"
    elif [[ -d "$root/platform-aws/deploy-node$n" ]]; then
      printf '%s\n' "$root/platform-aws/deploy-node$n"
    else
      echo "missing terraform dir: $root/platform-aws/node$n or deploy-node$n" >&2
      exit 1
    fi
  done
}

need terraform
[[ -x "$admin" && -x "$setup_tool" ]] || { echo "missing $admin or $setup_tool; build signer-admin first" >&2; exit 1; }
[[ -f "$template" && -f "$chain_json" ]] || { echo "missing $template or $chain_json" >&2; exit 1; }

# signing_mode = single is one signer that holds whole keys (1 of 1 import
# orders), so it takes one directory, given as the argument. threshold takes
# two or more: the directories are the signer (share index) order.
case "$mode" in
  threshold|single) ;;
  *) echo "SIGNING_MODE must be threshold or single, got: $mode" >&2; exit 1 ;;
esac
if [[ "$mode" == single ]]; then
  [[ $# -eq 1 ]] || { echo "signing_mode = single takes exactly one terraform directory: pass it as the argument" >&2; exit 1; }
  dirs=("$1")
elif [[ $# -eq 0 ]]; then
  mapfile -t dirs < <(default_dirs)
else
  dirs=("$@")
  [[ ${#dirs[@]} -ge 2 ]] || { echo "a threshold cluster needs at least 2 terraform directories" >&2; exit 1; }
fi

names=()
buckets=()
regions=()
arns=()
dates=()
pcr0="" pcr1="" pcr2="" lock_days=""

for dir in "${dirs[@]}"; do
  [[ -d "$dir" ]] || { echo "not a directory: $dir" >&2; exit 1; }
  dir=$(cd "$dir" && pwd)
  tf="$dir/terraform.tfvars"
  [[ -f "$dir/terraform.tfstate" && -f "$tf" ]] || { echo "missing state or tfvars: $dir" >&2; exit 1; }
  name=$(tfvar "$tf" node_key)
  bucket=$(tfvar "$tf" mark_bucket)
  region=$(tfvar "$tf" region)
  days=$(tfvar "$tf" mark_min_lock_days)
  a=$(tfvar "$tf" pcr0)
  b=$(tfvar "$tf" pcr1)
  c=$(tfvar "$tf" pcr2)
  arn=$(terraform -chdir="$dir" output -raw kms_key_arn)
  date=$(terraform -chdir="$dir" output -raw kms_key_creation_date)
  [[ "$arn" == arn:aws:kms:"$region":* ]] || { echo "$name: kms_key_arn is not in $region: $arn" >&2; exit 1; }
  [[ "$date" == 20*T*Z ]] || { echo "$name: unexpected kms_key_creation_date: $date" >&2; exit 1; }
  for p in "$a" "$b" "$c"; do
    [[ "$p" =~ ^[0-9a-fA-F]{96}$ ]] || { echo "$name: PCR must be 96 hex chars: $p" >&2; exit 1; }
  done
  if [[ -z "$pcr0" ]]; then
    pcr0=$a pcr1=$b pcr2=$c lock_days=$days
  elif [[ "$a" != "$pcr0" || "$b" != "$pcr1" || "$c" != "$pcr2" ]]; then
    echo "$name: PCRs differ from the first node; allowed_image_measurements is shared" >&2
    exit 1
  elif [[ "$days" != "$lock_days" ]]; then
    echo "$name: mark_min_lock_days $days, first node has $lock_days" >&2
    exit 1
  fi
  names+=("$name")
  buckets+=("$bucket")
  regions+=("$region")
  arns+=("$arn")
  dates+=("$date")
done

mkdir -p "$out_dir"
for name in "${names[@]}"; do
  [[ ! -e "$out_dir/$name.setup" ]] || { echo "refusing to overwrite $out_dir/$name.setup" >&2; exit 1; }
done

conf="$out_dir/cluster.conf"
{
  printf '%s\n' \
    "setup_format_version = 6" \
    "signing_mode = $mode" \
    "handover_generation = 1" \
    ""
  "$setup_tool" chain-lines "$chain_json"
  printf '\n%s\n' \
    "max_keys = 8192" \
    "slashing_log_min_lock_days = $lock_days" \
    ""
  emit_key allowed_client_ca || { echo "template has no allowed_client_ca" >&2; exit 1; }
  emit_key approvers || { echo "template has no approvers" >&2; exit 1; }
  emit_key approvals_needed || { echo "template has no approvals_needed" >&2; exit 1; }
  printf '%s\n' "change_delay_seconds = $change_delay"
  printf '%s\n' "allowed_image_measurements = nitro 0x$pcr0 0x$pcr1 0x$pcr2"
  if ! emit_key bare_root_domains; then
    printf '%s\n' "bare_root_domains = randao"
  fi
  printf '\n%s\n' \
    "time_policy.protocol = nts" \
    "time_policy.max_bound_ms = 100" \
    "time_policy.max_sample_bound_ms = 100"
  if ! emit_key deposit_policy.min_activation_balance; then
    emit_key min_activation_balance deposit_policy.min_activation_balance || { echo "template has no min_activation_balance" >&2; exit 1; }
    emit_key max_effective_balance deposit_policy.max_effective_balance || { echo "template has no max_effective_balance" >&2; exit 1; }
    emit_key withdrawal_credentials deposit_policy.withdrawal_credentials || { echo "template has no withdrawal_credentials" >&2; exit 1; }
    emit_key allowed_deposit_amounts deposit_policy.allowed_deposit_amounts || { echo "template has no allowed_deposit_amounts" >&2; exit 1; }
  else
    emit_key deposit_policy.max_effective_balance
    emit_key deposit_policy.withdrawal_credentials
    emit_key deposit_policy.allowed_deposit_amounts
  fi
  printf '\n'
  for i in "${!names[@]}"; do
    printf '%s\n' \
      "[signer ${names[$i]}]" \
      "platform = nitro" \
      "slashing_log_store.bucket = ${buckets[$i]}" \
      "slashing_log_store.region = ${regions[$i]}" \
      "sealing_key_release.region = ${regions[$i]}" \
      "sealing_key_release.kms_key_id = ${arns[$i]}" \
      "sealing_key_release.kms_key_creation_date = ${dates[$i]}" \
      ""
  done
} >"$conf"

"$admin" setup -build "$build" -out "$out_dir" "$conf"
for name in "${names[@]}"; do
  "$setup_tool" check -platform nitro -chain "$chain_json" "$out_dir/$name.setup"
done
