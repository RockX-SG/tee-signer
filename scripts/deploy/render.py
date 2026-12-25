#!/usr/bin/env python3
"""render.py writes one generated file of scripts/deploy to standard output.

    render.py tfvars       --config C --node-index I --pcrs-file F --pcr3 HEX --admin-role-arn ARN --ssh-key FILE
    render.py parent-env   --config C --vcpus N
    render.py cluster-conf --config C --pcrs-file F --chain-lines FILE --nodes FILE
    render.py gateway-yml  --config C --pcrs-file F --chain-json FILE --nodes FILE
    render.py cloud-json   --config C --node-index I --pcrs-file F --nodes FILE
    render.py cluster-json --config C

It reads its inputs and writes the file and nothing else: no AWS, no terraform.
The shell script that calls it decides where the text goes and whether an
existing file may be replaced (put_file in lib.sh).

--nodes FILE is a JSON array with one object per node, in node_keys order:
node_key, private_ip, kms_key_arn, kms_key_creation_date, setup_sha256 and
key_release_sha256 (each renderer says which of them it needs).

Dependencies: requirements.txt next to this file.
"""

import argparse
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import config  # noqa: E402

try:
    import yaml  # noqa: E402
except ImportError as e:  # the libraries of requirements.txt
    sys.stderr.write("[错误] 缺少 Python 依赖（%s）：按 scripts/deploy/requirements.txt 装进虚拟环境后重试\n" % e)
    sys.exit(3)

PCR_NAMES = ("PCR0", "PCR1", "PCR2")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
RFC3339 = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")


def fail(msg):
    sys.stderr.write("[错误] " + msg + "\n")
    sys.exit(1)


def q(s):
    """A double-quoted string for HCL (tfvars) and for YAML."""
    return json.dumps(str(s), ensure_ascii=False)


def read_pcrs(path):
    """PCR0, PCR1, PCR2 of an image_pcrs_<arch>_<time>.txt of build.sh."""
    pcrs = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                parts = line.split()
                if len(parts) == 2 and parts[0] in PCR_NAMES:
                    pcrs[parts[0]] = parts[1]
    except OSError as e:
        fail("读不了 PCR 文件 %s: %s" % (path, e))
    for name in PCR_NAMES:
        v = pcrs.get(name, "")
        if not re.fullmatch(r"[0-9a-f]{96}", v):
            fail("%s 里的 %s 不是 96 位小写十六进制" % (path, name))
    return pcrs


def read_nodes(path, need=()):
    try:
        with open(path, encoding="utf-8") as f:
            nodes = json.load(f)
    except (OSError, ValueError) as e:
        fail("读不了节点数据 %s: %s" % (path, e))
    if not isinstance(nodes, list) or not nodes:
        fail("节点数据 %s 不是非空的 JSON 数组" % path)
    for n in nodes:
        for key in need:
            if not n.get(key):
                fail("节点数据 %s 里 %s 缺少 %s" % (path, n.get("node_key", "?"), key))
    return nodes


def node(cfg, index):
    try:
        i = int(index)
        return {
            "node_key": cfg["node_keys"][i],
            "tf_dir": cfg["tf_dir"][i],
            "parent_role_name": cfg["parent_role_name"][i],
            "mark_bucket": cfg["mark_bucket"][i],
        }
    except (ValueError, IndexError):
        fail("node-index %s 超出范围（node_keys 有 %d 项）" % (index, len(cfg["node_keys"])))


def hcl_list(items):
    return "[" + ", ".join(q(x) for x in items) + "]"


