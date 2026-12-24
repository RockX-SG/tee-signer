# 在新机器上生成主网 setup

`scripts/gen-node-setups.sh` 把若干已 apply 的 Terraform 目录编成一套 threshold setup。它不接收手续费地址、提款地址、CA 或审批密钥参数。这些要在运行前写进模板和链文件。

不要用 `scripts/make-test-ca.sh` 做这套 PKI。它的根证书大约 10 年，签名中间 CA 和管理中间 CA 只有 365 天，叶子只有 1 天。下面的根、每个中间 CA、每张叶子都是 3650 天（`87600h`）。

主网构建不把根 CA 直接签发的管理叶子当管理员。管理叶子必须由带管理标记的中间 CA 签发。

## 脚本读什么

| 要放进 setup 的值 | 从哪来 |
|---|---|
| 链参数、`allowed_fee_recipients` | `setup-tool chain-lines governance/chains/$CHAIN.json` |
| `allowed_client_ca`、`approvers`、`approvals_needed`、`deposit_policy.withdrawal_credentials` | `SETUP_TEMPLATE`，默认 `setup-test/signer-1.conf` |
| `slashing_log_min_lock_days` | 每个目录 `terraform.tfvars` 的 `mark_min_lock_days`，各目录必须相同 |
| PCR0/1/2 | 各目录 tfvars，各目录必须相同，且必须是这次主网 EIF 的 PCR |
| 桶、区域、KMS ARN、KMS 创建时间 | 该目录的 tfvars 和 `terraform output` |
| `cluster_id` 和 salt | `signer-admin setup` 运行时随机抽取，只抽一次 |

`CHAIN` 和 `BUILD` 默认是 `hoodi`。`CHANGE_DELAY_SECONDS` 默认是 `120`，主网会拒绝。主网至少 172800 秒（2 天），至多 30 天。

审批人私钥不进 setup。setup 里只有 `approvers = 0x...` 公钥。

## 1. 准备机器

在这份源码上编译工具，并放到脚本查找的路径：

```sh
scripts/build-admin.sh
(cd signer-admin && CGO_ENABLED=0 go build -trimpath -buildvcs=false -o bin/setup-tool ./cmd/setup-tool)
cp build/$(uname -m)/bin/signer-admin signer-admin/bin/signer-admin
```

`uname -m` 为 `x86_64` 时，`build-admin.sh` 的输出在 `build/x86_64/bin/`。

每个节点目录都要有 `terraform.tfvars` 和已 apply 的 `terraform.tfstate`。`pcr0`、`pcr1`、`pcr2` 用主网镜像的测量值，不要用 Hoodi 的。`mark_min_lock_days` 至少 7，并且不能大于桶的 COMPLIANCE 保留天数。

输出目录必须是空的。默认的 `setup-test/setups-nodes` 里已有 Hoodi setup，不要复用。下面用 `/secure/setups-mainnet`。

### 验证

在仓库根目录执行。任一条失败就停。成功标记在每段最后一行。

```sh
set -e
test "$(pwd)" = /home/ubuntu/tee-signer
test -x ./signer-admin/bin/signer-admin
test -x ./signer-admin/bin/setup-tool
echo tools_ok
./signer-admin/bin/setup-tool chain-lines ./governance/chains/mainnet.json >/tmp/mainnet-chain-lines.txt 2>/tmp/mainnet-chain-lines.err
echo chain_lines_exit:$?
wc -c /tmp/mainnet-chain-lines.txt /tmp/mainnet-chain-lines.err
test ! -s /tmp/mainnet-chain-lines.err
test -s /tmp/mainnet-chain-lines.txt
grep -q '^allowed_fee_recipients = 0x' /tmp/mainnet-chain-lines.txt
echo chain_lines_ok
```

成功是 `tools_ok`、`chain_lines_exit:0`、`wc` 里 txt 不是 0、err 是 0，然后 `chain_lines_ok`。链内容写在 `/tmp/mainnet-chain-lines.txt`，这条命令本身不把链内容打到屏幕上。屏幕上如果有字，那是标准错误，同时在 `/tmp/mainnet-chain-lines.err`。当前目录不是 `/home/ubuntu/tee-signer` 时，shell 会先把 txt 建成 0 字节，再在屏幕上报 `No such file or directory`。这一步只证明链文件能被读，还不要求手续费地址已经换成正式地址。

