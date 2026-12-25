#!/usr/bin/env bash
# 步骤 8：把一个节点要用的文件放到它的 EC2 实例上，装成 systemd 服务 signer-runner，
# 再核对 enclave 的 PCR。plan.md 第 8 条；实例上的命令照 platform-aws/deploy/README.md「Restarts」一节。
#
# 每次处理一个 Terraform 目录，可以重复运行：实例上的文件与这次的一致、服务在运行时，只做核对。
# 不静默覆盖实例上已有的东西：
#   服务在运行时，signer.setup、EIF、writer credentials 永远不替换（它们决定这个 signer 是谁、能打开什么）；
#   工具类文件不同（parent-run.sh、parent-service.sh、allocator.yaml、unit、parent.env）时要带 --replace，
#   实例上原有的文件先备份，再覆盖并重启服务。
#
# 用法: install-runner.sh -c CONFIG TERRAFORM_DIR [--replace]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: install-runner.sh -c CONFIG TERRAFORM_DIR [--replace]\n'; }
TF_DIR_ARG=""
REPLACE=0
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    --replace) REPLACE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "未知参数: $1"$'\n'"  → $(usage)" ;;
    *) [ -z "$TF_DIR_ARG" ] || die "只能给一个 Terraform 目录"$'\n'"  → $(usage)"; TF_DIR_ARG="$1"; shift ;;
  esac
done
[ -n "$TF_DIR_ARG" ] || die "要给出节点的 Terraform 目录"$'\n'"  → $(usage)"
cfg_load "${CONFIG:-$(default_config)}"
for c in aws jq terraform ssh scp ssh-keygen "$PYTHON"; do need_cmd "$c"; done

# need_file 文件 提示：这一步要用的输入文件必须在。
need_file() { [ -s "$1" ] || die "缺少文件: $1"$'\n'"  → $2"; }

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

ARCH="$(cfg arch)"
ARCH_WANT=x86_64
if [ "$ARCH" = aarch64 ]; then ARCH_WANT=arm64; fi
SRC="$(cfg src_dir)"
NITRO_DIR="$(cfg nitro_dir)"
TARGET_BIN="$(cfg target_bin_dir)"
DEPLOY_SRC="$SRC/platform-aws/deploy"
SETUPS="$(cfg setups_dir)"
CRED_DIR="$(cfg credentials_dir)"
PCRS="$(resolve_pcrs_file "$ARCH")"

need_file "$NITRO_DIR/runner-$ARCH.eif" "先运行 build 步骤: $SCRIPT_DIR/build.sh -c $CONFIG"
for f in hostagent forwarder udprelay; do need_file "$TARGET_BIN/$f" "先运行 build 步骤"; done
for f in parent-run.sh parent-service.sh allocator.yaml signer-runner.service; do need_file "$DEPLOY_SRC/$f" "源码里缺少 platform-aws/deploy/$f"; done
need_file "$SETUPS/$nk.setup" "先运行 gen-setups 步骤: $SCRIPT_DIR/gen-setups.sh -c $CONFIG"
need_file "$CRED_DIR/$nk.kms" "先运行凭据步骤: $SCRIPT_DIR/gen-node-credentials.sh -c $CONFIG $dir"

SSH_KEY="$(ssh_key_path)"
SSH_PUB="$(ssh_pub_path)"
need_file "$SSH_KEY" "先运行 check-aws-env 步骤（它会创建 ssh 密钥）"
need_file "$SSH_PUB" "先运行 check-aws-env 步骤"
# 实例只认 terraform.tfvars 里登记的那把公钥；与这里要用的私钥不是一对的话连不上。
tf_pub="$(sed -n -E 's/^ssh_public_key = "(.*)"$/\1/p' "$dir/terraform.tfvars")"
[ -n "$tf_pub" ] || die "$dir/terraform.tfvars 里没有 ssh_public_key"
[ "$tf_pub" = "$(cat "$SSH_PUB")" ] ||
  die "terraform.tfvars 里的公钥与 $SSH_PUB 不是同一把，$SSH_KEY 登录不了实例。"$'\n'"  → 用生成 tfvars 时的那把密钥（或换一台机器重跑 tf-prepare）"

outputs="$(tf_outputs "$dir")"
instance_id="$(tf_req "$outputs" instance_id)"
parent_arn="$(tf_req "$outputs" parent_role_arn)"

