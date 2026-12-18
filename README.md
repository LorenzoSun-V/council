# Council

让 **Claude Code** 作为主线程，把开发任务派给 **Codex**（GPT）和 **Antigravity agy**（Gemini）在独立的 git worktree 里全自动完成，两者自动交叉审查，测试通过后才合并；也可以请它们只读参与方案会审、评审文档。可选地和 [Orca](https://orca.dev) 结合，用它的界面查看多个 agent 的进度。

*English summary: a Claude Code skill that dispatches coding tasks to the Codex and Antigravity (agy) CLIs in isolated git worktrees, cross-reviews each result with the other model, enforces scope/contract checks, and squash-merges only after tests pass on the latest base. agy runs inside a macOS `sandbox-exec` profile that only allows writes to its worktree. Optional Orca integration. macOS only.*

```
council/            Claude Code 端 skill：SKILL.md + council.sh（所有确定性操作）
  orca/agy-sandboxed  给 Orca 用的 agy 启动脚本（套同一个系统沙箱）
  README.md           详细说明：命令、配置、沙箱规则、注意事项
  tests/              测试（模拟 CLI，另有用真实 sandbox-exec 的边界测试）
council-worker/     Antigravity 端 skill：agy 被派活、审查、会审时遵守的规则
council-plan_v3.2.md  设计方案（含实测记录）
```

## 运行条件

| 必需 | 说明 |
|---|---|
| macOS | agy 的写入边界依赖系统自带的 `sandbox-exec`；Linux / Windows 不支持自动调用 agy |
| git ≥ 2.31、bash、perl | macOS 自带的即可 |
| [Claude Code](https://claude.com/claude-code) | 主线程。Claude Desktop 的 Code 标签页（本地会话）或终端里的 `claude` 都可以 |
| [Codex CLI](https://github.com/openai/codex) | 已 `codex login` |

| 可选 | 说明 |
|---|---|
| Antigravity CLI `agy` | 已交互式登录过一次。没有 agy 也能用：设 `COUNCIL_AGENTS=codex`，只用 Codex |
| [Orca](https://orca.dev) | 多 agent 界面，见下文"和 Orca 结合" |

## 单独使用

### 安装

```bash
git clone https://github.com/LorenzoSun-V/council.git
```

```bash
cd council && mkdir -p ~/.claude/skills && ln -sfn "$PWD/council" ~/.claude/skills/council
```

用 agy 的话再装 Antigravity 端的 skill：

```bash
mkdir -p ~/.gemini/config/skills && ln -sfn "$PWD/council-worker" ~/.gemini/config/skills/council-worker
```

只建软链接，不改 `~/.claude`、`~/.codex`、`~/.gemini` 下的任何配置文件。仓库放在哪里都可以，以后 `git pull` 就是更新。

### 自检

在任意一个 git 仓库里运行：

```bash
bash ~/.claude/skills/council/council.sh doctor
```

它检查 git 版本、codex 和 agy 的登录与默认模型、系统沙箱、两个 skill 的软链接。有 ✗ 的项按提示处理。

默认模型是作者的选择（Codex 用最新的 GPT，agy 用 `gemini-4-neon-high`），你的账号里没有时 doctor 会报出来，用环境变量换成你有的：`COUNCIL_CODEX_CODE_MODEL`、`COUNCIL_CODEX_DESIGN_MODEL`、`COUNCIL_AGY_CODE_MODEL`、`COUNCIL_AGY_DESIGN_MODEL`（设为空字符串则沿用各 CLI 自己的默认）。可用的模型名：`codex debug models`、`agy models`。

### 使用

新开一个 Claude Code 会话（skill 在会话开始时加载），在你的项目里直接说：

| 你说 | 发生什么 |
|---|---|
| "这个功能先会审一下" | Codex 和 agy 各自独立出方案，Claude 汇总共识和分歧 |
| "评审一下 docs/xxx.md" | 两个模型各自给文档挑问题、提修改建议 |
| "把这个派给 Codex" / "让 agy 做" | Claude 写任务单，执行者在独立 worktree 里完成，另一个模型自动审查 |
| "退回去改" | Claude 写返工意见，开下一轮 |
| "合并吧" | 在最新的目标分支上跑测试，通过才 squash 合并，然后清理 |
| "现在有哪些任务" | 列出所有任务和状态 |

项目必须是至少有一个提交的 git 仓库。worktree 默认建在"项目上一级目录/council-worktrees/"，可用 `COUNCIL_WORKTREE_ROOT` 改。命令、配置、沙箱规则、注意事项见 [council/README.md](council/README.md)。

## 和 Orca 结合

分工：**council 负责派活和把关，Orca 负责看**。在 Orca 里开一个 Claude 终端，照常说"派给 Codex"；council 建的 worktree 会出现在 Orca 侧边栏，可以看 diff、开终端。

先完成上面的"单独使用"安装，然后在 Orca 里改这几项（Orca 没有修改这些设置的命令行，要在界面里改）：

1. **设置 → 智能体 → Antigravity → 命令**：填 `council/orca/agy-sandboxed` 的**绝对路径**（例如 `~/.claude/skills/council/orca/agy-sandboxed` 展开后的路径），参数照旧。这样 Orca 启动 agy 时（终端和聊天两种方式都会）先套上 council 的系统沙箱，写入只放行当前 git 工作区。
2. **设置 → 通用 → 来自其他工具的工作树 → 添加文件夹**：填 council 的 worktree 根目录，也就是你项目的上一级目录加 `/council-worktrees`（项目分散在几个目录下就每个都加），并打开开关。
3. **设置 → 智能体 → 权限**：用"替我批准"或手动，**不要用默认的 Yolo**（它会给各 agent 加跳过权限的参数）。
4. **项目**：按项目添加仓库，不要把整个 home 目录加成项目（agy 启动脚本会拒绝在 home 目录里启动）。
5. 可选：**设置 → 通用 → 工作区文件夹**，改到你希望 Orca 自己的工作区放的位置（默认 `~/orca/workspaces`）。

**不要在 Orca 里做的事**（会破坏 council 的记录）：删除 council 建的 worktree（Orca 会连分支一起删，清理用 `council.sh clean`）；在 council 的 worktree 里提交或推送；打开"工作区与输入 → 自动清理"里的规则；安装 Orca 的"编排技能"（它写入各 agent 的配置目录，派活也绕过 council 的检查）。

## 给 agent 的安装清单

如果你是被要求安装这个 skill 的 agent，按顺序做，每一步做完再进行下一步：

1. 确认运行在 macOS 上（`uname` 为 `Darwin`），并且 `git --version` ≥ 2.31、`codex --version` 能运行。不满足就停下告诉用户。
2. 问用户仓库要克隆到哪里；用户的项目有固定的磁盘或目录习惯时照着放。克隆后**先征得用户同意**，再建 `~/.claude/skills/council` 的软链接；用户要用 agy 时，同样征得同意后建 `~/.gemini/config/skills/council-worker` 的软链接。目标位置已经存在时停下问用户，不要覆盖。
3. 在一个 git 仓库里运行 `bash ~/.claude/skills/council/council.sh doctor`，把结果原样告诉用户。没登录的 CLI 让用户自己登录（`codex login`、交互式运行一次 `agy`），不要代为输入任何凭证。
4. 可选：运行 `bash <克隆目录>/council/tests/run.sh` 验证（只在临时目录里运行，不调用真实的 codex / agy）。
5. 用户要和 Orca 结合时，把上面"和 Orca 结合"的 5 项设置列给用户，由用户在 Orca 界面里修改，或者在用户明确同意后代为操作。`agy-sandboxed` 的路径用克隆目录下 `council/orca/agy-sandboxed` 的绝对路径。
6. 告诉用户：需要**新开**一个 Claude Code 会话，skill 才会加载。

不要做的事：不要修改 `~/.codex`、`~/.gemini`、`~/.claude` 下已有的配置文件；不要给任何 CLI 加 `--dangerously-*` 之类跳过权限的参数；不要安装 Orca 的编排技能。

## 安全与条款

- agy 的写入边界由外层 `sandbox-exec` 保证：实测 agy 自己的权限设置管不住它的写文件工具。系统沙箱不可用时，council 拒绝自动运行 agy。
- 用个人订阅无头调用未修改的官方 `agy -p`、被其他工具当作子代理调用，依据的是 Antigravity [FAQ](https://antigravity.google/docs/faq) 和[附加条款](https://antigravity.google/terms)（2026-11-30 读取）。条款可能变化，使用前请自行核对；council 不读取、不转交 agy 的登录凭证。
- 永远不用 `--dangerously-skip-permissions`、`--dangerously-bypass-approvals-and-sandbox`。

## 许可证

[MIT](LICENSE)
