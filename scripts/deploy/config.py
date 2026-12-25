#!/usr/bin/env python3
"""config.yml of the deploy scripts of scripts/deploy: validate, example, export.

    config.py check   CONFIG       validate only
    config.py example CONFIG       write an example if CONFIG does not exist
    config.py export  CONFIG       validate, then print KEY<TAB>VALUE<NUL> records for lib.sh

The file is ordinary YAML (PyYAML). What this adds on top of parsing: every key
must be one of the known ones and set once, every value must have the type and
the range the deployment needs, and the relations between keys must hold.
EIP-55 address checksums use Keccak-256 from pycryptodome. Messages are in
Chinese, like the shell scripts that use them.
"""

import ipaddress
import os
import re
import sys

try:
    import yaml
    from Crypto.Hash import keccak
except ImportError as e:  # the libraries of requirements.txt
    _MISSING = e
else:
    _MISSING = None


class ConfigError(Exception):
    """The file is not usable. The message names file and line."""


# ---------------------------------------------------------------- EIP-55

def to_checksum_address(addr):
    """EIP-55 form of a "0x" + 40 hex address, any case."""
    body = addr[2:].lower()
    digest = keccak.new(digest_bits=256, data=body.encode()).hexdigest()
    return "0x" + "".join(ch.upper() if int(digest[i], 16) >= 8 else ch for i, ch in enumerate(body))


def eip55_ok(addr):
    """True for an address that is all lower case, all upper case, or a correct EIP-55 mix."""
    body = addr[2:]
    if body == body.lower() or body == body.upper():
        return True
    return addr == to_checksum_address(addr)


# ---------------------------------------------------------------- parsing

def parse_config(text, path):
    """-> (data, {key: line}). data is what yaml.safe_load gives; keys must be strings, set once."""
    try:
        root = yaml.compose(text, Loader=yaml.SafeLoader)
        data = yaml.safe_load(text)
    except yaml.YAMLError as e:
        mark = e.problem_mark or e.context_mark
        where = "%s:%d" % (path, mark.line + 1) if mark else path
        raise ConfigError("%s: YAML 语法错误: %s" % (where, e.problem or e))
    if data is None:
        raise ConfigError("%s: 文件是空的" % path)
    if not isinstance(data, dict):
        raise ConfigError("%s: 最外层需要是 key: value 的映射" % path)
    lines, seen = {}, set()
    for key_node, _ in root.value:
        if not (isinstance(key_node, yaml.ScalarNode) and key_node.tag == "tag:yaml.org,2002:str"):
            raise ConfigError("%s:%d: key 必须是字符串: %s" % (path, key_node.start_mark.line + 1, key_node.value))
        key, line = key_node.value, key_node.start_mark.line + 1
        if key in seen:
            raise ConfigError("%s:%d: %s 重复出现（第一次在第 %d 行）" % (path, line, key, lines[key]))
        seen.add(key)
        lines[key] = line
    return data, lines


# ---------------------------------------------------------------- validation

REQUIRED = [
    "arch", "network", "mode", "threshold_n", "threshold_m", "approvers", "approvals_needed",
    "slashing_log_min_lock_days", "fee_recipients", "withdrawal_credentials", "out_dir", "region",
    "instance_type", "ami_id", "subnet_id", "mark_bucket", "mark_min_lock_days", "node_keys",
    "git_url", "git_branch", "entry_cidrs", "ssh_cidrs",
]
OPTIONAL = ["max_keys", "gateway_listen", "enclave_cpu_count", "enclave_memory_mib"]
KNOWN = set(REQUIRED) | set(OPTIONAL)

DEFAULTS = {"max_keys": 8192, "gateway_listen": "127.0.0.1:19000"}

CHANGE_DELAY = {"mainnet": 172800, "hoodi": 120}
MIN_LOCK_DAYS_PROD = 7
BURN_ADDRESS = "0x000000000000000000000000000000000000dead"

