#!/usr/bin/env bash
# lib.sh —— scripts/deploy 各步骤脚本共用的函数。只被 source，不单独运行。
#
#   set -euo pipefail
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "$SCRIPT_DIR/lib.sh"
#   cfg_load /abs/config.yml      # 之后用 cfg KEY / cfg_list KEY / cfg_at KEY I / cfg_node_list KEY I 取值
#
# 无状态文件：每个脚本只依赖配置、$out_dir 里已有的产物和 terraform 的输出，
# 所以每个步骤脚本都能单独运行，也都能重复运行。
#
# 不静默覆盖：需要替换一个内容不同的已有文件时一律走 put_file（先确认，旧文件留备份）；
# 确认一律读 /dev/tty，没有终端就拒绝，无人值守时脚本不会替人做决定。

# ---- 运行环境 ----
# PATH 里已有的目录不动，也不抢到它们前面：selftest-flow.sh 把桩件目录放在 PATH 最前面，必须仍然管用。
# go 的官方安装包在 /usr/local/go：装了就优先用它。aws cli 可能是 snap 装的（/snap/bin），
# 官方安装脚本装在 /usr/local/bin；这两个目录只在 PATH 里还没有时才追加到末尾。
if [ -x /usr/local/go/bin/go ]; then PATH="/usr/local/go/bin:$PATH"; fi
case ":$PATH:" in *":/snap/bin:"*) ;; *) PATH="$PATH:/snap/bin" ;; esac
case ":$PATH:" in *":/usr/local/bin:"*) ;; *) PATH="$PATH:/usr/local/bin" ;; esac
export PATH
# aws cli v2 在终端里会弹分页器，卡住后面的确认。
export AWS_PAGER=""
# terraform 少打印进度动画。
export TF_IN_AUTOMATION=1
# apt 在 Ubuntu 24.04 上会弹 needrestart 的对话框。
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1

# ---- 意外的命令失败 ----
# 各脚本都 set -e：没有预料到的命令失败会让脚本退出。没有下面这一行，用户只看到那条命令自己的报错，
# 不知道脚本已经停了。ERR 在 if、|| 这类已经处理了失败的位置不会触发。set -E 让它在函数和子 shell 里也生效。
set -E
_lib_err() {
  log_err "上面的命令失败了（$(basename "${BASH_SOURCE[1]:-?}") 第 $1 行），脚本在这里停止。"
}
trap '_lib_err "$LINENO"' ERR

# ---- 退出时的清理 ----
# on_exit 函数名：脚本退出时依次调用（后登记的先执行），用来删临时文件。
_LIB_TMPFILES=()
_LIB_EXIT_HOOKS=()
on_exit() { _LIB_EXIT_HOOKS+=("$1"); }
_lib_exit() {
  local f
  # 钩子是一段 shell 代码（通常是 "rm -rf '/abs/path'" 或一个函数名）。
  for f in "${_LIB_EXIT_HOOKS[@]+"${_LIB_EXIT_HOOKS[@]}"}"; do eval "$f" || true; done
  for f in "${_LIB_TMPFILES[@]+"${_LIB_TMPFILES[@]}"}"; do rm -f "$f"; done
}
trap _lib_exit EXIT

# ---- 日志 ----
log_info() { printf '[信息] %s\n' "$*"; }
log_ok() { printf '[成功] %s\n' "$*"; }
log_note() { printf '       %s\n' "$*"; }
log_warn() { printf '[警告] %s\n' "$*" >&2; }
log_err() { printf '[错误] %s\n' "$*" >&2; }
# die 消息：原因，换行后写「→ 下一步」。非零退出，后面的步骤不再运行。
die() {
  log_err "$*"
  exit 1
}

timestamp() { date -u +%Y%m%d-%H%M%S; }

need_cmd() { # need_cmd 命令 [安装提示]
  if ! command -v "$1" >/dev/null 2>&1; then
    die "缺少命令: $1"$'\n'"  → ${2:-用 apt 安装后重试}"
  fi
}