def attestation(cfg, pcrs, n):
    """The pins of one signer, the same in gateway.yml and cloud-<node_key>.json."""
    if not n.get("private_ip"):
        fail("节点 %s 没有 private_ip（实例的私网 IP）" % n["node_key"])
    if not HEX64.fullmatch(n.get("setup_sha256", "")):
        fail("节点 %s 的 setup_sha256 不是 64 位小写十六进制" % n["node_key"])
    a = {
        "verifier": "aws-nitro",
        "nitro_pcrs": {str(i): pcrs[name] for i, name in enumerate(PCR_NAMES)},
        "setup_sha256": n["setup_sha256"],
    }
    if cfg["prod"]:
        if not HEX64.fullmatch(n.get("key_release_sha256", "")):
            fail("节点 %s 缺少 key_release_sha256（mainnet 必填）" % n["node_key"])
        a["mainnet"] = True
        a["key_release_sha256"] = n["key_release_sha256"]
    return a


# ---------------------------------------------------------------- tfvars

def render_tfvars(cfg, a):
    n, pcrs = node(cfg, a.node_index), read_pcrs(a.pcrs_file)
    try:
        with open(a.ssh_key, encoding="utf-8") as f:
            pubkey = f.read().strip()
    except OSError as e:
        fail("读不了 SSH 公钥 %s: %s" % (a.ssh_key, e))
    if not re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/=]+(\s.*)?", pubkey):
        fail("%s 不是一行 ssh-ed25519 公钥" % a.ssh_key)
    if not re.fullmatch(r"arn:[a-z0-9-]+:iam::\d{12}:role/\S+", a.admin_role_arn):
        fail("admin_role_arn 的形式不对: %s" % a.admin_role_arn)
    if not re.fullmatch(r"[0-9a-f]{96}", a.pcr3 or ""):
        fail("pcr3 不是 96 位小写十六进制")
    return "\n".join([
        "# 私网部署：NAT 子网 + associate_public_ip_address = false（main.tf 已改）",
        "# 由 scripts/deploy/tf-prepare.sh 按 config.yml 生成；要改就改 config.yml 再重跑。",
        "",
        "region        = %s" % q(cfg["region"]),
        "instance_type = %s" % q(cfg["instance_type"]),
        "ami_id        = %s" % q(cfg["ami_id"]),
        "subnet_id     = %s" % q(cfg["subnet_id"]),
        "",
        "pcr0 = %s" % q(pcrs["PCR0"]),
        "pcr1 = %s" % q(pcrs["PCR1"]),
        "pcr2 = %s" % q(pcrs["PCR2"]),
        "pcr3 = %s" % q(a.pcr3),
        "",
        "admin_role_arn   = %s" % q(a.admin_role_arn),
        "key_policy_locked = %s                   # hoodi设置false；mainnet必须 true" % cfg["key_policy_locked"],
        "",
        "node_key            = %s" % q(n["node_key"]),
        "parent_role_name    = %s" % q(n["parent_role_name"]),
        "security_group_name = %s" % q("signer-node-security-group-" + n["node_key"]),
        "instance_name       = %s" % q("signer-instance-" + n["node_key"]),
        "mark_bucket         = %s" % q(n["mark_bucket"]),
        "mark_min_lock_days  = %d" % cfg["mark_min_lock_days"],
        "",
        "entry_cidrs = %s            # 签名客户端（gateway/工作机）所在网段" % hcl_list(cfg["entry_cidrs"]),
        "entry_port  = 7100",
        "ssh_public_key = %s" % q(pubkey),
        "ssh_cidrs      = %s       # 仅工作机私网 IP（SSH 走跳板）" % hcl_list(cfg["ssh_cidrs"]),
        "",
    ])


# ---------------------------------------------------------------- parent.env

def enclave_cpu_count(cfg, vcpus):
    """parent-run.sh derives CPU_COUNT from nproc, which drops once vCPUs belong to a running
    enclave, and an odd count is refused on x86_64. So the value is written out."""
    if cfg.get("enclave_cpu_count"):
        return cfg["enclave_cpu_count"]
    if vcpus >= 4:
        return 2
    if cfg["arch"] == "aarch64":
        return 1
    fail("机型只有 %d 个 vCPU：x86_64 上 enclave 要占偶数个 vCPU，还得给父机留核，至少用 4 vCPU 的机型"
         "（或在 config.yml 里显式设置 enclave_cpu_count）" % vcpus)