同一 shell 里先传入目录，顺序就是份额顺序，至少两个。后面的检查和生成都用这组参数。不要省略参数：`gen-node-setups.sh` 不传参数时会自己找 `platform-aws/node1`..`4` 或 `deploy-node1`..`4`。

```sh
set -- /第一个/terraform目录 /第二个/terraform目录
```

```sh
set -e
[ "$#" -ge 2 ] || { echo "usage: set -- TERRAFORM_DIR ..." >&2; exit 1; }
for d in "$@"; do
  test -s "$d/terraform.tfstate"
  test -f "$d/terraform.tfvars"
  arn=$(terraform -chdir="$d" output -raw kms_key_arn)
  date=$(terraform -chdir="$d" output -raw kms_key_creation_date)
  printf '%s arn=%s date=%s\n' "$d" "$arn" "$date"
  case $arn in arn:aws:kms:*) ;; *) echo "bad arn: $arn"; exit 1 ;; esac
  case $date in 20*T*Z) ;; *) echo "bad date: $date"; exit 1 ;; esac
done
echo kms_ok $#
```

成功是每个目录一行：`arn=` 都以 `arn:aws:kms:` 开头，`date=` 都像 `2026-...T...Z`。最后一行是 `kms_ok` 和目录个数。

```sh
[ "$#" -ge 2 ] || { echo "usage: set -- TERRAFORM_DIR ..." >&2; exit 1; }
python3 - "$@" <<'PY'
import re
import sys
from pathlib import Path
dirs = [Path(a) for a in sys.argv[1:]]
if len(dirs) < 2:
    raise SystemExit("usage: set -- TERRAFORM_DIR ...")
keys = ("pcr0", "pcr1", "pcr2", "mark_min_lock_days")
rows = []
for d in dirs:
    tf = (d / "terraform.tfvars").read_text()
    row = {}
    for key in keys:
        m = re.search(rf"(?m)^[ \t]*{key}[ \t]*=[ \t]*\"?([^\"\s#]+)\"?", tf)
        if not m:
            raise SystemExit(f"missing {key} in {d}")
        row[key] = m.group(1)
    rows.append(row)
    print(d, row["pcr0"], row["mark_min_lock_days"])
if any(len({r[k] for r in rows}) != 1 for k in keys):
    raise SystemExit("pcr or lock days differ")
for k in ("pcr0", "pcr1", "pcr2"):
    if not re.fullmatch(r"[0-9a-fA-F]{96}", rows[0][k]):
        raise SystemExit(f"{k} is not 96 hex chars")
lock = int(rows[0]["mark_min_lock_days"])
if lock < 7:
    raise SystemExit(f"lock days {lock} < 7")
print("pcr_and_lock_ok", lock, len(dirs))
PY
mkdir -p /secure/setups-mainnet
find /secure/setups-mainnet -name '*.setup' -print
test -z "$(find /secure/setups-mainnet -name '*.setup' -print)"
echo setups_dir_empty
```

成功是 `pcr_and_lock_ok`、一个不小于 7 的天数、目录个数，然后 `setups_dir_empty`。`find` 没有输出。传入的每个目录 PCR0 必须是同一串 96 位十六进制。

## 2. 审批密钥

每个审批人一把 32 字节种子。私钥不由 CA 签发，也没有有效期。

```sh
umask 077
mkdir -p /secure/approvers && chmod 700 /secure/approvers
openssl rand -hex 32 > /secure/approvers/approver-1.key
openssl rand -hex 32 > /secure/approvers/approver-2.key
openssl rand -hex 32 > /secure/approvers/approver-3.key
signer-admin/bin/signer-admin approver-key -key /secure/approvers/approver-1.key
signer-admin/bin/signer-admin approver-key -key /secure/approvers/approver-2.key
signer-admin/bin/signer-admin approver-key -key /secure/approvers/approver-3.key
```

每条 `approver-key` 打两行：先是 `approver key of ...`，然后一行 `approvers = 0x...`。只把这三行 `approvers = 0x...` 抄进模板。`approvals_needed = 2` 表示三把里任意两把可以批准导入和配置更新。

### 验证