# as_root 命令…：已是 root 就直接执行，否则用免密 sudo（check-os.sh 已确认可用）。
as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@"; fi
}

# invoking_home：发起本次运行的用户的主目录（用 sudo 时不是 root 的主目录）。
invoking_home() {
  local u="${SUDO_USER:-}"
  if [ -n "$u" ]; then getent passwd "$u" | cut -d: -f6; else printf '%s\n' "$HOME"; fi
}

# ---- 确认 ----
# confirm 提示：回答 y 返回 0，其它返回 1。只读 /dev/tty（标准输入可能正被内容占用），
# 没有终端时直接拒绝。调用方写: confirm "…" || die "已取消"
# DEPLOY_NO_TTY=1 让确认一律按「没有终端」处理，只给 selftest 用（它只能让确认失败，不能跳过确认）。
no_tty() { [ "${DEPLOY_NO_TTY:-}" = 1 ] || ! { : </dev/tty; } 2>/dev/null; }

confirm() {
  local prompt=$1 ans
  if no_tty; then
    log_err "需要人工确认，但没有可用的终端（脚本不会自行决定）: $prompt"
    return 1
  fi
  printf '%s [y/N]: ' "$prompt" >/dev/tty
  if ! IFS= read -r ans </dev/tty; then
    printf '\n' >/dev/tty
    return 1
  fi
  [[ "$ans" == [yY] || "$ans" == [yY][eE][sS] ]]
}

# confirm_typed 提示：要原样输入 yes 才返回 0，用于改不回来的操作（如改动已有的 AWS 资源）。
confirm_typed() {
  local prompt=$1 ans
  if no_tty; then
    log_err "需要人工输入 yes 来确认，但没有可用的终端（脚本不会自行决定）: $prompt"
    return 1
  fi
  printf '%s\n  输入完整的 yes 继续，其它任何输入都取消: ' "$prompt" >/dev/tty
  if ! IFS= read -r ans </dev/tty; then
    printf '\n' >/dev/tty
    return 1
  fi
  [ "$ans" = yes ]
}

# ---- 写文件 ----
# put_file 权限 路径：内容来自标准输入。不静默覆盖已有文件：
#   不存在       → 写入
#   存在且相同   → 提示并跳过
#   存在且不同   → 显示差异并要求确认；同意后旧文件改名为 路径.bak.<时间> 再写入，否则退出
# 内容先落在同目录的临时文件里，最后一步改名，不会留下写了一半的文件。
put_file() {
  local mode=$1 path=$2 dir tmp ts bak
  dir="$(dirname "$path")"
  [ -d "$dir" ] || die "目录不存在: $dir"
  tmp="$(mktemp "$dir/.deploy-tmp.XXXXXX")" || die "无法在 $dir 创建临时文件"
  _LIB_TMPFILES+=("$tmp")
  cat >"$tmp" || die "读取要写入 $path 的内容失败"
  if [ -e "$path" ] || [ -L "$path" ]; then
    if [ ! -L "$path" ] && cmp -s "$tmp" "$path"; then
      rm -f "$tmp"
      log_info "已存在且内容一致，跳过: $path"
      return 0
    fi
    log_warn "文件已存在，且与新内容不同: $path"
    diff -u "$path" "$tmp" 2>&1 | sed -n '1,80p' >&2 || true
    confirm "用新内容替换 $path ？（旧文件会备份为 $path.bak.<时间>）" || die "已取消，没有改动 $path"
    ts="$(timestamp)"
    bak="$path.bak.$ts"
    [ ! -e "$bak" ] || die "备份文件已存在: $bak"
    mv -- "$path" "$bak" || die "备份失败: $path → $bak"
    log_info "旧文件已备份: $bak"
  fi
  { chmod "$mode" "$tmp" && mv -f -- "$tmp" "$path"; } || die "写入失败: $path"
  log_info "已写入 $path"
}

