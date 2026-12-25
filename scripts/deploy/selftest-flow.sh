#!/usr/bin/env bash
# scripts/deploy 的流程测试：用桩件把 deploy.sh 的整条流程在一个临时目录里跑几遍。
#
#   A. 搭沙盒：假的 aws、terraform、ssh、systemctl 等命令，一个假的源码仓库（它的「编译脚本」
#      产出确定性的 PCR），一份配置。
#   B. deploy.sh（不带 --apply）：应当停在 tf-prepare，什么都没有 apply。
#   C. --apply --from tf-apply：走完剩下的步骤（apply 的确认走真实的提示，由伪终端回答）。
#   D. 整条流程再跑一遍：每一步都应当跳过，已有的文件一个都不被改写。
#   E. 保护逻辑：脏的源码目录、会重建 KMS 密钥的 plan、需要输入 yes 的 apply、
#      运行中的节点上替换 setup / 工具文件、PCR 对不上、已存在的配置文件被改过。
#   F. mainnet + single 模式再走一遍（key_policy_locked、172800、key_release_sha256）。
#
# 不联网、不碰真的 AWS 和实例，也不往系统里装东西：apt-get、dpkg-query、sudo 都是桩件，
# HOME 指向沙盒（ssh 密钥生成在那里）。需要 requirements.txt 里的 Python 库。
# 有一步不过，最后返回非 0。
#
# 用法: selftest-flow.sh        （需要 util-linux 的 script，用来给确认提示提供伪终端）
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"
export PYTHONDONTWRITEBYTECODE=1

FAILS=0
PASSES=0
ok() { PASSES=$((PASSES + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAILS=$((FAILS + 1)); printf '  FAIL  %s\n' "$1"; }
section() { printf '\n== %s\n' "$1"; }
need_python_libs
need_cmd script "apt 包 util-linux"
need_cmd git
need_cmd make
SB="$(mktemp -d "${TMPDIR:-/tmp}/deploy-selftest-flow.XXXXXX")"
# SELFTEST_KEEP=1：退出时保留沙盒（排查失败用）。
cleanup_flow() {
  if [ "${SELFTEST_KEEP:-}" = 1 ]; then log_note "保留沙盒: $SB"; else rm -rf "$SB"; fi
}
on_exit cleanup_flow
mkdir -p "$SB"/{bin,home,stubs,state,remote,logs}
chmod 700 "$SB/home"

has() { tr -d '\r' <"$1" | grep -qF -- "$2"; } # has 日志文件 一段文字
clean() { ! tr -d '\r' <"$1" | grep -q '^\[错误\]'; } # 日志里没有 [错误] 行
sha() { sha256sum <"$1" | cut -d' ' -f1; }

RUN_DIR="$SCRIPT_DIR"

# run 日志名 [环境…] -- 参数…：在沙盒里跑 deploy.sh，输出进 $SB/logs/日志名。
# DEPLOY_NO_TTY=1：需要确认的地方一律按「没有终端」处理，测试不会停下来等人。
run() {
  local log="$SB/logs/$1" envs=()
  shift
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  : >"$log"
  if [ "${envs[0]:-}" = PTY ]; then
    # 给一个伪终端，把「y」喂给确认提示（真实的确认路径）。
    local cmd a path
    path="$SB/bin:$PATH"
    cmd="env PATH=$(printf '%q' "$path") HOME=$(printf '%q' "$SB/home") SANDBOX=$(printf '%q' "$SB") $(printf '%q' "$RUN_DIR/deploy.sh")"
    for a in "$@"; do cmd+=" $(printf '%q' "$a")"; done
    printf 'y\n' | timeout 900 script -qfec "$cmd" /dev/null >>"$log" 2>&1 || return $?
    return 0
  fi
  env PATH="$SB/bin:$PATH" HOME="$SB/home" SANDBOX="$SB" DEPLOY_NO_TTY=1 "${envs[@]}" \
    "$RUN_DIR/deploy.sh" "$@" >>"$log" 2>&1 </dev/null || return $?
  return 0
}
# step 脚本名 日志名 参数…：单独跑一个步骤脚本（同样在沙盒里，没有终端）。
step() {
  local s="$RUN_DIR/$1.sh" log="$SB/logs/$2"
  shift 2
  : >"$log"
  env PATH="$SB/bin:$PATH" HOME="$SB/home" SANDBOX="$SB" DEPLOY_NO_TTY=1 \
    "$s" "$@" >>"$log" 2>&1 </dev/null || return $?
  return 0
}
# check 描述 命令：在沙盒里执行一条判断，成功记 ok，失败记 FAIL。命令里可以用 a、b、c、d 当临时变量。
check() {
  local desc="$1"
  shift
  if eval "$1" 2>/dev/null; then ok "$desc"; else bad "$desc"; fi
}

# ---------------------------------------------------------------- A. 桩件
section "A. 沙盒：桩件、假的源码仓库、配置"
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  x86_64) AWS_ARCH=x86_64; ITYPE=c5a.xlarge ;;
  aarch64) AWS_ARCH=arm64; ITYPE=c6g.large ;;
  *) die "这台机器的架构是 $HOST_ARCH，流程测试只在 x86_64 和 aarch64 上跑" ;;
esac
IP="$(hostname -I | awk '{print $1}')"
[ -n "$IP" ] || die "取不到本机的 IP（hostname -I）"

stub() { # stub 名称；内容来自标准输入
  cat >"$SB/bin/$1"
  chmod +x "$SB/bin/$1"
}

