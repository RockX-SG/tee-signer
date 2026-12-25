#!/usr/bin/env bash
# 步骤 7：生成所有节点的 setup。plan.md 第 7 条。
#   1. 拼出 cluster.conf：plan.md 的模板（allowed_client_ca、approvers、approvals_needed、
#      bare_root_domains、deposit_policy.*、allowed_fee_recipients）+ 链参数（setup-tool chain-lines）
#      + 每个节点的 KMS 密钥和 mark 桶（terraform output）。
#   2. signer-admin setup 把它编码成二进制的 <node_key>.setup（只抽一次 cluster_id 和 salt）。
#   3. setup-tool check 逐个校验。
#
# mainnet 用 CHAIN=mainnet BUILD=mainnet CHANGE_DELAY_SECONDS=172800，hoodi 用 120。
# 手续费地址取自 config.yml：链文件里的是仓库的占位地址，chain-lines 输出的那几行会被换成配置里的值
#（解析器不允许同一个 key 出现两次），所以不需要改源码。
#
# $out_dir/setups/ 里已经有整套 setup 时不重新生成（再抽一次 cluster_id 会得到另一套 signer）：
# 本次渲染的 cluster.conf 与现存的一致才跳过。
#
# 用法: gen-setups.sh -c CONFIG [--pcrs-file FILE]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: gen-setups.sh -c CONFIG [--pcrs-file FILE]\n'; }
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
for c in jq terraform "$PYTHON"; do need_cmd "$c"; done

SETUPS="$(cfg setups_dir)"
HOST_BIN="$(cfg host_bin_dir)"
SETUP_TOOL="$HOST_BIN/setup-tool"
SIGNER_ADMIN="$HOST_BIN/signer-admin"
CHAIN_JSON="$(cfg chain_json)"
CA_FILE="$(cfg allowed_client_ca_file)"
NETWORK="$(cfg network)"
MODE="$(cfg signing_mode)"
N="$(cfg_count node_keys)"
[ -x "$SETUP_TOOL" ] && [ -x "$SIGNER_ADMIN" ] && [ -s "$CHAIN_JSON" ] ||
  die "缺少 setup-tool、signer-admin 或链文件（$HOST_BIN，$CHAIN_JSON）"$'\n'"  → 先运行 build 步骤: $SCRIPT_DIR/build.sh -c $CONFIG"
[ -s "$CA_FILE" ] || die "找不到 allowed_client_ca: $CA_FILE"$'\n'"  → 先运行 gen-certs 步骤: $SCRIPT_DIR/gen-certs.sh -c $CONFIG"
PCRS="$(resolve_pcrs_file "$(cfg arch)")"
WANT_PCRS="$(read_pcr "$PCRS" PCR0) $(read_pcr "$PCRS" PCR1) $(read_pcr "$PCRS" PCR2)"

work="$(mktemp -d "${TMPDIR:-/tmp}/deploy-setups.XXXXXX")"
on_exit "rm -rf '$work'"
nodes_json="$work/nodes.json"
chain_lines="$work/chain-lines.txt"
chain_err="$work/chain-lines.err"
new_conf="$work/cluster.conf"

# ---- 每个节点的 KMS 密钥（已 apply 的 terraform 输出），顺便核对 tfvars 里的 PCR 就是这次的镜像 ----
{
  printf '['
  for ((i = 0; i < N; i++)); do
    nk="$(cfg_at node_keys "$i")"
    dir="$(cfg_at tf_dir "$i")"
    outputs="$(tf_outputs "$dir")"
    got="$(sed -n -E 's/^pcr[0-2] = "([0-9a-f]{96})".*/\1/p' "$dir/terraform.tfvars" | tr '\n' ' ' | sed 's/ $//')"
    [ "$got" = "$WANT_PCRS" ] ||
      die "节点 $nk 的 terraform.tfvars 里的 PCR 与这次的镜像记录（$PCRS）不同。KMS 密钥策略放行的是 tfvars 里的那个镜像，setup 不能钉另一个:"$'\n'"  tfvars: $got"$'\n'"  记录:   $WANT_PCRS"
    [ "$i" -eq 0 ] || printf ','
    printf '{"node_key":"%s","kms_key_arn":%s,"kms_key_creation_date":%s}' "$nk" \
      "$(jq -c '.kms_key_arn.value' <<<"$outputs")" "$(jq -c '.kms_key_creation_date.value' <<<"$outputs")"
  done
  printf ']\n'
} >"$nodes_json"

# ---- 链参数 ----
"$SETUP_TOOL" chain-lines "$CHAIN_JSON" >"$chain_lines" 2>"$chain_err" ||
  { cat "$chain_err" >&2; die "setup-tool chain-lines 失败: $CHAIN_JSON"; }
[ -s "$chain_lines" ] && grep -q '^genesis_validators_root = ' "$chain_lines" ||
  die "setup-tool chain-lines 的输出里没有 genesis_validators_root: $CHAIN_JSON"
[ ! -s "$chain_err" ] || log_warn "setup-tool chain-lines 在标准错误上输出: $(tr '\n' ' ' <"$chain_err")"
log_info "链参数: $CHAIN_JSON；chain-lines 里链文件自带的 allowed_fee_recipients（仓库的占位地址）$(grep -c '^allowed_fee_recipients = ' "$chain_lines") 行已换成 config.yml 里的手续费地址"

