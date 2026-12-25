#!/usr/bin/env python3
"""keyrelease.py: key_release_sha256 of one AWS KMS key, and whether that key is locked.

    keyrelease.py --kms-key-arn ARN [--require-locked]     -> one JSON object on stdout
    keyrelease.py self-test [--vectors FILE]

A runner reads the rule that releases its sealing key at start (DescribeKey and
the default key policy of its KMS key) and puts the hash of that rule in its
attested identity: key_release_hash (docs/setup-pins.md). A client that pins
key_release_sha256 refuses a signer whose rule changed, which gateway.yml and
cloud-<node_key>.json need on mainnet (attestation-verify/runnerclient/verify).

The runner publishes 32 zero bytes when the rule is not locked, and "0" is not
a pin. So this also runs the runner's own lock rule, policyLock, grantLock and
keyPolicyNamesLock of platform-aws/nitro/keylock.go, on what the same calls
return: with --require-locked an unlocked key is an error. It reads the key
only; it changes nothing.

self-test checks the hash and the canonical JSON against the Nitro vector of
attestation-verify/docs/attestation-statement-vectors.json.
"""

import argparse
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys

CTX = b"signer-key-release-v1"
NITRO_PLATFORM = 1

# The lock rule, as platform-aws/nitro/keylock.go has it.
LOCK_ACTIONS = ["kms:PutKeyPolicy", "kms:CreateGrant", "kms:ImportKeyMaterial", "kms:ReplicateKey",
                "kms:CreateAlias", "kms:UpdateAlias", "kms:DeleteAlias", "kms:ScheduleKeyDeletion",
                "kms:DisableKey"]
KEY_ACTIONS = ["kms:Decrypt", "kms:GenerateDataKey", "kms:GenerateDataKeyPair", "kms:ReEncryptFrom",
               "kms:ReEncryptTo"]
ENCRYPT_ACTION = "kms:Encrypt"
PURPOSE_KEY = "kms:encryptioncontext:purpose"
RECORD_CREDS = "record-creds"
RECIPIENT_PREFIX = "kms:recipientattestation:"
IMAGE_PCRS = ["pcr0", "pcr1", "pcr2"]
ZERO_IMAGE_KEYS = ["pcr0", "pcr1", "pcr2", "imagesha384"]
SHA384_HEX = re.compile(r"^[0-9a-fA-F]{96}$")
KEY_ARN = re.compile(r"^arn:aws:kms:([a-z0-9-]+):\d{12}:key/[0-9a-fA-F-]{36}$")


class Num(str):
    """A JSON number, kept as the text it was written with."""