# ---- aws：只认这些脚本会发出的调用 ----
stub aws <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
OUTPUT=json
REGION="${AWS_REGION:-eu-west-3}"
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --output) OUTPUT="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
ST="$SANDBOX/state"
printf '%s\n' "${args[*]}" >>"$ST/aws.log"
val() {
  local i
  for ((i = 0; i < ${#args[@]}; i++)); do
    if [ "${args[$i]}" = "$1" ]; then printf '%s\n' "${args[$((i + 1))]}"; return 0; fi
  done
  return 1
}
acct=111122223333
arch="$(sed -n 's/^arch: //p' "$SANDBOX/config.yml")"
aws_arch=x86_64
[ "$arch" != aarch64 ] || aws_arch=arm64
case "${args[0]:-} ${args[1]:-}" in
  "--version ") printf 'aws-cli/2.35.21 Python/3.12.3 Linux/6.8.0 botocore/2.15.0\n' ;;
  "sts get-caller-identity")
    printf '{"UserId":"AROAEXAMPLE","Account":"%s","Arn":"arn:aws:sts::%s:assumed-role/tee-signer-deploy-role/deploy"}\n' "$acct" "$acct" ;;
  "iam get-role") printf 'arn:aws:iam::%s:role/%s\n' "$acct" "$(val --role-name)" ;;
  "ec2 describe-images")
    printf '{"Images":[{"ImageId":"%s","Architecture":"%s","State":"available","Name":"al2023-ami-2023.6.20250107.0-kernel-6.1"}]}\n' \
      "$(val --image-ids)" "$aws_arch" ;;
  "ec2 describe-instance-types")
    printf '{"InstanceTypes":[{"InstanceType":"%s","ProcessorInfo":{"SupportedArchitectures":["%s"]},"NitroEnclavesSupport":"supported","VCpuInfo":{"DefaultVCpus":4}}]}\n' \
      "$(val --instance-types)" "$aws_arch" ;;
  "ec2 describe-subnets") printf '{"Subnets":[{"SubnetId":"%s","VpcId":"vpc-0123456789abcdef0"}]}\n' "$(val --subnet-ids)" ;;
  "ec2 describe-instances")
    jq --arg id "$(val --instance-ids)" '
      . as $all | [$all | to_entries[] | select(.value.id == $id)][0].value as $n
      | {Reservations: [{Instances: [{InstanceId: $n.id, InstanceType: $n.type, Architecture: $n.arch,
          EnclaveOptions: {Enabled: true}, PrivateIpAddress: $n.ip, State: {Name: $n.state}}]}]}' "$ST/instances.json" ;;
  "ec2 wait ") : ;;
  "s3api get-bucket-location")
    if [ "$REGION" = us-east-1 ]; then printf '{"LocationConstraint":null}\n'
    else printf '{"LocationConstraint":"%s"}\n' "$REGION"; fi ;;
  "s3api get-object-lock-configuration")
    b="$(val --bucket)"
    if [ -f "$ST/bucket-retention-$b.json" ]; then
      jq -n --slurpfile cfg "$ST/bucket-retention-$b.json" '{ObjectLockConfiguration: $cfg[0]}'
    elif [ -f "$ST/bucket-no-retention" ] && [ "$b" = org-marks-calvin ]; then
      printf '{"ObjectLockConfiguration":{"ObjectLockEnabled":"Enabled"}}\n'
    else
      printf '{"ObjectLockConfiguration":{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":30}}}}\n'
    fi ;;
  "s3api put-object-lock-configuration")
    b="$(val --bucket)"
    printf '%s\n' "$(val --object-lock-configuration)" >"$ST/bucket-retention-$b.json" ;;
  "s3api get-bucket-lifecycle-configuration")
    echo "An error occurred (NoSuchLifecycleConfiguration) when calling the GetBucketLifecycleConfiguration operation: The lifecycle configuration for the specified bucket does not exist" >&2
    exit 254 ;;
  "kms describe-key")
    if [ "$OUTPUT" = text ]; then printf '%s\n' "$(val --key-id)"
    else jq -n --arg arn "$(val --key-id)" '{KeyMetadata: {Arn: $arn, Origin: "AWS_KMS", KeyManager: "CUSTOMER", MultiRegion: false}}'; fi ;;
  "kms get-key-policy")
    if [ "$OUTPUT" = text ]; then cat "$SANDBOX/stubs/policy.json"
    else jq -n --rawfile p "$SANDBOX/stubs/policy.json" '{Policy: $p}'; fi ;;
  "kms list-grants") printf '{"Grants":[]}\n' ;;
  "kms list-key-policies") printf '{"PolicyNames":["default"]}\n' ;;
  "kms encrypt") printf 'ciphertext-for-%s\n' "$(val --key-id)" | base64 ;;
  "iam list-access-keys")
    u="$(val --user-name)"
    n=0
    [ ! -f "$ST/access-keys/$u" ] || n="$(wc -l <"$ST/access-keys/$u")"
    jq -n --arg u "$u" --argjson n "$n" '{AccessKeyMetadata: [range($n) | {UserName: $u, Status: "Active"}]}' ;;
  "iam create-access-key")
    u="$(val --user-name)"
    mkdir -p "$ST/access-keys"
    n=0
    [ ! -f "$ST/access-keys/$u" ] || n="$(wc -l <"$ST/access-keys/$u")"
    id="AKIA$(printf '%016d' "$((n + 1))")X"
    printf '%s\n' "$id" >>"$ST/access-keys/$u"
    jq -n --arg u "$u" --arg id "$id" '{AccessKey: {UserName: $u, AccessKeyId: $id, SecretAccessKey: ("secret-" + $id), Status: "Active"}}' ;;
  *) echo "桩件 aws：不认识的调用: ${args[*]}" >&2; exit 255 ;;
esac
EOF

# ---- terraform：init / plan / show / apply / output / version ----
stub terraform <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dir=.
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -chdir=*) dir="${1#-chdir=}"; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
ST="$SANDBOX/state"
printf '%s | %s\n' "$dir" "${args[*]}" >>"$ST/terraform.log"
val() {
  local i
  for ((i = 1; i < ${#args[@]}; i++)); do
    if [ "${args[$i]}" = "$1" ]; then printf '%s\n' "${args[$((i + 1))]}"; return 0; fi
  done
  return 1
}
tfvar() { sed -n -E "s/^$1[[:space:]]*=[[:space:]]*\"?([^\"#]*)\"?.*$/\1/p" "$dir/terraform.tfvars" | head -n 1 | sed -E 's/[[:space:]]+$//'; }
aws_arch=x86_64
[ "$(sed -n 's/^arch: //p' "$SANDBOX/config.yml")" != aarch64 ] || aws_arch=arm64
case "${args[0]}" in
  version)
    if [ "${args[1]:-}" = -json ]; then printf '{"terraform_version":"1.17.3"}\n'; else printf 'Terraform v1.17.3\n'; fi ;;
  init)
    if [ ! -f "$dir/.terraform.lock.hcl" ]; then
      printf 'provider "registry.terraform.io/hashicorp/aws" {\n  version = "6.0.0"\n}\n' >"$dir/.terraform.lock.hcl"
    fi
    echo "Initializing the backend..."
    echo "Initializing provider plugins..."
    echo "- Installed hashicorp/aws v6.0.0 (signed, hashed)"
    echo "Terraform has been successfully initialized!" ;;
  output)
    if [ ! -s "$dir/terraform.tfstate" ]; then
      echo "Warning: No state file was found!" >&2
      echo "No outputs." >&2
      exit 1
    fi
    jq '.outputs' "$dir/terraform.tfstate" ;;
  plan)
    out=""
    for a in "${args[@]:1}"; do
      case "$a" in -out=*) out="${a#-out=}" ;; esac
    done
    had=no
    [ ! -s "$dir/terraform.tfstate" ] || had=yes
    acts=()
    for r in aws_kms_key.enclave aws_iam_role.parent aws_iam_user.record_writer aws_security_group.node aws_instance.node; do
      a=create
      [ "$had" = yes ] && a=no-op
      if [ -f "$ST/plan-destructive" ] && { [ "$r" = aws_kms_key.enclave ] || [ "$r" = aws_instance.node ]; }; then a=replace; fi
      if [ -f "$ST/plan-update-role" ] && [ "$r" = aws_iam_role.parent ]; then a=update; fi
      acts+=("$r $a")
    done
    printf '%s\n' "${acts[@]}" |
      jq -R 'split(" ") | {address: .[0], change: {actions: (if .[1] == "replace" then ["delete", "create"] else [.[1]] end)}}' |
      jq -s '{format_version: "1.2", resource_changes: .}' >"$ST/plan-$(basename "$out").actions.json"
    printf 'stub plan file\n' >"$out"
    for e in "${acts[@]}"; do printf '  # %s will be %s\n' "${e% *}" "${e#* }"; done
    echo "Plan saved to: $out" ;;
  show) cat "$ST/plan-$(basename "${args[${#args[@]} - 1]}").actions.json" ;;
  apply)
    if [ ! -s "$dir/terraform.tfstate" ]; then
      nk="$(tfvar node_key)" region="$(tfvar region)" itype="$(tfvar instance_type)" role="$(tfvar parent_role_name)"
      n=0
      [ ! -f "$ST/instances.json" ] || n="$(jq 'length' "$ST/instances.json")"
      id="i-$(printf '%08x' $((0x60000000 + n)))"
      ip="172.31.48.$((74 + n))"
      key="arn:aws:kms:$region:111122223333:key/00000000-0000-0000-0000-$(printf '%012d' $((n + 1)))"
      jq -n --arg nk "$nk" --arg id "$id" --arg kms "$key" --arg role "$role" '{outputs: {
        kms_key_arn: {value: $kms, type: "string"},
        kms_key_creation_date: {value: "2026-12-24T00:00:00Z", type: "string"},
        parent_role_arn: {value: ("arn:aws:iam::111122223333:role/" + $role), type: "string"},
        instance_id: {value: $id, type: "string"},
        public_ip: {value: "", type: "string"},
        record_writer_user: {value: ("signer-record-writer-" + $nk), type: "string"},
        key_pair_name: {value: ("signer-node-operator-" + $nk), type: "string"}}}' >"$dir/terraform.tfstate.stub"
      mv "$dir/terraform.tfstate.stub" "$dir/terraform.tfstate"
      if [ -f "$ST/instances.json" ]; then
        jq --arg nk "$nk" --arg id "$id" --arg ip "$ip" --arg t "$itype" --arg a "$aws_arch" \
          '. + {($nk): {id: $id, ip: $ip, type: $t, arch: $a, state: "running"}}' "$ST/instances.json" >"$ST/instances.json.stub"
      else
        jq -n --arg nk "$nk" --arg id "$id" --arg ip "$ip" --arg t "$itype" --arg a "$aws_arch" \
          '{($nk): {id: $id, ip: $ip, type: $t, arch: $a, state: "running"}}' >"$ST/instances.json.stub"
      fi
      mv "$ST/instances.json.stub" "$ST/instances.json"
    fi
    echo "aws_instance.node: Creating..."
    echo "Apply complete! Resources: 5 added, 0 changed, 0 destroyed." ;;
  *) echo "桩件 terraform：不认识的调用: ${args[*]}" >&2; exit 255 ;;