# write_owned 权限 路径：内容来自标准输入。给脚本自己的工作文件用（日志、plan、暂存文件），每次重写。
write_owned() {
  local mode=$1 path=$2 dir tmp
  dir="$(dirname "$path")"
  [ -d "$dir" ] || die "目录不存在: $dir"
  tmp="$(mktemp "$dir/.deploy-tmp.XXXXXX")" || die "无法在 $dir 创建临时文件"
  _LIB_TMPFILES+=("$tmp")
  cat >"$tmp" || die "读取要写入 $path 的内容失败"
  { chmod "$mode" "$tmp" && mv -f -- "$tmp" "$path"; } || die "写入失败: $path"
}

# ---- 配置 ----
# ---- Python ----
# config.py、render.py、keyrelease.py 依赖 requirements.txt（本目录）里的库。
# 脚本不通过 apt 安装 Python 库，也不替用户安装：缺了就停下，提示装进虚拟环境。
# 用哪个解释器：环境变量 DEPLOY_PYTHON，默认 python3（激活了虚拟环境时它就是虚拟环境里的）。
PYTHON="${DEPLOY_PYTHON:-python3}"
need_python_libs() {
  need_cmd "$PYTHON" "Ubuntu 24.04 自带 python3；检查 PATH"
  if ! "$PYTHON" -c 'import yaml; from Crypto.Hash import keccak' >/dev/null 2>&1; then
    die "Python 依赖缺失: $PYTHON 里没有 PyYAML 或 pycryptodome（清单: $SCRIPT_DIR/requirements.txt）"$'\n'
"  → 脚本不通过 apt 安装 Python 库。把它们装进一个虚拟环境，例如:"$'\n'
"      python3 -m venv ~/venvs/tee-signer-deploy"$'\n'
"      ~/venvs/tee-signer-deploy/bin/pip install -r $SCRIPT_DIR/requirements.txt"$'\n'
"    然后先 source ~/venvs/tee-signer-deploy/bin/activate 再重跑，或者用 DEPLOY_PYTHON 指定解释器:"$'\n'
"      DEPLOY_PYTHON=~/venvs/tee-signer-deploy/bin/python3 $0 -c $CONFIG"$'\n'
"    （系统的 python3 没有 pip 时建不出带 pip 的 venv，需要先有一个带 pip 的 Python。）"
  fi
}

# cfg_load 配置路径：用 config.py 校验并把配置和派生值装进关联数组 CFG。
# 标量用 cfg KEY 取；列表用 cfg_list KEY（换行分隔）、cfg_count KEY、cfg_at KEY 下标 取；
# 每个节点的列表字段（entry_cidr、ssh_cidr）用 cfg_node_list KEY 下标 取。
# 第 i 个节点的 node_keys、tf_dir、parent_role_name、mark_bucket、node_region、node_instance_type、
# node_ami_id、node_subnet_id、node_mark_min_lock_days 下标一一对应。
declare -A CFG=()
CONFIG=""
OUT_DIR=""
cfg_load() {
  local config=$1 records key val n=0
  [ -f "$config" ] || die "找不到配置文件: $config"
  CONFIG="$(readlink -f "$config")"
  need_python_libs
  # config.py 把所有问题一次报完；它的报错在上面，这里只说结论。
  # 记录以 NUL 分隔，bash 的命令替换会丢掉 NUL，所以先写进临时文件再读。
  records="$(mktemp "${TMPDIR:-/tmp}/deploy-cfg.XXXXXX")" || die "创建临时文件失败"
  _LIB_TMPFILES+=("$records")
  if ! "$PYTHON" "$SCRIPT_DIR/config.py" export "$CONFIG" >"$records"; then
    die "配置没有通过校验: $CONFIG（原因见上面的 [错误] 行）"
  fi
  CFG=()
  # 每条记录是 KEY<TAB>VALUE<NUL>；同一个 KEY 的多条记录（列表）在 CFG[KEY] 里按换行分隔，末尾也带一个换行。
  # 取值一律经过 cfg / cfg_list / cfg_at，它们负责去掉这个换行。
  while IFS=$'\t' read -r -d '' key val; do
    CFG["$key"]+="${val}"$'\n'
    n=$((n + 1))
  done <"$records"
  if [ "$n" -eq 0 ] || [ -z "${CFG[out_dir]:-}" ]; then
    die "配置里读不出任何内容: $CONFIG"
  fi
  OUT_DIR="$(cfg out_dir)"
  mkdir -p "$OUT_DIR" || die "无法创建输出目录: $OUT_DIR"
  # 各节点可以位于不同区域（按节点传 --region），这里用第一个节点的区域作为 aws cli 的默认区域（供 sts/iam 等全局调用）。
  export AWS_REGION="$(cfg default_region)" AWS_DEFAULT_REGION="$(cfg default_region)"
  # 各节点的 terraform 目录共用一份 provider 缓存，init 只下载一次。
  export TF_PLUGIN_CACHE_DIR="$OUT_DIR/.terraform.d/plugin-cache"
  mkdir -p "$TF_PLUGIN_CACHE_DIR" || die "无法创建 $TF_PLUGIN_CACHE_DIR"
}

