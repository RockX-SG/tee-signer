# tee-signer AWS Nitro 部署实录：从零到验证者在链上签名（Hoodi 测试网）

> 本文记录 2026-11-17 一次完整部署的**全部过程**，包括每一次踩坑和修复。
> 面向第一次接触本项目的读者：所有专有名词在 [名词表](#1-名词表先看这个) 都有解释，遇到不懂的词先回那里查。
>
> **最终结果**：验证者 `0xb8a51d14...94b` 的 attestation 通过
> `lighthouse VC → gateway → EC2 父实例上的 Nitro Enclave（TEE 内签名）→ beacon 节点`
> 成功发布到 Hoodi 测试网链上。

---

## 目录

1. [名词表（先看这个）](#1-名词表先看这个)
2. [系统架构：谁在哪儿，信谁](#2-系统架构谁在哪儿信谁)
3. [本次部署的实际参数清单](#3-本次部署的实际参数清单)
4. [阶段一：构建 enclave 镜像（CHAIN=hoodi）](#4-阶段一构建-enclave-镜像chainhoodi)
5. [阶段二：云资源（Terraform + S3 桶 + 记录写入者凭证）](#5-阶段二云资源terraform--s3-桶--记录写入者凭证)
6. [阶段三：父实例部署（把 enclave 跑起来）](#6-阶段三父实例部署把-enclave-跑起来)
7. [阶段四：客户端验证（attestation 体检）](#7-阶段四客户端验证attestation-体检)
8. [阶段五：导入验证者密钥](#8-阶段五导入验证者密钥)
9. [阶段六：把收益地址改进 locked 配置（治理流程示范）](#9-阶段六把收益地址改进-locked-配置治理流程示范)
10. [阶段七：部署 gateway](#10-阶段七部署-gateway)
11. [阶段八：部署 lighthouse validator client](#11-阶段八部署-lighthouse-validator-client)
12. [阶段九：端到端验证](#12-阶段九端到端验证)
13. [【重点补充】gateway 和 VC 不在一台机器上怎么办](#13重点补充gateway-和-vc-不在一台机器上怎么办)
14. [踩坑全记录（troubleshooting）](#14-踩坑全记录troubleshooting)
15. [日常运维手册](#15-日常运维手册)

---

## 1. 名词表（先看这个）

### 以太坊共识层相关

| 名词 | 解释 |
|---|---|
| **共识层 / beacon 链** | 以太坊的 PoS 层，由验证者投票决定链的走向。本文说的"链"指这一层 |
| **验证者 (validator)** | 存了 32 ETH（或其倍数）保证金、负责出块和投票的参与者。每个验证者有一把 **BLS 密钥对**，公钥即其身份 |
| **BLS 签名** | 一种支持"多把钥匙签名可合并成一个签名"的签名算法，以太坊共识层用它。私钥就是验证者的"命"，丢了被盗都会出事 |
| **attestation（投票）** | 验证者每个 epoch（32 个 slot，约 6.4 分钟）都要投一次票，说"我认为链头是这个"。这是验证者最基本的职责 |
| **slot / epoch** | 时间单位。1 slot = 12 秒（每个 slot 理论上出一个块）；32 个 slot = 1 epoch |
| **出块 (proposal)** | 验证者偶尔（随机）被分配在某个 slot 打包区块，收益远高于投票 |
| **slashing（罚没）** | 验证者作恶（如对同一 slot 投两票"双签"）会被罚掉保证金。**防双重签名是本项目的核心使命** |
| **fee recipient（收益地址）** | 出块时手续费打入的执行层地址，由验证者客户端在签名出块消息时指定。**签名器会检查这个地址是否在白名单里**，防止被人改成攻击者地址 |
| **Hoodi** | 以太坊官方长期测试网之一（替代 Holesky 的定位），用的是测试币。本文整条链路都跑在 Hoodi 上 |
| **beacon 节点 (BN)** | 跟踪共识层链头完整数据的节点。**VC 需要它**来知道"现在该干什么活"；签名器本身不需要 |
| **validator client (VC)** | 验证者客户端：向 BN 查职责（"我这个 slot 要投票吗"），然后用验证者私钥签名后发布。Lighthouse / Teku / Prysm 都是这个 |
| **Web3Signer** | Consensys 出的一个"远程签名器"事实标准 HTTP API。VC 原生支持把签名工作交给一个 Web3Signer URL。**本项目的 gateway 说的就是这门"方言"** |
| **EIP-2335 keystore** | 以太坊标准的 BLS 私钥加密存储格式（`keystore-*.json` + 密码文件） |

### 可信执行环境相关

| 名词 | 解释 |
|---|---|
| **TEE（可信执行环境）** | CPU 里的"保密保险箱"：连宿主机操作系统都看不到里面跑的代码和数据。本项目的签名私钥就放在 TEE 里 |
| **AWS Nitro Enclave** | AWS 的 TEE 产品：在普通 EC2 实例（叫**父实例**）上划出一块隔离内存和 CPU 跑一个"enclave"，没有磁盘、没有网络，一切进出都经过父实例转发 |
| **enclave 镜像 (EIF)** | 放进 enclave 跑的磁盘镜像文件（Enclave Image File），由 nitro-cli 从 Docker 镜像打包而成 |
| **度量值 (PCR0/1/2/3)** | enclave 启动时硬件自动计算的哈希，回答"里面跑的到底是什么代码"。PCR0=整体，PCR1=内核，PCR2=应用镜像，PCR3=父实例的 IAM 角色。**PCR 不可伪造**，是整个信任链的地基 |
| **attestation（远程证明）** | enclave 用 CPU 私钥（AWS 根证书背书）签出一份含 PCR 的文档，外部验证者由此确认"我真的在和一个跑着已知代码的真 enclave 说话，不是中间人" |
| **KMS** | AWS 密钥管理服务。本项目里 enclave 的数据加密密钥（sealing key）由 KMS 发放，且 **KMS key policy 写明"只有 PCR 匹配的 enclave 才能解密"**——连 AWS 账号管理员都拿不到 |
| **sealing（封存）** | 把 enclave 内的数据用它独有的密钥加密后存在父实例磁盘上；换了代码（PCR 变了）或换了 setup 就解不开 |

### 本项目专有

| 名词 | 解释 |
|---|---|
| **runner** | 跑在 enclave 里的那个签名程序（仓库叫 tee-signer，二进制名 `runner-aws`）。它持有验证者密钥、执行 slashing 防护、验证一切来客 |
| **setup** | 一个二进制配置文件，包含：链参数、允许的客户端 CA、KMS key、mark 桶、签名模式、审批人公钥、允许的镜像 PCR 等。它的哈希 **setup_sha256** 是所有客户端 pin 的对象 |
| **mark log（标记日志）** | runner 每次签名都往一个带**法律级不可删除保护**（S3 Object Lock）的桶里写"我签到了哪个高度"。作用：就算父实例磁盘被回滚/克隆，runner 也不会签出低于已记录高度的消息（防回滚双签）。这是克隆攻击的防线 |
| **gateway** | 一个无密钥的翻译层：对 VC 说 Web3Signer 协议，对 runner 说它自己的二进制协议（经 attested mTLS）。多签名器时还负责把"部分签名"合成完整签名 |
| **forwarder** | 父实例上的透明 TCP→vsock 字节转发器。enclave 没有网卡，这是它的"网线" |
| **vsock** | 父实例和 enclave 之间的高速虚拟套接字（不走网络栈） |
| **hostagent** | 父实例上的小助手：保管封存的数据块、把 setup 喂给 enclave、给 runner 传实例角色凭证 |
| **vsock-proxy** | 官方工具，把 enclave 里发往特定外部地址（KMS、时间服务器等）的 TCP 连接代理出去。带白名单，enclave 只能去 setup 里写明的地址 |
| **NTS** | 带认证的 NTP（RFC 8915）：时间服务器的应答带密码学认证，网络上的中间人**伪造不了时间**。enclave 里没有可信时钟（系统时钟由不可信的父实例设置），所以 runner 自己从 4 家独立运营商取时间做仲裁 |
| **appover（审批人）** | setup 里登记的公钥（本次 3 把，需 2 把同意）。**locked 配置的任何修改、密钥导入令单都必须凑够审批人签名**，防止单个管理员作恶 |
| **locked / open 配置组** | setup 参数分两组：locked 组（审批人、收益地址白名单、允许镜像等，改动要审批+时间锁）；open 组（fork 时间表等，改动只要审批） |
| **mTLS（双向 TLS）** | 客户端和服务器**都要**出示证书的 TLS。runner 只接受由 setup 里 pinned CA 签发的客户端证书 |
| **客户端角色** | 证书上的 OID 标记分三种：**signing**（能签名，gateway 用）、**attest-only**（只能查询身份/健康，监控用，有每分钟 4 次新鲜证明的限流）、**admin**（能发配置更新/导入/签退出版消息，离线保管） |
| **单机模式 (single / 1-of-1)** | 一个签名器持有完整密钥。生产推荐 threshold 模式（密钥切成 n 份放多个签名器），本次测试用单机 |
| **entry（网络入口）** | forwarder 监听的 TCP 端口 7100，客户端从这里进来 |

---

## 2. 系统架构：谁在哪儿，信谁

```
┌─ 这台工作机 (EC2, VPC 内) ──────────────────────────────┐
│  lighthouse-vc.service   tee-gateway.service            │
│        │  Web3Signer HTTP        ▲                      │
│        ▼  (127.0.0.1:19000)     │ msg=signed            │
└────────┼────────────────────────┼───────────────────────┘
         │                        │ attested mTLS (PCR+setup pin 校验)
         ▼                        ▼
   beacon 节点(外部)      ┌─ signer 父实例 (EC2 c5a.xlarge) ─────────┐
   141.94.141.36:5052    │  forwarder :7100 ──vsock──▶ ┌──────────┐ │
   (VC 从这查职责)         │  vsock-proxy ×9  ────────▶ │ enclave  │ │
                         │  udprelay       ────────▶ │ (runner) │ │
                         │  hostagent      ◀─vsock─── │ BLS 签名  │ │
                         │                             │ slashing │ │
                         │  /var/lib/signer-runner     │ 防护     │ │
                         │  (封存数据+writer凭证)        └──────────┘ │
                         └───────────┬───────────────────────────────┘
                                     │ PCR 绑定的 KMS 解密 / S3 mark log
                                     ▼
                          KMS key + teesigner-marks-node-1 桶
```

**信任关系一句话版**：除了 enclave 里面的 runner，**其他所有组件（父实例、gateway、VC、BN）都不可信**。runner 靠 PCR 度量 + setup pin + mTLS + 自查 slashing 规则保证：拿到密钥的只有它自己，能签出去的只有不违规的消息。

---

## 3. 本次部署的实际参数清单

（写文档时留档，供复盘和后续变更对照）

| 项 | 值 |
|---|---|
| 区域 | `eu-west-3`（巴黎） |
| 父实例 | `c5a.xlarge`（4 vCPU / 8 GB / x86_64），ID `i-0a89147b937b64522` |
| 父实例 IP | 公网 `15.237.96.40`，**VPC 内 `172.31.7.114`**（客户端一律走这个） |
| KMS key | `arn:aws:kms:eu-west-3:063886237440:key/c533fdf8-69e2-4987-9367-1035ae33f01a`（未锁定，测试用） |
| mark 桶 | `teesigner-marks-node-1`（Object Lock COMPLIANCE / 30 天默认保留） |
| 记录写入者 | IAM user `signer-record-writer-node-1`，access key `AKIAQ5X7KT4ACQEFESLM`（测试后可删） |
| 链 | Hoodi（`genesis_fork_version 0x10000910`，`genesis_validators_root 0x212f13fc...cb5f`） |
| 镜像 | `build/nitro-hoodi/runner-x86_64.eif`（CHAIN=hoodi 构建，含 GTS 根修复） |
| **PCR0** | `f21814e901e3064b8bb58496e26c26a4145e19a6de2a6e718175bcf6d595dad12d5f8ba52a72717b00b6ab21fbc1e3a2` |
| **PCR1** | `0343b056cd8485ca7890ddd833476d78460aed2aa161548e4e26bedf321726696257d623e8805f3f605946b3d8b0c6aa` |
| **PCR2** | `8feaf181a7cb471c2d9125fb5bb0f374cd156f3d80fb8df2fa6864c1b34721a5023b70778e1aea0bbcb0a0115c9a12ea` |
| **setup_sha256** | `5d49aacf57c71195c1351b0b0002f1c1f30e28587638b279d9ac3611cd05056f` ⚠️ 每次重新 encode 都会变，别重复 encode |
| 签名器 | `signer-1`，单机模式（1-of-1），approvers 3 取 2 |
| 验证者 | `0xb8a51d14ae41a7141098323781aa83f4a3df67d848f1622852a0052c628696b08747ae723f80ffeee8b027aefc61994b`（Hoodi index 1412714，active，2048 ETH） |
| 收益地址 | `0x9b108015fe433f173696af3aa0cf7cdb3e104258`（locked v1 更新已生效） |
| beacon | `http://141.94.141.36:5052`（外部，已同步） |
| gateway | `127.0.0.1:19000`（systemd `tee-gateway.service`） |
| VC | lighthouse v8.3.3（systemd `lighthouse-vc.service`，datadir `/var/lib/lighthouse-vc`） |
| 关键文件 | 见下表 |

| 路径 | 内容 |
|---|---|
| `setup-test/signer-1.conf` → `signer-1.setup` | 人类可读 setup → 二进制 setup（**后者是唯一凭证，别再 encode**） |
| `setup-test/cloud.json` | attest-only 客户端连接配置（identity-check / HEALTH 用） |
| `setup-test/cloud-admin.json` | admin 客户端连接配置（signer-admin 工具用） |
| `setup-test/cluster.json` | signer-admin 的集群描述（指向上面两个文件） |
| `setup-test/gateway.yml` | gateway 配置 |
| `build/nitro/test-ca/` | 测试 PKI：root/intermediate/admin CA + 三种角色的客户端证书（叶子 30 天有效期，2026-12-17 到期） |
| `setup-test/approver-[123].key` | 三个测试审批人私钥（**生产必须换真离线密钥**） |
| `/home/ubuntu/signer-stage/` | writer 凭证密文等暂存 |
| `/dev/shm/split-out/` | split 输出（tmpfs，重启即消失；`shares.txt` 导完应删） |

---

## 4. 阶段一：构建 enclave 镜像（CHAIN=hoodi）

### 4.1 为什么必须 `CHAIN=hoodi`（这次最大的概念坑）

**坑**：最初构建的 EIF 是默认的**主网构建**（`runner-aws`），而 setup 是 Hoodi 链的。
runner 里有一条铁律（`governance/runnerchain/chains.go`）：

> 主网构建只接受主网精确的创世参数；非 prod 构建（hoodi/devnet/ci-test）只接受自己那条链。

为什么管这么严？因为 BLS 运算虽然与链无关，但 runner 不是"哑签名器"：
① 它要自己从**类型化消息**算 SSZ 哈希根和 domain（需要链的 fork 时间表、preset）；
② slashing 防护要做 epoch 换算（需要 genesis_time / slot 时长）；
③ **治理强度绑定在构建上**——非 prod 构建把配置更新的时间锁从 48 小时缩到 2 分钟，如果主网构建能跑任意链的 setup，就等于拿主网密钥配测试强度的治理。

**结论**：跑 Hoodi 必须构建 hoodi 专属镜像，PCR 随之全部改变，下游（KMS policy、setup、客户端 pin）全部要跟着换。

### 4.2 构建命令

```sh
cd /home/ubuntu/tee-signer
NITRO_CLI_REUSE=1 CHAIN=hoodi scripts/nitro-eif.sh
# NITRO_CLI_REUSE=1 复用本地已构建的 nitro-cli docker 镜像，省时且离线安全
```

这一条命令内部完成：编译 `runner-aws-hoodi`（及全套工具）→ 打 enclave Docker 镜像 →
**从零构建 EIF 两遍并比对 PCR 一致**（防构建不确定性）→ `eif-check.sh` 独立重算 PCR 复核。

产物在 `build/nitro-hoodi/`：`runner-x86_64.eif`、`build-enclave-x86_64.json`（PCR）、
`inputs-x86_64.txt`、`kms-key-policy-x86_64.json` 等。**记下三个 PCR。**

> 前置条件（本机已就绪）：`make core`（C 签名核心 + blst）、`make nts`（Rust NTS 库）、
> docker、nitro-cli 镜像。首次全新环境见根 README 的 Build 一节。

### 4.3 构建途中遇到的环境坑：git dubious ownership

以 root 运行、仓库属主是 ubuntu 时，`go build` 的 VCS 版本戳会失败
（`error obtaining VCS status: exit status 128`）。修复：

```sh
git config --global --add safe.directory /home/ubuntu/tee-signer
```

---

## 5. 阶段二：云资源（Terraform + S3 桶 + 记录写入者凭证）

### 5.1 Terraform 变量（`platform-aws/deploy/terraform.tfvars`）

关键变量逐个解释：

```hcl
region            = "eu-west-3"        # 必须与 setup 的 sealing_key_release.region 一致
instance_type     = "c5a.xlarge"       # 必须是支持 enclave 的机型；x86_64 配 x86_64 AMI
ami_id            = "ami-..."          # AL2023 x86_64（SSM 参数可查最新）
subnet_id         = "subnet-..."
pcr0/pcr1/pcr2    = "<新构建的三个 PCR>"  # 写进 KMS key policy：只有这个镜像能解密
pcr3              = "<见下>"            # 48 零字节+父实例角色 ARN 的 SHA-384
key_policy_locked = false              # 测试=false；主网必须=true（创建即锁定，永不再改）
mark_bucket       = "teesigner-marks-node-1"  # 需提前在外面建好（版本化+Object Lock）
mark_min_lock_days = 30                # 所有写此桶 setup 的 slashing_log_min_lock_days 最小值
entry_cidrs       = ["172.31.0.0/20"]  # 谁能连 forwarder 7100 端口
entry_port        = 7100
ssh_public_key / ssh_cidrs             # 运维 SSH（建议收敛）
```

- **pcr3 怎么算**：`scripts/kms-policy.sh pcr3 arn:aws:iam::063886237440:role/signer-parent`
  （角色没变就不变；应与线上 KMS policy 里的值核对一致）
- **apply 后预期**：`Plan: 0 to add, 1 to change, 0 to destroy`，唯一变更是
  `aws_kms_key.enclave[0]` 的 policy（换 PCR 条件）。

### 5.2 必修坑：mark 桶缺默认保留期

Terraform 只写桶 **policy**，桶本身的 Object Lock 默认保留要自己设。
runner 启动时会做 lock 自检（`CheckLock`）：必须 COMPLIANCE 模式且保留 ≥
`slashing_log_min_lock_days`（我们 30 天），否则拒绝启动。

```sh
aws s3api put-object-lock-configuration --bucket teesigner-marks-node-1 --region eu-west-3 \
  --object-lock-configuration '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":30}}}'
```

> ⚠️ 方向不可逆：COMPLIANCE 模式下已写对象的保留期只能延长不能缩短。桶是空的时候设最干净。

### 5.3 记录写入者凭证（writer credentials）

**这是干什么的**：runner 要往 mark 桶写"签到了哪"的记录（克隆防线），但父实例不可信、
不能给它写权限。所以 terraform 建了一个专用 IAM user（只能写 `marks/`、`config/` 且必须带保留期），
它的 access key 用 KMS 以 `purpose=record-creds` 上下文加密后放父实例磁盘——
**父实例解不开这个密文**（key policy 只允许 enclave 以 PCR 证明解密），只有 enclave 里的 runner 能拿到明文。

制作命令（全程不落明文、不打印；`jq`/`shred` 需要）：

```sh
umask 077 && mkdir -p ~/signer-stage && cd ~/signer-stage
aws iam create-access-key --user-name signer-record-writer-node-1 --output json > ck.json
jq '{access_key_id: .AccessKey.AccessKeyId, secret_access_key: .AccessKey.SecretAccessKey}' ck.json > creds.json
jq -r .AccessKey.AccessKeyId ck.json > record-writer-access-key-id.txt   # 留档 key id（非机密）
shred -u ck.json
aws kms encrypt --key-id <KMS_KEY_ARN> --encryption-context purpose=record-creds \
  --plaintext fileb://creds.json --query CiphertextBlob --output text | base64 -d > writer-credentials.kms
shred -u creds.json
# 产物 270 字节的 writer-credentials.kms，稍后放到父实例 /var/lib/signer-runner/record/
```

---

## 6. 阶段三：父实例部署（把 enclave 跑起来）

### 6.1 拷贝文件（SSH 到 15.237.96.40）

需要的文件（放 `~/signer/`）：

```
runner-x86_64.eif      ← build/nitro-hoodi/ 的镜像，文件名必须保持（脚本按 uname -m 找）
hostagent / forwarder / udprelay   ← build/x86_64/bin/（与链无关，可复用）
parent-run.sh, allocator.yaml      ← platform-aws/deploy/
signer-1.setup                     ← 新编码的 setup
writer-credentials.kms             ← 上一步产物
```

```sh
ssh ec2-user@15.237.96.40 'mkdir -p ~/signer'
scp build/nitro-hoodi/runner-x86_64.eif build/x86_64/bin/{hostagent,forwarder,udprelay} \
    platform-aws/deploy/{parent-run.sh,allocator.yaml} setup-test/signer-1.setup ec2-user@15.237.96.40:signer/
scp ~/signer-stage/writer-credentials.kms ec2-user@15.237.96.40:signer/
```

### 6.2 装 nitro CLI、加组、放凭证

```sh
sudo dnf install -y aws-nitro-enclaves-cli aws-nitro-enclaves-cli-devel
sudo usermod -aG ne ec2-user        # ne 组才能碰 /dev/nitro_enclaves；下次登录生效！
sudo mkdir -p /var/lib/signer-runner/record
sudo chown -R ec2-user:ec2-user /var/lib/signer-runner
cp ~/signer/writer-credentials.kms /var/lib/signer-runner/record/
chmod 600 /var/lib/signer-runner/record/writer-credentials.kms
```

> **为什么要加 ne 组**：enclave 设备文件只对该组开放读写，不加组 nitro-cli 会失败。
> 组身份在**下一次登录**才生效——所以"装包加组"和"跑 parent-run.sh"必须是两个独立 SSH 会话。

### 6.3 启动

```sh
SETUP=$HOME/signer/signer-1.setup bash $HOME/signer/parent-run.sh
```

脚本自动完成：校验 setup → 写 allocator 配置 → 起 9 个 vsock-proxy（KMS/STS/cloudflare/
mark 桶/4×NTS-KE）→ 起 udprelay（NTP 出口）→ 起 hostagent → `nitro-cli run-enclave` → 起 forwarder。

**验证**：输出的 `Measurements` 三项 PCR 必须**逐字等于**构建时打印的值——
这是"硬件度量的就是我构建的代码"的最终对账。

### 6.4 重启时的坑：CPU_COUNT 必须显式传 2

第一次 enclave 启动后，2 个 vCPU（1、3 号）被划走并从父系统下线，`nproc` 从 4 变 2。
再跑 `parent-run.sh` 时它的默认逻辑会算出 `CPU_COUNT=1` 写进 allocator——
而 **enclave 必须拿完整的物理核（2 个超线程兄弟对）**，allocator 报
`The CPU count is not multiple of 2 (threads per core)` 拒绝启动。

**修复**：重启永远显式 `CPU_COUNT=2 SETUP=... parent-run.sh`，
或者直接装 systemd 服务（见 [15. 日常运维](#15-日常运维手册)）。

---

## 7. 阶段四：客户端验证（attestation 体检）

### 7.1 客户端证书（测试 PKI）

`build/nitro/test-ca/` 是 `scripts/make-test-ca.sh` 生成的一套测试 CA：
setup 的 `allowed_client_ca` pin 的是**根证书**，所以叶子过期只需用**现有中间 CA 密钥重签**，
不用动 setup。三种角色的叶子：

- `client.pem`（signing，gateway 用）——不带 OID 标记
- `attest-client.pem`（attest-only，查询/监控用）——带 ATTEST_ONLY OID
- `admin-client.pem`（admin，治理操作用）——带 ADMIN OID，**且必须是"叶子+admin中间+根"三段链**

**本次踩坑**：默认叶子只有 1 天有效期，过期后 runner 拒绝。
用 `make-test-ca.sh` 里的同款 openssl 命令以现有中间 CA 重签了 30 天（详见踩坑记录 §14.2）。

### 7.2 连接配置与验证工具

`setup-test/cloud.json`（attest 用）：

```json
{
  "address": "tcp:172.31.7.114:7100",      // 必须用 VPC 内私网 IP！见 §14.4
  "client_cert": ".../test-ca/attest-client.pem",
  "client_key":  ".../test-ca/attest-client-key.pem",
  "attestation": {
    "verifier": "aws-nitro",
    "nitro_pcrs": {"0": "<PCR0>", "1": "<PCR1>", "2": "<PCR2>"},
    "setup_sha256": "5d49aacf..."
  },
  "allow_chain_build": "hoodi"             // 非 prod 构建必须显式放行
}
```

验证：

```sh
signer-admin/bin/identity-check -config setup-test/cloud.json -health
```

期望输出：`accepted (aws-nitro)`、`build: hoodi (version 0.1.0+hoodi)`，以及 HEALTH JSON。

**HEALTH 关键字段解读**：

| 字段 | 含义 | 健康值 |
|---|---|---|
| `ready` | runner 就绪 | true |
| `validators` | 已加载的验证者密钥数 | 导入后为 1 |
| `clock_trusted` / `clock_nts.quorum` | NTS 时间仲裁状态 | true；bound < 100ms |
| `image.state` | 当前镜像是否在允许列表 | allowed |
| `setup.setup_hash` | 生效的 setup 哈希 | = 我们 pin 的值 |
| `key_lock` | KMS key policy 是否锁定 | 测试 not_locked；主网必须 locked |
| `record` | mark log 认领状态 | 有 owner、version 递增 |
| `stats.signatures` | 累计签名数 | 随职责增长 |

> **attest-only 限流**：每张 attest-only 证书每分钟 4 次"新鲜"证明（新 nonce 的
> ATTEST/IDENTITY），防观察者耗尽 enclave 里的 NSM 证明设备。`identity-check` 默认开 3
> 条连接各带新 nonce，很容易撞上（`RATE_LIMITED`）——等 60 秒即可，或 `-n 1`。

---

## 8. 阶段五：导入验证者密钥

### 8.1 为什么 1-of-1 也要走 split

三个原因：① 发布版 runner **只有**"密封导入"这一个入口（share 用 HPKE 加密到 runner
每次启动生成、且绑定进 attestation 的导入公钥上，明文从不上网/不落父实例）；
② 导入必须持有 **2/3 审批人签名的令单（order）**，令单承诺 split 产生的公开承诺值
（Feldman commitments），堵住"有证书的人塞自己的钥匙进来"这条路；
③ 工具链对 single/threshold 是同一条路，single 只是 n=1 的退化（1 号 share = 完整密钥）。

### 8.2 实际命令序列

```sh
# 0) staging：split 只认 keystore-*.json 文件名模式
mkdir -p /root/import-stage
cp /root/0xb8a5.../keystore.json /root/import-stage/keystore-hoodi-1.json
cp /root/0xb8a5.../password /root/import-stage/password && chmod 600 /root/import-stage/password

# 1) split（受信 dealer：它见明文密钥。要求 tmpfs 输出、swap 关闭，导完 shred）
rm -rf /dev/shm/split-out
signer-admin/bin/signer-admin split -keystores /root/import-stage \
  -password-file /root/import-stage/password -t 1 -n 1 -signers signer-1 \
  -chain hoodi -out /dev/shm/split-out
# 产出：split.json（公开承诺）、shares/signer-1/shares.txt（=完整密钥，机密）、manifest.json

# 2) 起草导入令单（需要 cluster.json，见下）
signer-admin/bin/signer-admin import-draft -cluster setup-test/cluster.json \
  -signer signer-1 -split /dev/shm/split-out/split.json -out /dev/shm/split-out/import.bin

# 3) 审批人核对并签名（show 打印 order_sha256，两个 approver 各签一次）
signer-admin/bin/signer-admin show /dev/shm/split-out/import.bin
signer-admin/bin/signer-admin sign -key setup-test/approver-1.key \
  -expect-sha256 <order_sha256> -out /dev/shm/split-out/sig1 /dev/shm/split-out/import.bin
signer-admin/bin/signer-admin sign -key setup-test/approver-2.key \
  -expect-sha256 <order_sha256> -out /dev/shm/split-out/sig2 /dev/shm/split-out/import.bin

# 4) 组装
signer-admin/bin/signer-admin assemble -out /dev/shm/split-out/import.signed \
  /dev/shm/split-out/import.bin /dev/shm/split-out/sig1 /dev/shm/split-out/sig2

# 5) 导入（从能连 172.31.7.114:7100 的机器，用 admin 证书）
signer-admin/bin/signer-admin import -cluster setup-test/cluster.json -signer signer-1 \
  -order /dev/shm/split-out/import.signed \
  -shares /dev/shm/split-out/shares/signer-1/shares.txt \
  -commitments /dev/shm/split-out/split.json

# 6) 导完立即删机密（生产纪律；shares.txt 别留）
shred -u /dev/shm/split-out/shares/signer-1/shares.txt
```

`cluster.json` 和 admin 版连接配置：

```json
// setup-test/cluster.json
{"signers": [{"name": "signer-1", "cloud": "cloud-admin.json", "setup": "signer-1.setup"}]}
// setup-test/cloud-admin.json = cloud.json 换成 admin-client.pem/key
```

验证：`identity-check ... -health` 里 `"validators": 1`。

> 令单有 `not_after`（默认约 12 小时，最长 7 天）；导入是幂等的（重复导入报 already held）。

---

## 9. 阶段六：把收益地址改进 locked 配置（治理流程示范）

收益地址是 **locked 组**参数，runner 会拒绝签任何 fee recipient 不在名单里的出块消息。
改它 = 一次完整的配置更新治理流程（也是将来一切 locked 变更的模板）：

```sh
# 1) 更新文件：locked 组要带【整组】当前值（工具自己 diff），改的只是 fee 那行。
#    ⚠️ 必须包含 allowed_image_measurements 行，否则等于把在跑的镜像踢出允许列表，直接被拒
cat > /dev/shm/fee-update.txt <<'EOF'
approvers = 0xcd7a...    # 三个审批人公钥（原样）
approvers = 0xd087...
approvers = 0xde5b...
approvals_needed = 2
change_delay_seconds = 120
allowed_fee_recipients = 0x9b108015fe433f173696af3aa0cf7cdb3e104258   # ← 唯一的变更
builder_gas_limit_min = 30000000
builder_gas_limit_max = 200000000
builder_registration_max_future_seconds = 3600
min_activation_balance = 32 ETH
max_effective_balance = 2048 ETH
withdrawal_credentials = 0x0200...dead
allow_unverified_nonslashable_signing = false
allowed_image_measurements = nitro 0x<PCR0> 0x<PCR1> 0x<PCR2>
EOF

# 2) 起草（-margin 2m 缩短生效等待；hoodi 构建时间锁本来就只有 2 分钟）
signer-admin draft -cluster setup-test/cluster.json -group locked -margin 2m \
  -out /dev/shm/fee-update.bin /dev/shm/fee-update.txt

# 3) show 核对 diff（确认只有 fee 行变了）→ 两个 approver sign → assemble（同 §8.2）

# 4) 推送并等待生效
signer-admin push -cluster setup-test/cluster.json /dev/shm/fee-update.signed
# 输出 "... pending, effective <时间>"（约 2~4 分钟后）

# 5) 确认
signer-admin status -cluster setup-test/cluster.json
# 期望 locked=v1/<新哈希>
```

> 主网构建上同样的操作要等默认 48 小时时间锁——这正是"治理强度绑定构建"的意义。

---

## 10. 阶段七：部署 gateway

### 10.1 构建

```sh
cd gateway && ../scripts/build-core.sh 已就绪时直接:
./scripts/build.sh        # 产出 gateway/bin/gateway（依赖 make core 的静态库）
```

### 10.2 配置 `setup-test/gateway.yml`（逐段解释）

```yaml
listen: 127.0.0.1:19000     # VC 在本机 → 只听回环，无需 TLS（access 默认 local）
chain:
  preset: mainnet           # ⚠️ 这是"规范预设"（SSZ 容器尺寸/每 epoch slot 数），
                            # 不是"主网"！Hoodi 用的就是 mainnet 规模的 preset。
                            # 网络身份由下面两行 + forks 决定
  genesis_fork_version: "0x10000910"          # Hoodi 的创世 fork 版本
  genesis_validators_root: "0x212f13fc...cb5f" # Hoodi 的创世验证者根（链的指纹）
  forks:                     # fork 时间表：算 domain 用；新 fork 前要加行
    - {epoch: 0, version: "0x20000910"}   # Altair
    - {epoch: 0, version: "0x30000910"}   # Bellatrix
    - {epoch: 0, version: "0x40000910"}   # Capella
    - {epoch: 0, version: "0x50000910"}   # Deneb
    - {epoch: 2048, version: "0x60000910"}   # Electra
    - {epoch: 50688, version: "0x70000910"}  # Fulu
signers:
  client_cert: .../test-ca/client.pem    # 【signing 角色】证书（叶子+中间两段）
  client_key:  .../test-ca/client-key.pem
  nodes:
    - name: signer-1
      address: tcp:172.31.7.114:7100     # forwarder，VPC 内私网 IP
      allow_chain_build: hoodi           # 非 prod 构建必须放行
      attestation:
        verifier: aws-nitro
        nitro_pcrs: { "0": "...", "1": "...", "2": "..." }   # pin 当前镜像
        setup_sha256: "5d49aacf..."       # pin 当前 setup
policy:
  fee_recipient_allowlist: ["0x9b108015fe433f173696af3aa0cf7cdb3e104258"]
  # gateway 自己的出块收益白名单（VALIDATOR_REGISTRATION 类消息预检），与 signer 的 locked 名单保持一致
```

### 10.3 systemd 单元（`/etc/systemd/system/tee-gateway.service`）

```ini
[Unit]
Description=tee-signer gateway (Web3Signer API to the Nitro enclave signer)
After=network-online.target
Wants=network-online.target

[Service]
User=root
ExecStart=/home/ubuntu/tee-signer/gateway/bin/gateway -config /home/ubuntu/tee-signer/setup-test/gateway.yml
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

```sh
systemctl daemon-reload && systemctl enable --now tee-gateway
# 验证：
curl -s http://127.0.0.1:19000/upcheck                      # → OK
curl -s http://127.0.0.1:19000/api/v1/eth2/publicKeys       # → ["0xb8a51d14...94b"]
journalctl -u tee-gateway | grep "signer attested"          # → 认证链路 OK
```

---

## 11. 阶段八：部署 lighthouse validator client

### 11.1 安装

```sh
# 从 GitHub releases 取 x86_64-unknown-linux-gnu 包（本次 v8.3.3）
curl -sL https://api.github.com/repos/sigp/lighthouse/releases/latest | ...
tar xzf ... && install -m 755 lighthouse /usr/local/bin/
```

### 11.2 验证者定义（远程签名的挂接点）

`/var/lib/lighthouse-vc/validators/validator_definitions.yml`——**web3signer 配置在这里，
不在命令行参数里**：

```yaml
---
- enabled: true
  voting_public_key: "0xb8a51d14ae41a7141098323781aa83f4a3df67d848f1622852a0052c628696b08747ae723f80ffeee8b027aefc61994b"
  type: web3signer
  url: "http://127.0.0.1:19000"
```

### 11.3 初始化 slashing 库（首次必做，踩过的坑）

lighthouse 的本地 slashing 库**不会自动创建**，首次启动要加一次性参数：

```sh
lighthouse vc --network hoodi --datadir /var/lib/lighthouse-vc \
  --beacon-nodes http://141.94.141.36:5052 \
  --suggested-fee-recipient 0x9b108015fe433f173696af3aa0cf7cdb3e104258 \
  --init-slashing-protection        # ← 只在第一次！之后 systemd 运行不再带它
```

> 本地 slashing 库与 runner 的防护是**叠加**关系：runner 的防护在 TEE 里、以 mark log
> 为准（权威）；VC 本地这份是额外一道。两者都开着没有冲突。

### 11.4 systemd 单元（`/etc/systemd/system/lighthouse-vc.service`）

```ini
[Unit]
Description=Lighthouse validator client (hoodi via tee-signer gateway)
After=network-online.target tee-gateway.service
Wants=network-online.target tee-gateway.service

[Service]
User=root
ExecStart=/usr/local/bin/lighthouse vc --network hoodi \
  --datadir /var/lib/lighthouse-vc \
  --beacon-nodes http://141.94.141.36:5052 \
  --suggested-fee-recipient 0x9b108015fe433f173696af3aa0cf7cdb3e104258
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
```

注意 `After=/Wants= tee-gateway.service`：VC 依赖 gateway，重启时自动按序拉起。

---

## 12. 阶段九：端到端验证

一个 epoch（6.4 分钟）内应看到三层证据：

```sh
# ① gateway：每笔签名一行
journalctl -u tee-gateway | grep msg=signed
# msg=signed type=ATTESTATION signer_call=attestation signer_ms=70.4 ...
# msg=signed type=AGGREGATION_SLOT signer_call=selection_proof signer_ms=8.4 ...

# ② VC：职责发布成功（链上可见）
journalctl -u lighthouse-vc | grep "Successfully published"
# Successfully published attestations count: 1, validator_indices: [1412714], slot: ...

# ③ runner：签名数与水位推进
signer-admin/bin/identity-check -config setup-test/cloud.json -n 1 -health | grep -oE '"signatures":[0-9]+'
```

三处同时对上 = **VC → gateway → TEE → 链** 全链路健康。

---

## 13.【重点补充】gateway 和 VC 不在一台机器上怎么办

本次部署 VC 和 gateway 同机（gateway 听 `127.0.0.1`，明文 HTTP 即可）。
**分机部署时 gateway 必须开 mTLS**，额外要做四件事：

### 13.1 gateway 侧：配置改三处

```yaml
listen: 0.0.0.0:19000        # ① 监听所有接口
access: mtls                 # ② 显式 mTLS（不再是 local）
tls:                         # ③ 新增 tls 段：服务端证书 + 接受哪些客户端
  cert: server.pem           #    服务端证书（SAN 必须包含 VC 用来访问的名字/IP！）
  key: server-key.pem
  client_ca: vc-client-ca.pem   # VC 客户端证书的 CA；或用 client_fingerprints 指纹清单
  # min_version: "1.2"       #    仅 Teku 需要（Teku 对外签器只说 TLS 1.2）
```

> 原则：**绝不用 `unsafe_open_tls` / `unsafe_plain_http` 暴露到网络**——任何能到端口的人
> 都能要签名。虽然 runner 还会拦违规消息，但别把这层防线当日常防线。
> （本 gateway 在 prod 链上直接拒绝这两种模式；hoodi 属非 prod 只警告。）

### 13.2 证书制作（gateway README 的 openssl 配方）

```sh
# 服务端 CA + gateway 证书（SAN 写 VC 访问 gateway 用的地址）
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
  -subj "/CN=gateway server CA" -addext basicConstraints=critical,CA:TRUE \
  -addext keyUsage=critical,keyCertSign -keyout server-ca-key.pem -out server-ca.pem
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=gateway" \
  -keyout server-key.pem -out server.csr
printf 'subjectAltName=DNS:gateway.example,IP:10.0.0.5\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature\n' >server.ext
openssl x509 -req -in server.csr -CA server-ca.pem -CAkey server-ca-key.pem \
  -CAcreateserial -days 365 -extfile server.ext -out server.pem

# 客户端 CA + 每个 VC 一张客户端证书
openssl req -x509 ... -subj "/CN=validator client CA" ... -out client-ca.pem   # 同上套路
openssl req -newkey ec ... -subj "/CN=vc-1" -keyout vc-key.pem -out vc.csr
printf 'extendedKeyUsage=clientAuth\nkeyUsage=critical,digitalSignature\n' >client.ext
openssl x509 -req -in vc.csr -CA client-ca.pem -CAkey client-ca-key.pem -days 365 \
  -extfile client.ext -out vc.pem

# Lighthouse 只认 PKCS#12 格式的客户端身份
openssl pkcs12 -export -in vc.pem -inkey vc-key.pem -name validator-client -out vc.p12 -passout file:vc.p12.pass
```

### 13.3 VC 侧：Lighthouse 的 `validator_definitions.yml` 加证书字段

```yaml
- enabled: true
  voting_public_key: "0x..."
  type: web3signer
  url: "https://gateway.example:19000"          # https + gateway 的名字（要对上 SAN）
  root_certificate_path: /path/server-ca.pem    # 验证 gateway 服务端证书
  client_identity_path: /path/vc.p12            # VC 客户端身份（PKCS#12）
  client_identity_password: "<vc.p12.pass 内容>"
```

### 13.4 网络层：防火墙放行 + 连通性

- gateway 所在机器的安全组/防火墙放行 **TCP 19000**，来源限制为 VC 的 IP；
- VC 所在机器必须能路由到 gateway（跨 VPC 要对等连接/公网+TLS）；
- gateway 必须能路由到 signer 的 forwarder（`172.31.7.114:7100`，VPC 内）。
  **若 gateway 也搬出 VPC**：要么给它开一条到 VPC 的路由（VPN/对等），
  要么把父实例安全组的 `entry_cidrs` 加上 gateway 的出口 IP 并走公网 IP
  （`15.237.96.40:7100`）——注意 forwarder 只转发字节，TLS 在 enclave 里终结，安全不受影响，
  但**私网优先**仍是最佳实践。

### 13.5 Teku 的特别说明

Teku 当 VC 时：gateway 配 `tls.min_version: "1.2"`（Teku 对外部签名器只支持 1.2），
信任库要转成 PKCS#12（keytool）。完整参数见 `gateway/README.md` "Teku" 一节。

---

## 14. 踩坑全记录（troubleshooting）

按时间序，每条都是真实发生的：

### 14.1 主网镜像 ≠ hoodi setup（致命，启动即退）
**现象**：enclave 起来 90 秒后 runner 退出。
**根因**：默认构建是主网版，拒绝 Hoodi setup（见 §4.1）。
**修复**：`CHAIN=hoodi` 重建 → 换 tfvars PCR → 重新 apply → 换 setup 的
`allowed_image_measurements` → 重新 encode（**新 setup_sha256**）→ 所有客户端 pin 更新。

### 14.2 测试客户端证书只有 1 天有效期
**现象**：`identity-check` 报 `client_cert: expired on ...`。
**修复**：用现有中间 CA 密钥按 `make-test-ca.sh` 的原始命令重签三种角色叶子（30 天）。
setup pin 的是根 CA，无需动 setup。

### 14.3 NTS 时钟起不来：Cloudflare 网站换了 CA（环境漂移）

**背景：enclave 为什么需要 NTS。** enclave 没有可信时钟（系统时钟由不可信的父实例设置），
而 runner 的一切判断——客户端证书有效期、epoch 换算、slashing 判定、S3 请求签名——
都依赖真实时间。所以 runner 用 **NTS（带认证的 NTP）** 从 4 家独立运营商
（Cloudflare、Netnod、PTB、time.nl）取时间做仲裁（quorum，误差 >100ms 拒绝签名）。

**背景：鸡生蛋问题与"粗校时"。** 验证 NTS 服务器的 TLS 证书本身需要大致正确的时间，
所以启动时先用三个 HTTPS `Date` 响应头拿粗略时间（KMS、STS、`www.cloudflare.com` 三源取二），
再进入 NTS。

**这个坑的关键：两个 cloudflare 是不同的服务、不同的证书。**

| | 角色 | 当时证书链 | 结果 |
|---|---|---|---|
| `time.cloudflare.com:4460` | 4 个 NTS 时间服务器**之一** | SSL.com（pin 匹配 ✓） | 没轮到它出场 |
| `www.cloudflare.com:443` | 3 个**粗校时**源之一（读网页响应的 Date 头） | **2026 年已换到 GTS Root R4**（pin 池没有） | 验证失败 ✗ |

**现象**：`runner: nts clock: no quorum after 1m30s ... certificate signed by unknown authority`。
**根因链**：粗校时三源取二——KMS ✓、STS（HEAD 被重定向到 `aws.amazon.com`，
vsock-proxy 白名单无此路由，按设计失败）✗、`www.cloudflare.com` ✗
（根池只有 AWS 云根 + SSL.com + ISRG，没有 GTS）→ 凑不够 2/3 → **没有粗略时间**
→ NTS-KE 的 TLS 证书验证无法进行 → 时钟起不来 → runner 90 秒后退出。
注意日志里四个 NTS 服务器全显示 `ke0`（零次密钥交换）不是网络问题——
父实例到 4 台的 TCP 4460 全通，是"没时间就不敢验证书"的连锁。
**修复**（改代码+重建，值得回馈上游）：
- `trusted-time/nts/roots/` 新增 `gts-root-r4.pem`（mozilla 库取，sha256 pin `349dfa40...`）
- `roots.go` 注册哈希 + 新增导出 `CoarseRoots`（**只**给粗校时用，NTS 服务器的集合不动）
- `tee-signer/platforms_nts.go` 的 `coarseClient` 追加 `nts.CoarseRoots`
- 重建镜像 → 又一轮 PCR/setup 连锁更新（§14.1 流程）

### 14.4 连 7100 端口：公网 IP 超时、私网 IP 秒通
**现象**：从 VPC 内另一台机器 telnet 父实例**公网 IP** 的 7100 一直超时（不是拒绝）。
**根因**：VPC 内访问公网 IP 会绕行 IGW，源地址变成调用方的**公网** IP——不在
`entry_cidrs`（`172.31.0.0/20`）里，安全组丢弃。SSH 能通是因为 22 端口对 0.0.0.0/0 开。
**结论**：**VPC 内客户端一律用私网 IP** `172.31.7.114:7100`。

### 14.5 重启 enclave 报 E29 "full CPU cores have not been set"
**根因**：第一次启动后 2 个 vCPU 被划给 enclave 并下线，`nproc` 变 2，
`parent-run.sh` 默认逻辑写下 `cpu_count: 1` → 单数 CPU 不是完整物理核 → allocator 拒绝。
**修复**：重启显式 `CPU_COUNT=2`；根治装 systemd 服务。

### 14.6 修改源码重建时的连环三坑（GTS 根修复实录）

这次为了修 NTS 粗校时改了两处源码（`trusted-time/nts/roots.go`、`tee-signer/platforms_nts.go`），
过程中连环踩了三个坑，值得完整记录：

**坑一：编辑工具的字符串精确匹配。** 第一次编辑 `roots.go` 时按文件开头的注释表格风格
猜了 `//\trootSHA256`（制表符缩进），但目标行实际是 `// rootSHA256`（空格缩进）——
精确匹配失败，编辑被拒绝。教训：**编辑前先读目标行原文，逐字符照抄，不要按"风格"推断**。
（有趣的是 `platforms_nts.go` 那处一次成功，因为那行我是逐字复制的。）

**坑二：后台重建"无声失败"。** 改完源码后台重跑 `nitro-eif.sh`，退出码 1，
但日志只有两行 nitro-cli 镜像信息就结束了——因为脚本内部是
`bash scripts/build-runner.sh "$arch" >/dev/null 2>&1`，**把真正的编译输出全吞了**。
教训：脚本化构建失败时，把它内部调用的子命令**单独在前台重跑**（这里是
`CHAIN=hoodi bash scripts/build-runner.sh x86_64`），错误才会现形。

**坑三（根因）：git dubious ownership。** 前台重跑后真错误浮出：
`error obtaining VCS status: exit status 128`。仓库属主是 `ubuntu`、运行用户是 root，
git 的安全保护拒绝读仓库，`go build` 默认要往二进制里盖 VCS 版本戳于是失败。
诡异的是**第一次构建明明成功过**——排查不必纠结何时变坏，直接修：

```sh
git config --global --add safe.directory /home/ubuntu/tee-signer
```

修完重跑构建即过。**复盘**：三坑是叠层的——如果只看后台日志（坑二）会完全没头绪，
前台化（坑二解法）才暴露根因（坑三）；而坑一提醒改代码前先读原文。

### 14.7 lighthouse slashing 库不会自建
**现象**：`unable to open database file: .../slashing_protection.sqlite` 反复崩溃重启
（strace 证实 open 从不带 O_CREAT——它就是故意的）；手动 touch 空文件也不行（不会建表）。
**修复**：首次启动加 `--init-slashing-protection`（一次即可），之后正常 systemd 运行。

### 14.8 attest-only 角色的限流（不是故障，是设计）

**现象**：`identity-check` 默认跑 3 次，第 1 次 `accepted`，第 2、3 次被拒：

```
RATE_LIMITED: IDENTITY: this attest-only client certificate had 4 fresh
attestations in the last minute, the limit; the next one is possible in 60 s
```

**先弄清三种客户端角色**（runner 按 TLS 证书链上的 OID 判定，角色表就是全部权限）：

| 角色 | 标记 | 能做什么 | 典型使用者 |
|---|---|---|---|
| signing（默认） | 无 OID | `SIGN` 等签名消息 | gateway |
| attest-only | ATTEST_ONLY OID | 仅 `HEALTH`/`PUBLIC_KEYS`/`ATTEST`/`IDENTITY` | 监控、看板、第三方核验者 |
| admin | ADMIN OID + 三段精确链 | 配置更新、导入令单、退出消息 | signer-admin（离线保管） |

**限流规则**（每分钟，"新鲜"= 出现了这张证书上一分钟没回答过的 nonce；
同 nonce 且状态未变 → 返回缓存答案、**不计数**）：

| 对象 | 限额 | 说明 |
|---|---|---|
| 单张 attest-only 证书 | **4**（ATTEST+IDENTITY 合计，连接自身的 IDENTITY 也算） | 我们撞的就是这条 |
| 单张 signing 证书 | 64 | = 签名客户端 16 连接池的 4 倍 |
| 全部 attest-only 合计 | 128 | |
| 全部 signing 合计 | 768 | |

**为什么这么设计**：每答一次新鲜 attestation 都要调 enclave 里的 NSM 硬件设备生成签名
证明文档（ioctl，不便宜）。attest-only 就是发给**不可信外部观察者**的角色——
观察者不该有能力靠刷新鲜证明把 NSM 打满（对 enclave 的资源耗尽面）。
每连接新 nonce 是防重放的核心，所以"多条连接各验证一次"天然消耗额度。

**本次怎么撞上的**：`identity-check` 默认 `-n 3`（3 条连接各带新 nonce 跑 IDENTITY）
+ 紧接着 `-health` 又一次 → 一分钟内 5 次 > 4 次。

**正确姿势**：等 60 秒再用；或 `-n 1`；监控场景用同 nonce 拿缓存答案不耗额度；
需要高频健康检查的，间隔拉开或复用连接。**不要**把它当故障去重启任何组件。

### 14.9 identity-check 的 show 参数形式
`signer-admin show FILE`（位置参数），`sign` 的输出用 `-out`（不是位置参数）。

---

## 15. 日常运维手册

### 15.1 三个服务的日常

| 服务 | 位置 | 命令 |
|---|---|---|
| enclave + 父进程 | 父实例 | 手动重启：`nitro-cli terminate-enclave --all && pkill -x 'vsock-proxy|udprelay|hostagent|forwarder'` 然后 `CPU_COUNT=2 SETUP=... parent-run.sh`；**建议改装 `signer-runner.service` 实现开机自启+自动重启**（文件在 `platform-aws/deploy/`，安装步骤见其 README "Restarts"） |
| gateway | 工作机 | `systemctl status/restart tee-gateway`；日志 `journalctl -u tee-gateway -f` |
| VC | 工作机 | `systemctl status/restart lighthouse-vc`；日志 `journalctl -u lighthouse-vc -f` |

### 15.2 例行检查（建议每天）

```sh
# runner 健康（validators/signatures/时钟）
signer-admin/bin/identity-check -config setup-test/cloud.json -n 1 -health
# 治理状态
signer-admin/bin/signer-admin status -cluster setup-test/cluster.json
# 网关近期签名（有没有 denied/failed）
journalctl -u tee-gateway --since -1h | grep -cE "msg=signed"
journalctl -u tee-gateway --since -1h | grep -E "denied|failed" || echo clean
# 父实例上的退出记录（runner 若退出会留痕）
ssh ec2-user@15.237.96.40 'cat /var/lib/signer-runner/last-exit.txt 2>/dev/null || echo none'
```

### 15.3 证书生命周期（记日历！）

| 证书 | 有效期至 | 续期方式 |
|---|---|---|
| 测试 CA 三种叶子 | **2026-12-17** | 用 `test-ca/` 的中间 CA 密钥重签（§14.2），重启 gateway；runner 端无需任何操作 |
| gateway 客户端证书 | 同上（同一批） | 同上 |
| admin 证书 | 同上 | 治理操作前检查 |

### 15.4 测试结束后的清理清单

- [ ] 删记录写入者 access key：`aws iam delete-access-key --user-name signer-record-writer-node-1 --access-key-id AKIAQ5X7KT4ACQEFESLM`（确认不再跑 signer 后）
- [ ] `shred` 掉 `/dev/shm/split-out`（重启即没）与 `/root/import-stage`（密码文件！）
- [ ] 父实例旧 store 备份 `/var/lib/signer-runner.before-gts-fix` 可删
- [ ] mark 桶里的对象受 30 天 COMPLIANCE 保留**不可删**，等自然过期
- [ ] 若整个下线：`terraform destroy`（KMS key 若曾锁定则不会真删）

### 15.5 上生产前必须重来的事（本配置是测试形态）

1. **KMS key**：`key_policy_locked = true` 从创建即锁定（主网 runner 见未锁定 key 拒绝启动）
2. **测试 PKI / 测试 approver 密钥全部换掉**：approvers 换真实离线密钥（2/3 不同人保管）；
   客户端 CA 用正式流程签发，根离线
3. **阈值模式**：生产应 threshold 多签名器多云部署（如 AWS+Azure+GCP 3 取 2），单机模式只配测试
4. **GTS 根修复**合入上游并沿用（或等上游修复后再基线化）
5. setup 重新编码 → 全部 pin 更新（本次的 PCR/setup_sha256 作废）
6. gateway 对外开 mTLS（§13），不再 local 明文
7. `parent-run.sh` 换成 `signer-runner.service`（开机自启、崩溃退避重启）

---

*文档生成于 2026-11-17，对应仓库 commit `d0c543c` + 本地 GTS 根修复（未提交）。*