```sh
set -e
A=signer-admin/bin/signer-admin
: > /tmp/approver-pubs.txt
test "$(stat -c '%a' /secure/approvers)" = 700
for i in 1 2 3; do
  f=/secure/approvers/approver-$i.key
  test "$(stat -c '%a' "$f")" = 600
  python3 - "$f" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
if not (len(lines) == 1 and re.fullmatch(r"[0-9a-f]{64}", lines[0])):
    raise SystemExit(f"bad seed {sys.argv[1]}: {lines!r}")
print("seed_ok", sys.argv[1])
PY
  p1=$($A approver-key -key "$f" | awk '/^approvers = 0x/{print $3}')
  p2=$($A approver-key -key "$f" | awk '/^approvers = 0x/{print $3}')
  test "$p1" = "$p2"
  python3 - "$p1" <<'PY'
import re, sys
if not re.fullmatch(r"0x[0-9a-f]{64}", sys.argv[1]):
    raise SystemExit("bad public key: " + sys.argv[1])
print("pub_ok", sys.argv[1])
PY
  echo "$p1" >> /tmp/approver-pubs.txt
done
test "$(sort /tmp/approver-pubs.txt | uniq | wc -l)" -eq 3
echo approvers_ok
```

成功：三行 `seed_ok`，三行 `pub_ok`，最后 `approvers_ok`。同一把密钥跑两次，公钥必须相同。三把公钥都必须是 `0x` 加 64 位小写十六进制，并且互不相同。`/tmp/approver-pubs.txt` 留给第 5 节用。

## 3. 10 年 CA 和证书

根证书 3650 天。中间 CA 和叶子用 `-valid 87600h`（同样是 3650 天）。签发工具会把 `NotAfter` 截到签发者的到期时间，所以叶子不会长过它的中间 CA，中间 CA 不会长过根。

不要用 `scripts/make-test-ca.sh`。

```sh
umask 077
mkdir -p /secure/pki && chmod 700 /secure/pki
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out /secure/pki/root-ca-key.pem
openssl req -x509 -new -sha256 -days 3650 -key /secure/pki/root-ca-key.pem \
  -subj "/CN=signer client root CA" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:1" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -out /secure/pki/root-ca.pem
```

三个中间 CA，都直接挂在根下面：

```sh
A=signer-admin/bin/signer-admin
for role in admin signing attest; do
  $A issue-client-cert -ca-cert /secure/pki/root-ca.pem -ca-key /secure/pki/root-ca-key.pem \
    -make-intermediate "$role" -name "$role" -out /secure/pki -valid 87600h
done
```

叶子同样 10 年。管理叶子只能由 `admin-ca.pem` 签发。签名叶子由 `signing-ca.pem` 签发。attest-only 叶子由 `attest-ca.pem` 签发。

```sh
$A issue-client-cert -ca-cert /secure/pki/admin-ca.pem -ca-key /secure/pki/admin-ca-key.pem \
  -role admin -name admin-client -out /secure/pki -valid 87600h
$A issue-client-cert -ca-cert /secure/pki/signing-ca.pem -ca-key /secure/pki/signing-ca-key.pem \
  -role signing -name client -out /secure/pki -valid 87600h
$A issue-client-cert -ca-cert /secure/pki/attest-ca.pem -ca-key /secure/pki/attest-ca-key.pem \
  -role attest -name attest-client -out /secure/pki -valid 87600h
```

`admin-client.pem`、`client.pem`、`attest-client.pem` 已经是「叶子 + 中间 CA」，可直接写进 `cloud-*.json` 和 `gateway.yml` 的 `client_cert`。对应私钥是同名的 `-key.pem`。

setup 只钉根证书。把根的 DER 编成一行 base64，作为模板里的 `allowed_client_ca`：

```sh
openssl x509 -in /secure/pki/root-ca.pem -outform DER | base64 -w0; echo
```

根私钥离线保存。泄露的叶子在到期或被 `revoked_client_certs` 吊销之前一直有效。

### 验证

刚签发时到期日大约在 3650 天之后。下面用 3640 天做下限，避免签发后几秒因为时钟差把刚好 3650 天判失败。