esac
EOF

# ---- ssh / scp：把「实例」当成沙盒里的一个目录；远端命令在本地执行，路径由环境变量指进沙盒 ----
stub ssh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [ $# -gt 0 ]; do
  case "$1" in
    -i | -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
dest="$1"
shift
ip="${dest##*@}"
node="$(jq -r --arg ip "$ip" 'to_entries[] | select(.value.ip == $ip) | .key' "$SANDBOX/state/instances.json")"
[ -n "$node" ] || { echo "ssh: connect to host $ip port 22: Connection timed out" >&2; exit 255; }
printf '%s\n' "$*" >>"$SANDBOX/state/ssh.log"
r="$SANDBOX/remote/$node"
mkdir -p "$r/home"
cd "$r/home"
export SANDBOX SB_NODE="$node"
export SIGNER_RUNNER_SERVICE=signer-runner SIGNER_RUNNER_USER="$(id -un)" \
  SIGNER_RUNNER_DIR="$r/opt/signer-runner" SIGNER_RUNNER_CONF_DIR="$r/etc/signer-runner" \
  SIGNER_RUNNER_STATE_DIR="$r/var/lib/signer-runner" SIGNER_RUNNER_UNIT="$r/etc/systemd/system/signer-runner.service"
[ $# -gt 0 ] || exit 0
bash -c "$*" </dev/null
EOF
stub scp <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while [ $# -gt 0 ]; do
  case "$1" in
    -i | -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
last="${!#}"
srcs=("${@:1:$# - 1}")
ip="${last%%:*}"
ip="${ip##*@}"
rdir="${last#*:}"
node="$(jq -r --arg ip "$ip" 'to_entries[] | select(.value.ip == $ip) | .key' "$SANDBOX/state/instances.json")"
[ -n "$node" ] || { echo "scp: connect to host $ip port 22: Connection timed out" >&2; exit 255; }
mkdir -p "$SANDBOX/remote/$node/home/$rdir"
cp "${srcs[@]}" "$SANDBOX/remote/$node/home/$rdir/"
EOF

# ---- 实例上的命令 ----
stub sudo <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SANDBOX/state/sudo.log"
exec "$@"
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
d="$SANDBOX/remote/${SB_NODE:?}/svc"
mkdir -p "$d"
case "${1:-} ${2:-}" in
  "is-active "*)
    if [ -f "$d/active" ]; then cat "$d/active"; else echo inactive; exit 3; fi ;;
  "is-enabled "*)
    if [ -f "$d/enabled" ]; then echo enabled; else echo disabled; exit 1; fi ;;
  "enable "*)
    echo enabled >"$d/enabled"
    [ "${3:-}" != --now ] || echo active >"$d/active" ;;
  "restart "*) echo active >"$d/active" ;;
  "stop "*) rm -f "$d/active" ;;
  "status "*) echo "● signer-runner.service - Signer runner: parent tools and Nitro enclave"; echo "     Active: active (running)" ;;
esac
exit 0
EOF
stub nitro-cli <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
r="$SANDBOX/remote/${SB_NODE:?}"
if [ ! -f "$r/svc/active" ]; then echo "[]"; exit 0; fi
tf="$(ls "$SANDBOX"/out*/deploy-"$SB_NODE"/terraform.tfvars 2>/dev/null | head -n 1)"
[ -n "$tf" ] || { echo "桩件 nitro-cli：找不到节点 $SB_NODE 的 terraform.tfvars" >&2; exit 1; }
python3 - "$tf" "$SANDBOX/state/tamper-pcr" <<'PY'
import hashlib, json, os, re, sys
tf, tamper = open(sys.argv[1]).read(), os.path.exists(sys.argv[2])
pcr = lambda i: re.search(r'^pcr%d\s*=\s*"([0-9a-f]+)"' % i, tf, re.M).group(1)
role = re.search(r'^parent_role_name\s*=\s*"([^"]+)"', tf, re.M).group(1)
m = {"PCR%d" % i: pcr(i) for i in range(3)}
if tamper:
    m["PCR0"] = "00" * 48
m["PCR3"] = hashlib.sha384(b"\0" * 48 + ("arn:aws:iam::111122223333:role/" + role).encode()).hexdigest()
print(json.dumps([{"EnclaveID": "i-0000000000000000000000000000000-enc0123456789abcdef0", "ProcessID": 4242,
                   "State": "RUNNING", "Measurements": m}]))
PY
EOF
for s in dnf usermod; do
  stub "$s" <<'EOF'
#!/usr/bin/env bash
echo "桩件：$0 $*"
exit 0
EOF
done
stub journalctl <<'EOF'
#!/usr/bin/env bash
echo "-- 桩件 journalctl：没有日志"
EOF
stub dpkg-query <<'EOF'
#!/usr/bin/env bash
echo "install ok installed"
EOF
stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "桩件 apt-get $*（什么都没有装）"
EOF
stub go <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  version) echo "go version go1.26.0 linux/$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')" ;;
  *) exit 0 ;;
esac
EOF
stub docker <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  info | version) exit 0 ;;
  --version) echo "Docker version 29.1.3, build stub" ;;
  buildx) echo "github.com/docker/buildx v0.30.1" ;;
  image) [ "${2:-}" = inspect ] && [ ! -f "$SANDBOX/state/no-nitro-image" ] ;;
  *) exit 0 ;;