STR_KEYS = ["arch", "network", "mode", "withdrawal_credentials", "out_dir", "region", "instance_type",
            "ami_id", "subnet_id", "git_url", "git_branch", "gateway_listen"]
INT_KEYS = ["threshold_n", "threshold_m", "approvals_needed", "slashing_log_min_lock_days",
            "mark_min_lock_days", "max_keys", "enclave_cpu_count", "enclave_memory_mib"]
LIST_KEYS = ["approvers", "mark_bucket", "node_keys", "entry_cidrs", "ssh_cidrs"]


def _kind(value):
    if isinstance(value, bool):
        return "布尔值"
    if isinstance(value, int):
        return "整数"
    if isinstance(value, float):
        return "小数"
    if isinstance(value, list):
        return "列表"
    if isinstance(value, dict):
        return "映射"
    if value is None:
        return "空值"
    return type(value).__name__


def _check_address(s, where, errs):
    """-> the address in lower case, or None if it is not an address."""
    if not isinstance(s, str) or not re.fullmatch(r"0x[0-9a-fA-F]{40}", s):
        errs.append("%s: 不是 0x 加 40 位十六进制的地址（地址要加引号）" % where)
        return None
    low = s.lower()
    if low == "0x" + "0" * 40:
        errs.append("%s: 不能是零地址" % where)
    if low == BURN_ADDRESS:
        errs.append("%s: 这是仓库里的占位 burn 地址，要换成真实地址" % where)
    if not eip55_ok(s):
        errs.append("%s: 大小写混合的地址没有通过 EIP-55 校验（写成全小写总是可以）" % where)
    return low


def _check_cidr(s, where, errs):
    if not isinstance(s, str):
        return
    try:
        net = ipaddress.ip_network(s, strict=True)
    except ValueError as e:
        errs.append("%s: 不是合法的 IPv4 网段（主机位要为 0）: %s" % (where, e))
        return
    if net.version != 4:
        errs.append("%s: 只支持 IPv4 网段" % where)


def _repo_name(url):
    name = url.rstrip("/").rsplit("/", 1)[-1]
    return re.sub(r"\.git$", "", name, flags=re.IGNORECASE)


