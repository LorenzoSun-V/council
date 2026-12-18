# Council

让 Claude Desktop 主线程把开发任务派给 Codex（GPT）或 Antigravity（agy / Gemini）全自动完成，两者自动互审；也可以请它们只读参与方案会审、评审文档、交叉审查。方案见仓库根目录的 `council-plan_v3.2.md`。

```
council/
├── council.sh            所有确定性操作（worktree、加锁、超时、系统沙箱、范围检查、提交、审查、合并、清理）
├── SKILL.md              Claude 主线程的工作规则
├── templates/task.md     任务单模板
├── examples/config.sh    项目配置示例（初始化命令、要复制的文件、agy 额外可写目录）
├── orca/agy-sandboxed    给 Orca 用的 agy 启动脚本（套 council 的系统沙箱）
├── tests/run.sh          测试（tests/mock/ 下是假的 codex、agy、sandbox-exec）
└── README.md
council-worker/
└── SKILL.md              Antigravity 端的执行者规则（无头调用和接力共用）
```

## 安装

只建软链接，不修改 `~/.codex`、`~/.gemini` 下已有的任何配置文件。

```bash
ln -sfn "$PWD/council" ~/.claude/skills/council
```

```bash
mkdir -p ~/.gemini/config/skills && ln -sfn "$PWD/council-worker" ~/.gemini/config/skills/council-worker
```

（在本仓库根目录执行。）安装后：Claude Desktop 新开本地会话即可用 `/council`；agy 被 council 无头调用、或你在 Antigravity 里说“接任务 …”时，都会匹配到 council-worker。

前提：`codex` 已 `codex login`；`agy` 已交互式登录过一次；`git` ≥ 2.31；macOS 自带的 bash 3.2、perl 和 `sandbox-exec`。

装好后在要用的仓库里运行 `bash <council 目录>/council.sh doctor` 自检：逐项核对 git、codex 和 agy 的命令与登录、默认模型是否在 `codex debug models` / `agy models` 列表里（Codex 还核对推理强度）、系统沙箱、两个 skill 链接和项目配置。`✗` 要先处理，`!` 只是提示；`COUNCIL_AGENTS` 里没有的模型出问题只记 `!`。

## 主线程和执行者都可以换模型

| 角色 | 可以是 | 怎么用 |
|---|---|---|
| 主线程（定契约、派活、审查、合并） | Claude Code、Codex、agy | 加载 council skill（`~/.claude/skills/council`、`~/.codex/skills/council`、`~/.gemini/config/skills/council`），每条命令带 `COUNCIL_MAIN=<自己>` |
| 执行者 | `codex`、`claude`、`agy` | 任务单 `agent:` 写哪个，就 `council.sh task <它> <任务>` |
| 审查者 / 会审参与者 | `COUNCIL_AGENTS` 里的模型 | 自动跳过执行者和主线程本人 |

- **主线程不能在 `sandbox-exec` 里运行**：它要在项目上一级目录建 worktree、启动其他模型，而执行者各自要套沙箱，macOS 不允许嵌套。Claude Code 本地会话即可；Codex 当主线程时，运行 `council.sh` 要申请在它自己的沙箱外执行；agy 当主线程时在主仓库里直接运行 `agy`（不经过 Orca 里套了沙箱的启动命令）。
- **没有后台任务机制的主线程**（如 agy、Codex）：`task … --bg` / `review --task … --bg` 立即返回，再用 `council.sh wait <任务>` 等结果。
- **Claude 当执行者**：`claude -p --permission-mode dontAsk`，只放行 Read / Glob / Grep、写代码时的 Edit / Write 和任务单的 `test` 命令、只读 git 命令；`--settings` 关掉 Claude Code 自己的沙箱（外层已有）、打开 `permissions.blockWritesOutsideWorkingDirectories`；去掉 `ANTHROPIC_API_KEY`，用你的订阅登录。依据 Claude Code 官方说明（2026-12-17 读取）：用自己的订阅登录未修改的 Claude Code 无头运行是允许的，和交互使用共用额度。
- 2026-12-17 实测：agy 当主线程，把活派给 Claude，Codex 自动审查，agy 判断无需返工后合并、清理，全程通过。