esac
EOF
for f in "$SB"/bin/*; do bash -n "$f" || die "桩件语法错误: $f"; done
ok "桩件：$(ls "$SB/bin" | tr '\n' ' ')"
# 这些命令必须被桩件顶替，否则测试会碰真的 AWS、往系统里装东西。lib.sh 会改 PATH，所以按它的规则来查。
for c in aws terraform apt-get dpkg-query sudo systemctl dnf usermod ssh scp docker; do
  found="$(PATH="$SB/bin:$PATH" bash -c '. "$1/lib.sh" >/dev/null 2>&1; command -v "$2"' _ "$SCRIPT_DIR" "$c" || true)"
  [ "$found" = "$SB/bin/$c" ] ||
    die "桩件 $c 没有排在 PATH 最前面（找到的是 ${found:-无}）。测试中止，免得碰到真的命令。"
done
ok "需要顶替的命令在沙盒的 PATH 下都解析到桩件"
# /usr/local/go 里的 go 排在桩件前面。它要是不存在，用的就是桩件 go；它要是存在而不是 1.26，
# check-build-env 会要求替换 /usr/local/go，而下面带伪终端的运行会自动回答「y」——所以这种机器上不跑。
if [ -x /usr/local/go/bin/go ] && [[ "$(GOTOOLCHAIN=local /usr/local/go/bin/go version 2>/dev/null || true)" != "go version go1.26"* ]]; then
  die "这台机器 /usr/local/go 里的 Go 不是 1.26（$(GOTOOLCHAIN=local /usr/local/go/bin/go version 2>&1 | head -n 1)），流程测试不在这种机器上跑"
fi

# ---- KMS 密钥策略（已锁定的形状）：keyrelease.py 要拿它算 key_release_sha256 ----
PCR="abababababababababababababababababababababababababababababababababababababababababababababababab"
jq -n --arg p "$PCR" '{Version: "2012-10-17", Id: "signer-runner-enclave", Statement: [
  {Sid: "KeyAdministration", Effect: "Allow", Principal: {AWS: "arn:aws:iam::111122223333:role/tee-signer-deploy-role"},
   Action: ["kms:Describe*", "kms:Get*", "kms:List*", "kms:EnableKeyRotation", "kms:CancelKeyDeletion"], Resource: "*"},
  {Sid: "OperatorEncryptsRecordCredentials", Effect: "Allow", Principal: {AWS: "arn:aws:iam::111122223333:role/tee-signer-deploy-role"},
   Action: "kms:Encrypt", Resource: "*", Condition: {"StringEquals": {"kms:EncryptionContext:purpose": "record-creds"},
   "ForAllValues:StringEquals": {"kms:EncryptionContextKeys": ["purpose"]}}},
  {Sid: "EnclaveOnlyDataKeys", Effect: "Allow", Principal: {AWS: "arn:aws:iam::111122223333:role/signer-parent"},
   Action: ["kms:Decrypt", "kms:GenerateDataKey"], Resource: "*",
   Condition: {"StringEqualsIgnoreCase": {"kms:RecipientAttestation:PCR0": $p, "kms:RecipientAttestation:PCR1": $p,
   "kms:RecipientAttestation:PCR2": $p, "kms:RecipientAttestation:PCR3": $p}}},
  {Sid: "EnclaveReadsItsKeyPolicy", Effect: "Allow", Principal: {AWS: "arn:aws:iam::111122223333:role/signer-parent"},
   Action: ["kms:DescribeKey", "kms:GetKeyPolicy", "kms:ListKeyPolicies", "kms:ListGrants"], Resource: "*"}]}' >"$SB/stubs/policy.json"

# ---- 假的源码仓库：编译脚本是桩件，产出确定性的「PCR」；signer-admin 用真的 openssl 签证书 ----
REPO="$SB/tee-signer.git"
mkdir -p "$REPO"/{scripts,stubs,platform-aws/deploy,governance/chains,signer-admin/cmd/setup-tool}
cat >"$REPO/Makefile" <<'EOF'
SHELL := /bin/bash
ROOT := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
.PHONY: deps core admin
deps:
	@echo "桩件：make deps"
core:
	@echo "桩件：make core"
admin: core
	@mkdir -p $(ROOT)/build/$$(uname -m)/bin && cp $(ROOT)/stubs/signer-admin $(ROOT)/build/$$(uname -m)/bin/signer-admin
EOF
printf 'NITRO_CLI_TAG="v1.5.2"\n' >"$REPO/scripts/common.sh"
cat >"$REPO/scripts/build-runner.sh" <<'EOF'
#!/usr/bin/env bash
# 桩件：真的 build-runner.sh 编 runner 和实例上的工具；这里只放几个会输出固定内容的脚本。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
echo "桩件：build-runner.sh $*"
for arch in "$@"; do
  out="$ROOT/build/$arch/bin"
  mkdir -p "$out"
  for f in hostagent forwarder udprelay; do
    printf '#!/bin/sh\n[ "$1" = -setup ] && echo "8000 kms.eu-west-3.amazonaws.com 443"\n' >"$out/$f"
    chmod +x "$out/$f"
  done
  cp "$ROOT/stubs/setup-tool" "$out/setup-tool"
done
EOF
cat >"$REPO/scripts/nitro-eif.sh" <<'EOF'
#!/usr/bin/env bash
# 桩件：产出 runner-<arch>.eif、build-enclave-<arch>.json（PCR 是确定性的）和 inputs-<arch>.txt。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
for v in CLIENT_CA REGION KMS_KEY_ARN MARK_BUCKET MARK_SIGNER; do
  [ -z "${!v:-}" ] || { echo "桩件 nitro-eif.sh: 环境里有 $v，真的脚本会在这里退出" >&2; exit 1; }
done
arch="${1:-${ARCH:-$(uname -m)}}"
chain="${CHAIN:-mainnet}"
if [ "${NITRO_CLI_REUSE:-}" != 1 ]; then echo "桩件 nitro-eif.sh: 没带 NITRO_CLI_REUSE，先联网编译 nitro-cli" >&2; fi
suffix=""
[ "$chain" = mainnet ] || suffix="-$chain"
out="$ROOT/build/nitro$suffix"
mkdir -p "$out"
printf 'eif %s %s\n' "$arch" "$chain" >"$out/runner-$arch.eif"
python3 - "$out" "$arch" "$chain" <<'PY'
import hashlib, json, sys
out, arch, chain = sys.argv[1:]
m = {"PCR%d" % i: hashlib.sha384(("%s-%s-pcr%d" % (arch, chain, i)).encode()).hexdigest() for i in range(3)}
json.dump({"Measurements": m}, open("%s/build-enclave-%s.json" % (out, arch), "w"))
open("%s/inputs-%s.txt" % (out, arch), "w").write("".join("%s        %s\n" % (k, v) for k, v in m.items()))
print(json.dumps({"Measurements": m}))
PY
EOF
cat >"$REPO/scripts/kms-policy.sh" <<'EOF'
#!/usr/bin/env bash
# 与真的 scripts/kms-policy.sh pcr3 相同的算法：48 个零字节后接角色 ARN 的 SHA-384。
case "${1:-}" in
  pcr3) python3 -I -c 'import hashlib,sys; h=hashlib.sha384(); h.update(b"\0"*48); h.update(sys.argv[1].encode()); print(h.hexdigest())' "$2" ;;
  *) echo "usage: kms-policy.sh pcr3 <role-arn>" >&2; exit 2 ;;
esac
EOF
cat >"$REPO/stubs/setup-tool" <<'EOF'
#!/usr/bin/env bash
# 桩件：setup-tool 的 chain-lines / check / show。二进制 setup 在这里是普通文本。
set -euo pipefail
case "${1:-}" in
  chain-lines)
    cat <<'LINES'
# chain: fixed for the life of the signer
genesis_validators_root = 0x212f13fc4df078b6cb7db228f1c8307566dcecf900867401a92023d7ba99cb5f
genesis_fork_version = 0x10000910
genesis_time = 1742213400

# locked: the values chain.json holds; add the others
allowed_fee_recipients = 0x000000000000000000000000000000000000dEaD
builder_gas_limit_min = 30000000

# open: the fork schedule, one fork per epoch
fork_schedule = 0 0x50000910
fork_schedule = 2048 0x60000910
LINES
    ;;
  check | show)
    cmd="$1"
    shift
    f=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -platform | -chain) shift 2 ;;
        -has-fork-update) shift ;;
        *) f="$1"; shift ;;
      esac
    done
    [ -n "$f" ] && [ -s "$f" ] || { echo "setup-tool: open $f: no such file or directory" >&2; exit 1; }
    if [ "$cmd" = show ]; then cat "$f"; exit 0; fi
    printf 'setup_sha256 %s\nplatform nitro\n' "$(sha256sum <"$f" | cut -d' ' -f1)"
    sed -n -E 's/^(signer|signing_mode) = /\1 /p' "$f"
    printf 'policy_root %s\nplatform_commitment %s\n' "$(sed -n 's/^policy_root = //p' "$f")" "$(sha256sum <"$f" | cut -c1-64)" ;;
  *) echo "桩件 setup-tool：不认识的调用: $*" >&2; exit 255 ;;
esac
EOF
cat >"$REPO/stubs/signer-admin" <<'EOF'
#!/usr/bin/env bash
# 桩件：signer-admin 的 issue-client-cert（用 openssl 签出真的三级 PKI）和 setup。
set -euo pipefail
ADMIN_OID=1.2.840.113556.1.8000.2554.49247.57036.45844.17649.38356.1811430.10320378.2
ATTEST_OID=1.2.840.113556.1.8000.2554.49247.57036.45844.17649.38356.1811430.10320378.1
case "${1:-}" in
  issue-client-cert)
    shift
    ca_cert="" ca_key="" role="" inter="" name="" dir=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -ca-cert) ca_cert="$2"; shift 2 ;;
        -ca-key) ca_key="$2"; shift 2 ;;
        -role) role="$2"; shift 2 ;;
        -make-intermediate) inter="$2"; shift 2 ;;
        -name) name="$2"; shift 2 ;;
        -out) dir="$2"; shift 2 ;;
        -valid) shift 2 ;;
        *) echo "usage: signer-admin issue-client-cert …" >&2; exit 2 ;;
      esac
    done
    [ "$(stat -c '%a' "$ca_key")" = 600 ] || { echo "signer-admin: -ca-key must have mode 0600" >&2; exit 1; }
    for f in "$dir/$name.pem" "$dir/$name-key.pem" "$dir/$name-ca.pem" "$dir/$name-ca-key.pem"; do
      [ ! -e "$f" ] || { echo "signer-admin: $f exists; not overwriting" >&2; exit 1; }
    done
    umask 077
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    eku="extendedKeyUsage=clientAuth"
    case "${inter:-$role}" in admin) eku="$eku,$ADMIN_OID" ;; attest) eku="$eku,$ATTEST_OID" ;; esac
    if [ -n "$inter" ]; then
      printf 'basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\n%s\n' "$eku" >"$tmp/ext"
      key="$dir/$name-ca-key.pem"
      cert="$dir/$name-ca.pem"
    else
      printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n%s\n' "$eku" >"$tmp/ext"
      key="$dir/$name-key.pem"
      cert="$tmp/leaf"
    fi
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$key"
    openssl req -new -sha256 -key "$key" -subj "/CN=$name" -out "$tmp/csr"
    openssl x509 -req -sha256 -in "$tmp/csr" -CA "$ca_cert" -CAkey "$ca_key" -CAserial "$tmp/serial" -CAcreateserial \
      -days 3650 -extfile "$tmp/ext" -out "$cert"
    if [ -z "$inter" ]; then cat "$tmp/leaf" "$ca_cert" >"$dir/$name.pem"; fi
    chmod 644 "$cert"
    ;;
  setup)
    shift
    build=mainnet out="" file=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -build) build="$2"; shift 2 ;;
        -out) out="$2"; shift 2 ;;
        -allow-gcp-unsafe-single-key) shift ;;
        *) file="$1"; shift ;;
      esac
    done
    delay="$(sed -n 's/^change_delay_seconds = //p' "$file")"
    if [ "$build" = mainnet ] && [ "$delay" -lt 172800 ]; then
      echo "signer-admin setup: change_delay_seconds $delay is below the $((172800)) s a mainnet build needs" >&2
      exit 1
    fi
    cid="0x$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    mode="$(sed -n 's/^signing_mode = //p' "$file")"
    names=()
    for n in $(grep -oE '^\[signer [^]]+\]' "$file" | sed -E 's/^\[signer (.*)\]$/\1/'); do names+=("$n"); done
    for n in "${names[@]}"; do
      [ ! -e "$out/$n.setup" ] || { echo "signer-admin setup: $out/$n.setup exists; remove the old setups first (each run draws a new cluster_id)" >&2; exit 1; }
    done
    proot="0x$(printf 'policy-root-of-%s' "$cid" | sha256sum | cut -d' ' -f1)"
    printf 'cluster_id %s\nsigning_mode %s\n' "$cid" "$mode"
    for n in "${names[@]}"; do
      printf 'cluster_id = %s\nsigner = %s\nsigning_mode = %s\npolicy_root = %s\n' "$cid" "$n" "$mode" "$proot" >"$out/$n.setup"
      printf '%s setup_sha256 %s %s\n%s policy_root %s\n' "$n" "$(sha256sum <"$out/$n.setup" | cut -d' ' -f1)" "$out/$n.setup" "$n" "$proot"
    done
    ;;
  *) echo "桩件 signer-admin：不认识的调用: $*" >&2; exit 255 ;;
esac
EOF
chmod +x "$REPO/stubs/setup-tool" "$REPO/stubs/signer-admin"
for f in "$REPO"/stubs/* "$REPO"/scripts/*.sh; do bash -n "$f" || die "假源码仓库里的脚本语法错误: $f"; done
REAL_DEPLOY="$SCRIPT_DIR/../../platform-aws/deploy"
for f in main.tf parent-run.sh parent-service.sh allocator.yaml signer-runner.service; do
  printf '# stub %s\n' "$f" >"$REPO/platform-aws/deploy/$f"
  [ ! -s "$REAL_DEPLOY/$f" ] || cp "$REAL_DEPLOY/$f" "$REPO/platform-aws/deploy/$f"
done
for c in hoodi mainnet; do
  cp "$SCRIPT_DIR/../../governance/chains/$c.json" "$REPO/governance/chains/$c.json"
done
printf 'package main\n' >"$REPO/signer-admin/cmd/setup-tool/main.go"
mkdir -p "$REPO/scripts/deploy"
cp -a "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR"/*.py "$SCRIPT_DIR/requirements.txt" "$REPO/scripts/deploy/"
git -C "$REPO" init -q -b main
git -C "$REPO" -c user.name=selftest -c user.email=selftest@example.invalid add -A
git -C "$REPO" -c user.name=selftest -c user.email=selftest@example.invalid commit -q -m "stub source tree for selftest-flow"
RUN_DIR="$REPO/scripts/deploy"
ok "假的源码仓库: $REPO"

# ---- 配置 ----
A1="0x188eb6b1b0bcf48e8a44ab15a6f891c9a2d1d4dd4a4a5f8d0a37a1a9f6dbd2aa"
A2="0xc45353d8bd6a9bb2e2f30b2e2b2bb2c3bd6e2d7f18f3e0b5d0f0e8b3a4a6f8c1"
A3="0x8b6f7d3e5a1c4b2d9e8f7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f9a8b7c6d"
cat >"$SB/config.yml" <<YML
arch: $HOST_ARCH
network: hoodi
mode: thresh_hold
threshold_n: 2
threshold_m: 2
approvers: ["$A1", "$A2", "$A3"]
approvals_needed: 2
slashing_log_min_lock_days: 30
fee_recipients: ["0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"]
withdrawal_credentials: "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
out_dir: "$SB/out"
nodes:
  - node_key: calvin
    region: eu-west-3
    instance_type: $ITYPE
    ami_id: ami-0123456789abcdef0
    subnet_id: subnet-0123456789abcdef0
    entry_cidr: ["$IP/32"]
    ssh_cidr: ["$IP/32"]
    mark_bucket: org-marks-calvin
    mark_min_lock_days: 30
  - node_key: ivy
    region: us-east-1
    instance_type: $ITYPE
    ami_id: ami-1123456789abcdef0
    subnet_id: subnet-1123456789abcdef0
    entry_cidr: ["$IP/32"]
    ssh_cidr: ["$IP/32"]
    mark_bucket: org-marks-ivy
    mark_min_lock_days: 20
YML
export SANDBOX="$SB"   # 桩件要用
ok "配置: $SB/config.yml（arch $HOST_ARCH，节点 calvin[eu-west-3]、ivy[us-east-1]，网络 hoodi）"

# ---------------------------------------------------------------- B.
section "B. deploy.sh（不带 --apply）：停在 tf-prepare"
if run b -- -c "$SB/config.yml" && has "$SB/logs/b" "准备阶段完成" && has "$SB/logs/b" "--apply --from tf-apply" &&
  clean "$SB/logs/b" && [ -z "$(find "$SB/out" -name terraform.tfstate 2>/dev/null)" ] && [ ! -e "$SB/out/cert" ] &&
  [ -s "$SB/out/deploy-calvin/terraform.tfvars" ] && [ -s "$SB/out/deploy-ivy/terraform.tfvars" ] &&
  [ -n "$(ls "$SB/out"/image_pcrs_"$HOST_ARCH"_*.txt 2>/dev/null)" ] && [ -s "$SB/home/.ssh/id_ed25519.pub" ] &&
  ! has "$SB/logs/b" "[步骤 6/"; then
  ok "停在 tf-prepare：有 PCR 记录、tfvars、plan；没有 apply，没有证书"
  grep -E '^pcr[03] |^parent_role_name|^key_policy_locked' "$SB/out/deploy-calvin/terraform.tfvars" | sed 's/^/        /'
  has "$SB/logs/b" "不带 NITRO_CLI_REUSE" && bad "本地有 nitro-cli 镜像时不该退回联网构建" || ok "build 带 NITRO_CLI_REUSE=1"
else bad "deploy.sh（不带 --apply）: $(grep -v '^\s*$' "$SB/logs/b" | tail -n 12)"; fi

# ---------------------------------------------------------------- C.
section "C. --apply --from tf-apply：走完剩下的步骤（确认由伪终端回答）"
if run c PTY -- -c "$SB/config.yml" --apply --from tf-apply && clean "$SB/logs/c" && has "$SB/logs/c" "对以上 2 个节点执行 terraform apply ？"; then
  ok "apply 的确认走了真实的提示"
  check "两个节点都有 terraform.tfstate" "[ -s $SB/out/deploy-calvin/terraform.tfstate ] && [ -s $SB/out/deploy-ivy/terraform.tfstate ]"
  check "PKI 的 14 个文件和 allowed_client_ca.txt" "[ \$(ls $SB/out/cert | wc -l) -eq 15 ] && [ -s $SB/out/cert/allowed_client_ca.txt ]"
  check "PKI 目录是 700、根私钥是 600" "[ \$(stat -c %a $SB/out/cert) = 700 ] && [ \$(stat -c %a $SB/out/cert/root-ca-key.pem) = 600 ]"
  check "writer credentials（密文 0600）和 access key 的 ID" "[ \$(stat -c %a $SB/out/credentials/calvin.kms) = 600 ] && [ -s $SB/out/credentials/ivy.access-key-id.txt ]"
  check "每个 record writer 只建了 1 把 access key" "[ \$(wc -l < $SB/state/access-keys/signer-record-writer-calvin) -eq 1 ] && [ \$(wc -l < $SB/state/access-keys/signer-record-writer-ivy) -eq 1 ]"
  check "cluster.conf 和两个 setup（含跨区域配置）" "[ -s $SB/out/setups/cluster.conf ] && [ -s $SB/out/setups/calvin.setup ] && [ -s $SB/out/setups/ivy.setup ] && grep -qxF 'slashing_log_store.region = eu-west-3' $SB/out/setups/cluster.conf && grep -qxF 'slashing_log_store.region = us-east-1' $SB/out/setups/cluster.conf"
  check "gateway.yml、cloud-*.json、cluster.json" "[ -s $SB/out/gateway/gateway.yml ] && [ -s $SB/out/gateway/cloud-calvin.json ] && [ -s $SB/out/gateway/cloud-ivy.json ] && [ -s $SB/out/gateway/cluster.json ]"
  check "两个节点都装上了（unit 文件在位）" "[ -f $SB/remote/calvin/etc/systemd/system/signer-runner.service ] && [ -f $SB/remote/ivy/etc/systemd/system/signer-runner.service ]"
  check "setup 原样放到实例上" "a=\$(sha $SB/out/setups/calvin.setup); b=\$(sha $SB/remote/calvin/opt/signer-runner/signer.setup); [ \$a = \$b ]"
  check "writer credentials 放到实例上的固定路径" "a=\$(sha $SB/out/credentials/calvin.kms); b=\$(sha $SB/remote/calvin/var/lib/signer-runner/record/writer-credentials.kms); [ \$a = \$b ]"
  check "实例上的服务在运行、开机启动已设" "[ \$(cat $SB/remote/calvin/svc/active) = active ] && [ \$(cat $SB/remote/ivy/svc/enabled) = enabled ]"
  check "gateway.yml 钉的是两个节点的私网 IP" "grep -q 'address: tcp:172.31.48.74:7100' $SB/out/gateway/gateway.yml && grep -q 'address: tcp:172.31.48.75:7100' $SB/out/gateway/gateway.yml && [ \$(grep -c nitro_pcrs $SB/out/gateway/gateway.yml) -eq 2 ]"
  echo "        实例上的 parent.env:"; grep -v '^#' "$SB/remote/calvin/etc/signer-runner/parent.env" | sed 's/^/          /'
  echo "        gateway.yml 的节点:"; grep -E '^\s+(- name|address)' "$SB/out/gateway/gateway.yml" | sed 's/^/          /'
else bad "--apply: $(grep -v '^\s*$' "$SB/logs/c" | tr -d '\r' | tail -n 14)"; fi

# ---------------------------------------------------------------- D.
section "D. 整条流程再跑一遍：每一步都跳过，已有的文件不被改写"
snap() { # 产物文件的校验和（不含日志、plan 文件、暂存目录这类每次都会重写的）
  # go 的遥计计数（home/.config）和 git 的内部文件每次运行都会变，不属于产物。
  (cd "$SB" && find out remote home tee-signer.git/build -type f ! -path '*/.git/*' ! -path 'home/.config/*' ! -path 'out/logs/*' ! -path '*/.terraform*' ! -name 'tfplan-*' \
    ! -name 'plan-*' ! -name 'gen-*' ! -path 'out/stage/*' ! -name '.deploy.lock' ! -name '*.stub' ! -path '*/home/signer-stage-*' \
    ! -name 'aws.log' -print0 | sort -z | xargs -0 sha256sum)
}
snap >"$SB/before.txt"
if run d -- -c "$SB/config.yml" --apply && clean "$SB/logs/d"; then
  miss=""
  for m in "复用已有的构建" "已存在且内容一致，跳过" "所有节点的 plan 都没有变更" "PKI 已存在且校验通过" "已存在，跳过: $SB/out/credentials/calvin.kms" \
    "setup 已存在且校验通过" "IDENTICAL: 实例上的文件与这次的一致" "客户端配置已生成"; do
    has "$SB/logs/d" "$m" || miss="$miss\n  日志里没有: $m"
  done
  [ -z "$miss" ] && ok "每一步都识别出「已经做过」" || bad "重复运行时的跳过提示:$miss"
  snap >"$SB/after.txt"
  if cmp -s "$SB/before.txt" "$SB/after.txt"; then ok "已有的文件一个都没有变（$(wc -l <"$SB/after.txt") 个文件的校验和相同）"
  else bad "重复运行改写了文件: $(diff "$SB/before.txt" "$SB/after.txt" | head -n 12 || true)"; fi
  if [ -z "$(find "$SB/out" "$SB/remote" -name '*.bak.*' 2>/dev/null)" ] && [ "$(wc -l <"$SB/state/access-keys/signer-record-writer-calvin")" -eq 1 ]; then
    ok "没有产生 .bak 备份，没有多建 access key"
  else bad "重复运行产生了备份或多建了 access key"; fi
