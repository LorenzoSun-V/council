---
name: council
description: 多模型协作：把开发任务派给 Codex（GPT）或 Antigravity（agy/Gemini）在独立 worktree 里完成，由你审查、返工、合并；也可以请它们只读参与方案会审、评审现成文档、交叉审查代码。当用户说“派给 Codex”“让 agy 做”“派活”“返工”“合并任务”“会审”“评审这份文档”“交叉审查”“第二意见”“让 Codex 也看看”，或输入 /council 时使用。
---

# Council：派活、会审与交叉审查

你是**主线程**：定契约、写任务单、派活、审查、唯一的合并者、向用户汇报。动手的确定性操作全部交给本 skill 目录下的 `council.sh`，不要自己手动建 worktree、提交或合并任务分支。

- 运行：`bash <本 skill 目录>/council.sh <命令> ...`，在仓库内任意目录都可以。
- **只在本地会话运行**（需要本机的 codex、git worktree 和用户的 Antigravity）。
- 所有任务和结果都在 `<仓库>/.council/` 下，已写进 `.git/info/exclude`，不会被提交。

## 1. 什么时候派、派给谁

1. **值得才派**。小改动、和当前对话强相关的活（要用到大量对话上下文），你自己做。适合派的是边界清楚、能写出验收标准、能用测试检查的独立任务。
2. **先契约后派活**。对话里定下的接口、数据结构、约束，派活前必须写回任务单的“背景与约束”；共享接口文件列进 `contract`。
3. **派给谁先提建议**，一句话说明理由，例如：
   - Codex：全自动，适合明确的实现、修复、补测试。
   - agy：用户在 Antigravity 里亲自驱动（半自动接力），适合需要用户实时把关的活。
   - Claude 子 agent：用 Claude Code 原生子 agent 加 worktree 隔离；不经过 council.sh，完成后你同样审 diff。
   用户说“直接派”之后，这一轮不再问。

## 2. 写任务单

1. 任务目录：`.council/tasks/<id>/task.md`，id 用 `YYYYMMDD-简短英文名`，必须和目录名相同。
2. 按 `templates/task.md` 写。头部格式严格：只有 `id / agent / scope / contract / test`，`scope`、`contract` 每项一行 `  - 路径`。格式不对脚本会直接报错，按报错改，不要猜。
3. `scope` 尽量窄；目录项以 `/` 结尾。`contract` 里的文件即使位于 `scope` 内也不许改。
4. `test` 写一条能在仓库根目录直接运行的命令，合并前会在最新代码上再跑一次。
5. 项目需要安装依赖或测试配置时，确认 `.council/config.sh` 存在（参考 `examples/config.sh`）；里面的命令以用户权限运行，新增或修改前先给用户看。

## 3. 派活与收尾

### Codex（全自动）

1. **后台运行**（Claude Code 里用后台 Bash），完成后会通知你：
   `bash .../council.sh task codex <id>`
2. 读输出里的“状态”行，再读 `report-latest.md`。状态含义：
   - `finished`：已提交到任务分支 `council/<id>`，进入审查（第 4 节）。
   - `out-of-scope`：越界或改了契约，**没有提交，现场保留**。把越界文件列给用户，问怎么处理：撤销这些改动后运行 `council.sh finish <id>` 重新收尾，或者修改任务单的 scope 后返工。不要自作主张扩大 scope。
   - `no-changes` / `failed` / `timeout`：看报告和日志（`.council/tasks/<id>/.codex-r<N>.log`，只读需要的几行），决定重派、改任务单还是自己做。
3. 通知漏了也能找回：`council.sh tasks`。

### agy（半自动接力）

1. `bash .../council.sh prepare agy <id>`
2. 把输出里的三样东西原样告诉用户：worktree 路径、终端命令 `cd <worktree> && agy`、要对 Antigravity 说的话（“接任务 <id> 第 N 轮”）。然后**等用户回来说做完了**，期间可以处理别的事。
3. 用户说做完后：`council.sh finish <id>`。
   - `stale-report`：agy 写的是旧报告或开头的 id、轮次不对。请用户让 agy 按本轮重写报告，再 finish。
   - 报告缺失：任务未完成，问用户情况。
   - 其余状态同 Codex。
4. `COUNCIL_AGY_MODE=apikey` 时才能用 `council.sh task agy <id>` 全自动运行（按 API 计费）。不要为了省事建议用户切到这个模式。

## 4. 审查（不盲收）

1. 先自己看：`git diff <base>..council/<id>`（base 在 `status.json`），在任务 worktree 里跑一遍 `test`。
2. 改动不小时，后台运行 `council.sh review --task <id>`：审查“基准提交到任务分支最新提交”，自动附上契约和验收标准，并跳过执行者本人。
   - `reviewed`：读 `review-r<N>-<模型>.md`。
   - `review-pending`：跳过执行者后没有可自动调用的审查者，**这不算审查通过**。告诉用户可以在 Antigravity 里对该任务 worktree 说“审查任务 <id>”，agy 写完后再运行一次 `review --task` 收回；用户不想审，就由你自己审，合并时加 `--self-reviewed`。