# ---- 实例 ----
describe() { aws ec2 describe-instances --region "$n_region" --instance-ids "$instance_id" --output json; }
inst="$(jq -c '.Reservations[0].Instances[0] // empty' <<<"$(describe)")"
[ -n "$inst" ] || die "找不到实例 $instance_id（可能已经被终止）"
state="$(jq -r '.State.Name' <<<"$inst")"
[ "$state" = running ] ||
  die "实例 $instance_id 的状态是 $state，不是 running。脚本不会替你启动或停止实例"$'\n'"  → stopped 的实例先启动: aws ec2 start-instances --region $n_region --instance-ids $instance_id"
inst_arch="$(jq -r '.Architecture' <<<"$inst")"
[ "$inst_arch" = "$ARCH_WANT" ] ||
  die "实例 $instance_id 的架构是 $inst_arch，而构建的产物是 $ARCH 的，不能用"$'\n'"  → 换与 arch 一致的 AMI / 机型后重新部署这个节点"
want_profile="${parent_arn/:role\//:instance-profile/}"
inst_profile="$(jq -r '.IamInstanceProfile.Arn // ""' <<<"$inst")"
[ "$inst_profile" = "$want_profile" ] ||
  die "实例 $instance_id 的实例配置文件是 ${inst_profile:-（空）}，预期 $want_profile（决定 enclave 的 PCR3）"$'\n'"  → 确认实例是用父进程角色 $parent_arn 启动的"
IP="$(jq -r '.PrivateIpAddress // ""' <<<"$inst")"
[ -n "$IP" ] || die "实例 $instance_id 没有私网 IP"
itype="$(jq -r '.InstanceType' <<<"$inst")"
VCPU="$(aws ec2 describe-instance-types --region "$n_region" --instance-types "$itype" --output json | jq -r '.InstanceTypes[0].VCpuInfo.DefaultVCpus // 0')"
log_info "节点 $nk（$n_region）: 实例 $instance_id（$itype，$VCPU vCPU），私网 IP $IP"