def go_string(s):
    """A string the way Go's encoding/json writes it: control characters as \\u00XX except
    newline, return and tab, and U+2028 and U+2029 escaped (signer-protocol/canonjson.go)."""
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20 or o in (0x2028, 0x2029):
            out.append("\\u%04x" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def canonical(text):
    """Canonical JSON of a policy: members sorted by UTF-8 bytes, arrays as they are,
    no whitespace, numbers as written (signer-protocol/canonjson.go)."""
    def pairs(seq):
        seen, out = set(), {}
        for k, v in seq:
            if k in seen:
                raise ValueError("duplicate key %s" % k)
            seen.add(k)
            out[k] = v
        return out

    def enc(v):
        if isinstance(v, dict):
            return "{" + ",".join(go_string(k) + ":" + enc(x) for k, x in sorted(v.items(), key=lambda kv: kv[0].encode())) + "}"
        if isinstance(v, list):
            return "[" + ",".join(enc(x) for x in v) + "]"
        if isinstance(v, Num):
            return str(v)
        if isinstance(v, str):
            return go_string(v)
        if v is True:
            return "true"
        if v is False:
            return "false"
        if v is None:
            return "null"
        raise ValueError("unsupported JSON value %r" % (v,))

    return enc(json.loads(text, parse_int=Num, parse_float=Num, object_pairs_hook=pairs)).encode()


def key_release_hash(arn, origin, key_manager, multi_region, policy_text):
    """The runner's key_release_hash on Nitro (platform-aws/nitro/nitro.go)."""
    fields = [arn.encode(), origin.encode(), key_manager.encode(), bytes([1 if multi_region else 0]),
              canonical(policy_text)]
    h = hashlib.sha256()
    h.update(len(CTX).to_bytes(2, "big") + CTX + bytes([NITRO_PLATFORM]))
    for f in fields:
        h.update(len(f).to_bytes(4, "big") + f)
    return h.hexdigest()


# ---------------------------------------------------------------- the lock rule

def _str_list(v):
    if v is None:
        return None
    return v if isinstance(v, list) else [v]


def _match_any(patterns, action):
    for p in patterns:
        lp, la = p.lower(), action.lower()
        if "[" in lp or "\\" in lp:
            # IAM reads no class and no escape; path.Match would (keylock.go, matchAny)
            if lp == la:
                return True
            continue
        if fnmatch.fnmatchcase(la, lp):
            return True
    return False


def _grants(s, action):
    not_action = _str_list(s.get("NotAction"))
    if not_action is not None:
        return not _match_any(not_action, action)
    return _match_any(_str_list(s.get("Action")) or [], action)


def _record_creds_only(s):
    for op, keys in (s.get("Condition") or {}).items():
        if op.lower() != "stringequals":
            continue
        for k, raw in keys.items():
            if k.lower() != PURPOSE_KEY:
                continue
            vals = _str_list(raw)
            if vals == [RECORD_CREDS]:
                return True
    return False


def _known_recipient_key(name):
    if name == "imagesha384":
        return True
    n = name[3:]
    if not name.startswith("pcr") or not n or len(n) > 2 or (len(n) == 2 and n[0] == "0"):
        return False
    return n.isdigit() and 0 <= int(n) <= 31


def _enclave_binding(s):
    """(bound, bad): bound when StringEquals/StringEqualsIgnoreCase fix PCR0, PCR1 and PCR2."""
    fixed = set()
    for op, keys in (s.get("Condition") or {}).items():
        exact = op.lower() in ("stringequals", "stringequalsignorecase")
        for k, raw in keys.items():
            lk = k.lower()
            if not lk.startswith(RECIPIENT_PREFIX):
                continue
            name = lk[len(RECIPIENT_PREFIX):]
            if not _known_recipient_key(name):
                return False, "condition key %s is not a Nitro PCR or ImageSha384" % k
            vals = _str_list(raw)
            if not vals or not all(isinstance(v, str) for v in vals):
                return False, "condition %s on %s has no string values" % (op, k)
            for v in vals:
                if not SHA384_HEX.match(v):
                    return False, "condition %s on %s has the value %r, not 96 hex digits" % (op, k, v)
                if v.strip("0") == "" and name in ZERO_IMAGE_KEYS:
                    return False, "condition %s on %s is all zeros, the value of a debug-mode enclave" % (op, k)
            if exact:
                fixed.add(name)
    for p in IMAGE_PCRS:
        if p not in fixed:
            return False, ""
    return True, ""


def policy_lock(policy_text, origin, multi_region):
    """Why the key's rule is not locked (policyLock of keylock.go). Empty list: locked."""
    problems = []
    if origin != "AWS_KMS":
        problems.append("key origin %s, not AWS_KMS: the key material may be known outside KMS" % origin)
    if multi_region:
        problems.append("the key is a multi-Region key: replicas in other regions have their own policies")
    try:
        stmts = json.loads(policy_text).get("Statement")
        if isinstance(stmts, dict):
            stmts = [stmts]
        if not isinstance(stmts, list) or not all(isinstance(s, dict) for s in stmts):
            raise ValueError("Statement is not a list of objects")
    except ValueError as e:
        return problems + ["the key policy does not parse: %s" % e]
    for i, s in enumerate(stmts):
        if str(s.get("Effect", "")).lower() != "allow":
            continue
        name = s.get("Sid") or ("number %d" % (i + 1))
        problems += ["statement %s allows %s" % (name, a) for a in LOCK_ACTIONS if _grants(s, a)]
        bound, bad = _enclave_binding(s)
        if bad:
            problems.append("statement %s: %s" % (name, bad))
            continue
        if bound:
            continue
        for a in KEY_ACTIONS:
            if _grants(s, a):
                problems.append("statement %s allows %s without literal kms:RecipientAttestation:PCR0, "
                                "PCR1 and PCR2 conditions: a principal outside the enclave, or an enclave "
                                "of another image, gets the key" % (name, a))
        if _grants(s, ENCRYPT_ACTION) and not _record_creds_only(s):
            problems.append("statement %s allows %s under other encryption contexts than {%s: %s}: "
                            "a principal outside the enclave can plant a sealing or mark log key"
                            % (name, ENCRYPT_ACTION, PURPOSE_KEY, RECORD_CREDS))
    return problems


def grants_lock(grants):
    if not grants:
        return []
    g = grants[0]
    return ["the key has %d grant(s), for example %s to %s for %s: a grant is outside the key policy "
            "and cannot require the enclave as recipient"
            % (len(grants), g.get("GrantId", "?"), g.get("GranteePrincipal", "?"),
               ", ".join(g.get("Operations") or []))]


def policy_names_lock(names):
    if names == ["default"]:
        return []
    if "AWS_RAM" in names:
        return ["the key has key policies %s: AWS_RAM (an AWS RAM share) can allow key use and "
                "kms:PutKeyPolicy that the default policy does not show" % names]
    return ["the key has key policies %s: a locked key has the one policy \"default\"" % names]


# ---------------------------------------------------------------- AWS

def aws(args, region):
    cmd = ["aws", "--output", "json"]
    if region:
        cmd += ["--region", region]
    cmd += args
    try:
        p = subprocess.run(cmd, capture_output=True, text=True)
    except OSError as e:
        return fail("运行不了 aws: %s" % e)
    if p.returncode != 0:
        return fail("aws %s 失败:\n%s" % (" ".join(args[:3]), p.stderr.strip()))
    try:
        return json.loads(p.stdout)
    except ValueError:
        return fail("aws %s 的输出不是 JSON:\n%s" % (" ".join(args[:3]), p.stdout[:400]))


def fail(msg):
    sys.stderr.write("[错误] " + msg + "\n")
    sys.exit(1)


def check_key(arn, require_locked):
    m = KEY_ARN.match(arn or "")
    if not m:
        fail("不是一个 KMS key 的 ARN（arn:aws:kms:区域:账号:key/ID）: %s" % arn)
    region = m.group(1)
    meta = aws(["kms", "describe-key", "--key-id", arn], region)["KeyMetadata"]
    policy = aws(["kms", "get-key-policy", "--key-id", arn, "--policy-name", "default"], region)["Policy"]
    grants = aws(["kms", "list-grants", "--key-id", arn], region)["Grants"]
    names = aws(["kms", "list-key-policies", "--key-id", arn], region)["PolicyNames"]
    problems = (policy_lock(policy, meta["Origin"], meta.get("MultiRegion"))
                + grants_lock(grants) + policy_names_lock(names))
    result = {
        "kms_key_arn": meta["Arn"],
        "key_release_sha256": key_release_hash(meta["Arn"], meta["Origin"], meta["KeyManager"],
                                               meta.get("MultiRegion"), policy),
        "locked": not problems,
        "problems": problems,
    }
    if require_locked and problems:
        sys.stderr.write("[错误] KMS key 的规则没有锁定，runner 在 mainnet 会拒绝启动，它的 key_release_hash 会是全 0，"
                         "不能当 pin: %s\n" % arn)
        for p in problems:
            sys.stderr.write("  - %s\n" % p)
        sys.exit(1)
    return result


def self_test(vectors_path):
    try:
        with open(vectors_path, encoding="utf-8") as f:
            v = json.load(f)["key_release"]["nitro"]
    except (OSError, ValueError, KeyError) as e:
        fail("读不了仓库的测试向量 %s: %s" % (vectors_path, e))
    fields = {f["name"]: bytes.fromhex(f["value"][2:]) for f in v["fields"]}
    # 1. the framing: the published input hashes to the published hash
    got = hashlib.sha256(bytes.fromhex(v["input"][2:])).hexdigest()
    if got != v["key_release_hash"][2:]:
        fail("self-test: 对向量 input 的哈希不对: %s" % got)
    # 2. the hash function on the vector's fields
    got = key_release_hash(fields["arn"].decode(), fields["origin"].decode(),
                           fields["key_manager"].decode(), fields["multi_region"] == b"\x01",
                           fields["policy"].decode())
    if got != v["key_release_hash"][2:]:
        fail("self-test: key_release_hash 对向量算出了 %s" % got)
    # 3. canonical JSON: the vector's policy, re-serialized with the members in
    #    another order and whitespace everywhere (outside the strings)
    def reverse_members(o):
        if isinstance(o, dict):
            return {k: reverse_members(o[k]) for k in reversed(list(o))}
        if isinstance(o, list):
            return [reverse_members(x) for x in o]
        return o
    scrambled = json.dumps(reverse_members(json.loads(fields["policy"].decode())), indent=4)
    if canonical(scrambled) != fields["policy"]:
        fail("self-test: canonical() 与仓库向量的规范 JSON 不一致:\n%s\n%s"
             % (canonical(scrambled).decode(), fields["policy"].decode()))
    # 4. numbers stay as written, keys sort by byte, strings escape the Go way: control
    #    characters as \u00XX but newline, return and tab; U+2028 escaped; other text as UTF-8
    checks = [
        ('{"b": 1.50, "a": [10, 1e3, "x"], "B": 1}', b'{"B":1,"a":[10,1e3,"x"],"b":1.50}'),
        ('{"s": "a\\u2028b\\"c\\n\\u0008\\u00e9", "t": [true, null]}',
         b'{"s":"a\\u2028b\\"c\\n\\u0008\xc3\xa9","t":[true,null]}'),
    ]
    for text, want in checks:
        if canonical(text) != want:
            fail("self-test: canonical(%s) 给出 %s，应当是 %s" % (text, canonical(text), want))
    print("[成功] keyrelease.py self-test：哈希和规范 JSON 与仓库向量一致（%s）" % v["key_release_hash"])


def main():
    ap = argparse.ArgumentParser(prog="keyrelease.py", description="key_release_sha256 and the lock rule of one KMS key")
    ap.add_argument("cmd", nargs="?", default="check", choices=["check", "self-test"])
    ap.add_argument("--kms-key-arn")
    ap.add_argument("--require-locked", action="store_true")
    ap.add_argument("--vectors", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..",
                                                      "attestation-verify", "docs", "attestation-statement-vectors.json"))
    a = ap.parse_args()
    if a.cmd == "self-test":
        self_test(a.vectors)
        return
    if not a.kms_key_arn:
        ap.error("需要 --kms-key-arn ARN")
    print(json.dumps(check_key(a.kms_key_arn, a.require_locked), indent=2))


if __name__ == "__main__":
    main()
