# Council 多模型协作方案 v3.2

> 目标：继续用 Claude Desktop 的主线程、子线程开发方式，让主线程能把活派给 Claude、Codex（GPT）、Antigravity（Gemini），或者请它们审查。只用官方 harness 和官方 CLI，不经过任何第三方网关，不做条款不允许的自动化。
>
> 状态：v3.2，已实现并通过真实验收（第 11.3 节）。相对 v3.1 的改动见第 13 节。主要变化：Antigravity 条款更新后，agy 可以用个人订阅全自动运行，Codex 和 agy 改为自动互审。

---

## 1. 总体结构

```
你 ── Claude Desktop（Code 标签页 · 本地会话 · Claude 订阅）
        │
        │  主线程：定契约 → 写任务单 → 派活 → 审查 → 合并 → 汇报
        │
        ├─ Claude 子线程  原生子 agent + 原生 worktree 隔离                     全自动
        ├─ Codex 子线程   本机 codex（ChatGPT 订阅），council worktree          全自动
        └─ agy 子线程     官方 agy CLI（Antigravity 个人订阅），council worktree  全自动（默认）/ 接力（可选）
```

三种子线程的分工：

| 角色 | 工具 | 职责 |
|---|---|---|
| 架构师、项目经理 | Claude Desktop 主线程 | 定契约、拆任务、审查、唯一合并者 |
| 执行者 | Claude 子 agent / Codex / agy | 在各自的 worktree 里按任务单写代码、跑测试、写报告 |
| 审查者 | Codex 和 agy 互审：谁写的代码，就由另一个审 | 交叉审查别人写的代码 |

不能做到的：主线程本身换成 GPT 或 Gemini。

---

## 2. 交付物：要写哪些东西

| # | 文件 | 类型 | 作用 | 规模估计 |
|---|---|---|---|---|
| 1 | `council/council.sh` | **代码**（bash + 少量 perl） | 所有确定性操作：建 worktree、加锁、派 Codex / agy、超时、范围检查、提交、状态记录、审查、合并、清理 | 约 1300 行（v3.1 实现约 1200 行，auto 模式约 +80 行） |
| 2 | `council/SKILL.md` | 提示词 | Claude 主线程的工作规则：何时派、派给谁、怎么写任务单、怎么审查合并、合规边界 | 约 160 行 |
| 3 | `council/templates/task.md` | 模板 | 任务单格式（含机器可读头部） | 约 30 行 |
| 4 | `council-worker/SKILL.md` | 提示词 | Antigravity 端的规则：接力和无头调用两种情况下怎么接任务、写代码、写报告、审查、会审 | 约 80 行 |
| 5 | `council/examples/config.sh` | 示例配置 | worktree 初始化命令、要复制的测试配置 | 约 20 行 |
| 6 | `council/tests/` | 测试 | 用模拟 CLI 覆盖全部流程 | 约 700 行 |
| 7 | `council/README.md` | 文档 | 安装、配置、首轮冒烟测试步骤、合规边界 | — |

为什么核心是脚本，不只是 skill：worktree、加锁、超时杀进程、范围检查、提交、合并这些操作必须每次都一模一样，交给模型临场执行容易出错，也难以排查。skill 只负责"判断和流程"，"动手"全部交给脚本。

---

## 3. 三种子线程的运行方式

### 3.1 调用参数

| 子线程 | 写代码 | 只读（会审、审查） |
|---|---|---|
| Claude | 原生子 agent，指定 worktree 隔离 | 原生子 agent |
| Codex | `codex exec -s workspace-write -C <worktree> -o <报告> -`，prompt 走 stdin | `codex exec -s read-only` / `codex exec review` |
| agy（auto / apikey） | `cd <worktree> && sandbox-exec -f <写入白名单> agy -p <prompt> --settings '<关内层沙箱 + 允许的命令>'` | 同左，写入白名单里不含 worktree |
| agy（relay） | 你在官方客户端里交互运行（第 5.2 节） | 同左 |

- Codex 按用途选模型：写代码和审查用 `gpt-6.2-sol`，方案设计和讨论用 `gpt-6.2-astra`，推理强度都是 `max`（第 9 节）。
- agy 的写入边界**由外层的 macOS 系统沙箱保证，不靠 agy 自己的权限设置**。第 11.2 节实测：在你的全局设置下，agy 的写文件工具能写到磁盘任何位置，`--settings` 覆盖不了；agy 的 `--sandbox` 失败时会自行改为不用沙箱重试。外层沙箱只放行 worktree、agy 自己的状态目录（不含 `settings.json`）和临时目录，写文件工具、shell、脚本往外写都会被系统拒绝。
- `--settings` 每次传入：`"enableTerminalSandbox": false`（内层沙箱在外层沙箱里起不来，只会反复重试）和 `permissions.allow` 里的命令（任务单的 `test` 命令，以及 `git status`、`git diff` 等只读命令）。实测 `--settings` 里的 `permissions` 规则对当次调用生效。

### 3.2 权限与边界

