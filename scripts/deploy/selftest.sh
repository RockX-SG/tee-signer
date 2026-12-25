#!/usr/bin/env bash
# scripts/deploy 的自检。不需要网络、AWS 或实例：检查语法、配置校验、EIP-55、key_release_sha256 的算法、
# 各个渲染结果、lib.sh 在 bash 里读配置，以及总调度的参数处理。有一步不过，最后返回非 0。
# 整条流程的测试在 selftest-flow.sh（用桩件把 deploy.sh 跑几遍）。
#
# 用法: selftest.sh        （需要 requirements.txt 里的 Python 库）
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
# 不在仓库目录里留下 __pycache__。
export PYTHONDONTWRITEBYTECODE=1

FAILS=0
PASSES=0
ok() { PASSES=$((PASSES + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAILS=$((FAILS + 1)); printf '  FAIL  %s\n' "$1"; }
section() { printf '\n== %s\n' "$1"; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/deploy-selftest.XXXXXX")"
cleanup_selftest() { rm -rf "$TMP"; }
on_exit cleanup_selftest

# ---------------------------------------------------------------- 夹具
mkdir -p "$TMP/out/cert" "$TMP/ssh"
P0="$(printf '11%.0s' $(seq 48))"
P1="$(printf '22%.0s' $(seq 48))"
P2="$(printf '33%.0s' $(seq 48))"
P3="$(printf '44%.0s' $(seq 48))"
printf 'PCR0 %s\nPCR1 %s\nPCR2 %s\n' "$P0" "$P1" "$P2" >"$TMP/pcrs.txt"
printf '%s\n' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleEx test@host' >"$TMP/id_ed25519.pub"
printf '%s\n' 'MIIBqDCCAU6gAwIBAgIBAjANBgkqhkiG9w0BAQsFADAVMRMwEQYDVQQDDApz' >"$TMP/out/cert/allowed_client_ca.txt"
A1="0x188eb6b1b0bcf48e8a44ab15a6f891c9a2d1d4dd4a4a5f8d0a37a1a9f6dbd2aa"
A2="0xc45353d8bd6a9bb2e2f30b2e2b2bb2c3bd6e2d7f18f3e0b5d0f0e8b3a4a6f8c1"
A3="0x8b6f7d3e5a1c4b2d9e8f7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f9a8b7c6d"
S1="$(printf 'aa%.0s' $(seq 32))"
S2="$(printf 'bb%.0s' $(seq 32))"
K1="$(printf 'cc%.0s' $(seq 32))"
ADMIN="arn:aws:iam::111122223333:role/tee-signer-deploy-role"
cat >"$TMP/config.yml" <<YML
arch: aarch64
network: hoodi
mode: thresh_hold
threshold_n: 3
threshold_m: 4
approvers: ["$A1", "$A2", "$A3"]
approvals_needed: 2
slashing_log_min_lock_days: 30
fee_recipients: ["0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"]
withdrawal_credentials: "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
out_dir: "$TMP/out"
max_keys: 1024
nodes:
  - node_key: calvin
    region: eu-west-3
    instance_type: c6g.large
    ami_id: ami-0123456789abcdef0
    subnet_id: subnet-0123456789abcdef0
    entry_cidr: ["172.31.0.0/20"]
    ssh_cidr: ["172.31.0.0/20"]
    mark_bucket: org-marks-calvin
    mark_min_lock_days: 30
  - node_key: ivy
    region: us-east-1
    instance_type: c6g.xlarge
    ami_id: ami-1123456789abcdef0
    subnet_id: subnet-1123456789abcdef0
    entry_cidr: ["10.0.0.0/16"]
    ssh_cidr: ["10.0.1.0/24"]
    mark_bucket: org-marks-ivy
    mark_min_lock_days: 20
  - node_key: eason
    region: eu-west-3
    instance_type: c6g.large
    ami_id: ami-0123456789abcdef0
    subnet_id: subnet-0123456789abcdef0
    entry_cidr: ["172.31.0.0/20"]
    ssh_cidr: ["172.31.0.0/20"]
    mark_bucket: org-marks-eason
    mark_min_lock_days: 30
  - node_key: lj
    region: eu-west-3
    instance_type: c6g.large
    ami_id: ami-0123456789abcdef0
    subnet_id: subnet-0123456789abcdef0
    entry_cidr: ["172.31.0.0/20"]
    ssh_cidr: ["172.31.0.0/20"]
    mark_bucket: org-marks-lj
    mark_min_lock_days: 30
YML

# ---------------------------------------------------------------- 1. 语法
section "1. 语法"
for f in "$SCRIPT_DIR"/*.sh; do
  if out="$(bash -n "$f" 2>&1)"; then ok "bash -n $(basename "$f")"; else bad "bash -n $(basename "$f"): $out"; fi
done
for f in "$SCRIPT_DIR"/*.py; do
  if out="$("$PYTHON" -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1])' "$f" 2>&1)"
  then ok "python 语法 $(basename "$f")"; else bad "python 语法 $(basename "$f"): $out"; fi
done
need_python_libs

# ---------------------------------------------------------------- 2. EIP-55 与 key_release
section "2. EIP-55 与 key_release_sha256"
if out="$("$PYTHON" - "$SCRIPT_DIR" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import config
# EIP-55 的向量和按它的规则构造的地址
good = ["0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed", "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359",
        "0xdbF03B407c01E7cD3CBea99509d93f8DDDC8C6FB", "0xD1220A0cf47c7B9Be7A2E6BA89F429762e7b9aDb"]
for a in good:
    assert config.eip55_ok(a), "应当接受 " + a
    assert config.to_checksum_address(a.lower()) == a, "校验和形式不对 " + a
# 全大写、全小写：没有校验和信息，都接受
for a in ["0x52908400098527886E0F7030069857D2E4169EE7", "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"]:
    assert config.eip55_ok(a), "应当接受 " + a
# 混合大小写而校验不对
for a in ["0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed", "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d358",
          "0xD1220A0cf47c7B9Be7A2E6BA89F429762e7b9aDB"]:
    assert not config.eip55_ok(a), "应当拒绝 " + a
print("EIP-55 向量通过")
PY
)"; then ok "EIP-55（官方向量、全大写/全小写、3 个错误的混合大小写）"; else bad "EIP-55: $out"; fi
if "$PYTHON" "$SCRIPT_DIR/keyrelease.py" self-test >"$TMP/out.txt" 2>&1; then ok "keyrelease.py self-test（仓库的黄金向量）"
else bad "keyrelease.py self-test: $(cat "$TMP/out.txt")"; fi
if [ -x "$SCRIPT_DIR/../../scripts/kms-policy.sh" ]; then
  if bash "$SCRIPT_DIR/../../scripts/kms-policy.sh" self-test >/dev/null 2>&1; then ok "scripts/kms-policy.sh self-test"
  else bad "scripts/kms-policy.sh self-test"; fi
fi

# ---------------------------------------------------------------- 3. 配置校验
section "3. 配置校验"
if out="$("$PYTHON" - "$SCRIPT_DIR" "$TMP/config.yml" <<'PY' 2>&1
import copy
import os
import sys
sys.path.insert(0, sys.argv[1])
import yaml
import config

path = sys.argv[2]
base = yaml.safe_load(open(path, encoding="utf-8"))
case = os.path.join(os.path.dirname(path), "case.yml")

def errors(obj=None, text=None):
    """A config's error text; None when it passes."""
    with open(case, "w", encoding="utf-8") as f:
        f.write(text if text is not None else yaml.safe_dump(obj, allow_unicode=True, sort_keys=False))
    try:
        config.load(case)
    except config.ConfigError as e:
        return str(e)
    return None

assert errors(base) is None, errors(base)
def loaded(obj):
    cfg, errs = config.validate(*config.parse_config(yaml.safe_dump(obj, allow_unicode=True), case))
    assert not errs, errs
    return config.derive(cfg)
c = loaded(base)
assert c["src_dir"] == os.path.abspath(os.path.join(sys.argv[1], "..", ".."))
assert c["tf_dir"][1] == c["out_dir"] + "/deploy-ivy"
assert c["parent_role_name"][0] == "signer-parent-calvin"
assert c["node_region"] == ["eu-west-3", "us-east-1", "eu-west-3", "eu-west-3"]
assert c["default_region"] == "eu-west-3"
assert c["withdrawal_cred"] == "0x01" + "00" * 11 + "fb6916095ca1df60bb79ce92ce3ea74c37c5d359"
assert c["fee_recipients"] == ["0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"]
assert (c["signing_mode"], c["change_delay_seconds"], c["key_policy_locked"], c["nitro_suffix"]) == ("threshold", 120, "false", "-hoodi")
main = copy.deepcopy(base)
main.update(network="mainnet", slashing_log_min_lock_days=7)
for n in main["nodes"]:
    n["mark_min_lock_days"] = 7
c = loaded(main)
assert (c["change_delay_seconds"], c["key_policy_locked"], c["nitro_suffix"]) == (172800, "true", "")

def change(**kw):
    d = copy.deepcopy(base)
    d.update(kw)
    return errors(d)

def change_node(idx=0, **kw):
    d = copy.deepcopy(base)
    d["nodes"][idx].update(kw)
    return errors(d)

AB = "0x" + "ab" * 32
cases = [
    ("网络", dict(network="gloas"), "只能是 mainnet 或 hoodi"),
    ("模式", dict(mode="threshold"), "只能是 single 或 thresh_hold"),
    ("single 的门限", dict(mode="single", threshold_n=2), "都必须是 1"),
    ("2n - m", dict(threshold_n=3, threshold_m=5), "2n - m >= 2"),
    ("m < n", dict(threshold_n=5, threshold_m=4), "不能小于 threshold_n"),
    ("节点数", dict(nodes=base["nodes"][:2]), "必须等于 threshold_m"),
    ("nodes 不是列表", dict(nodes={"node": base["nodes"][0]}), "需要是节点列表"),
    ("nodes 为空", dict(nodes=[]), "不能是空列表"),
    ("nodes 项不是映射", dict(nodes=["calvin"]), "每个节点需要是 key: value 的映射"),
    ("审批人个数", dict(approvers=[AB]), "2 到 8"),
    ("approvals_needed 下限", dict(approvals_needed=1), "至少是 2"),
    ("approvals_needed 过半", dict(approvals_needed=2, approvers=[AB, AB + "00", AB + "01", AB + "02"]), "超过半数"),
    ("approvals_needed 上限", dict(approvals_needed=4), "不能超过审批人数"),
    ("mainnet 锁定天数", dict(network="mainnet", slashing_log_min_lock_days=6), "mainnet 至少是"),
    ("burn 地址", dict(fee_recipients=["0x000000000000000000000000000000000000dEaD"]), "占位 burn 地址"),
    ("EIP-55", dict(withdrawal_credentials="0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d358"), "EIP-55"),
    ("地址没加引号", dict(withdrawal_credentials=0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed), "整数"),
    ("out_dir", dict(out_dir="relative/path"), "绝对路径"),
    ("vCPU 奇数", dict(arch="x86_64", enclave_cpu_count=3), "偶数"),
    ("未知项", dict(terrafom_deploy_dirs=[]), "未知的配置项"),
    ("已移除的 git_url", dict(git_url="https://github.com/RockX-SG/tee-signer.git"), "未知的配置项"),
    ("已移除的 git_branch", dict(git_branch="main"), "未知的配置项"),
    ("占位符", dict(out_dir="/<输出目录>"), "占位符"),
]
for name, kw, want in cases:
    got = change(**kw)
    assert got is not None and want in got, "%s: 期望报错含「%s」，实际: %s" % (name, want, got)

node_cases = [
    ("大写节点名", 0, dict(node_key="Calvin"), "不能做节点名"),
    ("重复节点名", 1, dict(node_key="calvin"), "有重复的节点名"),
    ("mark_bucket 是数组", 0, dict(mark_bucket=["org-marks-calvin"]), "需要是字符串"),
    ("重复的桶", 1, dict(mark_bucket="org-marks-calvin"), "有重复的桶名"),
    ("桶名", 0, dict(mark_bucket="Bad_Name"), "不是合法的 S3 桶名"),
    ("mark_min_lock_days", 0, dict(mark_min_lock_days=31), "不能大于 slashing_log_min_lock_days"),
    ("区域", 0, dict(region="eu-west-3-x"), "区域名不对"),
    ("ami", 0, dict(ami_id="ami-XYZ"), "形如 ami-"),
    ("子网", 0, dict(subnet_id="subnet-XYZ"), "形如 subnet-"),
    ("CIDR 主机位", 0, dict(entry_cidr=["172.31.0.1/20"]), "主机位要为 0"),
    ("entry_cidr 不是数组", 0, dict(entry_cidr="172.31.0.0/20"), "需要是字符串数组"),
    ("ssh_cidr 不是数组", 0, dict(ssh_cidr="172.31.0.0/20"), "需要是字符串数组"),
    ("节点未知项", 0, dict(entry_cidrs=["172.31.0.0/20"]), "未知的节点配置项"),
    ("节点占位符", 0, dict(mark_bucket="<节点的桶名>"), "占位符"),
]
for name, idx, kw, want in node_cases:
    got = change_node(idx, **kw)
    assert got is not None and want in got, "%s: 期望报错含「%s」，实际: %s" % (name, want, got)

d = copy.deepcopy(base)
del d["approvers"]
assert "缺少必填项 approvers" in errors(d)
d = copy.deepcopy(base)
del d["nodes"][0]["region"]
assert "缺少必填项 region" in errors(d)
assert "重复出现" in errors(text=open(path, encoding="utf-8").read() + "\nnetwork: hoodi\n")
assert "nodes[0].region 重复出现" in errors(text=open(path, encoding="utf-8").read().replace(
    "    region: eu-west-3\n", "    region: eu-west-3\n    region: us-east-1\n", 1))
assert "YAML 语法错误" in errors(text="arch: [x86_64\nnetwork: hoodi\n")
d = copy.deepcopy(base)
d.update(approvals_needed=1)
d["nodes"][0].update(mark_min_lock_days=40, region="nope")
got = errors(d)
assert all(s in got for s in ("至少是 2", "不能大于 slashing_log_min_lock_days", "区域名不对")), got
print("配置校验通过（%d 条规则）" % (len(cases) + len(node_cases)))
PY
)"; then ok "配置校验：合法配置、37 条规则、缺项、重复 key（顶层与节点内）、语法错误、多个错误一起报"; else bad "配置校验: $out"; fi
"$PYTHON" "$SCRIPT_DIR/config.py" example "$TMP/example.yml" >/dev/null 2>&1 || bad "example 写不了文件"
if "$PYTHON" "$SCRIPT_DIR/config.py" example "$TMP/example.yml" >/dev/null 2>&1; then
  bad "example 不该覆盖已有文件"
elif grep -q '^network: hoodi' "$TMP/example.yml"; then ok "example：文件已存在时不覆盖"; else bad "example 的内容"; fi

# ---------------------------------------------------------------- 4. 渲染
section "4. 渲染"
R() { "$PYTHON" "$SCRIPT_DIR/render.py" "$@"; }
if R tfvars --config "$TMP/config.yml" --node-index 0 --pcrs-file "$TMP/pcrs.txt" --pcr3 "$P3" \
  --admin-role-arn "$ADMIN" --ssh-key "$TMP/id_ed25519.pub" >"$TMP/tfvars" 2>"$TMP/err"; then
  want_lines=(
    'region        = "eu-west-3"'
    'instance_type = "c6g.large"'
    'pcr0 = "'"$P0"'"'
    'pcr3 = "'"$P3"'"'
    'admin_role_arn   = "'"$ADMIN"'"'
    'key_policy_locked = false                   # hoodi设置false；mainnet必须 true'
    'node_key            = "calvin"'
    'parent_role_name    = "signer-parent-calvin"'
    'security_group_name = "signer-node-security-group-calvin"'
    'instance_name       = "signer-instance-calvin"'
    'mark_bucket         = "org-marks-calvin"'
    'mark_min_lock_days  = 30'
    'entry_cidrs = ["172.31.0.0/20"]            # 签名客户端（gateway/工作机）所在网段'
    'entry_port  = 7100'
    'ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleEx test@host"'
    'ssh_cidrs      = ["172.31.0.0/20"]       # 仅工作机私网 IP（SSH 走跳板）'
  )
  miss=""
  while IFS= read -r l; do grep -qxF -- "$l" "$TMP/tfvars" || miss="$miss\n  缺少: $l"; done < <(printf '%s\n' "${want_lines[@]}")
  if [ -z "$miss" ]; then ok "tfvars（节点 0，plan.md 的模板）"; else bad "tfvars:$miss"; fi
else bad "tfvars 渲染失败: $(cat "$TMP/err")"; fi
if R tfvars --config "$TMP/config.yml" --node-index 1 --pcrs-file "$TMP/pcrs.txt" --pcr3 "$P3" \
  --admin-role-arn "$ADMIN" --ssh-key "$TMP/id_ed25519.pub" >"$TMP/tfvars1" 2>"$TMP/err" &&
  grep -qxF 'region        = "us-east-1"' "$TMP/tfvars1" &&
  grep -qxF 'instance_type = "c6g.xlarge"' "$TMP/tfvars1" &&
  grep -qxF 'ami_id        = "ami-1123456789abcdef0"' "$TMP/tfvars1" &&
  grep -qxF 'subnet_id     = "subnet-1123456789abcdef0"' "$TMP/tfvars1" &&
  grep -qxF 'mark_bucket         = "org-marks-ivy"' "$TMP/tfvars1" &&
  grep -qxF 'mark_min_lock_days  = 20' "$TMP/tfvars1" &&
  grep -qxF 'entry_cidrs = ["10.0.0.0/16"]            # 签名客户端（gateway/工作机）所在网段' "$TMP/tfvars1" &&
  grep -qxF 'ssh_cidrs      = ["10.0.1.0/24"]       # 仅工作机私网 IP（SSH 走跳板）' "$TMP/tfvars1"; then
  ok "tfvars（节点 1：按节点独立区域、机型、子网、网段、保留天数）"
else bad "tfvars 节点 1: $(cat "$TMP/tfvars1" "$TMP/err")"; fi
sed 's/^arch: aarch64/arch: x86_64/' "$TMP/config.yml" >"$TMP/config-x86.yml"
if [ "$(R parent-env --config "$TMP/config.yml" --vcpus 2 | grep -x 'CPU_COUNT=.*')" = "CPU_COUNT=1" ] &&
  [ "$(R parent-env --config "$TMP/config.yml" --vcpus 4 | grep -x 'CPU_COUNT=.*')" = "CPU_COUNT=2" ] &&
  [ "$(R parent-env --config "$TMP/config-x86.yml" --vcpus 4 | grep -x 'CPU_COUNT=.*')" = "CPU_COUNT=2" ] &&
  R parent-env --config "$TMP/config-x86.yml" --vcpus 8 | grep -qx 'EIF=/opt/signer-runner/runner-x86_64.eif'; then
  ok "parent-env（aarch64：2 vCPU 给 1、4 给 2；x86_64：4 给 2）"
else bad "parent-env"; fi
if ! R parent-env --config "$TMP/config-x86.yml" --vcpus 2 >/dev/null 2>&1; then ok "parent-env（x86_64 的 2 vCPU 机型报错）"
else bad "parent-env 该拒绝 x86_64 的 2 vCPU 机型"; fi

cat >"$TMP/chain-lines.txt" <<EOF
# chain: fixed for the life of the signer
genesis_validators_root = 0x212f13fc4df078b6cb7db228f1c8307566dcecf900867401a92023d7ba99cb5f
genesis_fork_version = 0x10000910

# locked: the values chain.json holds; add the others
allowed_fee_recipients = 0x000000000000000000000000000000000000dEaD
builder_gas_limit_min = 30000000

# open: the fork schedule, one fork per epoch
fork_schedule = 0 0x50000910
fork_schedule = 2048 0x60000910
EOF
cat >"$TMP/nodes.json" <<EOF
[{"node_key": "calvin", "kms_key_arn": "arn:aws:kms:eu-west-3:111122223333:key/11111111-2222-3333-4444-555555555555", "kms_key_creation_date": "2026-11-20T06:59:28Z"},
 {"node_key": "ivy", "kms_key_arn": "arn:aws:kms:us-east-1:111122223333:key/66666666-7777-8888-9999-000000000000", "kms_key_creation_date": "2026-11-21T06:59:28Z"},
 {"node_key": "eason", "kms_key_arn": "arn:aws:kms:eu-west-3:111122223333:key/66666666-7777-8888-9999-000000000001", "kms_key_creation_date": "2026-11-22T06:59:28Z"},
 {"node_key": "lj", "kms_key_arn": "arn:aws:kms:eu-west-3:111122223333:key/66666666-7777-8888-9999-000000000002", "kms_key_creation_date": "2026-11-23T06:59:28Z"}]
EOF
signer_block() { # signer_block 节点名 桶 区域 key的UUID 日期
  printf '[signer %s]\nplatform = nitro\nslashing_log_store.bucket = %s\nslashing_log_store.region = %s\nsealing_key_release.region = %s\nsealing_key_release.kms_key_id = arn:aws:kms:%s:111122223333:key/%s\nsealing_key_release.kms_key_creation_date = %s\n\n' "$1" "$2" "$3" "$3" "$3" "$4" "$5"
}
{
  cat <<EOF
setup_format_version = 6
signing_mode = threshold
handover_generation = 1

# chain: fixed for the life of the signer
genesis_validators_root = 0x212f13fc4df078b6cb7db228f1c8307566dcecf900867401a92023d7ba99cb5f
genesis_fork_version = 0x10000910

# locked: the values chain.json holds; add the others
allowed_fee_recipients = 0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed
builder_gas_limit_min = 30000000

# open: the fork schedule, one fork per epoch
fork_schedule = 0 0x50000910
fork_schedule = 2048 0x60000910

max_keys = 1024
slashing_log_min_lock_days = 30

allowed_client_ca = MIIBqDCCAU6gAwIBAgIBAjANBgkqhkiG9w0BAQsFADAVMRMwEQYDVQQDDApz
approvers = $A1
approvers = $A2
approvers = $A3
approvals_needed = 2
change_delay_seconds = 120
allowed_image_measurements = nitro 0x$P0 0x$P1 0x$P2
bare_root_domains = randao

time_policy.protocol = nts
time_policy.max_bound_ms = 100
time_policy.max_sample_bound_ms = 100

deposit_policy.min_activation_balance = 32 ETH
deposit_policy.max_effective_balance = 2048 ETH
deposit_policy.withdrawal_credentials = 0x010000000000000000000000fb6916095ca1df60bb79ce92ce3ea74c37c5d359
deposit_policy.allowed_deposit_amounts = 32 ETH

EOF
  signer_block calvin org-marks-calvin eu-west-3 11111111-2222-3333-4444-555555555555 2026-11-20T06:59:28Z
  signer_block ivy org-marks-ivy us-east-1 66666666-7777-8888-9999-000000000000 2026-11-21T06:59:28Z
  signer_block eason org-marks-eason eu-west-3 66666666-7777-8888-9999-000000000001 2026-11-22T06:59:28Z
  signer_block lj org-marks-lj eu-west-3 66666666-7777-8888-9999-000000000002 2026-11-23T06:59:28Z
} >"$TMP/cluster.want"
# 文件以最后一个 signer 段的最后一行结束，后面没有空行。
sed -i -e '$ { /^$/d }' "$TMP/cluster.want"
if R cluster-conf --config "$TMP/config.yml" --pcrs-file "$TMP/pcrs.txt" --chain-lines "$TMP/chain-lines.txt" \
  --nodes "$TMP/nodes.json" >"$TMP/cluster.conf" 2>"$TMP/err"; then
  if cmp -s "$TMP/cluster.conf" "$TMP/cluster.want"; then ok "cluster.conf（链文件里的占位手续费地址被换成配置里的值）"
  else bad "cluster.conf: $(diff "$TMP/cluster.want" "$TMP/cluster.conf" | head -n 20 || true)"; fi
else bad "cluster.conf 渲染失败: $(cat "$TMP/err")"; fi
if R cluster-conf --config "$TMP/config.yml" --pcrs-file "$TMP/pcrs.txt" --chain-lines "$TMP/chain-lines.txt" \
  --nodes /dev/null >/dev/null 2>&1; then bad "cluster-conf 该拒绝空的节点数据"; else ok "cluster-conf 拒绝空的节点数据"; fi

cat >"$TMP/nodes.json" <<EOF
[{"node_key": "calvin", "private_ip": "172.31.48.74", "setup_sha256": "$S1", "key_release_sha256": ""},
 {"node_key": "ivy", "private_ip": "172.31.48.75", "setup_sha256": "$S2", "key_release_sha256": ""}]
EOF
"$PYTHON" - "$TMP/config.yml" "$TMP/config-2.yml" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
d["threshold_n"], d["threshold_m"], d["nodes"] = 2, 2, d["nodes"][:2]
yaml.safe_dump(d, open(sys.argv[2], "w", encoding="utf-8"), sort_keys=False)
PY
CHAIN="$SCRIPT_DIR/../../governance/chains/hoodi.json"
if [ ! -s "$CHAIN" ]; then
  log_warn "仓库里找不到 governance/chains/hoodi.json，跳过 gateway.yml 的测试"
elif R gateway-yml --config "$TMP/config-2.yml" --pcrs-file "$TMP/pcrs.txt" --chain-json "$CHAIN" \
  --nodes "$TMP/nodes.json" >"$TMP/gateway.yml" 2>"$TMP/err"; then
  cat >"$TMP/gateway.want" <<EOF
# gateway 的配置 —— 由 scripts/deploy/gen-client-configs.sh 生成；要改就改 config.yml 再重跑。
# 字段含义见 gateway/README.md：多一个未知字段 gateway 就会拒绝启动。
listen: 127.0.0.1:19000
chain:
  preset: mainnet
  genesis_fork_version: "0x10000910"
  genesis_validators_root: "0x212f13fc4df078b6cb7db228f1c8307566dcecf900867401a92023d7ba99cb5f"
  forks:
    - {epoch: 0, version: "0x20000910"}
    - {epoch: 0, version: "0x30000910"}
    - {epoch: 0, version: "0x40000910"}
    - {epoch: 0, version: "0x50000910"}
    - {epoch: 2048, version: "0x60000910"}
    - {epoch: 50688, version: "0x70000910"}
    - {epoch: 143616, version: "0x80000910"}
  gloas_fork_epoch: 143616
signers:
  client_cert: "$TMP/out/cert/client.pem"
  client_key: "$TMP/out/cert/client-key.pem"
  nodes:
    - name: calvin
      address: tcp:172.31.48.74:7100
      allow_chain_build: hoodi
      attestation:
        verifier: aws-nitro
        nitro_pcrs: {"0": "$P0", "1": "$P1", "2": "$P2"}
        setup_sha256: "$S1"
    - name: ivy
      address: tcp:172.31.48.75:7100
      allow_chain_build: hoodi
      attestation:
        verifier: aws-nitro
        nitro_pcrs: {"0": "$P0", "1": "$P1", "2": "$P2"}
        setup_sha256: "$S2"
policy:
  fee_recipient_allowlist: ["0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"]
EOF
  if cmp -s "$TMP/gateway.yml" "$TMP/gateway.want"; then ok "gateway.yml（hoodi，与 gateway/README.md 的示例同形）"
  else bad "gateway.yml（hoodi）: $(diff "$TMP/gateway.want" "$TMP/gateway.yml" | head -n 30 || true)"; fi
else bad "gateway.yml（hoodi）渲染失败: $(cat "$TMP/err")"; fi
cp "$TMP/nodes.json" "$TMP/nodes2.json"   # hoodi 的两个节点，后面 cloud-json 的用例要用

cat >"$TMP/nodes.json" <<EOF
[{"node_key": "calvin", "private_ip": "172.31.48.74", "setup_sha256": "$S1", "key_release_sha256": "$K1"}]
EOF
cat >"$TMP/config-main.yml" <<YML
arch: x86_64
network: mainnet
mode: single
threshold_n: 1
threshold_m: 1
approvers: ["$A1", "$A2", "$A3"]
approvals_needed: 2
slashing_log_min_lock_days: 365
fee_recipients: "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
withdrawal_credentials: "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
out_dir: "$TMP/out"
nodes:
  - node_key: calvin
    region: eu-west-3
    instance_type: c5a.xlarge
    ami_id: ami-0123456789abcdef0
    subnet_id: subnet-0123456789abcdef0
    entry_cidr: ["172.31.0.0/20"]
    ssh_cidr: ["172.31.0.0/20"]
    mark_bucket: org-marks-calvin
    mark_min_lock_days: 30
YML
CHAIN="$SCRIPT_DIR/../../governance/chains/mainnet.json"
if [ -s "$CHAIN" ] && R gateway-yml --config "$TMP/config-main.yml" --pcrs-file "$TMP/pcrs.txt" --chain-json "$CHAIN" \
  --nodes "$TMP/nodes.json" >"$TMP/gateway-main.yml" 2>"$TMP/err"; then
  if grep -qxF '        mainnet: true' "$TMP/gateway-main.yml" &&
    grep -qxF '        key_release_sha256: "'"$K1"'"' "$TMP/gateway-main.yml" &&
    grep -qxF '  genesis_fork_version: "0x00000000"' "$TMP/gateway-main.yml" &&
    ! grep -q 'allow_chain_build\|gloas_fork_epoch' "$TMP/gateway-main.yml"; then ok "gateway.yml（mainnet：mainnet: true、key_release_sha256、没有 allow_chain_build）"
  else bad "gateway.yml（mainnet）: $(cat "$TMP/gateway-main.yml")"; fi
else bad "gateway.yml（mainnet）渲染失败: $(cat "$TMP/err")"; fi
printf '[{"node_key": "calvin", "private_ip": "1.2.3.4", "setup_sha256": "%s"}]' "$S1" >"$TMP/nopin.json"
if ! R gateway-yml --config "$TMP/config-main.yml" --pcrs-file "$TMP/pcrs.txt" --chain-json "$CHAIN" --nodes "$TMP/nopin.json" >/dev/null 2>&1; then
  ok "mainnet 缺 key_release_sha256 时拒绝渲染"
else bad "mainnet 缺 key_release_sha256 时没有拒绝"; fi

if R cloud-json --config "$TMP/config-2.yml" --node-index 1 --pcrs-file "$TMP/pcrs.txt" --nodes "$TMP/nodes2.json" >"$TMP/cloud.json" 2>"$TMP/err" &&
  jq -e --arg p0 "$P0" --arg s2 "$S2" '.address == "tcp:172.31.48.75:7100" and .allow_chain_build == "hoodi" and .attestation.verifier == "aws-nitro" and
    .attestation.nitro_pcrs["0"] == $p0 and .attestation.nitro_pcrs["2"] == "'"$P2"'" and .attestation.setup_sha256 == $s2 and
    (.attestation | has("mainnet") | not) and
    .client_cert == "'"$TMP"'/out/cert/admin-client.pem" and .client_key == "'"$TMP"'/out/cert/admin-client-key.pem"' "$TMP/cloud.json" >/dev/null; then
  ok "cloud-<node_key>.json（hoodi：管理叶子、allow_chain_build）"
else bad "cloud-<node_key>.json: $(cat "$TMP/cloud.json" "$TMP/err")"; fi
printf '[{"node_key": "calvin", "private_ip": "172.31.48.74", "setup_sha256": "%s", "key_release_sha256": ""}]' "$S1" >"$TMP/one.json"
if R cloud-json --config "$TMP/config-2.yml" --node-index 0 --pcrs-file "$TMP/pcrs.txt" --nodes "$TMP/one.json" >/dev/null 2>"$TMP/err2" ||
  R cloud-json --config "$TMP/config-2.yml" --node-index 5 --pcrs-file "$TMP/pcrs.txt" --nodes "$TMP/nodes2.json" >/dev/null 2>>"$TMP/err2"; then
  bad "cloud-json 该拒绝节点数据与 node_keys 对不上的情况"
elif grep -q '不一致\|超出范围' "$TMP/err2"; then ok "cloud-json 拒绝节点个数不对、下标越界的数据"
else bad "cloud-json 拒绝时的提示不对: $(cat "$TMP/err2")"; fi
cat >"$TMP/nodes.json" <<EOF
[{"node_key": "calvin", "private_ip": "172.31.48.74", "setup_sha256": "$S1", "key_release_sha256": "$K1"}]
EOF
if R cloud-json --config "$TMP/config-main.yml" --node-index 0 --pcrs-file "$TMP/pcrs.txt" --nodes "$TMP/nodes.json" 2>"$TMP/err" |
  jq -e --arg k "$K1" '.attestation.mainnet == true and .attestation.key_release_sha256 == $k and (has("allow_chain_build") | not)' >/dev/null; then
  ok "cloud-<node_key>.json（mainnet）"
else bad "cloud-<node_key>.json（mainnet）: $(cat "$TMP/err")"; fi
if R cluster-json --config "$TMP/config-2.yml" 2>"$TMP/err" | jq -e --arg t "$TMP" '.signers == [
    {"name": "calvin", "cloud": ($t + "/out/gateway/cloud-calvin.json"), "setup": ($t + "/out/setups/calvin.setup")},
    {"name": "ivy", "cloud": ($t + "/out/gateway/cloud-ivy.json"), "setup": ($t + "/out/setups/ivy.setup")}]' >/dev/null 2>"$TMP/err3"; then
  ok "cluster.json"
else bad "cluster.json: $(cat "$TMP/err" "$TMP/err3")"; fi

# ---------------------------------------------------------------- 5. bash 这边
section "5. lib.sh 与 deploy.sh"
if out="$(bash -c '
    set -euo pipefail
    SCRIPT_DIR="$1"
    . "$SCRIPT_DIR/lib.sh"
    cfg_load "$2"
    [ "$(cfg_count node_keys)" = 4 ] && [ "$(cfg_at tf_dir 1)" = "$3/out/deploy-ivy" ] &&
      [ "$(cfg_at mark_bucket 2)" = "org-marks-eason" ] && [ "$(cfg_at parent_role_name 0)" = "signer-parent-calvin" ] &&
      [ "$(cfg_at node_region 0)" = "eu-west-3" ] && [ "$(cfg_at node_region 1)" = "us-east-1" ] &&
      [ "$(cfg_at node_mark_min_lock_days 1)" = "20" ] &&
      [ "$(cfg key_policy_locked)" = false ] && [ "$(cfg change_delay_seconds)" = 120 ] &&
      [ "$(cfg_node_list ssh_cidr 0)" = "172.31.0.0/20" ] && [ "$(cfg_node_list ssh_cidr 1)" = "10.0.1.0/24" ] &&
      [ "$(cfg_node_list entry_cidr 0)" = "172.31.0.0/20" ] && [ "$(cfg_node_list entry_cidr 1)" = "10.0.0.0/16" ] &&
      [ "$(cfg_list fee_recipients)" = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed" ] && [ "$AWS_REGION" = eu-west-3 ]
  ' _ "$SCRIPT_DIR" "$TMP/config.yml" "$TMP" 2>&1)"; then ok "cfg_load / cfg / cfg_at / cfg_list / cfg_node_list"; else bad "cfg_load: $out"; fi
check_pcrs "$TMP/pcrs.txt" && ok "check_pcrs" || bad "check_pcrs"
printf 'PCR0 %s\n' "$P0" >"$TMP/short.txt"
if pcrs_file_ok "$TMP/short.txt"; then bad "pcrs_file_ok 该拒绝不完整的记录"; else ok "pcrs_file_ok 拒绝不完整的记录"; fi
cp "$TMP/pcrs.txt" "$TMP/out/image_pcrs_aarch64_20260101-000000.txt"
printf 'arch aarch64\n' >"$TMP/out/image_pcrs_aarch64_20260101-000000.meta.txt"
cp "$TMP/pcrs.txt" "$TMP/out/image_pcrs_aarch64_20260102-000000.txt"
printf 'arch aarch64\n' >"$TMP/out/image_pcrs_aarch64_20260102-000000.meta.txt"
if [ "$(PCRS_FILE_OPT="" OUT_DIR="$TMP/out" resolve_pcrs_file aarch64 2>/dev/null)" = "$TMP/out/image_pcrs_aarch64_20260102-000000.txt" ] &&
  [ ! -e "$TMP/out/image_pcrs_aarch64_20260101-000000.txt" ] &&
  [ ! -e "$TMP/out/image_pcrs_aarch64_20260101-000000.meta.txt" ] &&
  [ -s "$TMP/out/image_pcrs_aarch64_20260102-000000.txt" ] &&
  [ -s "$TMP/out/image_pcrs_aarch64_20260102-000000.meta.txt" ]; then
  ok "resolve_pcrs_file 取最新的一份并删除旧的 image_pcrs* 文件"
else bad "resolve_pcrs_file"; fi
if printf 'b\n' | put_file 0644 "$TMP/put.txt" >/dev/null && printf 'b\n' | put_file 0644 "$TMP/put.txt" >/dev/null 2>&1 &&
  [ "$(cat "$TMP/put.txt")" = b ]; then ok "put_file：不存在就写，相同就跳过"; else bad "put_file 的前两种情况"; fi
if printf 'c\n' | put_file 0644 "$TMP/put.txt" >/dev/null 2>"$TMP/err"; then bad "put_file 在没有终端时不该覆盖内容不同的文件"
elif [ "$(cat "$TMP/put.txt")" = b ] && grep -q '需要人工确认' "$TMP/err"; then ok "put_file：内容不同且没有终端时拒绝，原文件不动"
else bad "put_file: $(cat "$TMP/err")"; fi
# on_exit 登记的是一段 shell 代码，退出时必须真的执行（临时目录、明文文件靠它清理）。
hook_dir="$(mktemp -d "${TMPDIR:-/tmp}/deploy-hooktest.XXXXXX")"
hook_file="$TMP/hook-ran"
# （内层脚本故意以失败结束，这里要接住它的退出码。）
bash -c 'set -euo pipefail; SCRIPT_DIR="$1"; . "$SCRIPT_DIR/lib.sh"
         on_exit "rm -r $2; echo ran >$3"; false' _ "$SCRIPT_DIR" "$hook_dir" "$hook_file" >/dev/null 2>&1 || true
if [ ! -e "$hook_dir" ] && [ -s "$hook_file" ]; then ok "on_exit：脚本退出时执行登记的清理代码"
else bad "on_exit 没有执行登记的清理代码"; rmdir "$hook_dir" 2>/dev/null; fi
if "$SCRIPT_DIR/deploy.sh" -h | grep -q '^用法: deploy.sh' && "$SCRIPT_DIR/deploy.sh" -h | grep -q '^  tf-apply'; then
  ok "deploy.sh -h"
else bad "deploy.sh -h"; fi
if "$SCRIPT_DIR/deploy.sh" --only no-such-step >/dev/null 2>&1; then bad "deploy.sh 该拒绝不认识的步骤名"; else ok "deploy.sh 拒绝不认识的步骤名"; fi
if "$SCRIPT_DIR/deploy.sh" -c "$TMP/none/config.yml" >"$TMP/o1" 2>&1; then bad "deploy.sh 缺配置时该退出非 0"
elif [ -s "$TMP/none/config.yml" ] && grep -q '生成一份示例' "$TMP/o1"; then ok "deploy.sh 找不到配置时生成示例并退出"
else bad "deploy.sh 缺配置时的行为: $(cat "$TMP/o1")"; fi
if "$SCRIPT_DIR/deploy.sh" -c "$TMP/config.yml" --only check-os >"$TMP/o2" 2>&1; then ok "deploy.sh --only check-os 在本机跑通（步骤提示、日志、汇总）"
else bad "deploy.sh --only check-os: $(tail -n 8 "$TMP/o2")"; fi

printf '\n'
if [ "$FAILS" -eq 0 ]; then
  log_ok "自检全部通过（$PASSES 项）"
else
  log_err "自检有 $FAILS 项没通过（通过 $PASSES 项）"
  exit 1
fi