def render_parent_env(cfg, a):
    return "\n".join([
        "# /etc/signer-runner/parent.env —— 由 scripts/deploy/install-runner.sh 生成。",
        "# 这里只有路径和资源数值，没有秘密（signer-runner.service 把本文件交给 parent-run.sh）。",
        "SETUP=/opt/signer-runner/signer.setup",
        "STATE_DIR=/var/lib/signer-runner",
        "EIF=/opt/signer-runner/runner-%s.eif" % cfg["arch"],
        "CPU_COUNT=%d" % enclave_cpu_count(cfg, a.vcpus),
        "MEMORY_MIB=%d" % cfg.get("enclave_memory_mib", 512),
        "ENTRY_PORT=7100",
        "",
    ])


# ---------------------------------------------------------------- cluster.conf

def render_cluster_conf(cfg, a):
    pcrs = read_pcrs(a.pcrs_file)
    nodes = read_nodes(a.nodes, ("kms_key_arn", "kms_key_creation_date"))
    if [n["node_key"] for n in nodes] != cfg["node_keys"]:
        fail("节点数据的顺序或名字与 config.yml 的 node_keys 不一致")
    try:
        with open(a.chain_lines, encoding="utf-8") as f:
            chain_lines = f.read().rstrip("\n").split("\n")
        with open(cfg["allowed_client_ca_file"], encoding="utf-8") as f:
            ca = f.read().strip()
    except OSError as e:
        fail("读不了输入文件: %s" % e)
    if not re.fullmatch(r"[A-Za-z0-9+/]+={0,2}", ca):
        fail("%s 不是一行 base64（allowed_client_ca）" % cfg["allowed_client_ca_file"])
    for n in nodes:
        if not n["kms_key_arn"].startswith("arn:aws:kms:%s:" % cfg["region"]):
            fail("节点 %s 的 kms_key_arn 不在区域 %s: %s" % (n["node_key"], cfg["region"], n["kms_key_arn"]))
        if not RFC3339.fullmatch(n["kms_key_creation_date"]):
            fail("节点 %s 的 kms_key_creation_date 不是 RFC 3339（UTC）: %s" % (n["node_key"], n["kms_key_creation_date"]))

    out = ["setup_format_version = 6", "signing_mode = %s" % cfg["signing_mode"], "handover_generation = 1", ""]
    # setup-tool chain-lines prints allowed_fee_recipients from the chain file, where the
    # repository keeps a burn address. The parser refuses a key set twice, so those lines go
    # and the configured recipients take their place.
    fees = ["allowed_fee_recipients = %s" % f for f in cfg["fee_recipients"]]
    replaced = False
    for line in chain_lines:
        if re.match(r"^\s*allowed_fee_recipients\s*=", line):
            if not replaced:
                out.extend(fees)
                replaced = True
            continue
        out.append(line)
    if not replaced:
        out.extend(fees)
    out += [
        "",
        "max_keys = %d" % cfg["max_keys"],
        "slashing_log_min_lock_days = %d" % cfg["slashing_log_min_lock_days"],
        "",
        "allowed_client_ca = %s" % ca,
    ]
    out += ["approvers = %s" % k for k in cfg["approvers"]]
    out += [
        "approvals_needed = %d" % cfg["approvals_needed"],
        "change_delay_seconds = %d" % cfg["change_delay_seconds"],
        "allowed_image_measurements = nitro 0x%s 0x%s 0x%s" % (pcrs["PCR0"], pcrs["PCR1"], pcrs["PCR2"]),
        "bare_root_domains = randao",
        "",
        "time_policy.protocol = nts",
        "time_policy.max_bound_ms = 100",
        "time_policy.max_sample_bound_ms = 100",
        "",
        "deposit_policy.min_activation_balance = 32 ETH",
        "deposit_policy.max_effective_balance = 2048 ETH",
        "deposit_policy.withdrawal_credentials = %s" % cfg["withdrawal_cred"],
        "deposit_policy.allowed_deposit_amounts = 32 ETH",
    ]
    for i, n in enumerate(nodes):
        out += [
            "",
            "[signer %s]" % n["node_key"],
            "platform = nitro",
            "slashing_log_store.bucket = %s" % cfg["mark_bucket"][i],
            "slashing_log_store.region = %s" % cfg["region"],
            "sealing_key_release.region = %s" % cfg["region"],
            "sealing_key_release.kms_key_id = %s" % n["kms_key_arn"],
            "sealing_key_release.kms_key_creation_date = %s" % n["kms_key_creation_date"],
        ]
    out.append("")
    return "\n".join(out)


