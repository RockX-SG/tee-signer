# 新增验证人密钥：离线切分 + 加密导入 操作手册

> **适用场景**：已有 4 台 enclave runner 跑 3-of-4 门限签名，现在要**新增一个或多个 validator key**，并全程使用"离线密封"流程——份额明文从离开离线机那一刻起就是密文，U 盘和在线运维机上没有任何明文。
>
> **离线机只去一次**：切分和加密在同一次完成，加密时不需要令单。令单是回到在线机之后才起草和审批的，转发时附上。审批耗时不可控的话用第 6 节的备选流程。

---

## 0. 一分钟原理

```
┌─────────────────┐   U盘①(全是公开文件)    ┌──────────────────┐
│  离线切分机      │ <───────────────────── │  在线运维机        │
│  (无网络·最安全)  │   NAME.identity.json    │  (有网络)          │
│                 │                         │                  │
│  split 切分     │   U盘②(公开文件 + 密文)  │  import-draft     │
│  seal  加密     │ ─────────────────────> │  sign / assemble  │
│  （不需要令单）   │   split.json            │  import -sealed   │
│                 │   NAME.sealed.json      │  （转发时附上令单） │
└─────────────────┘                         └─────────┬──────────┘
                                                       │ TLS 通道（仍是密文）
                                                       ▼
                                              ┌──────────────────┐
                                              │ 4 台 enclave      │
                                              │ runner (AWS)      │
                                              └──────────────────┘
```

- **加密用的算法/格式与原来在线加密完全相同**，只是把加密这一步从在线机**提前到了离线机**；
- runner 每次启动会生成一对一次性导入公私钥（私钥不出 TEE），`identity` 把公钥导出成**公开**文件带到离线机，`seal` 用它加密份额；
- **令单是审批人对"这批份额"的授权**：里面写着每个验证人和这次切分的承诺哈希，所以必须用**这一次切分产生的 `split.json`** 起草。密文本身不绑定令单，runner 是拿到转发来的签名令单、核对通过之后才解密的，所以令单可以在转发时才附上；
- 在线机最后只是把密文**转发**，它自己都解不开。

**这个流程的代价**：审批发生在加密之后。从导出 identity 到转发完成，这台 runner 不能重启，否则导入公钥更换、密文作废，要回离线机重新 seal。

---

## 1. 你需要准备的东西

| # | 物品 | 说明 |
|---|---|---|
| 1 | **离线机** | 无网络的干净机器，关 swap，能挂 tmpfs。原来说明书里的要求都适用 |
| 2 | **在线运维机** | 能访问 4 台 runner，放着 `cluster.json` 和各 signer 的 `cloud.json`、审批人密钥 |
| 3 | **U 盘一个** | 经它的全是公开文件和密文，用普通的就行 |
| 4 | **新的 keystore 文件** | 新验证人密钥的 EIP-2335 keystore（`keystore-*.json`，scrypt 或 pbkdf2） |
| 5 | **keystore 密码文件** | 一行密码，可打印 ASCII，文件权限 0600 |
| 6 | **signer-admin 二进制** | 用**本仓库当前代码**编译（见下），离线机和在线机各放一份。`seal` 不带 `-order` 的流程需要含该改动的版本 |
| 7 | 新 key 的**公钥**（0x…，96 位 hex） | 可选但强烈建议，用于 `-expect` 防呆 |

**编译新版工具**（在线机上）：

```bash
cd tee-signer/signer-admin
go build -o signer-admin ./cmd/signer-admin
# 把 signer-admin 拷到离线机（U盘即可，二进制不保密）
```

**本文用到的占位符**（操作时替换成你的实际值）：

| 占位符 | 含义 |
|---|---|
| `NAME1..NAME4` | `cluster.json` 里 4 个 signer 的名字，**顺序必须与集群原有顺序一致**（share index 1~4 依次对应） |
| `KEYSTORES/` | 只放**新 keystore** 的文件夹 |
| `PASSWORD` | keystore 密码文件路径 |
| `OUT` | 切分输出目录（tmpfs） |
| `M/` | U 盘挂载点 |
| `NEWPUBKEY` | 新 key 公钥 0x…（可选） |

---

## 2. 第一步（在线机）：导出各 runner 的 identity

对 `NAME = NAME1..NAME4` 各导出一份：

```bash
./signer-admin identity -cluster cluster.json -signer NAME -out NAME.identity.json
```

输出会打印 `identity of NAME (verifier aws-nitro) ... import key XXXXXXXX ...; valid until the runner restarts; wrote NAME.identity.json`。