```sh
set -e
P=/secure/pki
test "$(stat -c '%a' "$P")" = 700
test "$(stat -c '%a' "$P/root-ca-key.pem")" = 600
openssl verify -CAfile "$P/root-ca.pem" "$P/root-ca.pem"
openssl x509 -in "$P/root-ca.pem" -noout -dates
openssl x509 -in "$P/root-ca.pem" -checkend $((3640*86400)) -noout
echo root_still_valid_after_3640d
for role in admin signing attest; do
  cert=$P/$role-ca.pem
  test "$(stat -c '%a' "$P/$role-ca-key.pem")" = 600
  openssl verify -CAfile "$P/root-ca.pem" "$cert"
  openssl x509 -in "$cert" -noout -issuer | grep -F 'signer client root CA' >/dev/null
  openssl x509 -in "$cert" -checkend $((3640*86400)) -noout
  echo intermediate_ok "$role"
done
leaf_ok() {
  leaf=$1
  untrusted=$2
  n=$(grep -c 'BEGIN CERTIFICATE' "$leaf" || true)
  test "$n" = 2
  test "$(stat -c '%a' "${leaf%.pem}-key.pem")" = 600
  openssl verify -purpose sslclient -CAfile "$P/root-ca.pem" -untrusted "$untrusted" "$leaf"
  openssl x509 -in "$leaf" -checkend $((3640*86400)) -noout
  echo leaf_ok "$(basename "$leaf" .pem)"
}
leaf_ok "$P/admin-client.pem" "$P/admin-ca.pem"
leaf_ok "$P/client.pem" "$P/signing-ca.pem"
leaf_ok "$P/attest-client.pem" "$P/attest-ca.pem"
openssl x509 -in "$P/root-ca.pem" -outform DER -out /tmp/root-ca.der
openssl x509 -in "$P/root-ca.pem" -noout -fingerprint -sha256 | tee /tmp/root-ca.fp
base64 -w0 /tmp/root-ca.der > /tmp/root-ca.b64
echo >> /tmp/root-ca.b64
base64 -d /tmp/root-ca.b64 > /tmp/root-ca-decoded.der
openssl x509 -inform DER -in /tmp/root-ca-decoded.der -noout -fingerprint -sha256 > /tmp/root-ca-decoded.fp
cmp -s /tmp/root-ca.fp /tmp/root-ca-decoded.fp
cmp -s /tmp/root-ca.der /tmp/root-ca-decoded.der
echo ca_b64_ok
```

成功时能看到：

- 根和三张中间 CA 的 `verify` 行都以 `OK` 结尾。
- `root_still_valid_after_3640d`。
- `intermediate_ok admin`、`intermediate_ok signing`、`intermediate_ok attest`。
- 三张叶子的 `verify` 行都以 `OK` 结尾，并有 `leaf_ok admin-client`、`leaf_ok client`、`leaf_ok attest-client`。
- 两行 SHA-256 指纹相同，最后是 `ca_b64_ok`。

`/tmp/root-ca.b64` 就是模板要用的那一行 `allowed_client_ca`。

## 4. 手续费地址和提款地址

手续费地址是 20 字节。脚本不读模板里的这一项，只抄链文件的 `fee_recipients`。仓库里的 `governance/chains/mainnet.json` 现在是 `0x0000…dEaD`。跑脚本前只改这个数组，跑完改回去：

```json
"fee_recipients": ["0x<40 hex>"]
```

提款地址不是 20 字节。setup 的字段是 32 字节的 `deposit_policy.withdrawal_credentials`：

- `0x01` 后接 11 个 `00`，再接 20 字节地址：执行层提款账户。
- `0x02` 后接 11 个 `00`，再接 20 字节地址：复利提款凭证。

例如地址 `0xabc…`（40 个十六进制字符）的 `0x01` 凭证是 `0x010000000000000000000000` 接上这 40 个字符。

把真实提款地址放进 `ADDR`。下面的 `0x1111…1111` 只说明格式，不能用于主网。`PREFIX` 只用 `01` 或 `02`。

```sh
ADDR=0x1111111111111111111111111111111111111111
PREFIX=01
printf '0x%s000000000000000000000000%s\n' "$PREFIX" "${ADDR#0x}"
```

### 验证

改完 `governance/chains/mainnet.json` 后再跑。占位地址 `…dEaD` 不算成功。

```sh
set -e
python3 - <<'PY'
import json, re
from pathlib import Path
fees = json.loads(Path("governance/chains/mainnet.json").read_text())["fee_recipients"]
if not fees or any(re.fullmatch(r"0x[0-9a-fA-F]{40}", x) is None for x in fees):
    raise SystemExit(f"bad fee_recipients: {fees!r}")
if any(x.lower() == "0x000000000000000000000000000000000000dead" for x in fees):
    raise SystemExit("fee_placeholder: still the repository placeholder")
Path("/tmp/mainnet-fee.txt").write_text("".join(x.lower() + "\n" for x in fees))
print("fee_ok", *fees)
PY
```

