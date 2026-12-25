#!/usr/bin/env bash
# 步骤 9：客户端配置，都写到 $out_dir/gateway/：
#   gateway.yml           gateway 的配置（plan.md 第 9 条，字段见 gateway/README.md）
#   cloud-<node_key>.json signer-admin 连接各个 signer 用的文件（attestation 的钉与 gateway.yml 相同，
#                         客户端证书用管理叶子 admin-client）
#   cluster.json          signer-admin 的拓扑：节点名 → cloud-<node_key>.json 和 <node_key>.setup
#
# 每个节点钉三样东西：实例的私网 IP、PCR0–PCR2（镜像）、setup_sha256（这个 signer 的 setup）。
# mainnet 另外钉 key_release_sha256（KMS 密钥规则的哈希，用已 apply 的密钥算，keyrelease.py）。
#
# 用法: gen-client-configs.sh -c CONFIG [--pcrs-file FILE]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: gen-client-configs.sh -c CONFIG [--pcrs-file FILE]\n'; }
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
for c in aws jq terraform "$PYTHON"; do need_cmd "$c"; done

GATEWAY="$(cfg gateway_dir)"
SETUP_TOOL="$(cfg host_bin_dir)/setup-tool"
CHAIN_JSON="$(cfg chain_json)"
SETUPS="$(cfg setups_dir)"
CERT="$(cfg cert_dir)"
PROD="$(cfg prod)"
N="$(cfg_count node_keys)"
ARCH_WANT=x86_64
if [ "$(cfg arch)" = aarch64 ]; then ARCH_WANT=arm64; fi

[ -x "$SETUP_TOOL" ] && [ -s "$CHAIN_JSON" ] || die "缺少 setup-tool 或链文件（$CHAIN_JSON）"$'\n'"  → 先运行 build 步骤"
for f in client.pem client-key.pem admin-client.pem admin-client-key.pem; do
  [ -s "$CERT/$f" ] || die "缺少证书 $CERT/$f"$'\n'"  → 先运行 gen-certs 步骤: $SCRIPT_DIR/gen-certs.sh -c $CONFIG"
done
PCRS="$(resolve_pcrs_file "$(cfg arch)")"

work="$(mktemp -d "${TMPDIR:-/tmp}/deploy-client-configs.XXXXXX")"
on_exit "rm -rf '$work'"
nodes_json="$work/nodes.json"
: >"$nodes_json"
printf '[' >"$nodes_json"

for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  dir="$(cfg_at tf_dir "$i")"
  n_region="$(cfg_at node_region "$i")"
  outputs="$(tf_outputs "$dir")"
  instance_id="$(tf_req "$outputs" instance_id)"
  kms_arn="$(tf_req "$outputs" kms_key_arn)"
  inst="$(aws ec2 describe-instances --region "$n_region" --instance-ids "$instance_id" --output json | jq -c '.Reservations[0].Instances[0] // empty')"
  [ -n "$inst" ] || die "节点 $nk：找不到实例 $instance_id（可能已被终止）"
  [ "$(jq -r '.State.Name' <<<"$inst")" = running ] ||
    die "节点 $nk：实例 $instance_id 的状态是 $(jq -r '.State.Name' <<<"$inst")，不是 running（gateway 连不上一个没在运行的 signer）"$'\n'"  → 先运行 install-runner 步骤"
  ip="$(jq -r '.PrivateIpAddress // ""' <<<"$inst")"
  [ -n "$ip" ] || die "节点 $nk：实例 $instance_id 没有私网 IP"

  err="$work/check.err"
  if ! chk="$("$SETUP_TOOL" check -platform nitro -chain "$CHAIN_JSON" "$SETUPS/$nk.setup" 2>"$err")"; then
    cat "$err" >&2
    die "节点 $nk：setup-tool check 没有通过: $SETUPS/$nk.setup"
  fi
  sha="$(awk '$1 == "setup_sha256" { print $2 }' <<<"$chk")"
  [ "$(awk '$1 == "signer" { print $2 }' <<<"$chk")" = "$nk" ] || die "$SETUPS/$nk.setup 不是节点 $nk 的 setup"

  # key_release_sha256：runner 在启动时读到的密钥规则的哈希。
  if [ "$PROD" = true ]; then
    kr="$("$PYTHON" "$SCRIPT_DIR/keyrelease.py" --kms-key-arn "$kms_arn" --require-locked)" ||
      die "节点 $nk：算不出可以钉的 key_release_sha256（原因见上）"
  else
    kr="$("$PYTHON" "$SCRIPT_DIR/keyrelease.py" --kms-key-arn "$kms_arn")" ||
      die "节点 $nk：读不了 KMS 密钥 $kms_arn（原因见上）"
    [ "$(jq -r '.locked' <<<"$kr")" = true ] ||
      log_info "节点 $nk：KMS 密钥规则未锁定（hoodi 用 key_policy_locked = false，这是预期的），不写 key_release_sha256"
  fi
  krel="$(jq -r '.key_release_sha256' <<<"$kr")"
  log_info "节点 $nk: $ip:7100，setup_sha256 $sha，key_release_sha256 $krel"

  [ "$i" -eq 0 ] || printf ',' >>"$nodes_json"
  jq -c -n --arg nk "$nk" --arg ip "$ip" --arg sha "$sha" --arg krel "$krel" \
    '{node_key: $nk, private_ip: $ip, setup_sha256: $sha, key_release_sha256: $krel}' >>"$nodes_json"
done
printf ']\n' >>"$nodes_json"

mkdir -p "$GATEWAY"
"$PYTHON" "$SCRIPT_DIR/render.py" gateway-yml --config "$CONFIG" --pcrs-file "$PCRS" \
  --chain-json "$CHAIN_JSON" --nodes "$nodes_json" | put_file 0644 "$GATEWAY/gateway.yml"
for ((i = 0; i < N; i++)); do
  nk="$(cfg_at node_keys "$i")"
  "$PYTHON" "$SCRIPT_DIR/render.py" cloud-json --config "$CONFIG" --node-index "$i" --pcrs-file "$PCRS" \
    --nodes "$nodes_json" | put_file 0644 "$GATEWAY/cloud-$nk.json"
  jq . "$GATEWAY/cloud-$nk.json" >/dev/null || die "$GATEWAY/cloud-$nk.json 不是合法的 JSON"
done
"$PYTHON" "$SCRIPT_DIR/render.py" cluster-json --config "$CONFIG" | put_file 0644 "$GATEWAY/cluster.json"
jq . "$GATEWAY/cluster.json" >/dev/null || die "$GATEWAY/cluster.json 不是合法的 JSON"

log_ok "客户端配置已生成（$N 个节点）: $GATEWAY"
log_note "gateway:      $GATEWAY/gateway.yml"
log_note "  启动: gateway/bin/gateway -config $(cfg gateway_config)（监听 $(cfg gateway_listen)）"
log_note "signer-admin: $GATEWAY/cluster.json（导入密钥、推送配置更新时用 -cluster 指向它）"
if [ "$PROD" = false ]; then
  log_note "chain 里的 preset: mainnet 是 SSZ 预设的名字，不是网络；网络由 genesis 值和分叉表决定。"
fi