| | 文件 | 命令 | 网络 |
|---|---|---|---|
| Codex 写代码 | 只能写 worktree | 能执行 | 默认不能 |
| Codex 只读 | 不能写 | 能执行不写盘的命令（如 `git diff`） | 不能 |
| agy 无头写代码，外层系统沙箱（auto / apikey） | 只能写 worktree（已测：写文件工具、shell、python 往外写都被拒） | 能执行 `permissions.allow` 里的命令，写不出 worktree（已测） | 能 |
| agy 无头只读，外层系统沙箱 | 不能写仓库 | 只读命令 | 能 |
| agy 交互运行（relay） | 由 Antigravity 自身权限设置管理，你可以实时看到并批准 | 同左 | 同左 |

外层系统沙箱的规则（`sandbox-exec` 配置，由 council.sh 每次生成）：
- 默认禁止一切写入；只放行 worktree（写代码时）、`~/.gemini`（agy 的状态和对话记录）、`~/Library/Caches`、`~/Library/Application Support`、系统临时目录和 `/dev`。
- 单独禁止写 `~/.gemini/antigravity-cli/settings.json`，保证 agy 改不了自己的全局设置。
- 禁止读取 `~/.ssh` 和主仓库以外的 `.env` 等敏感文件（实现时补测）。其余位置可读，这和 Codex 的只读沙箱一致。
- `sandbox-exec` 是 macOS 自带的工具，苹果已标为不推荐使用，但在当前系统上实测可用。哪天系统不再支持时，auto 模式写代码要停用，退回接力模式。

永远不用：
- agy `--dangerously-skip-permissions`：**安全原因**，第 11 节实测它能写到工作区外。这条和条款无关，条款放开后仍然禁用。
- Codex `--dangerously-bypass-approvals-and-sandbox`。

### 3.3 agy 的三种模式

| 模式 | `COUNCIL_AGY_MODE` | 运行方式 | 额度 |
|---|---|---|---|
| **自动（默认）** | `auto` | council.sh 在后台调用官方 `agy -p` | 个人订阅 |
| 接力 | `relay` | 你在官方 Antigravity 桌面端或交互式 `agy` 里接任务（`prepare` / `finish`） | 个人订阅 |
| API key | `apikey` | 同自动，但走 Gemini API | 按 API 计费 |

接力模式适合需要你实时盯着、手动批准的任务；其余默认用自动模式。