成功是一行 `fee_ok` 加上你的地址，并且没有 `fee_placeholder`。地址写入 `/tmp/mainnet-fee.txt`。

把上面打印出的 66 字符凭证放进 `CRED` 后再检查。不要把例子地址写进模板。

```sh
set -e
CRED=0x0100000000000000000000001111111111111111111111111111111111111111
python3 - "$CRED" <<'PY'
import re, sys
from pathlib import Path
c = sys.argv[1]
if not (len(c) == 66 and re.fullmatch(r"0x(01|02)0{22}[0-9a-fA-F]{40}", c)):
    raise SystemExit(f"bad withdrawal credential: {c}")
if c.lower().endswith("1" * 40):
    raise SystemExit("withdrawal_example: replace the 0x1111... example before continuing")
Path("/tmp/mainnet-withdrawal.txt").write_text(c.lower() + "\n")
print("withdrawal_ok", c)
PY
```

成功是 `withdrawal_ok` 和你的凭证：一共 66 个字符，`0x01` 或 `0x02` 开头，紧接着 22 个 `0`，然后 40 个十六进制字符。凭证写入 `/tmp/mainnet-withdrawal.txt`。例子地址会打印 `withdrawal_example` 并失败。

## 5. 模板

另写一个模板，不要改 `setup-test/signer-1.conf`。至少包含：

```text
allowed_client_ca = <上一节的 base64 DER>
approvers = 0x<approver-1 的公钥>
approvers = 0x<approver-2 的公钥>
approvers = 0x<approver-3 的公钥>
approvals_needed = 2
bare_root_domains = randao
deposit_policy.min_activation_balance = 32 ETH
deposit_policy.max_effective_balance = 2048 ETH
deposit_policy.withdrawal_credentials = 0x01<11 个 00 字节><20 字节提款地址>
deposit_policy.allowed_deposit_amounts = 32 ETH
```

`deposit_policy.min_activation_balance` 这一行必须存在。脚本看到它就只从模板抄 `deposit_policy.*`，不再使用旧字段名。把文件存成 `/secure/mainnet-template.conf`。

### 验证

```sh
set -e
T=/secure/mainnet-template.conf
A=signer-admin/bin/signer-admin
: > /tmp/approvers.live
for i in 1 2 3; do
  $A approver-key -key /secure/approvers/approver-$i.key | awk '/^approvers = 0x/{print}' >> /tmp/approvers.live
done
awk '
  /^[[:space:]]*approvers[[:space:]]*=/ {
    sub(/^[[:space:]]*approvers[[:space:]]*=[[:space:]]*/, "approvers = ")
    sub(/[[:space:]]*#.*$/, "")
    print
  }
' "$T" > /tmp/approvers.tmpl
echo approvers_count "$(wc -l < /tmp/approvers.tmpl)"
test "$(wc -l < /tmp/approvers.tmpl)" -eq 3
diff -u <(sort /tmp/approvers.live) <(sort /tmp/approvers.tmpl)
echo approvers_match
python3 - <<'PY'
import base64, hashlib, re, subprocess
from pathlib import Path
text = Path("/secure/mainnet-template.conf").read_text().splitlines()
def vals(key):
    out = []
    for line in text:
        line = line.split("#", 1)[0].strip()
        m = re.match(rf"{re.escape(key)}\s*=\s*(.+)$", line)
        if m:
            out.append(m.group(1).strip())
    return out
ca = vals("allowed_client_ca")
if len(ca) != 1:
    raise SystemExit(f"allowed_client_ca count {len(ca)}")
der = base64.b64decode(ca[0], validate=True)
root = subprocess.check_output(["openssl", "x509", "-in", "/secure/pki/root-ca.pem", "-outform", "DER"])
if hashlib.sha256(der).digest() != hashlib.sha256(root).digest():
    raise SystemExit("template CA does not match root-ca.pem")
print("template_ca_match", hashlib.sha256(der).hexdigest())
w = vals("deposit_policy.withdrawal_credentials")
if not (len(w) == 1 and len(w[0]) == 66 and re.fullmatch(r"0x(01|02)0{22}[0-9a-fA-F]{40}", w[0])):
    raise SystemExit(f"bad withdrawal line: {w!r}")
if w[0].lower().endswith("1" * 40):
    raise SystemExit("template still has the example withdrawal address")
if vals("approvals_needed") != ["2"]:
    raise SystemExit(f"approvals_needed: {vals('approvals_needed')!r}")
if len(vals("deposit_policy.min_activation_balance")) != 1:
    raise SystemExit("missing deposit_policy.min_activation_balance")
if len(vals("approvers")) != 3:
    raise SystemExit("approvers count is not 3")
saved = Path("/tmp/mainnet-withdrawal.txt").read_text().strip()
if w[0].lower() != saved:
    raise SystemExit(f"template withdrawal {w[0]} != {saved}")
print("template_fields_ok", w[0])
PY
```