cfg() { # 标量
  local v="${CFG[$1]:-}"
  [ -n "$v" ] || die "内部错误: 配置里没有 $1"
  printf '%s\n' "${v%%$'\n'*}"
}

cfg_list() { # 列表的全部项，换行分隔，末尾没有换行
  local v="${CFG[$1]:-}"
  [ -n "$v" ] || return 0
  printf '%s' "${v%$'\n'}"
}

cfg_count() { # 列表的项数
  local v="${CFG[$1]:-}"
  if [ -z "$v" ]; then printf '0\n'; else printf '%s\n' "${v%$'\n'}" | wc -l; fi
}

cfg_at() { # 列表第 I 项（从 0 起）
  local v="${CFG[$1]:-}" i=$2 line
  [ -n "$v" ] || die "内部错误: 配置里没有 $1"
  line="$(printf '%s\n' "$v" | sed -n "$((i + 1))p")"
  [ -n "$line" ] || die "内部错误: $1 没有第 $((i + 1)) 项"
  printf '%s\n' "$line"
}

cfg_node_list() { # 节点 I 的列表字段（如 entry_cidr、ssh_cidr），换行分隔，末尾没有换行
  cfg_list "node_${2}_${1}"
}

# ---- terraform ----
# tf_outputs 目录：一次取齐该目录的全部输出（JSON）。还没有 apply 过就报错。
tf_outputs() {
  local dir=$1 json
  if [ ! -s "$dir/terraform.tfstate" ]; then
    die "Terraform 目录还没有 apply（没有 terraform.tfstate）: $dir"$'\n'"  → 先运行: $SCRIPT_DIR/deploy.sh -c $CONFIG --apply（或 --only tf-apply）"
  fi
  need_cmd terraform "check-aws-env 步骤会安装"
  json="$(terraform -chdir="$dir" output -json)" ||
    die "terraform output 失败: $dir"$'\n'"  → 在该目录运行 terraform output 看具体原因"
  printf '%s' "$json"
}

# tf_req 输出JSON 名称：某个输出的值；缺失时报错（public_ip 这种可以为空的输出用 tf_get）。
tf_req() {
  local v
  need_cmd jq "check-build-env 步骤会安装"
  v="$(printf '%s' "$1" | jq -r --arg n "$2" '(.[$n].value // null) as $v | if $v == null then "" else ($v | tostring) end')" ||
    die "解析 terraform 输出失败（不是 JSON）"
  [ -n "$v" ] || die "Terraform 的输出里没有 $2"
  printf '%s\n' "$v"
}