3. 每条意见都到代码里核实，归入三类：**必须修 / 可选 / 不成立**（写明理由）。不同来源的同一问题合并成一条。
4. 有“必须修”：写 `.council/tasks/<id>/feedback-r<N>.md`（N 是刚完成的轮次），逐条写清问题、位置、期望的改法，然后再次 `task codex <id>`，或 `prepare agy <id>` 并告诉用户在 Antigravity 原对话里说“接任务 <id> 第 N+1 轮，按 feedback 修改”。没写 feedback 脚本会拒绝返工。
5. 返工后重新审查。**合并的必须是最后一轮审过的代码**：审查之后任务分支若有新提交，脚本会拒绝合并，需要重新审查。

## 5. 合并（只有你能合并）

1. 越界、改了契约、或审查里有未解决分歧的任务，**合并前先问用户**。
2. 逐个任务合并：
   `bash .../council.sh merge <id> [--into <分支>] [--self-reviewed] [--skip-test]`
   脚本在目标分支**最新**提交上的临时 worktree 里应用改动、跑 `test`（pre-commit 钩子此时正常执行），通过后才压成一个提交并更新目标分支；失败时目标分支不动。
   - `--self-reviewed`：没有走 `review --task`（小改动或 `review-pending`）、由你审过时才加。
   - `--skip-test`：任务单没有测试命令且你确认不需要时才加。
3. 冲突（目标分支在任务期间前进了）：脚本停下并列出冲突文件。由你在任务 worktree 里解决（例如把目标分支合进任务分支后重新审查），不要让执行者自己解决。
4. 合并后清理：`council.sh clean <id>`。脚本核对记录的 squash 提交确实在目标分支上、任务分支合并后没有新提交；不满足会拒绝。只有用户同意丢弃时才用 `--force`。

## 6. 方案会审与文档评审（只读）

- **方案会审**：新建 `.council/<YYYYMMDD>-<主题>/brief.md`（背景、约束、已定决定、相关文件路径、希望回答的问题；必须能独立读懂），后台运行 `council.sh design <目录>`。
- **评审现成文档**：`council.sh design [<目录>] --doc <文件>`，提示词改为“找问题、提修改建议”。可以在目录里放 `brief.md` 作补充背景；不给目录时自动建 `.council/review-doc-<时间>-<文件名>/`。
- 等待期间，先把**你自己**的独立意见写进同目录 `claude.md`，写完前不读其他模型的答案。
- 结束后写 `synthesis.md`：共识、分歧表（议题 | 各方立场 | 你的判断和理由；依据是代码和约束，不是多数票）、值得吸收的想法、推荐结论、需要用户拍板的问题。
- agy 想参与：输出里会给出接力的话（“参与会审 <目录>”），转告用户；agy 的结果写在 `agy.md`。
- 用户想深入：`council.sh critique <目录>`，各模型挑战 synthesis，输出 `*-critique.md`；据此修订并说明改了什么。

## 7. 审查当前工作区（非任务）

`council.sh review [--base <分支>] [--uncommitted] [--focus "<重点>"]`：在功能分支上默认对比默认分支（含未提交改动），在默认分支上审查未提交改动。结果同样逐条核实后再汇报和修复。

## 8. 汇报

派活、审查、合并后都用一张表汇报，不贴报告全文：

| 任务 | 执行者 | 轮次 | 结果 | 审查意见 | 是否已合并 |
|---|---|---|---|---|---|

审查意见一栏写“必须修 N / 可选 N / 不成立 N”。会审只汇报结论、分歧表、待拍板问题和目录路径。

## 9. 失败处理

- 模型：写代码和审查默认 `gpt-6.2-sol`，方案设计和讨论默认 `gpt-6.2-astra`，推理强度都是 `max`。用户要换时，用 `COUNCIL_CODEX_CODE_MODEL`、`COUNCIL_CODEX_DESIGN_MODEL`（以及对应的 `_EFFORT`）覆盖当次调用，不要改 `~/.codex/config.toml`。
- 找不到命令：`COUNCIL_CODEX_BIN` / `COUNCIL_AGY_BIN` 指定路径。
- 没登录或额度用尽：日志里会有提示，请用户在终端运行 `codex login` 等。
- 超时：调大 `COUNCIL_TIMEOUT`（秒）；超时会结束整个进程组。
- “任务正被其他进程操作”：同一任务已有命令在运行，等它结束；确认没有在运行时，按提示删除锁目录。
- 永远不要使用 `--dangerously-bypass-approvals-and-sandbox`、`--dangerously-skip-permissions`，也不要手动改 `~/.codex`、`~/.gemini` 下的配置。