# ---- 暂存：这次要放到实例上的全部文件 ----
STAGE="$OUT_DIR/stage/$nk"
case "$STAGE" in
  "$OUT_DIR"/stage/*) rm -rf -- "$STAGE" ;;
  *) die "内部错误: 暂存目录不对: $STAGE" ;;
esac
mkdir -p "$STAGE"
chmod 700 "$OUT_DIR/stage" "$STAGE"
cp "$NITRO_DIR/runner-$ARCH.eif" "$STAGE/"
cp "$TARGET_BIN/hostagent" "$TARGET_BIN/forwarder" "$TARGET_BIN/udprelay" "$STAGE/"
cp "$DEPLOY_SRC/parent-run.sh" "$DEPLOY_SRC/parent-service.sh" "$DEPLOY_SRC/allocator.yaml" "$DEPLOY_SRC/signer-runner.service" "$STAGE/"
cp "$SETUPS/$nk.setup" "$STAGE/signer.setup"
cp "$CRED_DIR/$nk.kms" "$STAGE/writer-credentials.kms"
chmod 600 "$STAGE/writer-credentials.kms"
if ! "$PYTHON" "$SCRIPT_DIR/render.py" parent-env --config "$CONFIG" --vcpus "$VCPU" >"$STAGE/parent.env"; then
  rm -rf -- "$STAGE"
  die "生成 parent.env 失败（原因见上）"
fi
cat >"$STAGE/remote-install.sh" <<'REMOTE'
#!/usr/bin/env bash
# 由 install-runner.sh 上传到节点的 EC2 实例，以 ec2-user 运行：装 Nitro CLI、放文件、装 systemd 服务。
#   remote-install.sh <暂存目录> <node_key> <arch> <install|replace> <时间戳>
# 退出码：0 完成（或实例上的内容已经与这次的一致）；21 需要人来决定，这时什么都没有改动。
set -euo pipefail
STAGE=$1
NODE_KEY=$2
ARCH=$3
ACTION=$4
TS=$5
# 下面这些在实例上就是默认值。只有 selftest-flow.sh 会用环境变量把它们指到临时目录里，在别处跑这个脚本。
SVC=${SIGNER_RUNNER_SERVICE:-signer-runner}
OPT=${SIGNER_RUNNER_DIR:-/opt/signer-runner}
ETC=${SIGNER_RUNNER_CONF_DIR:-/etc/signer-runner}
STATE=${SIGNER_RUNNER_STATE_DIR:-/var/lib/signer-runner}
UNIT=${SIGNER_RUNNER_UNIT:-/etc/systemd/system/signer-runner.service}
SVC_USER=${SIGNER_RUNNER_USER:-ec2-user}

fail() {
  echo "  $*" >&2
  exit 21
}

[ "$(id -un)" = "$SVC_USER" ] || fail "必须以 $SVC_USER 运行，当前是 $(id -un)"
[ "$(uname -m)" = "$ARCH" ] || fail "实例的架构是 $(uname -m)，与配置的 arch（$ARCH）不一致"
# 暂存目录是相对家目录传进来的；下面一律用 绝对路径/文件名 取文件，所以先转成绝对路径。
STAGE="$(cd "$STAGE" 2>/dev/null && pwd)" || fail "找不到暂存目录 $STAGE"
for f in hostagent forwarder udprelay parent-run.sh parent-service.sh allocator.yaml "runner-$ARCH.eif" signer.setup parent.env signer-runner.service writer-credentials.kms; do
  [ -s "$STAGE/$f" ] || fail "暂存目录里缺少 $f"
done

# 暂存目录里的文件 → 实例上的位置和权限。
FILES=(
  "hostagent|$OPT/hostagent|0755"
  "forwarder|$OPT/forwarder|0755"
  "udprelay|$OPT/udprelay|0755"
  "parent-run.sh|$OPT/parent-run.sh|0755"
  "parent-service.sh|$OPT/parent-service.sh|0755"
  "allocator.yaml|$OPT/allocator.yaml|0644"
  "runner-$ARCH.eif|$OPT/runner-$ARCH.eif|0644"
  "signer.setup|$OPT/signer.setup|0644"
  "parent.env|$ETC/parent.env|0644"
  "signer-runner.service|$UNIT|0644"
  "writer-credentials.kms|$STATE/record/writer-credentials.kms|0600"
)
# 这三个决定这个 signer 是谁、能打开什么：服务运行时它们变了就不能直接换。
critical() {
  case "$1" in
    signer.setup | "runner-$ARCH.eif" | writer-credentials.kms) return 0 ;;
  esac
  return 1
}
sha() { sha256sum <"$1" | cut -d' ' -f1; }
# place 暂存名 目标 权限 [属主]
place() {
  local src=$1 dst=$2 mode=$3 owner=${4:-}
  if [ -n "$owner" ]; then
    sudo install -o "$owner" -g "$owner" -m "$mode" "$STAGE/$src" "$dst"
  else
    sudo install -m "$mode" "$STAGE/$src" "$dst"
  fi
}

# 装过的标志是 unit 文件：它是安装的最后几步之一。只有 $OPT 而没有 unit，
# 说明上一次安装中断了，不算在用的 signer。
active=$(systemctl is-active "$SVC" 2>/dev/null || true)
enabled=$(systemctl is-enabled "$SVC" 2>/dev/null || true)
if [ -e "$UNIT" ]; then
  different=()
  for e in "${FILES[@]}"; do
    IFS='|' read -r src dst mode <<<"$e"
    if [ -e "$dst" ] && [ "$(sha "$dst")" = "$(sha "$STAGE/$src")" ]; then continue; fi
    different+=("$src")
  done
  if [ "${#different[@]}" -eq 0 ]; then
    echo "IDENTICAL: 实例上的文件与这次的一致；signer-runner 的状态是 $active（开机启动: $enabled）"
    exit 0
  fi
  if [ "$active" = active ]; then
    for src in "${different[@]}"; do
      if critical "$src"; then
        echo "实例上已经装过，服务在运行，而这些文件与这次的不同: ${different[*]}" >&2
        echo "  → signer.setup、EIF 和 writer credentials 决定这个 signer 是谁、能打开什么，脚本不会在服务运行时替换它们。" >&2
        echo "  → 换 setup 或镜像按 docs/upgrade.md 的流程做。只是 writer credentials 还没放上去的话，先 sudo systemctl stop signer-runner，再带 --replace 重跑。" >&2
        exit 21
      fi
    done
  fi
  if [ "$ACTION" != replace ]; then
    echo "实例上已经装过，而这些文件与这次的不同: ${different[*]}" >&2
    echo "  → 没有带 --replace，脚本没有改动它们。确认要覆盖（服务会重启）就带 --replace 重跑。" >&2
    exit 21
  fi
  bak="$OPT.bak-$TS"
  for e in "${FILES[@]}"; do
    IFS='|' read -r src dst mode <<<"$e"
    [ -e "$dst" ] || continue
    sudo mkdir -p "$bak$(dirname "$dst")"
    sudo cp -p "$dst" "$bak$dst"
  done
  echo "BACKUP: 实例上原有的文件已备份到 $bak"
fi

echo "== 安装 Nitro CLI，把 $SVC_USER 加入 ne 组"
sudo dnf install -y aws-nitro-enclaves-cli aws-nitro-enclaves-cli-devel
sudo usermod -aG ne "$SVC_USER"

echo "== 放置文件"
sudo install -d -o "$SVC_USER" -g "$SVC_USER" -m 0755 "$OPT"
place hostagent "$OPT/hostagent" 0755 "$SVC_USER"
place forwarder "$OPT/forwarder" 0755 "$SVC_USER"
place udprelay "$OPT/udprelay" 0755 "$SVC_USER"
place parent-run.sh "$OPT/parent-run.sh" 0755 "$SVC_USER"
place parent-service.sh "$OPT/parent-service.sh" 0755 "$SVC_USER"
place allocator.yaml "$OPT/allocator.yaml" 0644 "$SVC_USER"
place "runner-$ARCH.eif" "$OPT/runner-$ARCH.eif" 0644 "$SVC_USER"
place signer.setup "$OPT/signer.setup" 0644 "$SVC_USER"
# systemd 看到它之前，先用 hostagent 检查一遍 setup（parent-run.sh 启动时也会检查）。
"$OPT/hostagent" -setup "$OPT/signer.setup" -proxy-routes >/dev/null ||
  fail "hostagent 拒绝了 signer.setup（见上面的输出）；服务没有启动"
sudo install -d -m 0755 "$ETC" "$(dirname "$UNIT")"
place parent.env "$ETC/parent.env" 0644
place signer-runner.service "$UNIT" 0644
# writer credentials 必须在第一次启动之前就位，否则 enclave 拒绝提供服务。
sudo install -d -o "$SVC_USER" -g "$SVC_USER" -m 0755 "$STATE" "$STATE/record"
place writer-credentials.kms "$STATE/record/writer-credentials.kms" 0600 "$SVC_USER"
sudo systemctl daemon-reload
sudo systemctl enable "$SVC"
sudo systemctl restart "$SVC"
echo "INSTALLED: $SVC 的状态是 $(systemctl is-active "$SVC" 2>/dev/null || true)（节点 $NODE_KEY）"
REMOTE

# ---- ssh ----
KNOWN_HOSTS="$OUT_DIR/ssh/known_hosts"
mkdir -p "$OUT_DIR/ssh"
chmod 700 "$OUT_DIR/ssh"
SSH_USER=ec2-user
SSH_OPTS=(-i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10
  -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$KNOWN_HOSTS")
ssh_node() { ssh "${SSH_OPTS[@]}" "$SSH_USER@$IP" "$@" </dev/null; }
scp_node() { scp "${SSH_OPTS[@]}" "$@" </dev/null; }

ready=no
for ((t = 0; t < 60; t++)); do
  if err="$(ssh_node true 2>&1)"; then
    ready=yes
    break
  fi
  case "$err" in
    *"REMOTE HOST IDENTIFICATION HAS CHANGED"* | *"Host key verification failed"*)
      die "实例 $IP 的主机密钥与 $KNOWN_HOSTS 里记录的不同（实例可能被重建过）。脚本不会自动删掉那条记录。"$'\n'"  → 确认这台实例确实是你的之后: ssh-keygen -R $IP -f $KNOWN_HOSTS，再重跑" ;;
  esac
  if [ "$t" -eq 0 ]; then log_info "等待 $SSH_USER@$IP 的 ssh 就绪（实例可能还在启动；最多 5 分钟）"; fi
  sleep 5
done
if [ "$ready" != yes ]; then
  log_err "最后一次的 ssh 报错: $err"
  die "5 分钟内连不上 $SSH_USER@$IP"$'\n'"  → 核对: 本机地址在节点 $nk 的 ssh_cidr 里；$SSH_PUB 就是 terraform.tfvars 里的 ssh_public_key；实例用的 AMI 的用户名是 ec2-user"
fi
remote_arch="$(ssh_node uname -m)"
[ "$remote_arch" = "$ARCH" ] || die "实例上的 uname -m 是 $remote_arch，与配置的 arch（$ARCH）不一致"

# 远端的暂存目录。时间戳只到秒，后面加上本进程的 PID，同一秒里对同一个节点再跑一次也不会重名。
RSTAGE="signer-stage-$(timestamp)-$$"
action=install
[ "$REPLACE" -eq 0 ] || action=replace
ssh_node "mkdir -m 700 '$RSTAGE'"
log_info "上传文件到 $SSH_USER@$IP:~/$RSTAGE/"
scp_node -p "$STAGE"/* "$SSH_USER@$IP:$RSTAGE/"
log_info "在实例上安装（$action）"
if remote_out="$(ssh_node "bash" "$RSTAGE/remote-install.sh" "$RSTAGE" "$nk" "$ARCH" "$action" "$(timestamp)")"; then
  rc=0
else
  rc=$?
fi
printf '%s\n' "$remote_out"
# 安装脚本用过之后暂存目录就没有用了（里面有 20 MB 上下的 EIF），删掉；删不掉只提示。
ssh_node "rm -rf -- '$RSTAGE'" >/dev/null 2>&1 ||
  log_warn "没能删除实例上的暂存目录 ~/$RSTAGE，可以手动删除"
case "$rc" in
  0) ;;
  21) die "节点 $nk：实例上已有的安装与这次的不同，脚本没有改动它（原因见上）。" ;;
  *) die "节点 $nk：实例上的安装脚本失败（退出码 $rc，输出见上）。" ;;
esac

# ---- 核对：enclave 在运行，PCR0–2 与构建记录一致（nitro-cli describe-enclaves 只报 PCR0–2；PCR3 由实例 IAM 角色在运行时写入 attestation） ----
show_diagnostics() {
  log_err "节点 $nk：signer-runner 的状态和最近的日志："
  ssh_node 'systemctl status signer-runner --no-pager -n 0 2>&1 | sed -n "1,14p"; echo "--- journalctl -u signer-runner（最近 40 行）"; sudo journalctl -u signer-runner -n 40 --no-pager 2>&1; echo "--- last-exit.txt"; sudo cat /var/lib/signer-runner/last-exit.txt 2>/dev/null || echo "(没有 last-exit.txt)"' >&2 ||
    true
}

log_info "等待 enclave 启动（最多 3 分钟）"
out=""
for ((t = 0; t < 36; t++)); do
  if out="$(ssh_node "sudo nitro-cli describe-enclaves" 2>/dev/null)"; then
    state="$(jq -r '.[0].State // empty' <<<"$out" 2>/dev/null || true)"
    if [ "$state" = RUNNING ]; then break; fi
  fi
  out=""
  sleep 5
done
if [ -z "$out" ]; then
  show_diagnostics
  die "节点 $nk：enclave 没有在 3 分钟内进入 RUNNING。服务会对被拒绝的 setup 反复重启，「active」不代表成功，所以脚本停在这里。"
fi
bad=""
for p in 0 1 2; do
  got="$(jq -r ".[0].Measurements.PCR$p" <<<"$out")"
  want="$(read_pcr "$PCRS" "PCR$p")"
  [ "$got" = "$want" ] || bad+="PCR$p: 实例上是 $got，构建记录（$PCRS）是 $want"$'\n'
done
if [ -n "$bad" ]; then
  show_diagnostics
  die "节点 $nk 的 enclave 在运行，但 PCR 与预期不一致，不要让这个节点上线:"$'\n'"$bad"$'\n'"  → 不要按实例上的 PCR 去改 KMS 策略；对照构建记录排查（docs: platform-aws/deploy/README.md「Check the PCRs on the parent」）"
fi

log_ok "节点 $nk 安装完成：signer-runner 已启用，enclave 在运行，PCR0–PCR2 与构建记录一致"
log_note "实例 $instance_id，私网 IP $IP，签名入口 $IP:7100"
log_note "服务日志: ssh -i $SSH_KEY $SSH_USER@$IP 'sudo journalctl -u signer-runner -n 50'"