成功是 `approvers_count 3`、`approvers_match`、`template_ca_match`、`template_fields_ok`。`diff` 没有输出。模板里的三行审批公钥必须和第 2 节现算的公钥相同，CA 必须是第 3 节的根，提款凭证必须和第 4 节写入 `/tmp/mainnet-withdrawal.txt` 的值相同。

## 6. 生成

在仓库根目录执行。目录用第 1 节同一个 shell 里 `set --` 传入的参数，顺序就是份额顺序。先确认第 4 节已经把正式手续费地址写进 `governance/chains/mainnet.json`，还没有改回去。

```sh
[ "$#" -ge 2 ] || { echo "usage: set -- TERRAFORM_DIR ..." >&2; exit 1; }
OUT_DIR=/secure/setups-mainnet \
SETUP_TEMPLATE=/secure/mainnet-template.conf \
CHAIN=mainnet BUILD=mainnet CHANGE_DELAY_SECONDS=172800 \
  scripts/gen-node-setups.sh "$@" \
  >/tmp/gen-node-setups.out
echo gen_exit:$?
cat /tmp/gen-node-setups.out
```

这两行之间不要跑别的命令。成功是 `gen_exit:0`。标准输出里有一行 `cluster_id 0x` 加 64 位十六进制，以及 `signing_mode threshold`。`cluster.conf` 本身没有 `cluster_id`。这个值只在生成时抽一次，并写进每个二进制 setup。

成功时目录里有 `cluster.conf`，以及每个参数目录一份 setup，文件名是该目录 `node_key` 加 `.setup`。再跑一次会抽新的 `cluster_id`，脚本会拒绝覆盖已有 `.setup`。

### 验证

先核对文本和每个参数目录的 setup，再把链文件改回去。`setup-tool check -chain` 不比对手续费地址，所以改回去不会让 `check` 失败。和 `/tmp/mainnet-fee.txt` 的比对使用的是生成前保存的文件。

```sh
set -e
grep -E 'allowed_fee_recipients|withdrawal_credentials|allowed_client_ca|change_delay_seconds|slashing_log_min_lock_days' \
  /secure/setups-mainnet/cluster.conf
python3 - <<'PY'
import base64, hashlib, re, subprocess
from pathlib import Path
conf = Path("/secure/setups-mainnet/cluster.conf").read_text().splitlines()
def vals(key):
    out = []
    for line in conf:
        line = line.split("#", 1)[0].strip()
        m = re.match(rf"{re.escape(key)}\s*=\s*(.+)$", line)
        if m:
            out.append(m.group(1).strip())
    return out
fees = [x.lower() for x in vals("allowed_fee_recipients")]
want = [x.strip() for x in Path("/tmp/mainnet-fee.txt").read_text().splitlines() if x.strip()]
if fees != want:
    raise SystemExit(f"fee mismatch: conf {fees} != {want}")
delay = vals("change_delay_seconds")
if delay != ["172800"]:
    raise SystemExit(f"change_delay_seconds {delay}")
w = vals("deposit_policy.withdrawal_credentials")
saved = Path("/tmp/mainnet-withdrawal.txt").read_text().strip()
if [x.lower() for x in w] != [saved]:
    raise SystemExit(f"withdrawal mismatch: {w} != {saved}")
locks = vals("slashing_log_min_lock_days")
if len(locks) != 1 or int(locks[0]) < 7:
    raise SystemExit(f"lock days {locks}")
ca = vals("allowed_client_ca")
if len(ca) != 1:
    raise SystemExit(f"allowed_client_ca count {len(ca)}")
der = base64.b64decode(ca[0], validate=True)
root = subprocess.check_output(["openssl", "x509", "-in", "/secure/pki/root-ca.pem", "-outform", "DER"])
if hashlib.sha256(der).digest() != hashlib.sha256(root).digest():
    raise SystemExit("cluster.conf CA does not match root-ca.pem")
print("cluster_conf_ok", delay[0], locks[0])
PY
```