- 此文件**全是公开内容**，拷到 U 盘。（aws-nitro 验证器不需要额外的 key set 文件，根证书已内置。）
- **现导出现用**：identity 文件里带的远程证明证书有效期只有 3 小时，而且可能在你导出之前已经用掉一部分。过了这个时间，离线机 `seal` 会报 `certificate has expired`。遇到就回在线机重新导出，**不需要重启 runner**。
- **从现在起到该 signer 转发完成，这台 runner 不能重启。**

---

## 3. 第二步（离线机，一次完成）：切分 + 加密

> ⚠️ **最容易犯的错**：`KEYSTORES/` 里**只放新 keystore**。如果把老 key 的 keystore 也放进去，它们会被重新切分，而 runner 已经持有老 key，导入时会整批拒绝。

### 3.1 切分

```bash
# 1) 准备 tmpfs 输出目录（必须是新建的空目录）
sudo mkdir -p /tmp/split-out && mount -t tmpfs none /tmp/split-out

# 2) 切分：3 of 4，signer 顺序与集群一致
./signer-admin split \
    -keystores KEYSTORES \
    -password-file PASSWORD \
    -t 3 -n 4 \
    -signers NAME1,NAME2,NAME3,NAME4 \
    [-expect NEWPUBKEY-file] \
    -out /tmp/split-out
```

- `-expect`：一个每行一个 `0x` 公钥的文件，写上 `NEWPUBKEY`，切分就只认这些 key、顺序也固定——建议用；
- 如果你的集群不是 mainnet，加 `-chain hoodi`（或 devnet 等）；
- 命令会自检（份额与承诺比对、3 份恢复原 key），失败会直接报错退出。

### 3.2 加密（不需要令单）

对 `NAME = NAME1..NAME4` 各做一遍：

```bash
./signer-admin seal \
    -identity M/NAME.identity.json \
    -shares   /tmp/split-out/shares/NAME/shares.txt \
    -split    /tmp/split-out/split.json \
    -out      NAME.sealed.json
```

- 命令先**离线验证** identity 文件里的远程证明（镜像 PCR、setup 哈希、公钥绑定），任何对不上直接拒绝；
- 再校验份额确实是 `split.json` 里该 signer 的 share index（拿错 signer 的文件会在这里被拦下）；
- 成功输出里带 `no import order yet`，这是正常的；
- 产物 `NAME.sealed.json` 是**纯密文**，拷回 U 盘。

### 3.3 产物

| 文件 | 性质 | 去向 |
|---|---|---|
| `split.json`、`manifest.json` | 公开 | 拷到 U 盘 → 带到在线机，起草令单要用 |
| `NAME1..4.sealed.json` | 密文 | 拷到 U 盘 → 带到在线机 |
| `shares/NAME1..4/shares.txt` | **机密，永远不离开这台机器** | 留在 tmpfs，全部导入成功后再销毁 |

---

## 4. 第三步（在线机）：起草并审批令单，然后转发

每个 signer 需要一份自己的令单（各自的 share index 不同）。对 `NAME = NAME1..NAME4` 各做一遍：

```bash
# 1) 起草（默认 12 小时有效，可用 -not-after 调整，最长 7 天）
./signer-admin import-draft -cluster cluster.json -signer NAME \
    -split M/split.json -out NAME.import.bin

# 2) 审批人检查并签名（每个审批人各自执行，k 个签名即可，你们是 3-of-4 的审批配置就按实际 k 来）
./signer-admin show NAME.import.bin
./signer-admin sign -key APPROVER.key -expect-sha256 HEX NAME.import.bin   # HEX 来自 show 的输出

# 3) 合成已签名的令单（给足 k 份签名文件）
./signer-admin assemble -out NAME.import.signed NAME.import.bin SIG1 SIG2 ...

# 4) 转发导入
./signer-admin import -cluster cluster.json -signer NAME \
    -order M/NAME.import.signed -commitments M/split.json \
    -sealed M/NAME.sealed.json
```

- **`-split` 和 `-commitments` 用的必须是第 3 步带回的那份 `split.json`。** 令单是从哪份切分文件起草的，就只认那份切分的份额。用错了，工具会在转发前拒绝（`does not name validator`），什么都不发。
- 不带令单密封的文件，转发时 `-order` 和 `-commitments` **必须带**，工具把令单附上再发。
- 转发前工具会先核对令单认领文件里的每个份额，再**当场连一次 runner 比对公钥指纹**。runner 在导出 identity 之后重启过，会直接拒绝并提示重新导出 identity、回离线机重新 seal。
- 成功输出类似：`NAME imported 0x新公钥… share_pubkey … (sealed offline, relayed)` 和 `NAME: relayed N sealed shares`。

---

## 5. 第四步：验证与收尾

```bash
# 每台的持钥数都应加上新 key 的个数（或在上面 import 输出里逐台确认 0x新公钥）
./signer-admin status -cluster cluster.json

# （可选）用任一签名客户端发一个测试签名请求，验证新 key 的 3-of-4 门限可用
```