def validate(data, lines):
    """-> (cfg, list of error strings)."""
    cfg, errs = {}, []
    for key, value in data.items():
        if key not in KNOWN:
            errs.append("第 %d 行 %s: 未知的配置项（可选项见示例配置）" % (lines[key], key))
            continue
        cfg[key] = value
    for key in REQUIRED:
        if key not in cfg:
            errs.append("缺少必填项 %s" % key)

    def where(key):
        return "第 %d 行 %s" % (lines.get(key, 0), key)

    # placeholders first: an untouched example should say so, once per key
    for key, value in list(cfg.items()):
        vals = value if isinstance(value, list) else [value]
        left = [v for v in vals if isinstance(v, str) and ("<" in v or ">" in v)]
        if left:
            errs.append("%s: 占位符还没有换成真实值: %s" % (where(key), ", ".join(left)))
            del cfg[key]

    # ---- types ----
    for key in STR_KEYS:
        if key in cfg and not isinstance(cfg[key], str):
            errs.append("%s: 需要是字符串，现在被 YAML 读成了%s（以数字或 0x 开头的值要加引号）" % (where(key), _kind(cfg[key])))
            del cfg[key]
        elif key in cfg and any(ch.isspace() for ch in cfg[key]):
            errs.append("%s: 不能含空白字符" % where(key))
            del cfg[key]
    for key in INT_KEYS:
        if key in cfg and (not isinstance(cfg[key], int) or isinstance(cfg[key], bool)):
            errs.append("%s: 需要是十进制整数，现在是%s" % (where(key), _kind(cfg[key])))
            del cfg[key]
    for key in LIST_KEYS:
        if key not in cfg:
            continue
        value = cfg[key]
        if not isinstance(value, list):
            errs.append("%s: 需要是字符串数组，写成 [a, b] 或每行一个「- 值」" % where(key))
            del cfg[key]
        elif not value:
            errs.append("%s: 不能是空数组" % where(key))
            del cfg[key]
        elif not all(isinstance(v, str) for v in value):
            errs.append("%s: 每一项都要是字符串（以数字或 0x 开头的值要加引号）" % where(key))
            del cfg[key]
    if "fee_recipients" in cfg:
        value = cfg["fee_recipients"]
        if isinstance(value, str):
            cfg["fee_recipients"] = value = [value]
        if not isinstance(value, list) or not value:
            errs.append("%s: 需要是一个地址或地址数组，不能为空" % where("fee_recipients"))
            del cfg["fee_recipients"]
        elif not all(isinstance(v, str) for v in value):
            errs.append("%s: 每一项都要是字符串（地址要加引号）" % where("fee_recipients"))
            del cfg["fee_recipients"]

    # ---- single values ----
    if "arch" in cfg and cfg["arch"] not in ("x86_64", "aarch64"):
        errs.append("%s: 只能是 x86_64 或 aarch64（现在是 %s）" % (where("arch"), cfg["arch"]))
    if "network" in cfg and cfg["network"] not in ("mainnet", "hoodi"):
        errs.append("%s: 只能是 mainnet 或 hoodi（现在是 %s）" % (where("network"), cfg["network"]))
    if "mode" in cfg and cfg["mode"] not in ("single", "thresh_hold"):
        errs.append("%s: 只能是 single 或 thresh_hold（现在是 %s）" % (where("mode"), cfg["mode"]))
    if "out_dir" in cfg:
        if not os.path.isabs(cfg["out_dir"]):
            errs.append("%s: 必须是绝对路径（以 / 开头）" % where("out_dir"))
        else:
            cfg["out_dir"] = os.path.normpath(cfg["out_dir"])
    if "region" in cfg and not re.fullmatch(r"[a-z]{2}(-gov)?-[a-z0-9]+-[0-9]+", cfg["region"]):
        errs.append("%s: 区域名不对，形如 eu-west-3、us-east-1、us-gov-west-1" % where("region"))
    if "instance_type" in cfg and not re.fullmatch(r"[a-z0-9][a-z0-9.-]*\.[a-z0-9][a-z0-9.-]*", cfg["instance_type"]):
        errs.append("%s: 机型名不对，形如 c6g.large、c5a.xlarge" % where("instance_type"))
    if "ami_id" in cfg and not re.fullmatch(r"ami-[0-9a-f]{8,17}", cfg["ami_id"]):
        errs.append("%s: 形如 ami-0123456789abcdef0" % where("ami_id"))
    if "subnet_id" in cfg and not re.fullmatch(r"subnet-[0-9a-f]{8,17}", cfg["subnet_id"]):
        errs.append("%s: 形如 subnet-0123456789abcdef0" % where("subnet_id"))
    if "git_url" in cfg:
        u = cfg["git_url"]
        if not re.match(r"^(https://|ssh://|git@|[-A-Za-z0-9_.]+@|file://|/)", u):
            errs.append("%s: 需要是 git clone 能用的地址，如 https://…/tee-signer.git 或 git@…:…/tee-signer.git" % where("git_url"))
        elif not re.fullmatch(r"[\w.-]+", _repo_name(u)):
            errs.append("%s: 从地址里取不出仓库短名" % where("git_url"))
    if "git_branch" in cfg and cfg["git_branch"].startswith("-"):
        errs.append("%s: 不能以 - 开头" % where("git_branch"))
    if "gateway_listen" in cfg and not re.fullmatch(
            r"([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:]+\]|(\d{1,3}\.){3}\d{1,3}):[0-9]{1,5}", cfg["gateway_listen"]):
        errs.append("%s: 需要是 主机:端口，如 127.0.0.1:19000" % where("gateway_listen"))

    # ---- lists ----
    if "approvers" in cfg:
        n = len(cfg["approvers"])
        if not 2 <= n <= 8:
            errs.append("%s: 需要 2 到 8 个公钥，现在是 %d 个（setup 的规则：至少 2 人，任何一人不能单独批准）" % (where("approvers"), n))
        for v in cfg["approvers"]:
            if not re.fullmatch(r"0x[0-9a-f]{64}", v):
                errs.append("%s: %s 不是 Ed25519 公钥的写法（0x 加 64 位小写十六进制，要加引号）" % (where("approvers"), v))
        if len(set(cfg["approvers"])) != n:
            errs.append("%s: 有重复的公钥" % where("approvers"))
    if "approvals_needed" in cfg and "approvers" in cfg:
        t, n = cfg["approvals_needed"], len(cfg["approvers"])
        if t < 2:
            errs.append("%s: 至少是 2（一个人不能单独批准配置更新）" % where("approvals_needed"))
        if t > n:
            errs.append("%s: 不能超过审批人数 %d" % (where("approvals_needed"), n))
        if 2 * t <= n:
            errs.append("%s: 必须超过半数（%d 个审批人至少需要 %d 票）" % (where("approvals_needed"), n, n // 2 + 1))
    if "node_keys" in cfg:
        for v in cfg["node_keys"]:
            if not re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,47}", v):
                errs.append("%s: %s 不能做节点名（只允许小写字母、数字和 . _ -，最长 48 个字符；它同时是 signer 名）" % (where("node_keys"), v))
        if len(set(cfg["node_keys"])) != len(cfg["node_keys"]):
            errs.append("%s: 有重复的节点名" % where("node_keys"))
    if "fee_recipients" in cfg:
        lows = []
        for v in cfg["fee_recipients"]:
            low = _check_address(v, "%s 的 %s" % (where("fee_recipients"), v), errs)
            if low:
                lows.append(low)
        if len(set(lows)) != len(lows):
            errs.append("%s: 有重复的地址" % where("fee_recipients"))
        cfg["fee_recipients"] = sorted(set(lows))
    if "withdrawal_credentials" in cfg:
        cfg["withdrawal_credentials"] = _check_address(cfg["withdrawal_credentials"], where("withdrawal_credentials"), errs) or ""
    if "mark_bucket" in cfg:
        for v in cfg["mark_bucket"]:
            ok = re.fullmatch(r"[a-z0-9](?:[a-z0-9.-]{0,61}[a-z0-9])?", v) and 3 <= len(v) <= 63
            if not ok or ".." in v or re.fullmatch(r"\d+\.\d+\.\d+\.\d+", v) or v.startswith(("xn--", "sthree-")):
                errs.append("%s: %s 不是合法的 S3 桶名（3 到 63 个小写字母、数字、. -）" % (where("mark_bucket"), v))
        if len(set(cfg["mark_bucket"])) != len(cfg["mark_bucket"]):
            errs.append("%s: 有重复的桶名（每个节点必须用自己的桶，否则各节点的桶策略会互相覆盖）" % where("mark_bucket"))
    for key in ("entry_cidrs", "ssh_cidrs"):
        if key in cfg:
            for v in cfg[key]:
                _check_cidr(v, "%s 的 %s" % (where(key), v), errs)

    # ---- ranges ----
    prod = cfg.get("network") == "mainnet"
    if "slashing_log_min_lock_days" in cfg:
        d = cfg["slashing_log_min_lock_days"]
        if not 1 <= d <= 36500:
            errs.append("%s: 范围是 1 到 36500" % where("slashing_log_min_lock_days"))
        if prod and d < MIN_LOCK_DAYS_PROD:
            errs.append("%s: mainnet 至少是 %d 天" % (where("slashing_log_min_lock_days"), MIN_LOCK_DAYS_PROD))
    if "mark_min_lock_days" in cfg:
        d = cfg["mark_min_lock_days"]
        if d < 1:
            errs.append("%s: 至少是 1" % where("mark_min_lock_days"))
        if "slashing_log_min_lock_days" in cfg and d > cfg["slashing_log_min_lock_days"]:
            errs.append("%s: 不能大于 slashing_log_min_lock_days（runner 写入 mark 日志时要求的保留期更短，S3 会拒绝它）" % where("mark_min_lock_days"))
    if "max_keys" in cfg and not 1 <= cfg["max_keys"] <= 8192:
        errs.append("%s: 范围是 1 到 8192" % where("max_keys"))
    if "enclave_cpu_count" in cfg:
        c = cfg["enclave_cpu_count"]
        if c < 1:
            errs.append("%s: 至少是 1" % where("enclave_cpu_count"))
        if cfg.get("arch") == "x86_64" and c % 2:
            errs.append("%s: x86_64 上必须是偶数（enclave 按整核分配）" % where("enclave_cpu_count"))
    if "enclave_memory_mib" in cfg and not 128 <= cfg["enclave_memory_mib"] <= 65536:
        errs.append("%s: 范围是 128 到 65536" % where("enclave_memory_mib"))

    # ---- relations between keys ----
    if "threshold_n" in cfg and "threshold_m" in cfg:
        n, m = cfg["threshold_n"], cfg["threshold_m"]
        if cfg.get("mode") == "single":
            if n != 1 or m != 1:
                errs.append("mode 是 single 时 threshold_n 和 threshold_m 都必须是 1（现在是 %d 和 %d）" % (n, m))
        elif cfg.get("mode") == "thresh_hold":
            if n < 1:
                errs.append("%s: 至少是 1" % where("threshold_n"))
            if m < n:
                errs.append("%s: threshold_m（节点数）不能小于 threshold_n" % where("threshold_m"))
            if 2 * n - m < 2:
                errs.append("thresh_hold 模式需要 2n - m >= 2（任意两个签名集合至少重叠 2 个节点，如 3 of 4、3 of 5、4 of 5、2 of 3）；现在是 n=%d, m=%d" % (n, m))
    if "node_keys" in cfg and "threshold_m" in cfg and len(cfg["node_keys"]) != cfg["threshold_m"]:
        errs.append("%s: 节点数 %d 必须等于 threshold_m（%d）" % (where("node_keys"), len(cfg["node_keys"]), cfg["threshold_m"]))
    if "mark_bucket" in cfg and "node_keys" in cfg and len(cfg["mark_bucket"]) != len(cfg["node_keys"]):
        errs.append("%s: 桶的个数 %d 必须等于 node_keys 的个数 %d（每个节点一个，按顺序对应）" % (where("mark_bucket"), len(cfg["mark_bucket"]), len(cfg["node_keys"])))
    return cfg, errs


def derive(cfg):
    """Adds the values the scripts compute from the config."""
    for key, val in DEFAULTS.items():
        cfg.setdefault(key, val)
    cfg["host_arch"] = os.uname().machine
    cfg["out_dir"] = cfg["out_dir"].rstrip("/") or "/"
    cfg["signing_mode"] = "single" if cfg["mode"] == "single" else "threshold"
    cfg["change_delay_seconds"] = CHANGE_DELAY[cfg["network"]]
    cfg["key_policy_locked"] = "true" if cfg["network"] == "mainnet" else "false"
    cfg["prod"] = cfg["network"] == "mainnet"
    cfg["nitro_suffix"] = "-hoodi" if cfg["network"] == "hoodi" else ""
    out_dir = cfg["out_dir"]
    src = out_dir + "/src/" + _repo_name(cfg["git_url"])
    cfg["src_dir"] = src
    cfg["nitro_dir"] = src + "/build/nitro" + cfg["nitro_suffix"]
    cfg["target_bin_dir"] = src + "/build/" + cfg["arch"] + "/bin"
    cfg["host_bin_dir"] = src + "/build/" + cfg["host_arch"] + "/bin"
    cfg["chain_json"] = src + "/governance/chains/" + cfg["network"] + ".json"
    cfg["cert_dir"] = out_dir + "/cert"
    cfg["allowed_client_ca_file"] = out_dir + "/cert/allowed_client_ca.txt"
    cfg["credentials_dir"] = out_dir + "/credentials"
    cfg["setups_dir"] = out_dir + "/setups"
    cfg["gateway_dir"] = out_dir + "/gateway"
    gateway = out_dir + "/gateway"
    cfg["gateway_config"] = gateway + "/gateway.yml"
    cfg["tf_dir"] = [out_dir + "/deploy-" + k for k in cfg["node_keys"]]
    cfg["parent_role_name"] = ["signer-parent-" + k for k in cfg["node_keys"]]
    cfg["withdrawal_cred"] = "0x01" + "00" * 11 + cfg["withdrawal_credentials"][2:]
    return cfg


def load(path):
    """The validated config with its derived values. Raises ConfigError."""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise ConfigError("读不了配置文件 %s: %s" % (path, e))
    data, lines = parse_config(text, path)
    cfg, errs = validate(data, lines)
    if errs:
        raise ConfigError("\n".join(errs))
    return derive(cfg)


PER_NODE = ["node_keys", "tf_dir", "parent_role_name", "mark_bucket", "fee_recipients"]


def _records(cfg):
    """KEY, VALUE pairs for lib.sh: scalars, then the per-node lists in node order."""
    out = []
    for key in sorted(cfg):
        value = cfg[key]
        if key in PER_NODE:
            continue
        if isinstance(value, bool):
            out.append((key, "true" if value else "false"))
        elif isinstance(value, list):  # entry_cidrs, ssh_cidrs: one record per item
            out.extend((key, v) for v in value)
        elif isinstance(value, (int, str)):
            out.append((key, str(value)))
    for key in PER_NODE:
        out.extend((key, v) for v in cfg[key])
    return out


def export_records(cfg):
    """The KEY<TAB>VALUE<NUL> records lib.sh reads."""
    return "".join("%s\t%s\0" % (k, v) for k, v in _records(cfg))


def example_text():
    return """\
# tee-signer 部署配置（scripts/deploy/deploy.sh 读取；文件名和位置随意，运行时用 -c 指定）。
# 普通 YAML。带 <...> 的是占位符，必须换成真实值；没有标「可选」的项都必须填。
# 以数字或 0x 开头的值都要加引号。

# enclave 与 EC2 实例的架构：x86_64 或 aarch64
arch: x86_64

# 网络：mainnet 或 hoodi。它决定构建产物目录、change_delay_seconds（mainnet 172800 / hoodi 120）
# 和 key_policy_locked（mainnet 必须 true：KMS 密钥策略创建之后永久不能再改）。
# 建议先用 hoodi + 一个新的 out_dir 把流程走通。
network: hoodi

# 签名模式：single（一个 signer 持有完整的验证者密钥）或 thresh_hold（t-of-n 份额）。
mode: single

# threshold_n：份额门限 t。single 时必须是 1；thresh_hold 时 m >= n 且 2n - m >= 2（如 3 of 4）。
threshold_n: 1
# threshold_m：节点数，等于下面 node_keys 的项数。single 时必须是 1。
threshold_m: 1

# 审批人公钥（Ed25519），每项 0x 加 64 位小写十六进制；2 到 8 个，顺序即签名时的位置。
approvers: ["0x<审批人1的公钥>", "0x<审批人2的公钥>"]
# 批准配置更新和密钥导入所需的票数：至少 2、不超过审批人数、并且超过半数。
approvals_needed: 2

# slashing 日志的最短锁定天数（写进 setup 的 slashing_log_min_lock_days）。mainnet 至少 7。
slashing_log_min_lock_days: 30

# 手续费地址：20 字节的执行层地址，支持 EIP-55 的大小写混合。只写一个时也可以直接写字符串。
fee_recipients: ["0x<40位十六进制地址>"]

# 提款地址：20 字节的执行层地址，支持 EIP-55。
# setup 里会变成 0x01 + 11 个 00 字节 + 这个地址（32 字节的 withdrawal credentials）。
withdrawal_credentials: "0x<40位十六进制地址>"

# 输出目录（绝对路径）。源码、PCR 记录、各节点的 terraform 目录、证书、凭据、setup、gateway 配置都在这里。
out_dir: "/secure/tee-signer-deploy"

# AWS 区域、机型、AMI、子网。AMI 必须是同一区域的 Amazon Linux 2023，架构与上面的 arch 一致。
region: "<区域，例如 eu-west-3>"
instance_type: "<机型，例如 c6g.large>"
ami_id: "<ami-xxxxxxxxxxxxxxxxx>"
subnet_id: "<subnet-xxxxxxxxxxxxxxxxx>"

# 每个节点自己的 mark bucket（S3 桶，事先开好 Object Lock 的 COMPLIANCE 默认保留期）。
# 与 node_keys 等长、按顺序一一对应；两个节点不能共用一个桶。
mark_bucket: ["<节点的桶名>"]
# 桶策略要求的最短保留天数：至少 1，并且不能大于 slashing_log_min_lock_days。
mark_min_lock_days: 30

# 节点名：同时是 signer 名、IAM 角色名后缀、terraform 目录名后缀（deploy-<node_key>）。
# 只能用小写字母、数字和 . _ -，最长 48 个字符；顺序就是 signer / 份额的顺序。single 模式只有一项。
node_keys: ["<节点名>"]

# 从哪里克隆源码，切换到哪个分支。构建产物、链文件、signer-admin 都取自这份源码。
git_url: "https://github.com/<组织>/tee-signer.git"
git_branch: "<分支>"

# 允许访问实例 7100 端口（签名客户端、gateway 所在网段）和 22 端口（运行本脚本的工作机）的网段。
# 运行本脚本的机器的私网 IP 必须在 ssh_cidrs 里。
entry_cidrs: ["172.31.0.0/20"]
ssh_cidrs: ["172.31.0.0/20"]

# ---- 以下都是可选的，不写就用默认值 ----
# setup 里的 max_keys（1 到 8192），默认 8192。
# max_keys: 1024
# gateway.yml 的监听地址，默认 127.0.0.1:19000。
# gateway_listen: "127.0.0.1:19000"
# enclave 的 vCPU 数和内存（MiB）。默认：机型有 4 个及以上 vCPU 时给 2 个，2 vCPU 的 aarch64 给 1 个；内存 512。
# x86_64 上 vCPU 数必须是偶数。
# enclave_cpu_count: 2
# enclave_memory_mib: 512
"""


def main(argv):
    usage = "用法: config.py check|example|export CONFIG"
    if len(argv) != 2 or argv[0] not in ("check", "example", "export"):
        print(usage, file=sys.stderr)
        return 2
    cmd, path = argv
    if cmd == "example":  # only writes the static text below, so it works without the libraries
        if os.path.exists(path):
            print("[错误] 文件已存在，没有覆盖: %s" % path, file=sys.stderr)
            return 1
        try:
            os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(example_text())
        except OSError as e:
            print("[错误] 写不了示例配置 %s: %s" % path, e, file=sys.stderr)
            return 1
        print("[信息] 已写入示例配置: %s" % path)
        return 0
    if _MISSING is not None:
        sys.stderr.write("[错误] 缺少 Python 依赖（%s）：按 scripts/deploy/requirements.txt 装进虚拟环境后重试\n" % _MISSING)
        return 3
    try:
        cfg = load(path)
    except ConfigError as e:
        print("[错误] 配置没有通过校验: %s" % path, file=sys.stderr)
        for line in str(e).split("\n"):
            print("  " + line, file=sys.stderr)
        return 1
    if cmd == "export":
        sys.stdout.buffer.write(export_records(cfg).encode("utf-8"))
        sys.stdout.buffer.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