else bad "重复运行: $(grep -v '^\s*$' "$SB/logs/d" | tail -n 12)"; fi

# ---------------------------------------------------------------- E.
section "E. 保护逻辑"
SRC="$REPO"
# E1 脏的源码目录
echo dirty >"$SRC/untracked.txt"
if step build e1 -c "$SB/config.yml" && :; then bad "build：源码目录不干净时不该继续"; else
  has "$SB/logs/e1" "未提交或未跟踪的文件" && ok "build：源码目录不干净时停下，不动那些文件" || bad "build：脏目录时的提示不对: $(tail -n 4 "$SB/logs/e1")"
fi
rm -f "$SRC/untracked.txt"
# E8 --rebuild，并且本地没有 nitro-cli 镜像
touch "$SB/state/no-nitro-image"
n_before="$(ls "$SB/out"/image_pcrs_"$HOST_ARCH"_*.txt | grep -vc '\.meta\.txt$')"
sleep 1
if step build e8 -c "$SB/config.yml" --rebuild && has "$SB/logs/e8" "不带 NITRO_CLI_REUSE" && has "$SB/logs/e8" "PCR 已记录" &&
  ! has "$SB/logs/e8" "PCR 与上一次的记录不同" && [ "$(ls "$SB/out"/image_pcrs_"$HOST_ARCH"_*.txt | grep -vc '\.meta\.txt$')" -eq $((n_before + 1)) ]; then
  ok "build --rebuild：重新编译，没有 nitro-cli 镜像时退回联网构建，记下新的 PCR 记录（内容相同）"
