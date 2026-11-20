# Council

让 Claude Desktop 主线程把开发任务派给 Codex（GPT）或 Antigravity（agy / Gemini），或请它们只读参与会审和审查。方案见仓库根目录的 `council-plan_v3.1.md`。

```
council/
├── council.sh            所有确定性操作（worktree、加锁、超时、范围检查、提交、审查、合并、清理）
├── SKILL.md              Claude 主线程的工作规则
├── templates/task.md     任务单模板
├── examples/config.sh    项目配置示例（初始化命令、要复制的文件）
├── tests/run.sh          模拟 CLI 测试（tests/mock/ 下是假的 codex 和 agy）
└── README.md
council-worker/
└── SKILL.md              Antigravity 端的接力规则
```

## 安装

只建软链接，不修改 `~/.codex`、`~/.gemini` 下已有的任何配置文件。

```bash
ln -sfn "$PWD/council" ~/.claude/skills/council
```

```bash
mkdir -p ~/.gemini/config/skills && ln -sfn "$PWD/council-worker" ~/.gemini/config/skills/council-worker
```

（在本仓库根目录执行。）安装后：Claude Desktop 新开本地会话即可用 `/council`；Antigravity 重启后，说“接任务 …”会匹配到 council-worker。

前提：`codex` 已 `codex login`；`git` ≥ 2.31；macOS 自带的 bash 3.2 和 perl 即可。

## 项目配置（可选）

在要使用的仓库里建 `.council/config.sh`（参考 `examples/config.sh`）：

- `COUNCIL_INIT_CMD`：新建 worktree 后运行的初始化命令（如安装依赖）。合并前的临时 worktree 也会运行。
- `COUNCIL_COPY_FILES`：从主仓库复制到 worktree 的文件。只放示例配置或测试配置，**不要复制真实 `.env`**；已被 git 跟踪的文件会被跳过。

复制进来的文件和初始化生成的未忽略文件，不参与范围检查，也不会被提交。

## 环境变量

| 变量 | 作用 | 默认 |
|---|---|---|
| `COUNCIL_AGENTS` | 会审和审查自动调用的模型（`codex`、`agy`） | `codex` |
| `COUNCIL_AGY_MODE` | `relay`（接力）/ `apikey` | `relay` |
| `COUNCIL_TIMEOUT` | 自动调用的超时（秒） | 会审、审查 900；派活、合并测试 1800 |
| `COUNCIL_KILL_GRACE` | 超时后 TERM 到 KILL 的宽限（秒） | 5 |
| `COUNCIL_CODEX_BIN` / `COUNCIL_AGY_BIN` | 命令路径 | 自动查找 |
| `COUNCIL_CODEX_CODE_MODEL` / `COUNCIL_CODEX_CODE_EFFORT` | 写代码和审查（`task`、`review`）用的 Codex 模型和推理强度 | `gpt-6.2-sol` / `max` |
| `COUNCIL_CODEX_DESIGN_MODEL` / `COUNCIL_CODEX_DESIGN_EFFORT` | 方案设计和讨论（`design`、`critique`）用的模型和推理强度 | `gpt-6.2-astra` / `max` |
| `COUNCIL_CODEX_ARGS` / `COUNCIL_AGY_ARGS` | 额外参数，追加在模型参数之后 | 无 |
| `COUNCIL_CODEX_NETWORK` | 设为 `1` 时 Codex 派活允许联网 | 关 |
| `COUNCIL_WORKTREE_ROOT` | worktree 根目录 | `<项目上一级目录>/council-worktrees`（和项目在同一块盘上） |
| `COUNCIL_MAX_DIFF_BYTES` | 嵌进审查提示词的 diff 上限 | 200000 |
| `COUNCIL_AGY_SETTINGS` | API key 模式只读调用时传给 `agy --settings` 的 JSON | `{"modelProvider":"gemini"}` |
| `COUNCIL_AGY_WRITE_SETTINGS` | API key 模式派活时的 `--settings`，`{{WORKTREE}}` 替换为 worktree 真实路径 | 见下方“待核对” |
| `COUNCIL_AGY_AUTH_PATTERN` | 判断日志里用了 API key 认证的 perl 正则 | `(?i)api[ _-]?key` |

模型参数以 `-c model="…" -c model_reasoning_effort="…"` 传给 codex，只影响当次调用，不改 `~/.codex/config.toml`。把某个模型或强度变量设为空字符串（如 `COUNCIL_CODEX_DESIGN_MODEL=`），就不传这一项，沿用 config.toml 的默认值。本机可用的模型名可以用 `codex debug models` 查。

## 命令

