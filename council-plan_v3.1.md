# Council 多模型协作方案 v3.1

> 目标：继续用 Claude Desktop 的主线程、子线程开发方式，让主线程能把活派给 Claude、Codex（GPT）、Antigravity（Gemini），或者请它们审查。只用官方 harness 和官方 CLI，不经过任何第三方网关，不用个人订阅做条款不允许的自动化。
>
> 状态：v3.1，定稿待实现。相对 v3 的改动见第 13 节。

---

## 1. 总体结构

```
你 ── Claude Desktop（Code 标签页 · 本地会话 · Claude 订阅）
        │
        │  主线程：定契约 → 写任务单 → 派活 → 审查 → 合并 → 汇报
        │
        ├─ Claude 子线程  原生子 agent + 原生 worktree 隔离                  全自动
        ├─ Codex 子线程   本机 codex（ChatGPT 订阅），council worktree       全自动
        └─ agy 子线程     官方 Antigravity（你亲自驱动），council worktree   半自动接力
```

三种子线程的分工：

| 角色 | 工具 | 职责 |
|---|---|---|
| 架构师、项目经理 | Claude Desktop 主线程 | 定契约、拆任务、审查、唯一合并者 |
| 执行者 | Claude 子 agent / Codex / agy | 在各自的 worktree 里按任务单写代码、跑测试、写报告 |
| 审查者 | Codex（官方插件或 `review --task`）；需要时 agy | 交叉审查别人写的代码 |

不能做到的：主线程本身换成 GPT 或 Gemini。

---

## 2. 交付物：要写哪些东西

| # | 文件 | 类型 | 作用 | 规模估计 |
|---|---|---|---|---|
| 1 | `council/council.sh` | **代码**（bash + 少量 perl） | 所有确定性操作：建 worktree、加锁、派 Codex、超时、范围检查、提交、状态记录、审查、清理 | 600–800 行 |
| 2 | `council/SKILL.md` | 提示词 | Claude 主线程的工作规则：何时派、派给谁、怎么写任务单、怎么审查合并 | 约 150 行 |
| 3 | `council/templates/task.md` | 模板 | 任务单格式（含机器可读头部） | 约 30 行 |
| 4 | `council-worker/SKILL.md` | 提示词 | Antigravity 端的规则：接任务、在 worktree 里干活、写报告、返工 | 约 60 行 |
| 5 | `council/examples/config.sh` | 示例配置 | worktree 初始化命令、要复制的测试配置 | 约 20 行 |
| 6 | `council/tests/` | 测试 | 用模拟 CLI 覆盖全部流程，交付前在我这边跑通 | 约 400 行 |
| 7 | `council/README.md` | 文档 | 安装、配置、首轮冒烟测试步骤 | — |

为什么核心是脚本，不只是 skill：worktree、加锁、超时杀进程、范围检查、提交这些操作必须每次都一模一样，交给模型临场执行容易出错，也难以排查。skill 只负责"判断和流程"，"动手"全部交给脚本。

---

## 3. 三种子线程的运行方式

### 3.1 调用参数（均已在你的 Mac 上实测）

| 子线程 | 写代码 | 只读（会审、审查） |
|---|---|---|
| Claude | 原生子 agent，指定 worktree 隔离 | 原生子 agent |
| Codex | `codex exec -s workspace-write -C <worktree> -o <报告> -`，prompt 走 stdin | `codex exec -s read-only` / `codex exec review` |
| agy | 你在官方客户端里交互运行（第 5 节） | 同左；或 API key 模式自动运行（第 3.3 节） |

### 3.2 权限与边界

| | 文件 | 命令 | 网络 |
|---|---|---|---|
| Codex 写代码 | 只能写 worktree | 能执行 | 默认不能 |
| Codex 只读 | 不能写 | 能执行不写盘的命令（如 `git diff`） | 不能 |
| agy 交互运行 | 由 Antigravity 自身权限设置管理，你可以实时看到并批准 | 同左 | 同左 |
| agy 无头 + `--sandbox` + 授权 worktree（仅 API key 模式） | 只能写 worktree（已测） | 能执行，写不出 worktree（已测） | 能（已测） |

