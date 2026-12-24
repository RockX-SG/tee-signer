# 用当前分支的镜像更新 3-of-4 runner

现网是 Hoodi 上的 4 台 x86_64 Nitro（Calvin、Ivy、Eason、LJ，3-of-4）。`key_policy_locked = false`，父实例手工跑 `~/signer/parent-run.sh`，`STATE_DIR` 默认 `/var/lib/signer-runner`。

**不能只换 EIF。** 现网 `setup-test/setups/*.setup` 是 setup format 5。当前分支打出来的 runner 只接受 format 6，旧 setup 直接拒绝启动。format 写进 `setup_hash`，旧份额、旧 mark log 都绑在旧哈希上，新镜像解不开。每台都是：新 setup、同一把 KMS、同一个桶里的新 log，然后把**原来那份份额**重新导入。不要重新 `split`，否则验证者公钥会变。

一次只动一台。另一台再停，3-of-4 就签不了。同一台的旧镜像和新镜像不要同时跑：两边 mark log 不同，拦不住双签。

## 1. 编译

在当前检出上记下 commit，再编 Hoodi 的 x86_64 EIF（不要省略 `CHAIN=hoodi`，否则是主网 runner）：

```sh
git rev-parse HEAD
NITRO_CLI_REUSE=1 CHAIN=hoodi scripts/nitro-eif.sh
```

产物：`build/nitro-hoodi/runner-x86_64.eif`，以及同一次编出来的 `build/x86_64/bin/{hostagent,forwarder,udprelay}`。PCR0/1/2 以 `build/nitro-hoodi/inputs-x86_64.txt` 为准（脚本会编两遍比对，不一致就停）。用本分支重新编译 `signer-admin/bin` 里的 `signer-admin` 和 `setup-tool`，旧二进制写不了 format 6。

现网 PCR（四台相同，当作旧镜像）：

```
pcr0 = f21814e901e3064b8bb58496e26c26a4145e19a6de2a6e718175bcf6d595dad12d5f8ba52a72717b00b6ab21fbc1e3a2
pcr1 = 0343b056cd8485ca7890ddd833476d78460aed2aa161548e4e26bedf321726696257d623e8805f3f605946b3d8b0c6aa
pcr2 = 8feaf181a7cb471c2d9125fb5bb0f374cd156f3d80fb8df2fa6864c1b34721a5023b70778e1aea0bbcb0a0115c9a12ea
```

## 2. 四把 KMS 先同时接受新旧 PCR

在 `platform-aws/deploy-calvin`、`deploy-ivy`、`deploy-eason`、`deploy-lj` 的 `terraform.tfvars` 里，把 `pcr0`–`pcr2` 改成新镜像，并加上旧镜像（`pcr3`、`key_policy_locked = false` 和其他项不动）：

```hcl
prev_pcrs = {
  pcr0 = "f21814e901e3064b8bb58496e26c26a4145e19a6de2a6e718175bcf6d595dad12d5f8ba52a72717b00b6ab21fbc1e3a2"
  pcr1 = "0343b056cd8485ca7890ddd833476d78460aed2aa161548e4e26bedf321726696257d623e8805f3f605946b3d8b0c6aa"
  pcr2 = "8feaf181a7cb471c2d9125fb5bb0f374cd156f3d80fb8df2fa6864c1b34721a5023b70778e1aea0bbcb0a0115c9a12ea"
}
```

每个目录 `terraform plan` 必须只改 key policy。出现替换 KMS key 或实例就停。然后 `terraform apply`。这一步不重启 runner，旧镜像还能继续签。

## 3. 编四份 format 6 setup，先别换上

`cluster_id` 保持现网的值，四台必须一样：

```
0xf4f67cc3d6edee4b185b61abad25e7ed457184aa9da5b5d0e75baa036ff3452e
```

用 `setup-tool encode` 一台一个文件。不要用 `signer-admin setup`：它会新抽 `cluster_id`，并且拒绝覆盖已有文件。

相对现行 format 5，只改这些：

- `setup_format_version = 6`
- 链相关行改成 `signer-admin/bin/setup-tool chain-lines governance/chains/hoodi.json` 的输出（本分支 Hoodi 含 Gloas epoch 143616），不要照抄旧 `fork_schedule`
- 四行押金改名，值不变：`deposit_policy.min_activation_balance`、`deposit_policy.max_effective_balance`、`deposit_policy.withdrawal_credentials`、`deposit_policy.allowed_deposit_amounts`
- 加上 `time_policy.protocol = nts`、`time_policy.max_bound_ms = 100`、`time_policy.max_sample_bound_ms = 100`
- `allowed_image_measurements` 只写**新** PCR 一行：`nitro 0x<PCR0> 0x<PCR1> 0x<PCR2>`（各 96 个 hex）
- 审批人、`approvals_needed`、`change_delay_seconds`、`signing_mode = threshold`、CA、fee recipient、桶、KMS ARN、signer 名保持现网。桶和 key 仍是 calvin / ivy / eason / lj 各一套