else bad "build --rebuild: $(grep -v '^\s*$' "$SB/logs/e8" | tail -n 8)"; fi
rm -f "$SB/state/no-nitro-image"
# E2 plan 会重建 KMS 密钥
touch "$SB/state/plan-destructive"
if step tf-prepare e2 -c "$SB/config.yml" && :; then bad "tf-prepare：plan 会重建 KMS 密钥时不该继续"; else
  has "$SB/logs/e2" "会改动、重建或删除已有的 KMS 密钥或实例" && ok "tf-prepare：plan 会重建 KMS 密钥或实例时停下" || bad "tf-prepare 的提示不对: $(tail -n 6 "$SB/logs/e2")"
fi
rm -f "$SB/state/plan-destructive"
# E3 apply 需要输入 yes，而没有终端
touch "$SB/state/plan-update-role"
step tf-prepare e3p -c "$SB/config.yml" || bad "tf-prepare（只有 IAM 角色更新的 plan）应当通过: $(tail -n 4 "$SB/logs/e3p")"
if step tf-apply e3 -c "$SB/config.yml" && :; then bad "tf-apply：没有终端时不该应用有修改动作的 plan"; else
  has "$SB/logs/e3" "需要人工输入 yes" && ok "tf-apply：新建以外的动作要输入 yes，没有终端就拒绝" || bad "tf-apply 的提示不对: $(tail -n 6 "$SB/logs/e3")"