"$PYTHON" "$SCRIPT_DIR/render.py" cluster-conf --config "$CONFIG" --pcrs-file "$PCRS" \
  --chain-lines "$chain_lines" --nodes "$nodes_json" >"$new_conf"

# verify_setups：每个 setup 过 setup-tool check，并核对 signer 名、signing_mode、cluster_id、policy_root。
verify_setups() {
  local i nk f chk err shown cid sha mode proot cluster_id="" policy_root=""
  declare -A seen=()
  for ((i = 0; i < N; i++)); do
    nk="$(cfg_at node_keys "$i")"
    f="$SETUPS/$nk.setup"
    [ -s "$f" ] || die "缺少 $f"
    err="$work/check.err"
    if ! chk="$("$SETUP_TOOL" check -platform nitro -chain "$CHAIN_JSON" "$f" 2>"$err")"; then
      cat "$err" >&2
      die "setup-tool check 没有通过: $f"
    fi
    [ ! -s "$err" ] || log_warn "setup-tool check 的提示: $(tr '\n' ' ' <"$err")"
    [ "$(awk '$1 == "signer" { print $2 }' <<<"$chk")" = "$nk" ] || die "$f 里的 signer 名不是 $nk"
    mode="$(awk '$1 == "signing_mode" { print $2 }' <<<"$chk")"
    [ "$mode" = "$MODE" ] || die "$f 的 signing_mode 是 $mode，配置是 $MODE"
    sha="$(awk '$1 == "setup_sha256" { print $2 }' <<<"$chk")"
    proot="$(awk '$1 == "policy_root" { print $2 }' <<<"$chk")"
    cid="$(sed -n 's/^cluster_id = //p' < <("$SETUP_TOOL" show "$f"))"
    [[ "$cid" =~ ^0x[0-9a-f]{64}$ ]] || die "从 $f 里读不出 cluster_id"
    if [ "$i" -eq 0 ]; then
      cluster_id="$cid"
      policy_root="$proot"
    else
      [ "$cid" = "$cluster_id" ] || die "$nk.setup 的 cluster_id 与第一个节点不同"
      [ "$proot" = "$policy_root" ] || die "$nk.setup 的 policy_root 与第一个节点不同"
    fi
    [ -z "${seen[$sha]:-}" ] || die "$nk.setup 与 ${seen[$sha]}.setup 的 setup_sha256 相同"
    seen[$sha]="$nk"
    printf '  %-12s setup_sha256 %s\n' "$nk" "$sha"
  done
  log_info "cluster_id $cluster_id，signing_mode $MODE"
}

# ---- 已有的 setup：整套都在就只校验；只有一部分就停下，不覆盖 ----
all_here=yes
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  [ -s "$SETUPS/$nk.setup" ] || all_here=no
done
[ -s "$SETUPS/cluster.conf" ] || all_here=no
for f in "$SETUPS"/*.setup; do
  [ -e "$f" ] || continue
  base="$(basename "$f" .setup)"
  ok=no
  for ((i = 0; i < N; i++)); do [ "$(cfg_at node_keys "$i")" = "$base" ] && ok=yes; done
  [ "$ok" = yes ] || die "$SETUPS 里有不属于这份配置的 setup: $f（每个 setup 绑定一个 cluster_id，不能混放）"$'\n'"  → 把它移走后重跑"
done
if [ "$all_here" = yes ]; then
  if cmp -s "$SETUPS/cluster.conf" "$new_conf"; then
    verify_setups
    log_ok "setup 已存在且校验通过，没有重新生成: $SETUPS"
    exit 0
  fi
  diff -u "$SETUPS/cluster.conf" "$new_conf" | sed -n '1,60p' >&2 || true
  die "$SETUPS/cluster.conf 与按现在的配置渲染出来的不同，脚本不会重新生成：再运行一次 signer-admin setup 会抽到新的 cluster_id，等于换了一套 signer。"$'\n'"  → 确实要换，把 $SETUPS 整个目录移走后重跑（实例上的 signer 也要按 docs/upgrade.md 换 setup）"
fi
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  [ ! -e "$SETUPS/$nk.setup" ] ||
    die "$SETUPS 里已经有 $nk.setup，但不是整套。signer-admin setup 会拒绝覆盖它，脚本也不会替你删除。"$'\n'"  → 把 $SETUPS 里现有的 setup 移走后重跑"
done

# ---- 生成 ----
mkdir -p "$SETUPS"
put_file 0644 "$SETUPS/cluster.conf" <"$new_conf"
log_info "signer-admin setup -build $NETWORK（只在这里抽一次 cluster_id 和 salt）"
if ! out="$("$SIGNER_ADMIN" setup -build "$NETWORK" -out "$SETUPS" "$SETUPS/cluster.conf" 2>&1)"; then
  printf '%s\n' "$out" >&2
  die "signer-admin setup 拒绝了 cluster.conf（原因见上）"$'\n'"  → 改 config.yml 后重跑；cluster.conf 的内容在 $SETUPS/cluster.conf"
fi
printf '%s\n' "$out" | write_owned 0644 "$SETUPS/gen-$(timestamp).log"
printf '%s\n' "$out"

verify_setups
log_ok "setup 已生成（$N 个节点）: $SETUPS"
log_note "每个节点安装时用的是自己的 $SETUPS/<node_key>.setup"