**收尾**：

1. 离线机：`umount /tmp/split-out` 并删除 `OUT` 目录（明文份额只在这里存在过，至此销毁）；
2. U 盘：上面的文件全是公开/密文，擦不擦都只是卫生问题，但建议清空；
3. 新 key 的存款/注册（deposit）按你原有流程另行完成——本手册只负责让 4 台 runner 安全持有新 key。

---

## 6. 备选流程：先签令单，再去离线机

**适用**：审批耗时不可控。离线机要去两次，但只有"导出 identity → seal → 转发"这一小段要求 runner 不重启。

1. **离线机**：`split`，把 `split.json`（公开）带回在线机；
2. **在线机**：起草、审批、合成 4 份令单（同第 4 步的 1~3），然后导出 identity；
3. **离线机**：`seal` 时带上令单：
   ```bash
   ./signer-admin seal \
       -identity M/NAME.identity.json \
       -shares   OUT/shares/NAME/shares.txt \
       -order    M/NAME.import.signed \
       -split    OUT/split.json \
       -out      NAME.sealed.json
   ```
4. **在线机**：转发（同第 4 步的 4）。

这种密封文件换了令单也能转发：只要新令单与文件里的每个份额一致（比如令单过期后重签），工具会打印一行 `NOTICE` 并照常导入，不需要重新 seal。

---

## 7. 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| `import -sealed` 报 `the import order does not name validator`，并有 `nothing sent` | 令单是从另一份 `split.json` 起草的，和密封文件不是同一次切分 | 用带回的那份 `split.json` 重新 draft → sign → assemble，再转发。**不用重新 seal** |
| `seal` 报 `the import order does not name validator`，并提示 `does not go with` | 备选流程：令单和 `-split` 不是同一次切分 | 同上，令单必须用密封所用的那份 `split.json` 起草 |
| `import -sealed` 报 `sealed without an import order` | 转发时没带 `-order` 和 `-commitments` | 两个参数一起带上（见第 4 步） |
| `import -sealed` 报 `sealed for split` | `-commitments` 给的不是密封时那份 `split.json` | 换成带回的那份。它的 sha256 应等于密封文件里的 `split_sha256` |
| `import -sealed` 打印 `NOTICE … sealed for order …, relayed under order …` | 转发用的令单不是密封时那份，但与每个份额一致（过期后重签，或备选流程换了令单） | 正常提示，不是错误 |
| import 报 order 过期（`not_after`） | 令单过了有效期 | 重新 draft → sign → assemble，再转发即可。**不用重新 seal** |
| `import -sealed` 报 `restarted since the file was sealed` | runner 在导出 identity 之后重启过（升级/崩溃），导入公钥已更换 | 对**该 signer** 重新导出 identity、回离线机重新 seal，再转发。其他 signer 不受影响 |
| `seal` 报 `certificate has expired` | identity 文件里的证明证书过了 3 小时有效期，或离线机时钟不对 | 在线机重新导出 identity（不用重启 runner）；核对离线机时间 |
| `seal` 报 `is an import order for setup …, the identity of NAME is of setup …` | 备选流程：identity 文件和令单不是同一个 signer 的 | 检查 NAME 是否张冠李戴（这是防呆检查，正常拦下） |
| `seal` 报 `user data does not match` 之类验证失败 | identity 文件被篡改或损坏 | 重新导出 identity，换新文件 |
| import 报 `SC_ERR_DUPLICATE` / validator 已持有 | 该 runner 已有这个 key（重复导入） | 无需处理；确认是否已经导入过 |
| 批量导入部分成功部分失败 | 中途某台 runner 拒绝 | 按输出提示对该 signer 单独重试；令单可重复使用直到 `not_after` |

---

## 8. 安全要点（给审查者/领导的核对清单）

- [ ] 切分目录 `KEYSTORES/` 里只有新 keystore，没有老 key 的 keystore
- [ ] `-signers` 顺序与集群原有顺序一致
- [ ] 离线机全程无网络、swap 关闭、输出在 tmpfs
- [ ] 明文份额文件（`shares/*/shares.txt`）从未被拷出离线机
- [ ] U 盘上只出现过：`*.identity.json`（公开，在线 → 离线），`split.json`、`manifest.json`（公开），`*.sealed.json`（密文）。令单只在备选流程里才进离线机
- [ ] 起草令单用的 `split.json` 就是密封所用的那份
- [ ] 每个 signer 的导入输出都确认了新公钥
- [ ] 结束后离线机 tmpfs 已卸载删除

---

*技术细节见 `signer-admin/README.md`（"Splitting existing keys"）与 `docs/encrypted-share-import-proposal.md`（方案汇报稿）。*