# ---------------------------------------------------------------- gateway.yml

def chain_pin(path):
    """The chain block of gateway.yml from governance/chains/<network>.json."""
    try:
        with open(path, encoding="utf-8") as f:
            c = json.load(f)
    except (OSError, ValueError) as e:
        fail("读不了链文件 %s: %s" % (path, e))
    block = {
        "preset": "mainnet",  # the SSZ preset, the same for every public network
        "genesis_fork_version": c["genesis_fork_version"],
        "genesis_validators_root": c["genesis_validators_root"],
        "forks": [{"epoch": f["epoch"], "version": f["version"]} for f in c.get("forks", [])],
    }
    if "gloas_fork_epoch" in c:
        block["gloas_fork_epoch"] = c["gloas_fork_epoch"]
    return block


def all_nodes(cfg, path, need=()):
    """The node data, which must have one entry per node_key, in that order."""
    nodes = read_nodes(path, need)
    if [n["node_key"] for n in nodes] != cfg["node_keys"]:
        fail("节点数据 %s 的名字或顺序与 config.yml 的 node_keys 不一致" % path)
    return nodes


def render_gateway_yml(cfg, a):
    pcrs, nodes = read_pcrs(a.pcrs_file), all_nodes(cfg, a.nodes, ("setup_sha256",))
    chain = chain_pin(a.chain_json)
    signers = []
    for n in nodes:
        s = {"name": n["node_key"], "address": "tcp:%s:7100" % n["private_ip"]}
        if not cfg["prod"]:
            s["allow_chain_build"] = "hoodi"
        s["attestation"] = attestation(cfg, pcrs, n)
        signers.append(s)
    cert = cfg["cert_dir"]
    want = {
        "listen": cfg["gateway_listen"],
        "chain": chain,
        "signers": {"client_cert": cert + "/client.pem", "client_key": cert + "/client-key.pem", "nodes": signers},
        "policy": {"fee_recipient_allowlist": cfg["fee_recipients"]},
    }
    lines = [
        "# gateway 的配置 —— 由 scripts/deploy/gen-client-configs.sh 生成；要改就改 config.yml 再重跑。",
        "# 字段含义见 gateway/README.md：多一个未知字段 gateway 就会拒绝启动。",
        "listen: %s" % cfg["gateway_listen"],
        "chain:",
        "  preset: mainnet",
        "  genesis_fork_version: %s" % q(chain["genesis_fork_version"]),
        "  genesis_validators_root: %s" % q(chain["genesis_validators_root"]),
    ]
    if chain["forks"]:
        lines.append("  forks:")
        lines += ["    - {epoch: %d, version: %s}" % (f["epoch"], q(f["version"])) for f in chain["forks"]]
    if "gloas_fork_epoch" in chain:
        lines += ["  gloas_fork_epoch: %d" % chain["gloas_fork_epoch"]]
    lines += [
        "signers:",
        "  client_cert: %s" % q(want["signers"]["client_cert"]),
        "  client_key: %s" % q(want["signers"]["client_key"]),
        "  nodes:",
    ]
    for s in signers:
        lines.append("    - name: %s" % s["name"])
        lines.append("      address: %s" % s["address"])
        if "allow_chain_build" in s:
            lines.append("      allow_chain_build: %s" % s["allow_chain_build"])
        lines.append("      attestation:")
        lines.append("        verifier: aws-nitro")
        lines.append("        nitro_pcrs: {%s}" % ", ".join(
            '%s: %s' % (q(k), q(v)) for k, v in s["attestation"]["nitro_pcrs"].items()))
        lines.append("        setup_sha256: %s" % q(s["attestation"]["setup_sha256"]))
        if cfg["prod"]:
            lines.append("        mainnet: true")
            lines.append("        key_release_sha256: %s" % q(s["attestation"]["key_release_sha256"]))
    lines += [
        "policy:",
        "  fee_recipient_allowlist: [%s]" % ", ".join(q(f) for f in cfg["fee_recipients"]),
        "",
    ]
    text = "\n".join(lines)
    # the file is written by hand, not by a YAML emitter, to keep the shape of the README's
    # example; read it back to be sure it says what it should
    try:
        back = yaml.safe_load(text)
    except yaml.YAMLError as e:
        fail("生成的 gateway.yml 不是合法的 YAML（脚本缺陷，请报告）: %s" % e)
    if back != want:
        fail("生成的 gateway.yml 读回来与要写的数据不一致（脚本缺陷，请报告）:\n%s" % json.dumps(back, indent=1))
    return text


