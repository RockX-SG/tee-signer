#!/usr/bin/env bash
# 步骤 3.2：在当前源码仓库编译 runner、signer-admin 和 Nitro enclave 镜像（EIF），
# 把 PCR0–PCR2 记到 $out_dir/image_pcrs_<arch>_<时间>.txt。plan.md 第 3.2 条。
#
# 用法: build.sh -c CONFIG [--rebuild]      --rebuild：不问有没有现成的构建，重新编译
#
# 产物（都在源码目录的 build/ 下）：
#   build/nitro[-hoodi]/runner-<arch>.eif            enclave 镜像，build-enclave-<arch>.json 里有 PCR
#   build/<arch>/bin/{hostagent,forwarder,udprelay}  实例上的父进程工具（实例的架构）
#   build/<主机架构>/bin/{signer-admin,setup-tool}    这台工作机上签证书、生成 setup 的工具
# 同一个 commit 的构建产物齐全时，再跑一次会直接复用（--rebuild 可以强制重编）。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/lib.sh"

usage() { printf '用法: build.sh -c CONFIG [--rebuild]\n'; }
REBUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) CONFIG="$2"; shift 2 ;;
    --rebuild) REBUILD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数: $1"$'\n'"  → $(usage)" ;;
  esac
done
cfg_load "${CONFIG:-$(default_config)}"

SRC="$(cfg src_dir)"
ARCH="$(cfg arch)"
HOST_ARCH="$(cfg host_arch)"
NETWORK="$(cfg network)"
NITRO_DIR="$(cfg nitro_dir)"
TARGET_BIN="$(cfg target_bin_dir)"
HOST_BIN="$(cfg host_bin_dir)"

for c in git make docker go "$PYTHON"; do need_cmd "$c"; done

# ---- 源码：核对当前仓库目录（不克隆、不切换分支），工作区须干净 ----
COMMIT=""
GIT_REF=""
check_source() {
  local dirty
  [ -d "$SRC/.git" ] || [ -f "$SRC/.git" ] ||
    die "当前源码目录不是 git 仓库: $SRC"$'\n'"  → 先克隆 tee-signer 仓库并切换到目标分支，再运行仓库内的 scripts/deploy/deploy.sh"
  [ -f "$SRC/Makefile" ] && [ -f "$SRC/scripts/build-runner.sh" ] && [ -f "$SRC/scripts/nitro-eif.sh" ] &&
    [ -f "$SRC/platform-aws/deploy/main.tf" ] ||
    die "当前源码目录不完整（缺少 Makefile、scripts/build-runner.sh、scripts/nitro-eif.sh 或 platform-aws/deploy/main.tf）: $SRC"
  # 编译自己的产物 build/ 和 logs/ 不算：仓库的 .gitignore 通常忽略它们，但不依赖这一点。
  dirty="$(git -C "$SRC" status --porcelain -- . ':(exclude)build' ':(exclude)logs')"
  [ -z "$dirty" ] ||
    die "源码目录里有未提交或未跟踪的文件，脚本不会动它们，而编译结果会因此与仓库里的代码不同:"$'\n'"$dirty"$'\n'"  → 提交、暂存（git stash）或移走这些文件后重跑"
  COMMIT="$(git -C "$SRC" rev-parse --verify HEAD)" || die "读不了当前仓库的 HEAD 提交: $SRC"
  GIT_REF="$(git -C "$SRC" symbolic-ref --short HEAD 2>/dev/null || echo detached)"
  log_info "源码就绪: $SRC，当前 $GIT_REF，提交 ${COMMIT:0:12}"
}

# ---- 现成的构建能不能复用 ----
artifacts_ok() {
  [ -s "$NITRO_DIR/runner-$ARCH.eif" ] && [ -s "$NITRO_DIR/build-enclave-$ARCH.json" ] &&
    [ -s "$NITRO_DIR/inputs-$ARCH.txt" ] &&
    [ -x "$TARGET_BIN/hostagent" ] && [ -x "$TARGET_BIN/forwarder" ] && [ -x "$TARGET_BIN/udprelay" ] &&
    [ -x "$HOST_BIN/signer-admin" ] && [ -x "$HOST_BIN/setup-tool" ]
}

