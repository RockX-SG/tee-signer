# 部署脚本的交付内容

`scripts/deploy/` 下新增 19 个文件，原有 4 个脚本没动，也没有改动任何已跟踪的文件。

| 类别 | 文件 |
|---|---|
| 调度与公共库 | `deploy.sh`、`lib.sh` |
| Python 辅助 | `config.py`（配置校验）、`render.py`（渲染各文件）、`keyrelease.py`（mainnet 的 `key_release_sha256`）、`requirements.txt` |
| 步骤脚本 | `check-os.sh`、`check-build-env.sh`、`check-aws-env.sh`、`build.sh`、`tf-prepare.sh`、`tf-apply.sh`、`gen-certs.sh`、`gen-node-credentials.sh`、`gen-setups.sh`、`install-runner.sh`、`gen-client-configs.sh` |
| 测试 | `selftest.sh`、`selftest-flow.sh` |

用法：`scripts/deploy/deploy.sh -c /abs/config.yml`。找不到配置时会在那里生成一份示例并退出。默认停在 `terraform plan`，加 `--apply` 才会确认后 apply 并继续；每一步都能用 `X.sh -c CONFIG` 单独运行，重复运行会跳过已完成的部分。

配置中的节点信息写在 `nodes` 列表下（每项包含 `node_key`、`region`、`instance_type`、`ami_id`、`subnet_id`、`entry_cidr`、`ssh_cidr`、`mark_bucket`、`mark_min_lock_days`），各节点可独立指定 AWS 区域、机型、子网、网段与 mark 桶。脚本直接使用当前已克隆并切换好分支的源码仓库编译，配置中无需填写 `git_url` / `git_branch`（要求工作区干净，不含未提交或未跟踪文件）。