# ---------------------------------------------------------------- cloud-<node_key>.json, cluster.json

def render_cloud_json(cfg, a):
    pcrs, nodes = read_pcrs(a.pcrs_file), all_nodes(cfg, a.nodes, ("setup_sha256",))
    try:
        i = int(a.node_index)
        n = nodes[i]
    except (TypeError, ValueError, IndexError):
        fail("node-index %s 超出范围（node_keys 有 %d 项）" % (a.node_index, len(cfg["node_keys"])))
    # signer-admin reaches a signer with the admin client certificate (signer-admin/cluster)
    conn = {
        "address": "tcp:%s:7100" % n["private_ip"],
        "attestation": attestation(cfg, pcrs, n),
        "client_cert": cfg["cert_dir"] + "/admin-client.pem",
        "client_key": cfg["cert_dir"] + "/admin-client-key.pem",
    }
    if not cfg["prod"]:
        conn["allow_chain_build"] = "hoodi"
    return json.dumps(conn, indent=2, sort_keys=True) + "\n"


def render_cluster_json(cfg, a):
    signers = [{
        "name": k,
        "cloud": cfg["gateway_dir"] + "/cloud-%s.json" % k,
        "setup": cfg["setups_dir"] + "/%s.setup" % k,
    } for k in cfg["node_keys"]]
    return json.dumps({"signers": signers}, indent=2) + "\n"


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(prog="render.py", description="write one generated file to stdout")
    ap.add_argument("what", choices=["tfvars", "parent-env", "cluster-conf", "gateway-yml", "cloud-json", "cluster-json"])
    ap.add_argument("--config", required=True)
    ap.add_argument("--node-index")
    ap.add_argument("--pcrs-file")
    ap.add_argument("--pcr3")
    ap.add_argument("--admin-role-arn")
    ap.add_argument("--ssh-key")
    ap.add_argument("--vcpus", type=int)
    ap.add_argument("--chain-lines")
    ap.add_argument("--chain-json")
    ap.add_argument("--nodes")
    a = ap.parse_args()
    try:
        cfg = config.load(a.config)
    except config.ConfigError as e:
        fail("配置没有通过校验: %s\n  %s" % (a.config, str(e).replace("\n", "\n  ")))
    what = a.what
    if what == "tfvars":
        text = render_tfvars(cfg, a)
    elif what == "parent-env":
        if a.vcpus is None:
            fail("parent-env 需要 --vcpus N")
        text = render_parent_env(cfg, a)
    elif what == "cluster-conf":
        text = render_cluster_conf(cfg, a)
    elif what == "gateway-yml":
        a.chain_json = a.chain_json or cfg["chain_json"]
        text = render_gateway_yml(cfg, a)
    elif what == "cloud-json":
        text = render_cloud_json(cfg, a)
    else:
        text = render_cluster_json(cfg, a)
    sys.stdout.write(text)


if __name__ == "__main__":
    main()