tf_get() { # 可以为空的输出
  need_cmd jq "check-build-env 步骤会安装"
  printf '%s' "$1" | jq -r --arg n "$2" '(.[$n].value // null) as $v | if $v == null then "" else ($v | tostring) end'
}

# ---- AWS ----
# aws_admin_role_arn：当前调用者所扮演的 IAM 角色的 ARN（KMS 密钥的管理员角色）。
# 调用者必须是角色：用 IAM 用户或 root 运行时，这个值没有意义，直接报错。
aws_admin_role_arn() {
  local ident arn role
  need_cmd aws "check-aws-env 步骤会安装"
  ident="$(aws sts get-caller-identity --output json)" ||
    die "AWS 凭证不可用（aws sts get-caller-identity 失败）"$'\n'"  → 运行 aws configure，或设置 AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_PROFILE"
  arn="$(printf '%s' "$ident" | jq -r '.Arn // ""')"
  case "$arn" in
    arn:*:sts::*:assumed-role/*/*)
      role="${arn#*:assumed-role/}"
      role="${role%%/*}"
      ;;
    arn:*:iam::*:role/*)
      role="${arn##*/}"
      ;;
    *)
      die "当前的 AWS 身份不是 IAM 角色，得不到 admin_role_arn: $arn"$'\n'"  → 用 tee-signer-deploy-role 这类角色（或它的 assumable 配置）运行本脚本"
      ;;
  esac
  aws iam get-role --role-name "$role" --query 'Role.Arn' --output text ||
    die "aws iam get-role 失败: $role"$'\n'"  → 当前凭证需要 iam:GetRole 权限"
}

# ---- PCR 记录 ----
# latest_pcrs_file：$out_dir 里本次 arch 最新的 image_pcrs_<arch>_<时间>.txt（build 步骤写的）。
latest_pcrs_file() {
  local arch=$1 f
  f="$(ls -1d "$OUT_DIR"/image_pcrs_"${arch}"_*.txt 2>/dev/null | grep -v '\.meta\.txt$' | sort | tail -n 1 || true)"
  printf '%s' "$f"
}

# read_pcr 文件 PCR0|PCR1|PCR2
read_pcr() {
  local v
  v="$(awk -v k="$2" '$1 == k { print $2 }' "$1")"
  printf '%s' "${v%%$'\n'*}"
}

# pcrs_file_ok 文件：是 build 步骤写的三行 PCR 记录（PCR0/PCR1/PCR2）时返回 0。
pcrs_file_ok() {
  local f=$1 p
  [ -s "$f" ] && [ "$(wc -l <"$f")" -eq 3 ] || return 1
  for p in PCR0 PCR1 PCR2; do
    [[ "$(read_pcr "$f" "$p")" =~ ^[0-9a-f]{96}$ ]] || return 1
  done
}

# check_pcrs 文件：三行齐全、都是 96 位小写十六进制；否则报错。
check_pcrs() {
  pcrs_file_ok "$1" || die "PCR 文件要正好 3 行（PCR0/PCR1/PCR2 各一行 96 位小写十六进制）: $1"
}

# prune_old_pcrs_files 保留的PCR文件路径：删除 $OUT_DIR 里其余的 image_pcrs_*.txt（含 .meta.txt）。
# 只在保留文件位于 $OUT_DIR 时执行；日志输出到 stderr，避免污染 resolve_pcrs_file 的标准输出。
prune_old_pcrs_files() {
  local keep=$1 keep_real out_real keep_meta f
  [ -n "${OUT_DIR:-}" ] && [ -d "$OUT_DIR" ] || return 0
  keep_real="$(readlink -f "$keep")"
  out_real="$(readlink -f "$OUT_DIR")"
  [ "$(dirname "$keep_real")" = "$out_real" ] || return 0
  keep_meta="${keep_real%.txt}.meta.txt"
  for f in "$out_real"/image_pcrs_*.txt; do
    [ -e "$f" ] || continue
    if [ "$f" = "$keep_real" ] || [ "$f" = "$keep_meta" ]; then
      continue
    fi
    rm -f -- "$f"
    printf '[信息] 已清理旧的 PCR 记录: %s\n' "$f" >&2
  done
}