fi
rm -f "$SB/state/plan-update-role"
step tf-prepare e3q -c "$SB/config.yml" || bad "tf-prepare（恢复成没有变更的 plan）: $(tail -n 4 "$SB/logs/e3q")"
# E10 桶开启了 Object Lock 但未设置默认保留期：无终端时拒绝并提示命令，有终端确认后自动补设
touch "$SB/state/bucket-no-retention"
if step tf-prepare e10a -c "$SB/config.yml" && :; then bad "tf-prepare：桶未设默认保留期、无终端时不该自动设置"; else
  if has "$SB/logs/e10a" "需要人工确认" && has "$SB/logs/e10a" "put-object-lock-configuration" && [ ! -e "$SB/state/bucket-retention-org-marks-calvin.json" ]; then
    ok "tf-prepare：桶开启 Object Lock 但未设默认保留期、无终端 → 拒绝并给出手动命令"
  else bad "tf-prepare（无默认保留期、无终端）: $(tail -n 8 "$SB/logs/e10a")"; fi
fi
if run e10b PTY -- -c "$SB/config.yml" --only tf-prepare && clean "$SB/logs/e10b" &&
  has "$SB/logs/e10b" "已为桶 org-marks-calvin 设置默认保留期（COMPLIANCE 30 天）" &&
  jq -e '.ObjectLockEnabled == "Enabled" and .Rule.DefaultRetention.Mode == "COMPLIANCE" and .Rule.DefaultRetention.Days == 30' \
    "$SB/state/bucket-retention-org-marks-calvin.json" >/dev/null 2>&1; then
  ok "tf-prepare：人工确认后自动补设默认保留期并复核通过"