**依据**（2026-11-30 读取 [Antigravity FAQ](https://antigravity.google/docs/faq) 和 [附加服务条款](https://antigravity.google/terms) 第 6 条；页面没有标注更新日期）：

- 允许：通过受支持的接口运行未修改的 Antigravity harness，包括无头运行 CLI（`agy -p`）、被其他 harness 当作工具或子代理调用；个人账号在任何套餐下都适用。
- 禁止：在官方运行时之外直接使用 Antigravity 提供的权益或凭证（如 OAuth 令牌）；修改或绕过运行时，或把 harness 当作原始模型代理（raw model proxy）；在多个用户之间共享、合用或转售个人权益。
- 违规后果：暂停 Antigravity 访问权限，可以申诉恢复，不影响整个谷歌账号。

**合规边界**（脚本和两个 skill 都遵守）：

1. 只调用未修改的官方 `agy` 命令，只通过官方支持的参数（`-p`、`--settings`、`--sandbox`、`--model` 等）。
2. 不读取、不复制、不转交 agy 的登录凭证；脚本不碰 `~/.gemini` 下的任何文件。
3. 不把 agy 当作单纯的文本生成接口：给它的提示词始终是"在这个仓库或 worktree 里完成任务"（写代码、审查改动、评审方案），由它自己读代码、跑命令。
4. 个人订阅只供你本人使用，不共享。
5. 用 `--settings` 只覆盖当次进程，**不改** `~/.gemini/antigravity-cli/settings.json`。

**API key 模式的防误用检查**（只在 `apikey` 模式下执行，任何一项不满足就停止，绝不回落到个人账号）：

1. `GEMINI_API_KEY` 非空。
2. 没有设置会把请求改道的变量（如自定义 base URL）。
3. 用 `--settings '{"modelProvider":"gemini", …}'` 只覆盖当次进程。
4. 运行后检查日志里使用的是 API 认证；看不出来就判失败。

作用从"保证合规"变为"保证计费方式和你选的一致"。

**auto 模式不需要反向检查**：官方文档说明只设置 `GEMINI_API_KEY` 环境变量没有作用，必须同时设置 `"modelProvider": "gemini"` 才走 API；第 11.2 节用假 key 实测，agy 照常走个人订阅。council 只在 apikey 模式下通过 `--settings` 传 `modelProvider`。

**外层系统沙箱**只限制 agy 能写哪里，不修改、不绕过 agy 本身，也不接触它的凭证，不违反第 6 条"不得修改或绕过运行时"。

---

## 4. 任务的文件与位置

### 4.1 位置

| 内容 | 位置 | 说明 |
|---|---|---|
| 任务目录 | `<仓库>/.council/tasks/<id>/` | `.council/` 写进 `.git/info/exclude`，不改项目 `.gitignore` |
| worktree | `<仓库上一级目录>/council-worktrees/<仓库名>-<短hash>/<id>/` | 和项目在同一块盘上（项目都放在外置盘，worktree 也在外置盘）；用不隐藏的目录，方便在 Antigravity 桌面端打开；可用 `COUNCIL_WORKTREE_ROOT` 统一指定 |
| 分支 | `council/<id>` | |
| 任务副本 | `<worktree>/.council-task/` | 给执行者读写；`.council-task/` 写进 `.git/info/exclude`，所有 worktree 共用这条规则，永远不会被提交 |

### 4.2 任务单 `task.md`

开头是机器可读头部，格式严格限定（脚本只解析这几个字段，每个列表项一行）：

```markdown
---
id: 20261120-login-form
agent: codex            # codex | agy | claude
scope:                  # 允许改动的路径前缀
  - web/src/login/
  - web/tests/login/
contract:               # 只读，不许改
  - api/openapi.yaml
test: npm test -- web/tests/login
---
## 目标
## 验收标准
## 背景与约束（对话里定下的接口和约束，必须写回这里）
```

### 4.3 任务目录里的文件

| 文件 | 谁写 | 说明 |
|---|---|---|
| `task.md` | 主线程 | 任务单 |
| `feedback-r<N>.md` | 主线程 | 对第 N 轮的返工意见，由第 N+1 轮执行 |
| `<agent>-report-r<N>.md` | 执行者（脚本收回） | 每轮报告，另有 `report-latest.md` 指向最新一轮 |
| `review-r<N>-<模型>.md` | 审查者（脚本收回） | 第 N 轮的审查结果 |
| `status.json` | 脚本 | id、执行者、轮次、阶段、退出码、时间、结论；**派活时的基准提交号**、任务分支最新提交号、审查时的提交号、合并后的 squash 提交号 |
| `task.snapshot.md` | 脚本 | 派活那一刻的任务单副本。范围检查只认它，执行者改了 worktree 里的 `task.md` 也没用 |
| `.<agent>-r<N>.log` | 脚本 | 完整日志（不打印给主线程） |
| `.lock/` | 脚本 | 防止同一任务被并发操作 |

### 4.4 状态

```
prepared（仅接力）→ running（auto / apikey / Codex）→ done → finished → reviewed / review-pending → merged → cleaned
              ↘ failed / timeout / no-changes / out-of-scope / stale-report（都停下，等主线程处理）
```

`stale-report` 只在接力模式下出现。

---

## 5. 流程

### 5.1 Codex 和 agy（全自动）

```
主线程：写 task.md → council.sh task codex|agy <任务>（后台运行）
脚本：  加锁 → 准备 worktree → 复制任务副本 → 运行执行者（超时保护）
        → 收回报告 → 范围检查 → 提交到任务分支 → 写 status.json
主线程：收到完成通知 → 审查（默认由另一个模型自动审）→ 合并或写 feedback → 再跑 task（返工）
```

两者流程相同，只有调用命令不同。agy 每轮都是一次新的无头调用，上一轮的情况靠 feedback 文件和 worktree 里留下的代码传递。

### 5.2 agy 接力（可选）

需要你实时盯着或手动批准时使用（`COUNCIL_AGY_MODE=relay`，或单个任务用 `prepare`）。

```
主线程：写 task.md → council.sh prepare agy <任务>
脚本：  分配轮次 N，记录基准提交号，准备 worktree，复制 task.md（和 feedback）到 .council-task/，
        把上一轮报告移到 .council-task/archive/，打印：
          · worktree 路径
          · 终端用：cd <worktree> && agy
          · 对 Antigravity 说的话：接任务 <id> 第 N 轮
你：    在 Antigravity 里打开 worktree，说出那句话
agy：   按 council-worker skill：读 .council-task/task.md → 写代码、跑测试
        → 写 .council-task/agy-report-r<N>.md（开头写明任务 id 和轮次）
你：    回到 Claude 说"agy 做完了"
主线程：council.sh finish <任务> → 只收 id 和轮次都匹配的报告 → 范围检查 → 提交 → 审查 → 合并或返工
返工：  主线程写 feedback → council.sh prepare agy <任务>（第 N+1 轮）
        → 你在 Antigravity 原对话里说"接任务 <id> 第 N+1 轮，按 feedback 修改"，它保留着之前的上下文
```

### 5.3 Claude 子线程

主线程用 Claude Code 原生子 agent 并指定 worktree 隔离，完成后同样审查 diff。

已知差距：原生隔离的 worktree 由 Claude Code 自己管理，不经过 council 的范围检查和状态记录。接受这个差距，靠主线程审查 diff 把关。

### 5.4 共用的收尾规则（`task` 和 `finish` 都执行）

1. **判定完成**：
   - Codex、agy（auto / apikey）看退出码和报告
   - agy 接力只接受 `.council-task/agy-report-r<N>.md`，且报告开头的任务 id 和轮次与 `status.json` 一致；旧报告或不匹配记为 `stale-report`
   - 报告缺失记为未完成；没有任何改动记为 `no-changes`
2. **范围检查**：检查的是**从派活基准提交到现在的全部改动**，所以执行者偷偷提交了也逃不掉：
   - 已提交部分：`git diff --name-status -z -M <基准提交> HEAD`
   - 未提交部分：`git status --porcelain=v1 -z -uall`
   - 重命名的新旧两个路径都要检查
   - **先查 `contract`，命中即越界**；再查 `scope`：路径必须等于某个范围项，或以"范围项去掉结尾斜杠再加 `/`"开头
   - 范围和契约只从 `task.snapshot.md` 读取
   - 复制进来的配置文件和初始化命令生成的未忽略文件不参与检查
   - 越界或改了契约：**停在 `out-of-scope`，不提交，保留现场**；执行者已经提交了越界改动时也不移动分支，交给主线程处理
3. **提交**：
   - 执行者自己的提交连同未提交改动，合成本轮的一个提交
   - 排除初始化时复制进来的文件和生成物，`.council-task/` 本来就被忽略
   - 用 `--no-verify`，钩子留到合并时再跑
   - 提交说明注明执行者和轮次
4. **脚本复跑测试**：提交后在 worktree 里跑一遍任务单的 `test`，结果记入 `status.json` 的 `test_result` 并在摘要里显示；只用于汇报，不改变状态（合并时还会在最新代码上再跑）。`COUNCIL_POSTCHECK=0` 可关闭。
5. **输出给主线程的内容要短**：状态、报告路径、越界文件、复跑测试结果。完整日志只写文件。

### 5.5 审查与合并（主线程）

- **审查**：`council.sh review --task <任务>` 审查"基准提交到任务分支最新提交"的改动，自动附上契约、验收标准和执行者报告，**跳过执行者本人，由另一个模型自动审**（Codex 写的由 agy 审，agy 写的由 Codex 审）。小改动可以跳过这一步，由主线程决定。
  - 只有在另一个模型不可用时（没登录、额度用完、`COUNCIL_AGENTS` 只设了一个模型、agy 为接力模式），状态记为 `review-pending`，**绝不算作审查通过**。脚本同时生成审查提示文件；agy 为接力模式时打印一句"审查任务 <id>"交给你，否则由 Claude 主线程自己审，合并时加 `--self-reviewed`。
  - 主线程逐条核实审查意见，按"必须修 / 可选 / 不成立"分类；有分歧时合并前先问你。
- **合并**：`council.sh merge <任务> [--into 分支] [--self-reviewed] [--skip-test]`，逐个任务进行：
  1. 在临时 worktree 里，把任务改动应用到**最新的**目标分支上（不先动目标分支）
  2. 跑测试，此时 pre-commit 钩子正常执行
  3. 通过后才压成一个提交，更新目标分支（目标分支被检出时用 `--ff-only` 同步该工作区）
  4. 在 `status.json` 记录任务分支最新提交号和 squash 后的提交号
  5. 状态为 `reviewed` 时，要求任务分支仍是审查时的那个提交，否则拒绝合并、要求重新审查。这保证**合进去的恰好是审过的代码**
- **清理**：`clean` 核对 `status.json` 里记录的 squash 提交号确实在目标分支上，并且任务分支在合并之后没有新提交；不满足就拒绝，除非 `--force`。
- **冲突**（例如任务期间目标分支有了新提交）：由主线程解决。

---

## 6. 命令

```text
council.sh task     codex <任务目录>        Codex 全自动派活（新任务或返工）
council.sh task     agy   <任务目录>        agy 全自动派活（auto 或 apikey 模式）
council.sh prepare  agy   <任务目录>        接力：准备 worktree 和任务副本，打印接任务的话
council.sh finish   <任务目录>              接力收尾；也用于越界处理后重新收尾
council.sh tasks                           列出所有任务及状态（通知漏了也能找回）
council.sh review   --task <任务目录>       合并前审查任务分支（由执行者之外的模型审）
council.sh merge    <任务目录> [--into 分支] [--self-reviewed] [--skip-test]
                                           在最新目标分支上测试通过后 squash 合并
council.sh clean    <任务目录> [--force]    删除 worktree 和分支（默认要求已合并）
council.sh review   [--base 分支] [--uncommitted] [--focus 重点]   审查当前工作区（已提交加未提交）
council.sh design   <目录>                  多模型方案会审（只读，目录里要有 brief.md）
council.sh design   [<目录>] --doc <文件>   多模型评审现成文档：找问题、提修改建议
council.sh critique <目录>                  挑战汇总结论（只读）
```

方案会审和审查默认同时自动调用 Codex 和 agy。agy 为接力模式时，`design` 生成一份 prompt 文件，你在 Antigravity 里说"参与会审 <目录>"运行，再回来汇总。

---

## 7. 两个 skill 的职责

### 7.1 Claude 端 `council/SKILL.md`

1. 值得才派：小改动、和当前对话强相关的活，主线程自己做。
2. 先契约后派活；对话里定下的接口和约束，派活前写回 `task.md`。
3. 派给谁：先提建议、说明理由；你说"直接派"后不再问。Codex 和 agy 现在都是全自动，按擅长的方向选，或者选当前额度更充裕的那个。
4. Codex 和 agy 都在后台运行；只有 agy 接力模式才需要把"接任务 <id>"那句话告诉你，然后等你回来说做完了。
5. 不盲收：跑测试、看 diff、读另一个模型的审查意见，按"必须修 / 可选 / 不成立"分类。
6. 只有主线程合并；越界、改了契约、或审查有分歧的任务，先问你。
7. 汇报用一张表：任务 | 执行者 | 轮次 | 结果 | 审查意见 | 是否已合并。
8. 只在本地会话运行。
9. 遵守第 3.3 节的合规边界：不碰 agy 的凭证，不把 agy 当作单纯的文本生成接口，不用 `--dangerously-skip-permissions`。

### 7.2 Antigravity 端 `council-worker/SKILL.md`

位置：`~/.gemini/config/skills/council-worker/SKILL.md`（全局，桌面端和 CLI 共用，所有 worktree 通用）。格式：YAML 头部写 `name` 和 `description`，触发词都写进 `description`。

同时用于两种情况：

| 情况 | 触发方式 | 区别 |
|---|---|---|
| 接力 | 你在 Antigravity 里说"接任务 <id> 第 N 轮"等 | 可以向你确认、等你批准 |
| 无头调用 | council.sh 的提示词里已附上任务单和要求 | 不等确认，按提示词完成；报告写到提示词要求的位置 |

覆盖三类工作：

| 触发 | agy 做什么 |
|---|---|
| "接任务 <id> 第 N 轮" / "按 feedback 修改"，或无头派活提示词 | 写代码 |
| "审查任务 <id>"，或无头审查提示词 | 按审查提示审查，写审查结果 |
| "参与会审 <目录>"，或无头会审提示词 | 按 brief 出独立方案，或按文档评审要求提意见 |

写代码时的规则：

1. 先确认当前工作区就是该任务的 worktree（`.council-task/task.md` 存在，id 和轮次一致），不一致就停下（接力时提醒你，无头时在报告里写明并结束）。
2. 只改 `scope` 范围内的文件，不碰 `contract`，不 `git commit`，不切分支。
3. 按 `test` 跑测试。
4. 写报告：开头写任务 id 和轮次，正文是改了什么、测试结果、未解决问题、对契约的疑问。
5. 返工时读最新的 `feedback-r<N>.md`，只修反馈里提到的问题，并在报告里逐条回应。

---

## 8. 超时（macOS 适配）

- macOS 默认没有 GNU `timeout`，改用系统自带的 perl 实现。
- 子进程放在独立进程组里运行；超时后先对整个进程组发 TERM，几秒后再发 KILL，连带清理它启动的测试服务等进程。
- 超时统一记为退出码 124。
- 用于所有自动调用：Codex、agy（auto / apikey）、合并前的测试。接力模式由你自己掌控时间。

---

## 9. 配置项

| 设置 | 作用 | 默认 |
|---|---|---|
| `COUNCIL_AGENTS` | 会审和审查自动调用的模型 | `codex agy` |
| `COUNCIL_AGY_MODE` | `auto` / `relay` / `apikey` | `auto` |
| `COUNCIL_TIMEOUT` | 自动调用的超时（秒） | 会审和审查 900；派活和合并测试 1800 |
| `COUNCIL_KILL_GRACE` | 超时后 TERM 到 KILL 的宽限（秒） | 5 |
| `COUNCIL_CODEX_BIN` / `COUNCIL_AGY_BIN` | 命令路径 | 自动查找 |
| `COUNCIL_CODEX_CODE_MODEL` / `_EFFORT` | 写代码和审查用的 Codex 模型、推理强度 | `gpt-6.2-sol` / `max` |
| `COUNCIL_CODEX_DESIGN_MODEL` / `_EFFORT` | 方案设计和讨论用的 Codex 模型、推理强度 | `gpt-6.2-astra` / `max` |
| `COUNCIL_AGY_CODE_MODEL` / `COUNCIL_AGY_DESIGN_MODEL` | 按用途选 agy 的模型（模型名用 `agy models` 查，如 `gemini-4-neon-xhigh`） | 都是 `gemini-4-neon-high`；设为空字符串时不传，沿用 agy 全局默认 |
| `COUNCIL_CODEX_ARGS` / `COUNCIL_AGY_ARGS` | 额外参数 | 无 |
| `COUNCIL_CODEX_NETWORK` | Codex 派活时允许联网 | 关 |
| `COUNCIL_AGY_SETTINGS` | 额外合并进 `--settings` 的 JSON | 无（脚本固定传 `enableTerminalSandbox: false` 和允许的命令） |
| `COUNCIL_WORKTREE_ROOT` | worktree 根目录 | `<仓库上一级目录>/council-worktrees` |
| `.council/config.sh` | 初始化命令、要复制的文件 | 无 |

模型设置为空字符串时不传，沿用各 CLI 自己配置文件里的默认值。

初始化原则：只放你审过的命令（它们以你的权限运行）；默认只复制 `.env.example` 或测试专用配置，**不复制真实 `.env`**；依赖重的项目用 pnpm 或缓存复用。

---

## 10. 额度与条款

| | 额度 | 条款 |
|---|---|---|
| Claude 主线程和子 agent | 交互式使用，扣订阅主额度；不使用 `claude -p` | 原生用法 |
| Codex | 官方 CLI，扣 Codex 额度 | 官方支持 |
| agy auto 和接力 | 个人订阅 | 官方明确允许（第 3.3 节） |
| agy API key | 按 API 计费 | 官方推荐的 API 用法 |

提醒：自动互审和会审会让 agy 的调用次数明显增加，需要留意订阅额度。额度用完时 agy 调用失败，审查退回 `review-pending`，由主线程自审。

---

## 11. 本机实测记录

### 11.1 已测（Mac mini M4，2026-11-20）

| 测试 | 结果 |
|---|---|
| 命令路径 | `~/miniconda3/bin/codex`、`~/.local/bin/agy`；Desktop 本地会话可以找到 |
| 版本 | codex-cli 0.171.0，agy 1.5.13 |
| Codex `read-only` / `workspace-write` | 都正常；写模式下改成 `print(3)` 并输出 3 |
| Codex 模型 | `codex debug models` 列出 `gpt-6.2-sol`、`gpt-6.2-astra` 等，推理强度支持到 `max` |
| agy `-p` 输出重定向 | 正常 |
| agy `--mode plan` | 只输出一句开场白，弃用 |
| agy 默认模式 | 能读；写文件和执行命令被自动拒绝，整轮无输出 |
| agy `--mode auto` | 该账号不可用 |
| agy `--sandbox` | 命令能执行、能联网；终端写工作区外被系统拒绝 |
| agy 授权 `write_file($(pwd -P)/)` + `--sandbox` | 改文件、新建文件、运行都成功；写文件工具写工作区外被拒 |
| agy 授权 `write_file($PWD/**)` | 无效 |
| agy `--dangerously-skip-permissions` | 写文件工具能写到 `~/`，禁用 |
| council 首轮真实验收（Codex） | 通过：派活 → 返工一次 → `review-pending` → 自审合并；合进去的恰好是第 2 轮代码 |
| council 第二轮真实验收（agy 接力） | 通过：接力两轮 → Codex 交叉审查两次 → 合并 |

### 11.2 auto 模式实测（agy 1.5.20，个人订阅，2026-11-30，外置盘临时仓库）

| 测试 | 结果 |
|---|---|
| 官方文档 | 权限规则在 `permissions.allow / ask / deny`，格式 `write_file(<绝对路径>)`、`command(<前缀>)`，优先级 deny > ask > allow；只设 `GEMINI_API_KEY` 没有作用，要配合 `"modelProvider": "gemini"` |
| `agy models` | 有 `gemini-4-neon-*`、`gemini-4-carbon-*`、`gemini-4-hydrogen-*`（low 到 xhigh）、Orchestrator 系列，以及 Claude 模型；你的全局默认是 Gemini 4 Neon (XHigh) |
| 只读审查（`-p --sandbox`，不授权） | **正常**：60 秒，退出码 0，自己读了文件，输出完整审查结果，仓库无改动 |
| 写代码（`-p --sandbox --settings` 授权 worktree） | 仓库内改代码、跑测试成功；**但写文件工具能写到仓库外任意位置**，shell 往外写被内层沙箱拒绝 |
| 原因 | 你的全局设置 `allowNonWorkspaceAccess = true`；用 `--settings` 设为 `false` **不生效** |
| `--settings` 里的 `deny` 规则 | **生效**（报错"Matches user-configured deny rule"）；但 deny 优先于 allow，没法"禁止全盘再放行 worktree" |
| `toolPermission: "strict"` | 所有写入都被拒，包括 worktree 内（allow 规则带不带结尾斜杠都不匹配），整轮无输出 |
| 外层 `sandbox-exec` 写入白名单 + agy `--sandbox` | 写文件工具往外写被系统拒绝；但内层沙箱起不来（`sandbox_apply: Operation not permitted`），shell 命令全部失败 |
| 外层 `sandbox-exec` + 不用 agy `--sandbox` | **通过**：改代码、跑测试成功；写文件工具、shell 重定向、python 往外写全部被拒；登录正常；全局 `settings.json` 未被改动。agy 内层沙箱失败后会自行改为不用沙箱重试（`BypassSandbox: true`），耗时 224 秒 |
| 同上 + `"enableTerminalSandbox": false` | **通过**，不再重试，148 秒 |
| 假的 `GEMINI_API_KEY` | 被忽略，照常走个人订阅 |
| 无头调用时 council-worker skill | **会被触发**：只说"接任务 probe 第 1 轮"，agy 读任务单、改代码、跑测试、写出格式正确的 `agy-report-r1.md`，没有自己提交 |

结论：
1. auto 模式可行，写入边界必须由外层系统沙箱保证（第 3.2 节）。
2. agy 自己的 `--sandbox` 不是可靠边界：起不来时会自行绕过。这也是不能只靠它的原因。
3. 不需要 auto 模式的 `GEMINI_API_KEY` 反向检查。
4. 提示词仍然写完整规则，同时 skill 也会被触发，两者一致即可。
5. 单次调用 1 到 4 分钟，比 Codex 慢；超时默认值够用。

### 11.3 v3.2 真实验收（2026-11-30，外置盘演示仓库）

| 轮次 | 过程 | 结果 |
|---|---|---|
| 第一轮：Codex 写、agy 审 | Codex（`gpt-6.2-sol`）修 bug → agy 自动审查（系统沙箱内只读）提出 2 条：补边界测试（采纳）、`lo > hi` 校验（契约未规定，不处理）→ 返工 → agy 复审"未发现问题" → 合并 | 通过。以 `reviewed` 状态直接合并，无需 `--self-reviewed`；合入代码与审过的代码 diff 为空 |
| 第二轮：agy 写、Codex 审 | agy（`gemini-4-neon-high`）自动写 `mean` → Codex 审出求和溢出（采纳）→ agy 自动返工 → Codex 复审提出复数、超大整数两条（不成立 / 可选，经你确认不修）→ 合并 | 通过。合入代码与审过的代码 diff 为空 |

验收中发现并修复：
- agy 第 1 轮的测试命令没跑成：agy 每条命令先套自己的终端沙箱，在外层沙箱里必然失败；改用不带沙箱重跑时，因实际命令与允许规则不一致被拒。修复：提示词里说明运行环境，要求不用终端沙箱、原样运行 `test` 命令。修复后第 2 轮 agy 自己跑通了测试。
- 新增**脚本复跑测试**（第 5.4 节）：执行者完成并提交后，脚本在 worktree 里自己跑一遍 `test`，结果写入摘要和 `status.json` 的 `test_result`，不依赖执行者自述；不改变状态。
- 全程：外层沙箱之外没有出现任何文件，`~/.gemini/antigravity-cli/settings.json` 未被改动。

---

## 12. 验收计划

| 阶段 | 内容 |
|---|---|
| 实现后（我这边，模拟 CLI） | v3.1 的全部项目继续通过；新增：agy auto 模式派活、超时、失败；Codex 和 agy 互审（执行者被跳过、另一个模型自动审）；`review-pending` 只在另一个模型不可用时出现；auto 模式下 `GEMINI_API_KEY` 的处理；`--settings` 不改全局配置；agy 模型参数 |
| 必须通过的场景 | v3.1 的四个场景继续通过：<br>1. **执行者提交了越界改动** → 仍判为 `out-of-scope`<br>2. **agy 接力返工后旧报告还在** → `stale-report`，不收<br>3. **另一个模型不可用时 `review --task`** → `review-pending`，不算通过<br>4. **两个任务先后合并到同一分支** → 每次都在最新代码上测试通过才更新分支；`clean` 按记录的 squash 提交号核对<br>新增：<br>5. **Codex 写、agy 自动审；agy 写、Codex 自动审** → 都记为 `reviewed`，审查者正确 |
| 第 11.2 节实测（你的 Mac） | 已完成（2026-11-30）。实现后在模拟测试里补：生成的沙箱配置只放行 worktree；`sandbox-exec` 不可用时 auto 模式写代码拒绝运行 |
| 真实验收（你的 Mac，项目建在外置盘） | 第一轮：Codex 写代码 → agy 自动审查 → 返工一次 → 合并<br>第二轮：agy 自动写代码 → Codex 审查 → 返工一次 → 合并<br>第三轮（可选）：接力模式回归一次<br>每轮都确认**合进去的恰好是最后一轮审过的代码** |

---

## 13. 版本记录

### v3.2（Antigravity 条款更新）

| 改动 | 来源 |
|---|---|
| agy 新增 `auto` 模式：个人订阅下由脚本无头调用官方 `agy -p`，设为默认；接力改为可选 | Antigravity FAQ、附加服务条款第 6 条（2026-11-30 读取） |
| 新增合规边界：只调用未修改的官方 CLI，不碰凭证，不当原始模型代理，不共享权益 | 同上 |
| `--dangerously-skip-permissions` 继续禁用，理由改为安全原因 | 第 11 节实测 |
| Codex 和 agy 自动互审，`COUNCIL_AGENTS` 默认 `codex agy`；`review-pending` 只在另一个模型不可用时出现 | 条款放开后的直接结果 |
| API key 模式降为可选，防误用检查只在该模式下执行；auto 模式新增 `GEMINI_API_KEY` 的反向处理 | 同上 |
| council-worker skill 同时覆盖接力和无头调用 | 同上 |
| 方案补齐 v3.1 实现中已有的内容：`merge` 命令、`design --doc`、Codex 按用途选模型、worktree 默认放在项目所在磁盘 | v3.1 实现与首轮、第二轮真实验收 |
| agy 的写入边界改由外层 `sandbox-exec` 系统沙箱保证，不用 agy 的 `--sandbox`；每次调用关闭内层沙箱、只允许必要的命令 | 第 11.2 节实测：全局 `allowNonWorkspaceAccess` 让写文件工具能写任意位置，且 `--settings` 覆盖不了；内层沙箱失败会自行绕过 |
| 去掉 auto 模式的 `GEMINI_API_KEY` 反向检查 | 官方文档和第 11.2 节实测：只设 key 不改变认证方式 |
| agy 提示词说明运行环境（不用终端沙箱、原样运行 `test`）；脚本提交后复跑测试 | 第 11.3 节真实验收 |

### v3.1（采纳 GPT、Gemini 第三轮评审）

| 改动 | 来源 |
|---|---|
| 范围检查覆盖"基准提交以来的全部改动"，执行者偷偷提交也查得出；只认派活时的任务单快照 | GPT |
| 报告按轮次命名，开头写 id 和轮次；`finish` 只收匹配的报告，旧报告记为 `stale-report` | GPT、Gemini |
| `review --task` 没有自动审查者时记为 `review-pending`，并生成给 agy 的审查提示 | GPT、Gemini |
| 合并先在最新代码上测试再更新分支；记录 squash 提交号，`clean` 据此核对 | GPT |
| 范围检查用 `-uall`、`-z`，处理重命名两侧路径；契约优先于范围；前缀按目录边界匹配 | Gemini |
| API key 模式：共用防误用检查，用 `--settings` 只覆盖当次进程，不改全局配置 | GPT、Gemini |
| 确定 Antigravity skill 位置和格式；skill 同时覆盖写代码、审查、会审三类接力 | GPT、Gemini |
| 第 3.3 节引用官方 FAQ | GPT |

### v3（采纳 Gemini 第二轮建议）

| 改动 | 原因 |
|---|---|
| agy 改为 `prepare` / `finish` 接力；`handoff`/`collect` 改名 | 你本人在官方客户端里驱动，合规；可以实时纠偏 |
| 任务单复制进 worktree 的 `.council-task/`，报告也写在那里 | agy 只在 worktree 里活动，不用跨目录访问主仓库 |
| 新增 Antigravity 端 `council-worker` skill | 你只需要说"接任务 <id>" |
| 返工在 Antigravity 原对话里进行 | 保留上下文，不用冷启动 |
| 用明确的任务 id，不用"最新任务" | 多任务并行时不会接错 |
| `finish` 不自动调用 Codex 审查 | 是否审查由主线程按改动大小决定，节省额度 |
| worktree 默认根目录从 `~/.cache/...` 改为 `~/council-worktrees` | 隐藏目录在桌面端"打开文件夹"里不好找 |
| 新增"交付物"一节 | 说明要写哪些东西 |

### v2（采纳 Gemini、GPT 第一轮评审）

agy 默认不再自动调用；输入内联、输出由脚本落盘；worktree 移到仓库外并用 `.git/info/exclude`；`review --task`；机器可读的范围；`porcelain` 检查；越界暂停；排除复制文件；处理无改动和钩子；加锁、报告分轮次；macOS 超时与进程组；状态文件与 `tasks` 找回；更正只读模式下能否执行命令的描述；审查用官方插件，派活不用 `/codex:rescue`。

---

## 14. 已知风险与待定事项

| # | 事项 | 处理 |
|---|---|---|
| 1 | Claude 原生子 agent 的 worktree 不经过 council 范围检查 | 靠主线程审查 diff 把关 |
| 2 | 任务单头部用 bash 解析 | 只支持第 4.2 节的严格格式；格式不对时直接报错，不猜测 |
| 3 | 接力期间主线程在等你 | 正常现象；主线程可以同时处理别的任务。auto 模式下不再有这个问题 |
| 4 | 任务进行中目标分支前进了 | 合并时由主线程解决冲突 |
| 5 | **agy 自身的权限设置限制不住写文件工具**（第 11.2 节） | 写入边界改由外层 `sandbox-exec` 保证；council 的范围检查仍然兜底检查 worktree 内的越界改动 |
| 5a | `sandbox-exec` 被苹果标为不推荐使用，将来系统可能移除 | 启动前检测；不可用时 auto 模式写代码直接报错，提示改用接力模式或派给 Codex，绝不在没有外层沙箱的情况下运行 |
| 6 | **条款可能再变**，页面没有更新日期 | 第 3.3 节注明读取日期（2026-11-30）；条款再变时对照原文重新评估，必要时把默认模式改回 `relay` |
| 7 | agy 订阅额度被自动互审和会审消耗 | 额度用完时退回 `review-pending` 由主线程自审；必要时把 `COUNCIL_AGENTS` 设为单个模型 |
| 8 | 无头调用时 council-worker skill 可能不被触发 | 提示词里完整写入规则，不依赖 skill 触发（第 11.2 节确认） |