# resolve_pcrs_file：--pcrs-file 指定的，或 $out_dir 里最新的一份；校验通过后清理其余旧的 image_pcrs* 文件。
resolve_pcrs_file() {
  local arch=$1 f
  if [ -n "${PCRS_FILE_OPT:-}" ]; then
    f="$PCRS_FILE_OPT"
    [ -s "$f" ] || die "--pcrs-file 指定的文件不存在: $f"
  else
    f="$(latest_pcrs_file "$arch")"
    [ -n "$f" ] || die "$OUT_DIR 里没有 image_pcrs_${arch}_<时间>.txt"$'\n'"  → 先运行 build 步骤: $SCRIPT_DIR/build.sh -c $CONFIG"
  fi
  check_pcrs "$f"
  prune_old_pcrs_files "$f"
  printf '%s\n' "$f"
}

sha256_of() { sha256sum <"$1" | cut -d' ' -f1; }

# ---- 系统软件包 ----
# apt_ensure 包名…：还没装的用 apt 装上，装完再核对一遍（幂等）。
apt_ensure() {
  local p missing=()
  need_cmd apt-get "这台机器不是 Ubuntu？"
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  if [ "${#missing[@]}" -eq 0 ]; then return 0; fi
  log_info "用 apt 安装: ${missing[*]}"
  as_root apt-get -o DPkg::Lock::Timeout=900 update -qq ||
    die "apt-get update 失败"$'\n'"  → 检查网络和 /etc/apt/sources.list.d 里的源"
  as_root apt-get -o DPkg::Lock::Timeout=900 install -y -qq "${missing[@]}" ||
    die "apt 安装失败: ${missing[*]}"
  for p in "${missing[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' ||
      die "apt 装过之后 $p 仍不可用"
  done
}

# ---- 只有 root 能写的位置 ----
# put_root_file 权限 路径：同 put_file，但目标在系统目录里（非 root 时内容经 sudo 写入）。
put_root_file() {
  local mode=$1 path=$2 tmp
  if [ "$(id -u)" -eq 0 ]; then
    put_file "$mode" "$path"
    return $?
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/deploy-rootfile.XXXXXX")" || die "创建临时文件失败"
  _LIB_TMPFILES+=("$tmp")
  cat >"$tmp" || die "读取要写入 $path 的内容失败"
  if as_root test -e "$path"; then
    if as_root cmp -s "$tmp" "$path"; then
      log_info "已存在且内容一致，跳过: $path"
      return 0
    fi
    log_warn "文件已存在，且与新内容不同: $path"
    as_root diff -u "$path" "$tmp" 2>&1 | sed -n '1,80p' >&2 || true
    confirm "用新内容替换 $path ？（旧文件会备份为 $path.bak.<时间>）" || die "已取消，没有改动 $path"
    as_root mv "$path" "$path.bak.$(timestamp)" || die "备份失败: $path"
  fi
  as_root install -m "$mode" "$tmp" "$path" || die "写入失败: $path"
  log_info "已写入 $path"
}

# ---- ssh ----
# ssh_key_path / ssh_pub_path：发起本次运行的那把 ed25519 密钥 ~/.ssh/id_ed25519（check-aws-env.sh 保证它存在）。
ssh_key_path() { printf '%s/.ssh/id_ed25519\n' "$(invoking_home)"; }
ssh_pub_path() { printf '%s/.ssh/id_ed25519.pub\n' "$(invoking_home)"; }

# default_config：没给 -c 时用的配置路径，当前目录的 config.yml（转成全路径）。
default_config() { readlink -f "$PWD/config.yml"; }
