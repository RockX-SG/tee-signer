#!/usr/bin/env bash
# tee-signer 的 AWS Nitro enclave runner 自动部署——总调度。
# 按 plan.md 的步骤依次调用本目录下的步骤脚本。每一步都能单独运行（X.sh -c CONFIG），也都能重复运行。
#
# 用法: deploy.sh [-c CONFIG | --out-dir DIR] [--apply] [--from STEP] [--only STEP [STEP ...]]
#
#   -c, --config CONFIG   配置文件（默认: 当前目录的 config.yml）。不存在时在那里生成一份示例并退出。
#   --out-dir DIR         用 DIR/config.yml 作为配置文件。
#   --apply               tf-prepare 之后继续：确认并 terraform apply，然后做后面的步骤。
#                         不带时停在 tf-prepare（plan 做完，什么都没有 apply）。
#   --from STEP           从这一步开始跑到最后（默认从头）。
#   --only STEP [STEP…]   只跑指定的步骤，按下面的固定顺序。
#   -h                    这段说明。
#
# 步骤（固定顺序，名字就是本目录下的脚本名）：
#   check-os              工作机是 Ubuntu 24.04
#   check-build-env       make、docker.io、docker-buildx（apt），Go 1.26
#   check-aws-env         aws cli、admin_role_arn、terraform（官方 apt 源）、ssh 密钥
#   build                 在当前仓库编译 runner、signer-admin、Nitro EIF，记录 PCR0–2
#   tf-prepare            只读预检；复制 platform-aws/deploy，生成 terraform.tfvars，init + plan
#   tf-apply              确认后 apply，等实例运行                   [需要 --apply]
#   gen-certs             根 CA、中间 CA、客户端证书，allowed_client_ca
#   gen-node-credentials  每个节点的 writer credentials（一次一个 Terraform 目录）
#   gen-setups            cluster.conf → <node_key>.setup
#   install-runner        每个节点：上传文件，装 systemd 服务，核对 enclave 的 PCR
#   gen-client-configs    gateway.yml、cloud-<node_key>.json、cluster.json
#
# Python 依赖在 requirements.txt 里，脚本不通过 apt 安装它们；缺了会停下并提示。
#
# 测试（同样需要那些 Python 库）：
#   selftest.sh        语法、配置校验、EIP-55、key_release 的算法、各个渲染结果
#   selftest-flow.sh   用桩件（假的 aws、terraform、ssh、源码仓库）把整条流程在临时目录里跑几遍
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

STEPS=(check-os check-build-env check-aws-env build tf-prepare tf-apply gen-certs gen-node-credentials
  gen-setups install-runner gen-client-configs)

usage() { sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed -E 's/^# ?//'; }
step_no() { # 步骤名在 STEPS 里的下标；没有则返回 1
  local i
  for i in "${!STEPS[@]}"; do
    if [ "${STEPS[$i]}" = "$1" ]; then printf '%s\n' "$i"; return 0; fi
  done
  return 1
}

