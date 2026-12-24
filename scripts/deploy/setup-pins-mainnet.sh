#!/bin/sh
# Print setup_sha256 of a binary setup and key_release_sha256 of its AWS KMS key.
# usage: scripts/setup-pins.sh SETUP_FILE TERRAFORM_DIR
set -eu
set -o pipefail
if [ "$#" -ne 2 ]; then
  echo "usage: scripts/setup-pins.sh SETUP_FILE TERRAFORM_DIR" >&2
  exit 1
fi
setup=$1
tfdir=$2
state=$tfdir/terraform.tfstate
if [ ! -s "$state" ]; then
  echo "missing terraform.tfstate in $tfdir" >&2
  exit 1
fi
key=$(python3 - "$state" << 'PY'
import json, sys
path = sys.argv[1]
with open(path) as f:
    state = json.load(f)
try:
    arn = state["outputs"]["kms_key_arn"]["value"]
except KeyError:
    raise SystemExit("terraform.tfstate has no outputs.kms_key_arn")
if not isinstance(arn, str) or not arn.startswith("arn:aws:kms:"):
    raise SystemExit("outputs.kms_key_arn is not a KMS key ARN: %r" % (arn,))
print(arn)
PY
)
root=$(cd "$(dirname "$0")/.." && pwd)
tool=$root/signer-admin/bin/setup-tool
region=$(printf '%s' "$key" | awk -F: 'NF>=4 && $1=="arn" {print $4}')
aws_region() {
  if [ -n "$region" ]; then
    aws --region "$region" "$@"
  else
    aws "$@"
  fi
}

echo -n "setup_sha256 "
"$tool" check -platform nitro -chain "$root/governance/chains/mainnet.json" "$setup" |
  awk '/^setup_sha256 /{print $2}'

desc=$(aws_region kms describe-key --key-id "$key" --output json)
pol=$(aws_region kms get-key-policy --key-id "$key" --policy-name default --output json)
DESC="$desc" POL="$pol" python3 - << 'PY'
import hashlib, json, os

ctx = b"signer-key-release-v1"

def go_string(s):
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == '\\':
            out.append('\\\\')
        elif ch == '\b':
            out.append('\\b')
        elif ch == '\f':
            out.append('\\f')
        elif ch == '\n':
            out.append('\\n')
        elif ch == '\r':
            out.append('\\r')
        elif ch == '\t':
            out.append('\\t')
        elif o < 0x20 or o in (0x2028, 0x2029):
            out.append('\\u%04x' % o)
        else:
            out.append(ch)
    out.append('"')
    return ''.join(out)

class Num(str):
    pass

def canonical(text):
    def pairs(seq):
        seen = set()
        out = {}
        for k, v in seq:
            if k in seen:
                raise SystemExit('duplicate key %s' % k)
            seen.add(k)
            out[k] = v
        return out
    val = json.loads(text, parse_int=Num, parse_float=Num, object_pairs_hook=pairs)
    def enc(v):
        if isinstance(v, dict):
            items = sorted(v.items(), key=lambda kv: kv[0].encode())
            return '{' + ','.join(go_string(k) + ':' + enc(x) for k, x in items) + '}'
        if isinstance(v, list):
            return '[' + ','.join(enc(x) for x in v) + ']'
        if isinstance(v, Num):
            return str(v)
        if isinstance(v, str):
            return go_string(v)
        if v is True:
            return 'true'
        if v is False:
            return 'false'
        if v is None:
            return 'null'
        raise SystemExit(type(v))
    return enc(val).encode()

meta = json.loads(os.environ['DESC'])['KeyMetadata']
policy = json.loads(os.environ['POL'])['Policy']
fields = [
    meta['Arn'].encode(),
    meta['Origin'].encode(),
    meta['KeyManager'].encode(),
    bytes([1 if meta['MultiRegion'] else 0]),
    canonical(policy),
]
h = hashlib.sha256()
h.update(len(ctx).to_bytes(2, 'big') + ctx + bytes([1]))
for f in fields:
    h.update(len(f).to_bytes(4, 'big') + f)
print('key_release_sha256', h.hexdigest())
PY