成功是 `cluster_conf_ok 172800` 和锁天数。手续费地址、提款凭证、CA 都在 `cluster.conf` 里，延迟是 `172800`。

```sh
set -e
[ "$#" -ge 2 ] || { echo "usage: set -- TERRAFORM_DIR ..." >&2; exit 1; }
python3 - "$@" <<'PY'
import re, subprocess, sys
from pathlib import Path
dirs = [Path(a) for a in sys.argv[1:]]
if len(dirs) < 2:
    raise SystemExit("usage: set -- TERRAFORM_DIR ...")
out = Path("/secure/setups-mainnet")
names = []
for d in dirs:
    tf = (d / "terraform.tfvars").read_text()
    m = re.search(r'(?m)^[ \t]*node_key[ \t]*=[ \t]*"([^"]+)"', tf)
    if not m:
        raise SystemExit(f"missing node_key in {d}")
    names.append(m.group(1))
files = [out / f"{name}.setup" for name in names]
missing = [str(p) for p in files if not p.is_file()]
if missing or not (out / "cluster.conf").is_file():
    raise SystemExit(f"missing {missing}")
rows = []
ids = []
for f in files:
    chk = subprocess.run(
        ["signer-admin/bin/setup-tool", "check", "-platform", "nitro",
         "-chain", "governance/chains/mainnet.json", str(f)],
        text=True, capture_output=True)
    print(f"== {f.name} check_exit:{chk.returncode}")
    print(chk.stdout, end="")
    if chk.stderr:
        print(chk.stderr, end="")
    if chk.returncode != 0:
        raise SystemExit(f"check failed: {f}")
    d = dict(re.findall(r"^(setup_sha256|platform|signer|signing_mode|policy_root) (\S+)$", chk.stdout, re.M))
    rows.append(d)
    shown = subprocess.check_output(["signer-admin/bin/setup-tool", "show", str(f)], text=True)
    cid = [ln.split("=", 1)[1].strip() for ln in shown.splitlines() if ln.startswith("cluster_id = ")]
    if len(cid) != 1 or not re.fullmatch(r"0x[0-9a-f]{64}", cid[0]):
        raise SystemExit(f"bad cluster_id in {f}: {cid}")
    ids.append(cid[0])
    print(f.name, "cluster_id", cid[0])
if any(r["platform"] != "nitro" or r["signing_mode"] != "threshold" for r in rows):
    raise SystemExit(rows)
if [r["signer"] for r in rows] != names:
    raise SystemExit(f"signers {[r['signer'] for r in rows]} != {names}")
if len({r["policy_root"] for r in rows}) != 1 or len(set(ids)) != 1:
    raise SystemExit("policy_root or cluster_id differs")
if len({r["setup_sha256"] for r in rows}) != len(rows):
    raise SystemExit("setup_sha256 values are not all different")
made = Path("/tmp/gen-node-setups.out").read_text().splitlines()
want = "cluster_id " + ids[0]
if made.count(want) != 1 or "signing_mode threshold" not in made:
    raise SystemExit("generation stdout does not match the setups")
print("setups_ok", len(rows), ids[0])
PY
```

成功：每个目录一个 `check_exit:0`，个数等于参数个数。`platform nitro`，`signing_mode threshold`，全部 `setup_sha256` 互不相同，全部 `policy_root` 相同，全部 `cluster_id` 相同，并且和 `/tmp/gen-node-setups.out` 里那一行一致。最后一行是 `setups_ok`、目录个数和 `cluster_id`。

把 `setup_sha256` 写进对应 `cloud-*.json` 的 `attestation.setup_sha256`。

确认无误后，把链文件里的临时手续费地址改回去。若这个文件上没有别的未提交修改：

```sh
git checkout -- governance/chains/mainnet.json
git diff -- governance/chains/mainnet.json
test -z "$(git diff -- governance/chains/mainnet.json)"
echo mainnet_json_restored
```

成功是 `git diff` 没有输出，然后 `mainnet_json_restored`。若该文件还有别的改动，不要用 `git checkout`，只把 `fee_recipients` 手工改回，再跑后三行。