```text
council.sh task     codex <任务>           Codex 全自动派活（新任务或返工）
council.sh task     agy   <任务>           仅 COUNCIL_AGY_MODE=apikey
council.sh prepare  agy   <任务>           接力：准备 worktree 和任务副本，打印接任务的话
council.sh finish   <任务>                 收尾：收报告、范围检查、提交
council.sh tasks                           列出所有任务及状态
council.sh review   --task <任务>          合并前审查任务分支（跳过执行者）
council.sh merge    <任务> [--into 分支] [--self-reviewed] [--skip-test]
council.sh clean    <任务> [--force]
council.sh review   [--base 分支] [--uncommitted] [--focus 重点] [--out 目录]
council.sh design   <目录>                 方案会审（目录里要有 brief.md）
council.sh design   [<目录>] --doc <文件>  评审现成文档：找问题、提修改建议
council.sh critique <目录>                 挑战 synthesis.md
```

`<任务>` 可以写任务目录路径，也可以只写 id。退出码：0 成功；1 停在需要主线程处理的状态（越界、失败、超时、review-pending、测试失败等）；2 用法错误或被拒绝（格式错误、锁被占用、状态不允许等）。

相对方案第 6 节的补充：

- `merge` 是第 5.5 节合并流程的脚本化：在目标分支**最新**提交上的临时 worktree 里应用改动、跑测试，通过后才 squash 并更新目标分支（目标分支被检出时用 `--ff-only` 同步该工作区）。状态为 `reviewed` 时要求任务分支仍是审查时的那个提交；`finished` / `review-pending` 必须显式加 `--self-reviewed`。
- `design --doc`：评审一份现成文档，文档快照存为目录里的 `.document.md`，`critique` 同样适用。
- `review --task` 返回 `review-pending` 后，agy 写好 `.council-task/agy-review-r<N>.md`，再运行一次 `review --task` 即收回并记为 `reviewed`。

## 任务文件

```
<仓库>/.council/tasks/<id>/
  task.md  task.snapshot.md  status.json  feedback-r<N>.md
  <agent>-report-r<N>.md  report-latest.md -> 最新一轮报告
  review-r<N>-<模型>.md  agy-review-prompt-r<N>.md  agy-review-r<N>.md
  .<agent>-r<N>.log  .merge.log  .excluded  .lock/
<项目上一级目录>/council-worktrees/<仓库名>-<hash>/<id>/   worktree，分支 council/<id>
  .council-task/  task.md、feedback、agy 报告（已被 .git/info/exclude 忽略）
```

`feedback-r<N>.md` 是主线程对第 N 轮的返工意见，由第 N+1 轮执行。

## 测试

```bash
bash council/tests/run.sh
```

全部在临时目录里运行（临时 HOME、临时仓库、模拟的 codex / agy），不会调用真实 CLI，也不会读写真实的 `~/.codex`、`~/.gemini`。可以带过滤词只跑部分测试，如 `bash council/tests/run.sh scope merge`。

覆盖第 12 节：加锁（含残留锁接管、真并发）；worktree 新建与复用；任务副本；返工轮次；范围检查（新增、删除、重命名两侧、未跟踪、新目录内文件、中文和带空格路径、前缀误匹配、契约在范围内）；越界暂停与重新收尾；无改动；排除复制文件和初始化产物；超时杀进程组；`tasks` 找回；`prepare`/`finish` 全流程；`clean` 的保护；API key 模式防误用检查；以及必须通过的四个场景。

## 首轮真实验收（第 12 节）

在一个真实的小项目里，由 Claude Desktop 主线程按 SKILL.md 操作：

1. 写任务单 `.council/tasks/<id>/task.md`（一个小修复，带 `test`）。
2. `council.sh task codex <id>`（后台）→ `finished`，读报告、看 diff。
3. 写 `feedback-r1.md` 退回一次 → 再 `task codex <id>` → 第 2 轮 `finished`。
4. `council.sh review --task <id>`：执行者是 Codex、agy 为接力模式时会得到 `review-pending`；由 Claude 主线程自审（或交给 agy 审）。
5. `council.sh merge <id> --self-reviewed`（若第 4 步已 `reviewed` 则不加）→ `merged`。
6. 核对：`git diff <reviewed_head> <目标分支> -- <scope>` 为空，即**合进去的恰好是第二轮审过的代码**；`status.json` 里 `head`、`reviewed_head`、`squash` 一致可查。
7. `council.sh clean <id>`。

## 待核对（第二轮验收前）

API key 模式（`COUNCIL_AGY_MODE=apikey`）的两处细节本机文档里查不到，已做成可配置项，第二轮验收时需用真实 agy 确认：

- 派活时授予 worktree 写权限的 `--settings` 键名。默认值 `{"modelProvider":"gemini","permissions":{"allow":["write_file({{WORKTREE}}/)"]}}` 是按第 11 节实测的授权语法推测的；如果 agy 不认，改 `COUNCIL_AGY_WRITE_SETTINGS`。
- 日志里 API key 认证的实际措辞；默认正则 `(?i)api[ _-]?key`，不匹配时调用会被判为失败（宁可失败也不回落到个人账号）。