else bad "tf-prepare（确认后自动补设默认保留期）: $(grep -v '^\s*$' "$SB/logs/e10b" | tr -d '\r' | tail -n 10)"; fi
rm -f "$SB/state/bucket-no-retention" "$SB/state/bucket-retention-org-marks-calvin.json"
# 下面这些要有 C 里装好的实例和生成的配置。
installed_checks() {
# E4 服务在运行时，setup 不同
SETUP_SHA="$(sha "$SB/remote/calvin/opt/signer-runner/signer.setup")"
printf 'changed\n' >>"$SB/out/setups/calvin.setup"
if step install-runner e4 -c "$SB/config.yml" "$SB/out/deploy-calvin" && :; then bad "install-runner：服务运行时不该替换 setup"; else
  if has "$SB/logs/e4" "脚本不会在服务运行时替换它们" && [ "$(sha "$SB/remote/calvin/opt/signer-runner/signer.setup")" = "$SETUP_SHA" ]; then
    ok "install-runner：服务在运行、setup 不同 → 拒绝，实例上什么都没动"
  else bad "install-runner（setup 不同）: $(tail -n 8 "$SB/logs/e4")"; fi
fi
# 把 calvin.setup 恢复原样：实例上那份就是原来的内容。
[ "$(sha "$SB/remote/ivy/opt/signer-runner/signer.setup")" = "$(sha "$SB/out/setups/ivy.setup")" ] ||
  bad "E4 不该动 ivy 的文件"
cp "$SB/remote/calvin/opt/signer-runner/signer.setup" "$SB/out/setups/calvin.setup"
# E5 工具文件不同：要先 --replace
ALLOC_SHA="$(sha "$SB/remote/calvin/opt/signer-runner/allocator.yaml")"
printf '# changed by the test\n' >>"$SRC/platform-aws/deploy/allocator.yaml"
if step install-runner e5a -c "$SB/config.yml" "$SB/out/deploy-calvin" && :; then bad "install-runner：工具文件不同、没带 --replace 时不该覆盖"; else
  if has "$SB/logs/e5a" "没有带 --replace" && [ "$(sha "$SB/remote/calvin/opt/signer-runner/allocator.yaml")" = "$ALLOC_SHA" ]; then
    ok "install-runner：工具文件不同、没带 --replace → 拒绝"
  else bad "install-runner（没有 --replace）: $(tail -n 8 "$SB/logs/e5a")"; fi
fi
if step install-runner e5b -c "$SB/config.yml" "$SB/out/deploy-calvin" --replace && has "$SB/logs/e5b" "BACKUP" &&
  grep -q 'changed by the test' "$SB/remote/calvin/opt/signer-runner/allocator.yaml" &&
  [ "$(find "$SB/remote/calvin/opt" -path '*signer-runner.bak-*' -name allocator.yaml | wc -l)" -eq 1 ]; then
  ok "install-runner --replace：先备份实例上的原文件，再覆盖并重启"
else bad "install-runner --replace: $(tail -n 10 "$SB/logs/e5b")"; fi
git -C "$SRC" checkout -q -- platform-aws/deploy/allocator.yaml
# E7 enclave 报的 PCR 与构建记录不一致
touch "$SB/state/tamper-pcr"
if step install-runner e7 -c "$SB/config.yml" "$SB/out/deploy-ivy" && :; then bad "install-runner：PCR 不一致时不该报成功"; else
  has "$SB/logs/e7" "PCR 与预期不一致" && ok "install-runner：enclave 的 PCR 与构建记录不一致时报错" || bad "install-runner（PCR 不一致）: $(tail -n 10 "$SB/logs/e7")"
fi
rm -f "$SB/state/tamper-pcr"
step install-runner e7ok -c "$SB/config.yml" "$SB/out/deploy-ivy" && has "$SB/logs/e7ok" "PCR0–PCR3 与构建记录一致" &&
  ok "install-runner：PCR 恢复一致后通过" || bad "install-runner（PCR 恢复后）: $(tail -n 8 "$SB/logs/e7ok")"
# E6 已有的 gateway.yml 被改过：没有终端就不覆盖
printf '# 改过的配置，不能被脚本悄悄覆盖\n' >>"$SB/out/gateway/gateway.yml"
G_SHA="$(sha "$SB/out/gateway/gateway.yml")"
if step gen-client-configs e6 -c "$SB/config.yml" && :; then bad "gen-client-configs：内容不同时不该悄悄覆盖"; else
  if has "$SB/logs/e6" "需要人工确认" && [ "$(sha "$SB/out/gateway/gateway.yml")" = "$G_SHA" ]; then
    ok "gen-client-configs：已有的 gateway.yml 内容不同、没有终端 → 拒绝，文件保持原样"
  else bad "gen-client-configs: $(tail -n 8 "$SB/logs/e6")"; fi
fi
# 同一个触发文件也保护 setup：setups 目录里已有整套 setup 时，cluster.conf 变了也不重新生成
sed -i 's/^approvals_needed: 2$/approvals_needed: 3/' "$SB/config.yml"
if step gen-setups e9 -c "$SB/config.yml" && :; then bad "gen-setups：配置变了也不该重新生成 setup"; else
  has "$SB/logs/e9" "不会重新生成" && ok "gen-setups：已有整套 setup 时，配置变了也只报错、不重新生成" || bad "gen-setups: $(tail -n 6 "$SB/logs/e9")"
fi
sed -i 's/^approvals_needed: 3$/approvals_needed: 2/' "$SB/config.yml"
}
if [ -s "$SB/remote/calvin/opt/signer-runner/signer.setup" ] && [ -s "$SB/out/gateway/gateway.yml" ]; then
  installed_checks
else
  bad "前面的流程没有成功：实例和配置上的保护逻辑（E4–E9）没法测"
fi

# ---------------------------------------------------------------- F.
section "F. mainnet + single 模式"
REPO_MAIN="$SB/tee-signer-main.git"
git clone -q "$REPO" "$REPO_MAIN"
RUN_DIR="$REPO_MAIN/scripts/deploy"
cat >"$SB/config-main.yml" <<YML
arch: $HOST_ARCH
network: mainnet
mode: single
threshold_n: 1
threshold_m: 1
approvers: ["$A1", "$A2", "$A3"]
approvals_needed: 2
slashing_log_min_lock_days: 365
fee_recipients: "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
withdrawal_credentials: "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
out_dir: "$SB/out-main"
nodes:
  - node_key: solo
    region: eu-west-3
    instance_type: $ITYPE
    ami_id: ami-0123456789abcdef0
    subnet_id: subnet-0123456789abcdef0
    entry_cidr: ["$IP/32"]
    ssh_cidr: ["$IP/32"]
    mark_bucket: org-marks-solo
    mark_min_lock_days: 30
YML
# aws 的桩件按 config.yml 判断架构；两个配置的架构相同。
if run f PTY -- -c "$SB/config-main.yml" --apply && clean "$SB/logs/f" && has "$SB/logs/f" "mainnet：key_policy_locked = true"; then
  check "tfvars 里 key_policy_locked = true" "grep -qxF 'key_policy_locked = true                   # hoodi设置false；mainnet必须 true' $SB/out-main/deploy-solo/terraform.tfvars"
  check "构建产物在 build/nitro（不是 nitro-hoodi）" "[ -n \"\$(ls $SB/out-main/image_pcrs_${HOST_ARCH}_*.txt)\" ] && [ -s $REPO_MAIN/build/nitro/runner-$HOST_ARCH.eif ] && [ ! -d $REPO_MAIN/build/nitro-hoodi ]"
  check "cluster.conf：signing_mode = single、change_delay_seconds = 172800" "grep -qxF 'signing_mode = single' $SB/out-main/setups/cluster.conf && grep -qxF 'change_delay_seconds = 172800' $SB/out-main/setups/cluster.conf && grep -qxF '[signer solo]' $SB/out-main/setups/cluster.conf"
  check "gateway.yml：mainnet: true、key_release_sha256，没有 allow_chain_build" "grep -qxF '        mainnet: true' $SB/out-main/gateway/gateway.yml && grep -Eq '^        key_release_sha256: .[0-9a-f]{64}.$' $SB/out-main/gateway/gateway.yml && ! grep -q allow_chain_build $SB/out-main/gateway/gateway.yml"
  check "gateway.yml 和 cloud-solo.json 钉的是同一组值" "a=\$(grep setup_sha256 $SB/out-main/gateway/gateway.yml | cut -d'\"' -f2); b=\$(jq -r .attestation.setup_sha256 $SB/out-main/gateway/cloud-solo.json); c=\$(grep key_release_sha256 $SB/out-main/gateway/gateway.yml | cut -d'\"' -f2); d=\$(jq -r .attestation.key_release_sha256 $SB/out-main/gateway/cloud-solo.json); [ \$a = \$b ] && [ \$c = \$d ]"
  check "实例上的 setup 和 writer credentials 就位" "[ -s $SB/remote/solo/var/lib/signer-runner/record/writer-credentials.kms ] && [ -s $SB/remote/solo/opt/signer-runner/signer.setup ]"
  check "独立的一份 PKI（与 hoodi 那份的根证书不同）" "a=\$(sha $SB/out-main/cert/root-ca.pem); b=\$(sha $SB/out/cert/root-ca.pem); [ \$a != \$b ]"
  echo "        key_release_sha256（keyrelease.py 按 runner 的规则从这把 KMS 密钥的策略算出）:"
  grep -o 'key_release_sha256: "[0-9a-f]*"' "$SB/out-main/gateway/gateway.yml" | head -n 1 | sed 's/^/          /'
else bad "mainnet 流程: $(grep -v '^\s*$' "$SB/logs/f" | tr -d '\r' | tail -n 14)"; fi

printf '\n'
if [ "$FAILS" -eq 0 ]; then
  log_ok "流程测试全部通过（$PASSES 项）"
else
  log_err "流程测试有 $FAILS 项没通过（通过 $PASSES 项）"
  exit 1
fi