CONFIG=""
APPLY=0
FROM=""
ONLY=()
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    --out-dir) CONFIG="$2/config.yml"; shift 2 ;;
    --apply) APPLY=1; shift ;;
    --from) FROM="$2"; shift 2 ;;
    --only)
      shift
      while [ $# -gt 0 ] && [[ "$1" != -* ]]; do ONLY+=("$1"); shift; done
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $SCRIPT_DIR/deploy.sh -h" ;;
  esac
done
[ -n "$CONFIG" ] || CONFIG="$(default_config)"

# ---- 选出要跑的步骤 ----
SELECTED=()
if [ "${#ONLY[@]}" -gt 0 ]; then
  for s in "${STEPS[@]}"; do
    for o in "${ONLY[@]}"; do [ "$s" = "$o" ] && SELECTED+=("$s"); done
  done
  [ "${#SELECTED[@]}" -eq "${#ONLY[@]}" ] || die "--only 里有不认识的步骤名。可选: ${STEPS[*]}"
else
  start="$(step_no "${FROM:-check-os}")" || die "--from 里有不认识的步骤名: $FROM。可选: ${STEPS[*]}"
  SELECTED=("${STEPS[@]:start}")
fi
if [ "$APPLY" -eq 0 ]; then
  filtered=()
  for s in "${SELECTED[@]}"; do [ "$s" = tf-apply ] || filtered+=("$s"); done
  SELECTED=("${filtered[@]}")
fi
# 不带 --apply 的完整流程停在 tf-prepare 之后。
STOP_AFTER=""
if [ "$APPLY" -eq 0 ] && [ "${#ONLY[@]}" -eq 0 ]; then
  for s in "${SELECTED[@]}"; do [ "$s" = tf-prepare ] && STOP_AFTER=tf-prepare; done
fi

# ---- 运行一步 ----
STEP_NO=0
LOG_DIR=""
EARLY_LOGS=()
run_step() { # run_step 步骤名 节点标签（没有就给空串） [参数…]
  local name=$1 label=$2 log status start title resume
  shift 2
  STEP_NO=$((STEP_NO + 1))
  title="$name${label:+ ($label)}"
  printf '\n[步骤 %d/%d] %s\n' "$STEP_NO" "${#SELECTED[@]}" "$title"
  if [ -n "$LOG_DIR" ]; then
    log="$LOG_DIR/$(printf '%02d' "$STEP_NO")-$name.log"
  else
    log="$(mktemp "${TMPDIR:-/tmp}/deploy-steplog.XXXXXX")"
    _LIB_TMPFILES+=("$log")
    EARLY_LOGS+=("$log")
  fi
  if [ "${#ONLY[@]}" -gt 0 ]; then
    resume="$SCRIPT_DIR/deploy.sh -c $CONFIG --only $name $*"
  elif [ "$name" = tf-apply ]; then
    resume="$SCRIPT_DIR/deploy.sh -c $CONFIG --from tf-prepare --apply"
  else
    resume="$SCRIPT_DIR/deploy.sh -c $CONFIG --from $name${APPLY:+ --apply}"
  fi
  start=$SECONDS
  if "$SCRIPT_DIR/$name.sh" -c "$CONFIG" "$@" 2>&1 | tee -a "$log"; then
    status=0
  else
    status=${PIPESTATUS[0]}
  fi
  if [ "$status" -ne 0 ]; then
    log_err "步骤失败: $title（退出码 $status，用时 $((SECONDS - start)) 秒）。后面的步骤没有运行。"
    if [ -n "$LOG_DIR" ]; then log_note "完整日志: $log"; fi
    log_note "修复后从这里继续: $resume"
    exit "$status"
  fi
  log_ok "步骤成功: $title（用时 $((SECONDS - start)) 秒）"
}

in_selection() {
  local s
  for s in "${SELECTED[@]}"; do [ "$s" = "$1" ] && return 0; done
  return 1
}

# 步骤 1 不需要配置，先做。
if in_selection check-os; then run_step check-os ""; fi

if [ ! -f "$CONFIG" ]; then
  need_cmd python3
  "$PYTHON" "$SCRIPT_DIR/config.py" example "$CONFIG" ||
    die "生成示例配置失败: $CONFIG"
  die "没有找到配置文件，已在 $CONFIG 生成一份示例（没有覆盖任何文件）。带 <...> 的是占位符，填好后重新运行。"
fi
cfg_load "$CONFIG"
mkdir -p "$OUT_DIR"
LOG_DIR="$OUT_DIR/logs/$(timestamp)"
mkdir -p "$LOG_DIR"
for l in "${EARLY_LOGS[@]+"${EARLY_LOGS[@]}"}"; do mv "$l" "$LOG_DIR/$(printf '%02d' "$STEP_NO")-check-os.log"; done

# 同一个 out_dir 同时只跑一个部署：nitro-eif.sh 和 terraform 的 state 都不能并发。
exec 9>"$OUT_DIR/.deploy.lock"
flock -n 9 || die "另一个 deploy.sh 正在使用 $OUT_DIR（锁: $OUT_DIR/.deploy.lock）。等它结束；确认它已经不在运行后才能删这个锁文件。"

log_info "配置: $CONFIG"
log_info "输出: $OUT_DIR（日志: $LOG_DIR）"
log_info "网络 $(cfg network)，架构 $(cfg arch)，模式 $(cfg mode)，节点: $(cfg_list node_keys | tr '\n' ' ')"
if [ "$APPLY" -eq 1 ]; then log_warn "带 --apply：plan 审阅确认之后会执行 terraform apply。"; fi

N="$(cfg_count node_keys)"
for s in "${SELECTED[@]}"; do
  [ "$s" = check-os ] && continue
  case "$s" in
    gen-node-credentials | install-runner)
      for ((i = 0; i < N; i++)); do
        nk="$(cfg_at node_keys "$i")"
        run_step "$s" "$nk" "$(cfg_at tf_dir "$i")"
      done
      ;;
    *)
      run_step "$s" ""
      ;;
  esac
  if [ "$s" = "$STOP_AFTER" ]; then
    printf '\n'
    log_ok "准备阶段完成：$N 个节点的 plan 已生成，还没有 apply。"
    log_note "审阅各节点目录里的 plan-<时间>.txt，确认无误后继续（会先要求确认）:"
    log_note "  $SCRIPT_DIR/deploy.sh -c $CONFIG --apply --from tf-apply"
    exit 0
  fi
done

printf '\n'
log_ok "全部步骤完成（$N 个节点）。产物都在 $OUT_DIR:"
log_note "PCR 记录      $(latest_pcrs_file "$(cfg arch)")"
for ((i = 0; i < N; i++)); do log_note "Terraform 目录  $(cfg_at tf_dir "$i")"; done
log_note "证书           $(cfg cert_dir)（根私钥只留在这台机器上）"
log_note "setup          $(cfg setups_dir)"
log_note "gateway 配置   $(cfg gateway_config)"