## agy 的三种模式

| `COUNCIL_AGY_MODE` | 运行方式 | 额度 |
|---|---|---|
| `auto`（默认） | council.sh 在后台调用官方 `agy -p` | 个人订阅 |
| `relay` | 你在 Antigravity 里亲自接任务（`prepare` / `finish`） | 个人订阅 |
| `apikey` | 同 auto，但走 Gemini API；先过防误用检查 | 按 API 计费 |

### 合规边界

依据 [Antigravity FAQ](https://antigravity.google/docs/faq) 和 [附加服务条款](https://antigravity.google/terms) 第 6 条（**2026-11-30 读取**，页面没有更新日期；条款再变时要重新对照）：个人订阅下无头运行未修改的 `agy -p`、被其他 harness 当作子代理调用，都是允许的；禁止在官方运行时之外使用它的凭证、把它当作原始模型代理、共享或转售个人权益。

council 因此：
1. 只调用未修改的官方 `agy` 命令，只用它支持的参数；
2. 不读取、不复制、不转交 agy 的登录凭证，不改 `~/.gemini` 下的任何文件；
3. 给 agy 的提示词始终是“在仓库里完成任务”（写代码、审查改动、评审方案）；
4. 永远不用 `--dangerously-skip-permissions`（安全原因：实测能写到工作区外）。

### 写入边界：外层系统沙箱

实测发现，agy 自己的权限设置限制不住它的写文件工具（全局设置 `allowNonWorkspaceAccess` 打开时能写到磁盘任何位置，`--settings` 覆盖不了），它的 `--sandbox` 起不来时还会自行改为不用沙箱重试。所以 council 用 macOS 的 `sandbox-exec` 把整个 agy 进程包起来：

- 同一套配置也用于 Claude 执行者（多放行 `~/.claude` 和 `~/.claude.json`，单独禁止写 `~/.claude/settings*.json`）。
- 默认禁止一切写入，只放行：写代码时这个任务的 worktree（以及它所在外置卷根目录的 `.TemporaryItems`，原子写入要用）；agy 自己的状态目录 `~/.gemini`；`~/Library/Caches`、`~/Library/Application Support`；系统临时目录；`/dev`；以及 `COUNCIL_AGY_WRITABLE` 里的目录。
- 审查和会审时连 worktree 也不放行。
- 单独禁止写 `~/.gemini/antigravity-cli/settings.json`；禁止读写 `~/.ssh`、`~/.aws`、`~/.gnupg`。
- 每次调用的配置文件保存在日志旁边（`.agy-r<N>.log.sb`），事后可查。
- `sandbox-exec` 不可用时，auto 模式拒绝运行 agy，绝不在没有外层沙箱的情况下调用。

agy 和它运行的命令都能看到环境变量 `COUNCIL_AGY_SANDBOX=1`，项目的测试脚本可以据此调整（见下节）。

### 在 agy 沙箱里跑测试要注意

macOS 不允许嵌套沙箱：在外层沙箱里，任何再调用 `sandbox-exec` 的工具都会失败（`sandbox_apply: Operation not permitted`）。已知会这样做的：
- **SwiftPM** 编译 `Package.swift`：`swift test` / `swift build` 加 `--disable-sandbox`
- **Xcode 包管理和插件**：`xcodebuild … -IDEPackageSupportDisableManifestSandbox=YES -IDEPackageSupportDisablePluginExecutionSandbox=YES`
- **Swift 宏插件**（如 `@Observable`）：`xcodebuild … 'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox'`

另外 `xcodebuild` 默认写 `~/Library/Developer/Xcode/DerivedData`，不在放行范围内，用 `-derivedDataPath .build/DerivedData` 放进 worktree；需要写登录钥匙串的测试在沙箱里会失败，不建议放行钥匙串。

做法：项目里放一个测试脚本，任务单的 `test` 写这个脚本；脚本在 `COUNCIL_AGY_SANDBOX=1` 时才关闭工具链自带的沙箱、跳过钥匙串测试，其余情况（你手动跑、council 复跑、合并前测试）照常全量运行。Swift / Xcode 项目的示例：

```bash
#!/usr/bin/env bash
# Scripts/council-test.sh：任务单里写 `test: Scripts/council-test.sh`
set -euo pipefail
cd "$(dirname "$0")/.."
swift_args=(--package-path Packages/MyKit)
xc_args=(-scheme MyApp -destination 'platform=macOS' -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO)
if [ -n "${COUNCIL_AGY_SANDBOX:-}" ]; then      # 只在 agy 的系统沙箱里放宽工具链自带的沙箱
  swift_args+=(--disable-sandbox --skip 'KeychainTests')
  xc_args+=(-IDEPackageSupportDisableManifestSandbox=YES -IDEPackageSupportDisablePluginExecutionSandbox=YES
            'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox')
fi
swift test "${swift_args[@]}"
xcodebuild "${xc_args[@]}" build-for-testing -quiet
```

每次调用还用 `--settings` 传入（只影响当次进程）：`"enableTerminalSandbox": false`（内层沙箱在外层里起不来），以及 `permissions.allow`：写代码时是任务单的 `test` 命令和 `git status / diff / log / show`，审查和会审时只有这几个 git 命令。其他命令会被 agy 自动拒绝，输出里会提示。

## 与 Orca 一起用（可选）

[Orca](https://orca.dev) 提供多 agent 并排工作的界面。分工是：**council 负责派活和把关，Orca 负责看**。2026-12-17 在 Orca 里实测通过。

**Orca 里的设置**

1. **智能体 → Antigravity → 命令**：填 `council/orca/agy-sandboxed` 的绝对路径，参数照旧。这个脚本把 agy 放进和 council 相同的系统沙箱，写入只放行当前 git 工作区；不在 git 仓库里、工作区是整个 home 目录、或系统沙箱不可用时拒绝启动。终端和聊天两种打开方式都会经过它。
2. **通用 → 工作区文件夹**：默认是 `~/orca/workspaces`；想放在别的磁盘（例如和项目同一块外置盘）就在这里改。
3. **通用 → 来自其他工具的工作树 → 添加文件夹**：填 council 的 worktree 根目录（`<项目上一级目录>/council-worktrees`）并打开开关。council 建的 worktree 就会出现在 Orca 侧边栏里，可以看 diff、开终端；`council.sh clean` 之后 Orca 会自动同步。
4. **权限**：用"替我批准"或手动，不要用默认的 Yolo。对 Codex，"替我批准"用的是 Codex 自己的 `workspace-write` 沙箱；对 Claude 只是自动审批，不是沙箱。
5. **项目**：按项目添加仓库，不要把整个 home 目录加成项目。

**不要在 Orca 里做的事**（会破坏 council 的记录）

- 删除 council 建的 worktree（Orca 会连分支一起删）：清理只用 `council.sh clean`。
- 在 council 的 worktree 里提交或推送：审查之后分支有新提交，council 会拒绝合并。
- 打开"工作区与输入 → 自动清理"里的规则，尤其是"删除已合并的工作区"。
- 安装 Orca 的"编排技能"：它会写入 `~/.claude`、`~/.codex`、`~/.gemini`，派活也绕过 council 的范围检查和合并保证。派活仍然在 Orca 里开一个 Claude 终端，用 council skill 完成。

## 项目配置（可选）

在要使用的仓库里建 `.council/config.sh`（参考 `examples/config.sh`）：

- `COUNCIL_INIT_CMD`：新建 worktree 后运行的初始化命令（如安装依赖）。合并前的临时 worktree 也会运行。
- `COUNCIL_COPY_FILES`：从主仓库复制到 worktree 的文件。只放示例配置或测试配置，**不要复制真实 `.env`**；已被 git 跟踪的文件会被跳过。
- `COUNCIL_AGY_WRITABLE`：agy 测试需要写的额外目录（绝对路径或 `~/` 开头），如 `(~/.npm)`。默认不放行。

复制进来的文件和初始化生成的未忽略文件，不参与范围检查，也不会被提交。

## 环境变量

| 变量 | 作用 | 默认 |
|---|---|---|
| `COUNCIL_AGENTS` | 会审和审查自动调用的模型（自动跳过执行者和主线程） | `codex agy claude` |
| `COUNCIL_MAIN` | 主线程是谁（`claude` / `codex` / `agy`） | 空 |
| `COUNCIL_AGY_MODE` | `auto` / `relay` / `apikey` | `auto` |
| `COUNCIL_TIMEOUT` | 自动调用的超时（秒） | 会审、审查 900；派活、合并测试 1800 |
| `COUNCIL_KILL_GRACE` | 超时后 TERM 到 KILL 的宽限（秒） | 5 |
| `COUNCIL_CODEX_BIN` / `COUNCIL_AGY_BIN` / `COUNCIL_SANDBOX_BIN` | 命令路径 | 自动查找 |
| `COUNCIL_CODEX_CODE_MODEL` / `_EFFORT` | Codex 写代码和审查的模型、推理强度 | `gpt-6.3-astra` / `max` |
| `COUNCIL_CODEX_DESIGN_MODEL` / `_EFFORT` | Codex 方案设计和讨论的模型、推理强度 | `gpt-6.3-astra` / `max` |
| `COUNCIL_AGY_CODE_MODEL` | agy 写代码和审查的模型 | `gemini-4-neon-high` |
| `COUNCIL_CLAUDE_CODE_MODEL` / `COUNCIL_CLAUDE_DESIGN_MODEL` | Claude 写代码和审查 / 会审的模型 | `claude-opus-5-5` |
| `COUNCIL_CLAUDE_EFFORT` | Claude 的推理强度（`--effort`） | `high` |
| `COUNCIL_CLAUDE_SETTINGS` / `COUNCIL_CLAUDE_ARGS` / `COUNCIL_CLAUDE_BIN` | 额外合并进 Claude `--settings` 的 JSON / 额外参数 / 命令路径 | 无 / 无 / 自动查找 |
| `COUNCIL_AGY_DESIGN_MODEL` | agy 方案设计和讨论的模型 | `gemini-4-neon-high` |
| `COUNCIL_AGY_SETTINGS` | 额外合并进 agy `--settings` 的 JSON（`permissions` 里的列表会追加） | 无 |
| `COUNCIL_CODEX_ARGS` / `COUNCIL_AGY_ARGS` | 额外参数 | 无 |
| `COUNCIL_CODEX_NETWORK` | 设为 `1` 时 Codex 派活允许联网 | 关 |
| `COUNCIL_WORKTREE_ROOT` | worktree 根目录 | `<项目上一级目录>/council-worktrees`（和项目在同一块盘上） |
| `COUNCIL_MAX_DIFF_BYTES` | 嵌进审查提示词的 diff 上限 | 200000 |
| `COUNCIL_AGY_AUTH_PATTERN` | apikey 模式下判断日志里用了 API key 认证的 perl 正则 | `(?i)api[ _-]?key` |

默认值跟着各家最新模型走（2026-12-13：Codex 全部用 `gpt-6.3-astra` / `max`，agy 用 `gemini-4-neon-high`）。换默认模型时改 `council.sh` 开头的默认值，同步本表、`SKILL.md` 和 `tests/run.sh`，再跑测试和 `doctor`。模型变量设为空字符串时不传该参数，沿用各 CLI 自己的默认。Codex 模型以 `-c model=… -c model_reasoning_effort=…` 传入，agy 以 `--model` 传入，都只影响当次调用。可用的模型名：`codex debug models`、`agy models`。

## 命令

```text
council.sh task     codex|claude|agy <任务> [--bg]   全自动派活（新任务或返工）；--bg 立即返回
council.sh wait     <任务>                 等后台的 task / review 结束，打印结果
council.sh prepare  agy   <任务>           接力：准备 worktree 和任务副本，打印接任务的话
council.sh finish   <任务>                 收尾：收报告、范围检查、提交（接力，或越界处理后）
council.sh tasks                           列出所有任务及状态
council.sh review   --task <任务> [--bg]   合并前审查任务分支（跳过执行者和主线程）
council.sh merge    <任务> [--into 分支] [--self-reviewed] [--skip-test]
council.sh clean    <任务> [--force]
council.sh review   [--base 分支] [--uncommitted] [--focus 重点] [--out 目录]
council.sh design   <目录>                 方案会审（目录里要有 brief.md）
council.sh design   [<目录>] --doc <文件>  评审现成文档：找问题、提修改建议
council.sh critique <目录>                 挑战 synthesis.md
council.sh doctor                          自检：命令、登录、默认模型、系统沙箱、skill 安装
```

`<任务>` 可以写任务目录路径，也可以只写 id。退出码：0 成功；1 停在需要主线程处理的状态（越界、失败、超时、review-pending、测试失败等）；2 用法错误或被拒绝（格式错误、锁被占用、状态不允许、系统沙箱不可用等）。

- `merge`：在目标分支**最新**提交上的临时 worktree 里应用改动、跑测试，通过后才 squash 并更新目标分支（目标分支被检出时用 `--ff-only` 同步该工作区）。状态为 `reviewed` 时要求任务分支仍是审查时的那个提交；`finished` / `review-pending` 必须显式加 `--self-reviewed`。
- `review --task`：另一个模型不可用时记为 `review-pending`（不算通过）。agy 接力模式下，agy 写好 `.council-task/agy-review-r<N>.md` 后再运行一次 `review --task` 即收回。
- agy 自动派活时，优先收它按 skill 写的 `.council-task/agy-report-r<N>.md`（开头的 id 和轮次要对），否则用它的最终回复作为报告。

## 任务文件

```
<仓库>/.council/tasks/<id>/
  task.md  task.snapshot.md  status.json  feedback-r<N>.md
  <agent>-report-r<N>.md  report-latest.md -> 最新一轮报告
  review-r<N>-<模型>.md  agy-review-prompt-r<N>.md（接力）  agy-review-r<N>.md（接力）
  .<agent>-r<N>.log  .<agent>-r<N>.log.sb（agy 的沙箱配置）  .merge.log  .excluded  .lock/
<项目上一级目录>/council-worktrees/<仓库名>-<hash>/<id>/   worktree，分支 council/<id>
  .council-task/  task.md、feedback、agy 报告（已被 .git/info/exclude 忽略）
```

`feedback-r<N>.md` 是主线程对第 N 轮的返工意见，由第 N+1 轮执行。

## 测试

```bash
bash council/tests/run.sh
```

全部在临时目录里运行（临时 HOME、临时仓库、模拟的 codex / agy / sandbox-exec），不会调用真实 CLI，也不会读写真实的 `~/.codex`、`~/.gemini`。`t_real_sandbox_profile` 用系统自带的 `sandbox-exec` 和 `bash` 验证生成的沙箱配置确实拦得住往外写（不调用 agy）。可以带过滤词只跑部分测试，如 `bash council/tests/run.sh agy merge`。

测试默认在 UTF-8 语言环境下运行（`LC_ALL=en_US.UTF-8`），因为 Orca 和终端启动的进程通常是 UTF-8。这时 macOS 自带的 bash 3.2 会把紧跟中文的变量名读错，例如 `"（$PWD）"` 会报 `PWD…: unbound variable`。所以脚本里变量后面紧跟中文时一律写成 `${PWD}`，`t_vars_before_multibyte_braced` 会检查这一点。想按没有语言设置的环境再跑一遍：`COUNCIL_TEST_LOCALE=C bash council/tests/run.sh`。

## 真实验收（方案第 12 节）

在外置盘上的演示仓库里，由 Claude Desktop 主线程按 SKILL.md 操作：

1. 第一轮：`task codex` → `review --task`（agy 自动审）→ 写 feedback 返工一次 → 再审 → `merge` → `clean`。
2. 第二轮：`task agy` → `review --task`（Codex 审）→ 返工一次 → 再审 → `merge` → `clean`。
3. 每轮核对 `git diff <reviewed_head> <目标分支> -- <scope>` 为空，即**合进去的恰好是最后一轮审过的代码**。