# latest_pcrs_record 排除的文件：同一 network、arch 的上一份 PCR 记录（文件名），没有则输出空。
previous_record() {
  local meta f
  while IFS= read -r meta; do
    f="${meta%.meta.txt}.txt"
    [ "$f" = "$1" ] && continue
    grep -qx "network $NETWORK" "$meta" || continue
    pcrs_file_ok "$f" || continue
    printf '%s\n' "$f"
    return 0
  done < <(ls -1r "$OUT_DIR"/image_pcrs_"${ARCH}"_[0-9]*.meta.txt 2>/dev/null || true)
}

find_reusable() {
  REUSE_FILE=""
  local meta f
  while IFS= read -r meta; do
    f="${meta%.meta.txt}.txt"
    grep -qx "network $NETWORK" "$meta" || continue
    grep -qx "commit $COMMIT" "$meta" || continue
    grep -qx "src_dir $SRC" "$meta" || continue
    pcrs_file_ok "$f" || continue
    artifacts_ok || continue
    [ "$(sha256_of "$NITRO_DIR/runner-$ARCH.eif")" = "$(sed -n 's/^eif_sha256 //p' "$meta")" ] || continue
    REUSE_FILE="$f"
    return 0
  done < <(ls -1r "$OUT_DIR"/image_pcrs_"${ARCH}"_[0-9]*.meta.txt 2>/dev/null || true)
}

# ---- nitro-eif.sh ----
# plan.md: NITRO_CLI_REUSE=1 CHAIN=$network ARCH=$arch scripts/nitro-eif.sh
# REUSE=1 要求本地已经有 nitro-cli 的 Docker 镜像；没有时不带 REUSE 运行，脚本会联网编译它。
# nitro-eif.sh 见到环境里有 REGION 等变量会直接退出（镜像里不该有这些值），这里把它们去掉。
NITRO_IMAGE=""
run_nitro_eif() {
  local reuse=()
  if docker image inspect "$NITRO_IMAGE" >/dev/null 2>&1; then
    reuse=(NITRO_CLI_REUSE=1)
  else
    log_warn "本地没有 Docker 镜像 $NITRO_IMAGE：这次不带 NITRO_CLI_REUSE 运行，nitro-eif.sh 会联网从源码编译 nitro-cli，第一次比较慢"
  fi
  (
    cd "$SRC"
    env -u CLIENT_CA -u REGION -u KMS_KEY_ARN -u MARK_BUCKET -u MARK_SIGNER \
      ${reuse[@]+"${reuse[@]}"} CHAIN="$NETWORK" ARCH="$ARCH" bash scripts/nitro-eif.sh
  )
}