永远不用：agy `--dangerously-skip-permissions`（已测能写到工作区外）、Codex `--dangerously-bypass-approvals-and-sandbox`。

### 3.3 agy 的两种模式

| 模式 | 运行方式 | 额度 | 条款 |
|---|---|---|---|
| **接力（默认）** | 你在官方 Antigravity 桌面端或交互式 `agy` 里接任务 | 个人订阅 | 你本人在官方客户端里操作 |
| **API key（可选）** | `COUNCIL_AGY_MODE=apikey` 时，`council.sh task agy` 自动运行 | 按 API 计费 | 官方推荐的自动化方式 |

不提供"用个人订阅让脚本自动调用 agy"。依据：[Google Antigravity FAQ](https://antigravity.google/docs/faq) 说明个人套餐不支持被第三方编程助手封装调用，自动化应使用 API 凭据（GPT 评审已核对原文；我这边访问不了该站点）。

**API key 模式的防误用检查**（所有自动调用 agy 的入口共用，任何一项不满足就停止，绝不回落到个人账号）：

1. `GEMINI_API_KEY` 非空。
2. 没有设置会把请求改道的变量（如自定义 base URL）。
3. 调用时用 `--settings '{"modelProvider":"gemini", …}'` 只覆盖当次进程，**不改** `~/.gemini/antigravity-cli/settings.json`，所以你平时手动用 agy 仍走个人订阅，互不影响。
4. 运行后检查日志里使用的是 API 认证；看不出来就判失败。

---

## 4. 任务的文件与位置

### 4.1 位置

| 内容 | 位置 | 说明 |
|---|---|---|
| 任务目录 | `<仓库>/.council/tasks/<id>/` | `.council/` 写进 `.git/info/exclude`，不改项目 `.gitignore` |
| worktree | `~/council-worktrees/<仓库名>-<短hash>/<id>/` | 在仓库外；用不隐藏的目录，方便在 Antigravity 桌面端打开 |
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
| `feedback-r<N>.md` | 主线程 | 第 N 轮返工意见 |
| `<agent>-report-r<N>.md` | 执行者（脚本收回） | 每轮报告，另有 `report-latest.md` 指向最新一轮 |
| `status.json` | 脚本 | id、执行者、轮次、阶段、退出码、时间、结论；**派活时的基准提交号**、任务分支最新提交号、合并后的 squash 提交号 |
| `task.snapshot.md` | 脚本 | 派活那一刻的任务单副本。范围检查只认它，执行者改了 worktree 里的 `task.md` 也没用 |
| `.<agent>-r<N>.log` | 脚本 | 完整日志（不打印给主线程） |
| `.lock/` | 脚本 | 防止同一任务被并发操作 |

### 4.4 状态

```
prepared → running（仅 Codex / API key）→ done → finished → reviewed / review-pending → merged → cleaned
              ↘ failed / timeout / no-changes / out-of-scope / stale-report（都停下，等主线程处理）
```

---

## 5. 流程

### 5.1 Codex（全自动）

```
主线程：写 task.md → council.sh task codex <任务>（后台运行）
脚本：  加锁 → 准备 worktree → 复制任务副本 → 运行 Codex（超时保护）
        → 收回报告 → 范围检查 → 提交到任务分支 → 写 status.json
主线程：收到完成通知 → 审查 → 合并或写 feedback → 再跑 task（返工）
```

### 5.2 agy（半自动接力）

```
主线程：写 task.md → council.sh prepare agy <任务>
脚本：  分配轮次 N，记录基准提交号，准备 worktree，复制 task.md（和 feedback）到 .council-task/，
        把上一轮报告改名归档，打印：
          · worktree 路径
          · 终端用：cd <worktree> && agy
          · 对 Antigravity 说的话：接任务 <id> 第 N 轮
你：    在 Antigravity 里打开 worktree，说出那句话
agy：   按 council-worker skill：读 .council-task/task.md → 写代码、跑测试
        → 写 .council-task/agy-report-r<N>.md（开头写明任务 id 和轮次）
你：    回到 Claude 说"agy 做完了"
主线程：council.sh finish <任务> → 只收 id 和轮次都匹配的报告 → 范围检查 → 提交 → 审查 → 合并或返工
返工：  主线程写 feedback → council.sh prepare agy <任务>（第 N+1 轮）
        → 你在 Antigravity 原对话里说"按 feedback 修改"，它保留着之前的上下文
```

### 5.3 Claude 子线程

主线程用 Claude Code 原生子 agent 并指定 worktree 隔离，完成后同样审查 diff。

已知差距：原生隔离的 worktree 由 Claude Code 自己管理，不经过 council 的范围检查和状态记录。第一版接受这个差距，靠主线程审查 diff 把关。

### 5.4 共用的收尾规则（`task` 和 `finish` 都执行）

1. **判定完成**：
   - Codex 看退出码和报告
   - agy 只接受 `.council-task/agy-report-r<N>.md`，且报告开头的任务 id 和轮次与 `status.json` 一致；旧报告或不匹配记为 `stale-report`
   - 报告缺失记为未完成；没有任何改动记为 `no-changes`
2. **范围检查**：检查的是**从派活基准提交到现在的全部改动**，所以执行者偷偷提交了也逃不掉：
   - 已提交部分：`git diff --name-status -M <基准提交>..HEAD`
   - 未提交部分：`git status --porcelain=v1 -z -uall`（`-uall` 展开新目录里的每个文件；`-z` 让中文和带空格的路径不被转义）
   - 重命名的新旧两个路径都要检查
   - **先查 `contract`，命中即越界**（契约优先于范围，即使契约文件位于 `scope` 目录内）；再查 `scope`：路径必须等于某个范围项，或以"范围项去掉结尾斜杠再加 `/`"开头，避免 `web/src/login` 误放行 `web/src/login-admin/`
   - 范围和契约只从 `task.snapshot.md` 读取
   - 越界或改了契约：**停在 `out-of-scope`，不提交，保留现场**；如果执行者已经提交了越界改动，也不移动分支，交给主线程处理
3. **提交**：
   - 排除初始化时复制进来的文件，`.council-task/` 本来就被忽略
   - 用 `--no-verify`，钩子留到主线程合并时再跑
   - 提交说明注明执行者和轮次
4. **输出给主线程的内容要短**：状态、报告路径、越界文件。完整日志只写文件。

### 5.5 合并（主线程）

- **审查**：`council.sh review --task <任务>` 审查"基准提交到任务分支最新提交"的改动，自动附上契约和验收标准，跳过执行者本人。小改动可以跳过这一步，由主线程决定。
  - 跳过执行者后**没有可自动调用的审查者**时（例如 Codex 写的任务，而 agy 是接力模式）：状态记为 `review-pending`，**绝不算作审查通过**。脚本同时生成一份给 agy 的审查提示文件（含 diff、契约和验收标准），并打印一句"审查任务 <id>"，你可以交给 Antigravity 审；不想审就由 Claude 主线程自己审。
- **合并**（逐个任务进行）：
  1. 把任务改动应用到**最新的**目标分支上（在临时状态下，不先动目标分支）
  2. 跑测试，此时 pre-commit 钩子正常执行
  3. 通过后才压成一个提交，更新目标分支
  4. 在 `status.json` 记录任务分支最新提交号和 squash 后的提交号
- **清理**：squash 合并后，Git 不会把任务分支认作目标分支的祖先，所以 `clean` 不能用"是否已合并"判断。改为核对 `status.json` 里记录的 squash 提交号确实在目标分支上，并且任务分支在合并之后没有新提交；不满足就拒绝，除非 `--force`。
- **冲突**（例如任务期间目标分支有了新提交）：由主线程解决。

---

## 6. 命令

```text
council.sh task     codex <任务目录>        Codex 全自动派活（新任务或返工）
council.sh task     agy   <任务目录>        仅 COUNCIL_AGY_MODE=apikey 时可用
council.sh prepare  agy   <任务目录>        接力：准备 worktree 和任务副本，打印接任务的话
council.sh finish   <任务目录>              接力收尾：收报告、范围检查、提交
council.sh tasks                           列出所有任务及状态（通知漏了也能找回）
council.sh review   --task <任务目录>       合并前审查任务分支
council.sh review   [--base 分支] [--uncommitted] [--focus 重点]   审查当前工作区（已提交加未提交）
council.sh design   <目录>                  多模型方案会审（只读）
council.sh critique <目录>                  挑战汇总结论（只读）
council.sh clean    <任务目录> [--force]    删除 worktree 和分支（默认要求已合并）
```

方案会审和审查默认只自动调用 Codex。agy 想参与会审，走接力：`design` 会为 agy 准备一份 prompt 文件，你在 Antigravity 里跑完，再回来汇总。

---

## 7. 两个 skill 的职责

### 7.1 Claude 端 `council/SKILL.md`

1. 值得才派：小改动、和当前对话强相关的活，主线程自己做。
2. 先契约后派活；对话里定下的接口和约束，派活前写回 `task.md`。
3. 派给谁：先提建议、说明理由；你说"直接派"后不再问。
4. Codex 在后台运行；agy 任务 `prepare` 后，把"接任务 <id>"那句话告诉你，然后等你回来说做完了。
5. 不盲收：跑测试、看 diff，按"必须修 / 可选 / 不成立"分类。
6. 只有主线程合并；越界或改了契约的任务，先问你。
7. 汇报用一张表：任务 | 执行者 | 轮次 | 结果 | 审查意见 | 是否已合并。
8. 只在本地会话运行。

### 7.2 Antigravity 端 `council-worker/SKILL.md`

位置：`~/.gemini/config/skills/council-worker/SKILL.md`（全局，桌面端和 CLI 共用，所有 worktree 通用）。项目级位置是 `<仓库>/.agents/skills/`，这里不用。来源：GPT 引用的 [Agent Skills 文档](https://antigravity.google/docs/skills)，以及 Gemini 在你本机读到的 Antigravity 内置文档，两者一致。

格式：YAML 头部写 `name` 和 `description`。Antigravity 启动时只加载这两项，你的话匹配到 `description` 才读全文，所以触发词都要写进 `description`。

覆盖三类接力：

| 你说 | agy 做什么 |
|---|---|
| "接任务 <id> 第 N 轮" / "按 feedback 修改" | 写代码 |
| "审查任务 <id>" | 按审查提示文件审查，写 `agy-review-r<N>.md` |
| "参与会审 <目录>" | 按 brief 出独立方案，写 `agy.md` |

写代码时的规则：

1. 先确认当前工作区就是该任务的 worktree（`.council-task/task.md` 存在，id 和轮次一致），不一致就停下来提醒你。
2. 只改 `scope` 范围内的文件，不碰 `contract`，不 `git commit`，不切分支。
3. 按 `test` 跑测试。
4. 写 `.council-task/agy-report-r<N>.md`，开头写任务 id 和轮次，正文是改了什么、测试结果、未解决问题、对契约的疑问。
5. 返工时读最新的 `feedback-r<N>.md`，只修反馈里提到的问题，并在报告里逐条回应。

---

## 8. 超时（macOS 适配）

- macOS 默认没有 GNU `timeout`，改用系统自带的 perl 实现。
- 子进程放在独立进程组里运行；超时后先对整个进程组发 TERM，几秒后再发 KILL，连带清理它启动的测试服务等进程。
- 超时统一记为退出码 124。
- 只用于全自动的调用（Codex、API key 模式的 agy）；接力模式由你自己掌控时间。

---

## 9. 配置项

| 设置 | 作用 | 默认 |
|---|---|---|
| `COUNCIL_AGENTS` | 会审和审查自动调用的模型 | `codex` |
| `COUNCIL_AGY_MODE` | `relay`（接力）/ `apikey` | `relay` |
| `COUNCIL_TIMEOUT` | 自动调用的超时（秒） | 会审和审查 900；派活 1800 |
| `COUNCIL_CODEX_BIN` / `COUNCIL_AGY_BIN` | 命令路径 | 自动查找 |
| `COUNCIL_CODEX_ARGS` / `COUNCIL_AGY_ARGS` | 额外参数 | 无 |
| `COUNCIL_CODEX_NETWORK` | Codex 派活时允许联网 | 关 |
| `COUNCIL_WORKTREE_ROOT` | worktree 根目录 | `~/council-worktrees` |
| `.council/config.sh` | 初始化命令、要复制的文件 | 无 |

初始化原则：只放你审过的命令（它们以你的权限运行）；默认只复制 `.env.example` 或测试专用配置，**不复制真实 `.env`**；依赖重的项目用 pnpm 或缓存复用。

---

## 10. 额度与条款

| | 额度 | 条款 |
|---|---|---|
| Claude 主线程和子 agent | 交互式使用，扣订阅主额度；不使用 `claude -p` | 原生用法 |
| Codex | 官方 CLI 和官方插件，扣 Codex 额度 | 官方支持 |
| agy 接力 | 个人订阅 | 你本人在官方客户端里操作 |
| agy API key | 按 API 计费 | 官方推荐的自动化方式 |

---

## 11. 本机实测记录（Mac mini M4，2026-11-20）

| 测试 | 结果 |
|---|---|
| 命令路径 | `~/miniconda3/bin/codex`、`~/.local/bin/agy`；Desktop 本地会话可以找到 |
| 版本 | codex-cli 0.171.0，agy 1.5.13 |
| Codex `read-only` / `workspace-write` | 都正常；写模式下改成 `print(3)` 并输出 3 |
| agy `-p` 输出重定向 | 正常 |
| agy `--mode plan` | 只输出一句开场白，弃用 |
| agy 默认模式 | 能读；写文件和执行命令被自动拒绝，整轮无输出 |
| agy `--mode auto` | 该账号不可用 |
| agy `--sandbox` | 命令能执行、能联网；终端写工作区外被系统拒绝 |
| agy 授权 `write_file($(pwd -P)/)` + `--sandbox` | 改文件、新建文件、运行都成功；写文件工具写工作区外被拒 |
| agy 授权 `write_file($PWD/**)` | 无效 |
| agy `--dangerously-skip-permissions` | 写文件工具能写到 `~/`，禁用 |

---

## 12. 验收计划

| 阶段 | 内容 |
|---|---|
| 实现后（我这边，模拟 CLI） | 加锁；worktree 新建与复用；任务副本复制；返工轮次；范围检查（新增、删除、重命名、未跟踪、新目录内文件、中文和带空格路径、前缀误匹配、契约在范围内）；越界暂停；无改动；排除复制文件；超时杀进程组；`tasks` 找回；`prepare`/`finish` 全流程；`clean` 的保护；API key 模式的防误用检查 |
| 必须通过的四个场景 | 1. **执行者提交了越界改动**（`porcelain` 为空）→ `finish` 仍判为 `out-of-scope`<br>2. **agy 返工后旧报告还在** → `finish` 判为 `stale-report`，不收<br>3. **Codex 写完后 `review --task`**，没有自动审查者 → `review-pending`，不算通过<br>4. **两个任务先后合并到同一分支** → 每次都在最新代码上测试通过才更新分支；`clean` 按记录的 squash 提交号核对 |
| 首轮真实验收（你的 Mac） | Claude Desktop 派一个小修复给 Codex → Claude 退回返工一次 → `review --task` → 主线程审查合并。重点确认：**合进去的恰好是第二轮审过的代码** |
| 第二轮 | agy 接力跑一个小任务，包括一次返工 |

---

## 13. 版本记录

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
| 1 | ~~Antigravity skill 的目录和格式未核对~~ | 已确定（第 7.2 节） |
| 2 | Claude 原生子 agent 的 worktree 不经过 council 范围检查 | 第一版靠主线程审查 diff 把关 |
| 3 | 任务单头部用 bash 解析 | 只支持第 4.2 节的严格格式；格式不对时直接报错，不猜测 |
| 4 | 接力期间主线程在等你 | 正常现象；主线程可以同时处理别的任务 |
| 5 | 任务进行中目标分支前进了 | 合并时由主线程解决冲突 |
