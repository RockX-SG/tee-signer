# setup_sha256 和 key_release_sha256

主网 Nitro 的 cloud JSON 要钉这两个值。`scripts/setup-pins.sh` 按下面的算法打印它们。

```sh
scripts/setup-pins.sh SETUP_FILE TERRAFORM_DIR
```

`SETUP_FILE` 是二进制 `.setup`。`TERRAFORM_DIR` 是该节点已 apply 的 Terraform 目录。脚本读 `terraform.tfstate` 的 `outputs.kms_key_arn`，用这个 ARN 调 `DescribeKey` 和 `GetKeyPolicy`。ARN 里的区域会传给 `aws`。

## setup_sha256

这是这份 setup 的 `setup_hash`，不是镜像 PCR。每个 signer 不同，因为 salt 和私钥部分（桶、KMS ARN）不同。

`signer-admin/bin/setup-tool check` 打印它。脚本用主网链文件调用：

```sh
signer-admin/bin/setup-tool check -platform nitro \
  -chain governance/chains/mainnet.json SETUP_FILE
```

取 `setup_sha256` 那一行的 64 位十六进制。不要手算。

算法在 `governance/setupwire/policy.go`：

```text
leaf                = SHA-256(len("signer-policy-leaf-v1"):u16 ‖ "signer-policy-leaf-v1" ‖ name_len:u8 ‖ name ‖ value_len:u32 ‖ value ‖ salt[32])
group root          = 该组叶子的 Merkle 根
policy_root         = SHA-256(len("signer-policy-root-v1"):u16 ‖ "signer-policy-root-v1" ‖ public_root ‖ locked_root ‖ open_root)
platform_commitment = SHA-256(len("signer-platform-commitment-v1"):u16 ‖ "signer-platform-commitment-v1" ‖ platform_salt[32] ‖ private)
setup_hash          = SHA-256(len("signer-setup-v1"):u16 ‖ "signer-setup-v1" ‖ policy_root ‖ platform_commitment)
```

`H(ctx, x)` 是 SHA-256，输入先写上下文名长度（uint16 大端）和上下文名，再接各段字节。

## key_release_sha256

这不是从 setup 文件算的。Runner 启动时读 KMS：`DescribeKey` 和 default key policy（`GetKeyPolicy`，policy 名 `default`）。Nitro 的平台字节是 `1`。字段顺序（`platform-aws/nitro/nitro.go`）：

1. `DescribeKey` 返回的 key ARN（不是调用时写的别名）
2. `Origin`，例如 `AWS_KMS`
3. `KeyManager`，例如 `CUSTOMER`
4. `MultiRegion`：一个字节，`0` 或 `1`
5. default key policy 的规范 JSON

规范 JSON（`signer-protocol/canonjson.go`）：对象成员按 UTF-8 字节序排序，数组保持原顺序，无空白，数字保持原文，字符串按 Go `encoding/json` 且关闭 HTML 转义。KMS 每次返回的对象成员顺序可能不同，所以不能直接哈希原文。

```text
SHA-256(
  len("signer-key-release-v1"):u16 ‖ "signer-key-release-v1" ‖
  platform:u8 = 1 ‖
  {len(field):u32 ‖ field} …
)
```

长度都是大端。脚本里的 Python 做的就是这件事。仓库样例 `attestation-verify/docs/attestation-statement-vectors.json` 的 Nitro 向量，哈希是 `46cdfddff622afe204178bd0200a0b5af00f5d9aedf62f393c2222763a2f003f`。

策略没锁定、读不到，或 key 上有 grant 时，runner 公布 32 个 `0`。`0` 不能当钉。这种情况下不要把脚本算出的值写进 cloud JSON。