# ---- 把 PCR 记下来 ----
record_pcrs() {
  local json inputs ts f meta p v iv pcr0 pcr1 pcr2 prev
  json="$NITRO_DIR/build-enclave-$ARCH.json"
  inputs="$NITRO_DIR/inputs-$ARCH.txt"
  for p in PCR0 PCR1 PCR2; do
    v="$(jq -r --arg p "$p" '.Measurements[$p] // ""' "$json")"
    [[ "$v" =~ ^[0-9a-f]{96}$ ]] || die "$json 里的 Measurements.$p 不是 96 位十六进制: '$v'"
    iv="$(awk -v k="$p" '$1 == k { print $2 }' "$inputs")"
    [ "$iv" = "$v" ] || die "$json 与 $inputs 里的 $p 不一致（$v 对 $iv）"
    printf -v "pcr_${p,,}" '%s' "$v"
  done
  ts="$(timestamp)"
  f="$OUT_DIR/image_pcrs_${ARCH}_$ts.txt"
  meta="$OUT_DIR/image_pcrs_${ARCH}_$ts.meta.txt"
  [ ! -e "$f" ] && [ ! -e "$meta" ] || die "要写的记录文件已存在: $f"
  printf 'PCR0 %s\nPCR1 %s\nPCR2 %s\n' "$pcr_pcr0" "$pcr_pcr1" "$pcr_pcr2" | write_owned 0644 "$f"
  {
    printf 'arch %s\nnetwork %s\ncommit %s\ngit_ref %s\n' "$ARCH" "$NETWORK" "$COMMIT" "$GIT_REF"
    printf 'eif_sha256 %s\neif %s\nsrc_dir %s\nnitro_dir %s\n' "$(sha256_of "$NITRO_DIR/runner-$ARCH.eif")" \
      "$NITRO_DIR/runner-$ARCH.eif" "$SRC" "$NITRO_DIR"
    printf 'built_at %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } | write_owned 0644 "$meta"
  prev="$(previous_record "$f")"
  if [ -n "$prev" ] && ! cmp -s "$prev" "$f"; then
    log_warn "PCR 与上一次的记录不同（$prev）：这是一个新镜像。"
    log_warn "mainnet 上已锁定的 KMS 密钥不会放行新镜像，换镜像的流程见 docs/upgrade.md；tf-prepare 不会改写已有节点的 PCR。"
  fi
  prune_old_pcrs_files "$f"
  log_ok "PCR 已记录: $f"
  log_note "PCR0 $pcr_pcr0"
  log_note "PCR1 $pcr_pcr1"
  log_note "PCR2 $pcr_pcr2"
  log_note "EIF: $NITRO_DIR/runner-$ARCH.eif（sha256 $(sha256_of "$NITRO_DIR/runner-$ARCH.eif")）"
  log_note "提交: $COMMIT"
}

check_source
[ "$REBUILD" -eq 1 ] || find_reusable
if [ -n "${REUSE_FILE:-}" ]; then
  prune_old_pcrs_files "$REUSE_FILE"
  log_ok "复用已有的构建（提交 ${COMMIT:0:12} 的产物齐全），PCR 记录: $REUSE_FILE"
  log_note "要重新编译: $SCRIPT_DIR/build.sh -c $CONFIG --rebuild"
  exit 0
fi

# nitro-eif.sh 用的 nitro-cli 镜像名写在源码的 scripts/common.sh 里。
NITRO_IMAGE="signer-cloud/nitro-cli:$(sed -n 's/^NITRO_CLI_TAG="\([^"]*\)".*/\1/p' "$SRC/scripts/common.sh")-$HOST_ARCH"
[ "$NITRO_IMAGE" != "signer-cloud/nitro-cli:-$HOST_ARCH" ] || NITRO_IMAGE="signer-cloud/nitro-cli:v1.5.2-$HOST_ARCH"

log_info "编译开始（首次要下载依赖、构建 Docker 镜像，耗时较长）"
log_info "[1/4] make deps"
(cd "$SRC" && make deps) || die "make deps 失败（见上面的输出）"
log_info "[2/4] scripts/build-runner.sh $ARCH"
(cd "$SRC" && bash scripts/build-runner.sh "$ARCH") ||
  die "build-runner.sh 失败（见上面的输出）"$'\n'"  → 核对 Go 是 1.26、Docker 可用；磁盘空间够不够"
if [ ! -x "$HOST_BIN/setup-tool" ]; then
  # 实例的架构不是本机架构时，build-runner.sh 只编了实例那一种；setup-tool 要在本机运行。
  log_info "为本机架构编译 setup-tool（与 scripts/common.sh 的 setup_tool 相同的命令）"
  (cd "$SRC/signer-admin" && CGO_ENABLED=0 go build -trimpath -buildvcs=false -o "$HOST_BIN/setup-tool" ./cmd/setup-tool) ||
    die "编译 setup-tool 失败"
fi
log_info "[3/4] make admin（signer-admin：签客户端证书、生成 setup）"
(cd "$SRC" && make admin) || die "make admin 失败（见上面的输出）"
log_info "[4/4] scripts/nitro-eif.sh（CHAIN=$NETWORK ARCH=$ARCH）"
if ! run_nitro_eif; then
  # nitro-eif.sh 把 runner 的编译日志写进文件，出错时只打印它的末尾。
  if [ -s "$NITRO_DIR/build-runner-$ARCH.log" ]; then
    log_err "build-runner-$ARCH.log 的末尾:"
    tail -n 30 "$NITRO_DIR/build-runner-$ARCH.log" >&2
  fi
  die "nitro-eif.sh 失败（见上面的输出）"$'\n'"  → 修复后重跑；同样的 commit 再次运行会从头编译这一步"
fi
artifacts_ok || die "编译结束了，但产物不齐全（期望的位置见本脚本开头的说明）"

record_pcrs
log_ok "编译完成: $NETWORK，$ARCH，提交 ${COMMIT:0:12}"