新文件放到 `setup-test/setups6/<signer>.setup`，先不要改 `cluster.json`。每份都过：

```sh
signer-admin/bin/setup-tool check -platform nitro -chain governance/chains/hoodi.json setup-test/setups6/<signer>.setup
signer-admin/bin/setup-tool show setup-test/setups6/<signer>.setup
```

记下四个新的 `setup_sha256`。

## 4. 一次一台

顺序建议 Calvin → Ivy → Eason → LJ。跳板 `ec2-user@172.31.10.224`。

| signer | 私网 IP | terraform |
| --- | --- | --- |
| calvin | 172.31.55.51 | `platform-aws/deploy-calvin` |
| ivy | 172.31.49.96 | `platform-aws/deploy-ivy` |
| eason | 172.31.59.146 | `platform-aws/deploy-eason` |
| lj | 172.31.63.30 | `platform-aws/deploy-lj` |

切之前：`signer-admin status -cluster setup-test/cluster.json`，另外三台要在签。从 VC 导出 EIP-3076 interchange（停掉这台旧 enclave 之后再导，把已经签过的历史带上）。没有 interchange 时，导入地板大约是时钟 epoch + 3，这台要再空约 20–25 分钟，而且地板若低于旧历史就有双签风险。

1. 新 EIF 和三个 parent 二进制先传到 `~/signer-next/`，不要覆盖正在用的 `~/signer/runner-x86_64.eif`。在父实例上 `nitro-cli describe-eif --eif-path ~/signer-next/runner-x86_64.eif`，PCR 必须等于第 1 步。
2. 停旧进程，确认没有 enclave：

   ```sh
   nitro-cli terminate-enclave --all
   pkill -x 'hostagent|forwarder|udprelay|vsock-proxy' || true
   nitro-cli describe-enclaves
   ```

3. 用 `~/signer-next/` 里的 EIF、`hostagent`、`forwarder`、`udprelay`、`parent-run.sh` 换掉 `~/signer/` 里的同名文件。新 setup 放到 `~/signer/<signer>.setup`。不要动 `/var/lib/signer-runner/record/writer-credentials.kms`，也不要换 `STATE_DIR`。
4. 新 SSH 会话里启动（`c5a.xlarge` 必须 `CPU_COUNT=2`）：

   ```sh
   SETUP=$HOME/signer/<signer>.setup CPU_COUNT=2 STATE_DIR=/var/lib/signer-runner \
     bash $HOME/signer/parent-run.sh
   ```

   `describe-enclaves` 的 PCR0/1/2 等于新镜像。失败看 `/var/lib/signer-runner/last-exit.txt` 和 `/tmp/hostagent.log`。等过 NTS（约 90 秒）确认没有马上退出。
5. 只改这一台的 pin：`setup-test/cloud-<Signer>.json` 的 `nitro_pcrs` 和 `setup_sha256`，`setup-test/cluster.json` 里该台的 `setup` 指到 `setups6/<signer>.setup`，`setup-test/gateway.yml` 里同名字段。然后 `systemctl restart tee-gateway`。另外三台仍 pin 旧 PCR。
6. `signer-admin pin` / `status -signers <Signer>` / `probe -signers <Signer>`。probe 的预期是 `BAD_REQUEST`。
7. 按 [add-key-encrypted-import-runbook.md](add-key-encrypted-import-runbook.md) 把**原份额**密封导入。令单的目标必须是这台的新 `setup_sha256`。从 `identity` 到 `import -sealed` 完成之前，这台不能再重启。
8. 过了重启地板之后，HEALTH `ready`，`validators` 等于密钥数，并且这台重新出签名。然后才动下一台。

若这台其实已经在用 `signer-runner.service`：停、起改成 `sudo systemctl stop/start signer-runner`，文件放 `/opt/signer-runner`，只改 `/etc/signer-runner/parent.env` 的 `SETUP`，`STATE_DIR` 不变。服务在跑时不要把新 EIF 拷进这个目录。

## 5. 收尾

每一台确认在新镜像上出签名之后，删掉该目录 tfvars 里的 `prev_pcrs`，再 `terraform apply`（仍然只许改 key policy）。四台都做完后，旧 EIF 不能再拿到密封密钥。旧 setup 文件留档，不要再拿来启动。

不需要先做 locked update。新 setup 自己列出新 PCR；旧的 format 5 更新（`setup-test/updates/locked-v1-*.signed`）在 format 6 上解不开。
