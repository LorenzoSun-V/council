---
name: council
description: 多模型协作（主线程和执行者都可以是 Claude、Codex 或 agy）：把开发任务派给另一个模型在独立 worktree 里全自动完成，由其他模型自动交叉审查，你核实、返工、合并；也可以请它们只读参与方案会审、评审现成文档、交叉审查代码。当用户说“派给 Codex / Claude / agy”“派活”“返工”“合并任务”“会审”“评审这份文档”“交叉审查”“第二意见”，或输入 /council 时使用。如果你的提示词以“你是 council 派活的执行者”开头，你是被派活的执行者，不要使用本 skill。
---

# Council：派活、会审与交叉审查

你是**主线程**（可以是 Claude、Codex 或 agy）：定契约、写任务单、派活、审查、唯一的合并者、向用户汇报。动手的确定性操作全部交给本 skill 目录下的 `council.sh`，不要自己手动建 worktree、提交或合并任务分支。

- 运行：`COUNCIL_MAIN=<你自己> bash <本 skill 目录>/council.sh <命令> ...`，在仓库内任意目录都可以。
  - `COUNCIL_MAIN` 填你自己是谁：`claude`、`codex` 或 `agy`。自动审查和会审会跳过你（你自己会审），每条命令都带上。
  - 第一次在某个仓库用时先跑 `council.sh doctor` 自检。
- **只在本地运行**，并且你自己**不能在 `sandbox-exec` 系统沙箱里**：council 要在项目上一级目录建 worktree、启动其他模型，执行者各自要套沙箱，macOS 不允许嵌套。
  - Claude Code：本地会话即可。
  - Codex：运行 `council.sh` 时会被它自己的沙箱拦住，需要申请在沙箱外执行（由用户批准）。
  - agy：在主仓库里直接运行 `agy`，不要通过 Orca 里套了沙箱的 agy 启动命令。
- 所有任务和结果都在 `<仓库>/.council/` 下，已写进 `.git/info/exclude`，不会被提交。

## 1. 什么时候派、派给谁

1. **值得才派**。小改动、和当前对话强相关的活（要用到大量对话上下文），你自己做。适合派的是边界清楚、能写出验收标准、能用测试检查的独立任务。
2. **先契约后派活**。对话里定下的接口、数据结构、约束，派活前必须写回任务单的“背景与约束”；共享接口文件列进 `contract`。
3. **派给谁先提建议**，一句话说明理由。三个执行者都是**全自动**，在系统沙箱里只能写自己的 worktree：
   - `codex`：OpenAI Codex CLI（ChatGPT 订阅）。
   - `claude`：Claude Code 无头模式（`claude -p`，用户自己的 Claude 订阅，和交互使用共用额度）。
   - `agy`：Antigravity CLI（个人订阅）。另有接力模式：用户在 Antigravity 里亲自驱动，只在用户要求时用。
   通常派给**不是你自己**的模型，这样主线程和执行者各有一个视角。按擅长的方向选，或者选当前额度更充裕的那个。用户说“直接派”之后，这一轮不再问。

## 2. 写任务单

1. 任务目录：`.council/tasks/<id>/task.md`，id 用 `YYYYMMDD-简短英文名`，必须和目录名相同。
2. 按 `templates/task.md` 写。头部格式严格：只有 `id / agent / scope / contract / test`，`agent` 是 `codex`、`claude` 或 `agy`，`scope`、`contract` 每项一行 `  - 路径`。格式不对脚本会直接报错，按报错改，不要猜。
3. `scope` 尽量窄；目录项以 `/` 结尾。`contract` 里的文件即使位于 `scope` 内也不许改。
4. `test` 写一条能在仓库根目录直接运行的命令，合并前会在最新代码上再跑一次。执行者在沙箱里只能运行这条命令和只读 git 命令。
5. 项目需要安装依赖或测试配置时，确认 `.council/config.sh` 存在（参考 `examples/config.sh`）；里面的命令以用户权限运行，新增或修改前先给用户看。

## 3. 派活与收尾

### 全自动（codex / claude / agy）

1. 派活：`COUNCIL_MAIN=<你> bash .../council.sh task <执行者> <id>`。一次通常要几分钟到半小时：
   - 你的环境能在后台运行命令、完成后通知你（如 Claude Code 的后台任务）：直接后台运行。
   - 不能的话：加 `--bg`，命令立即返回；再运行 `council.sh wait <id>` 等结果（它会打印和前台运行时一样的摘要）。
2. 读输出里的“状态”行，再读 `report-latest.md`。状态含义：
   - `finished`：已提交到任务分支 `council/<id>`，进入审查（第 4 节）。摘要里的“脚本复跑测试”是脚本自己跑的结果，不依赖执行者自述。
   - `out-of-scope`：越界或改了契约，**没有提交，现场保留**。把越界文件列给用户，问怎么处理：撤销这些改动后运行 `council.sh finish <id>` 重新收尾，或者修改任务单的 scope 后返工。不要自作主张扩大 scope。
   - `no-changes` / `failed` / `timeout`：看报告和日志（`.council/tasks/<id>/.<执行者>-r<N>.log`，只读需要的几行），决定重派、改任务单还是自己做。
   - 日志里出现命令被拒绝：执行者需要的命令不在允许列表里。允许列表只有任务单的 `test` 命令和只读 git 命令；需要别的命令时，把它写进 `test`。
3. 通知漏了也能找回：`council.sh tasks`。

### agy 接力（可选）

只在用户要求亲自驱动时用。

1. `bash .../council.sh prepare agy <id>`
2. 把输出里的三样东西原样告诉用户：worktree 路径、终端命令 `cd <worktree> && agy`、要对 Antigravity 说的话（“接任务 <id> 第 N 轮”）。然后**等用户回来说做完了**，期间可以处理别的事。
3. 用户说做完后：`council.sh finish <id>`。
   - `stale-report`：agy 写的是旧报告或开头的 id、轮次不对。请用户让 agy 按本轮重写报告，再 finish。
   - 报告缺失：任务未完成，问用户情况。
4. `COUNCIL_AGY_MODE=apikey` 是另一种全自动方式（按 API 计费），只在用户要求时使用。

## 4. 审查（不盲收）

1. 先自己看：`git diff <base>..council/<id>`（base 在 `status.json`），在任务 worktree 里跑一遍 `test`。
2. 改动不小时运行 `COUNCIL_MAIN=<你> bash .../council.sh review --task <id>`（同样可以 `--bg` 加 `wait`）：审查“基准提交到任务分支最新提交”，自动附上契约和验收标准（返工轮还会附上上一轮的 feedback）。审查者是 `COUNCIL_AGENTS`（默认 `codex agy claude`）里**除了执行者和你之外**的模型。
   - `reviewed`：读 `review-r<N>-<模型>.md`。
   - `review-pending`：没有可用的其他模型（没登录、额度用完、系统沙箱不可用，或 agy 是接力模式），**这不算审查通过**。agy 接力模式下输出会给出“审查任务 <id>”这句话，转告用户；否则由你自己审，合并时加 `--self-reviewed`。
3. 每条意见都到代码里核实，归入三类：**必须修 / 可选 / 不成立**（写明理由）。不同来源的同一问题合并成一条。
4. 有“必须修”：写 `.council/tasks/<id>/feedback-r<N>.md`（N 是刚完成的轮次），逐条写清问题、位置、期望的改法，然后再次 `task <执行者> <id>`（接力模式则 `prepare agy <id>`，并告诉用户在 Antigravity 原对话里说“接任务 <id> 第 N+1 轮，按 feedback 修改”）。没写 feedback 脚本会拒绝返工。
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

- **方案会审**：新建 `.council/<YYYYMMDD>-<主题>/brief.md`（背景、约束、已定决定、相关文件路径、希望回答的问题；必须能独立读懂），运行 `COUNCIL_MAIN=<你> bash .../council.sh design <目录>`。其他模型同时只读出方案，结果在 `<模型>.md`（如 `codex.md`、`agy.md`、`claude.md`）。
- **评审现成文档**：`council.sh design [<目录>] --doc <文件>`，提示词改为“找问题、提修改建议”。可以在目录里放 `brief.md` 作补充背景；不给目录时自动建 `.council/review-doc-<时间>-<文件名>/`。
- 等待期间，先把**你自己**的独立意见写进同目录 `<你自己>.md`，写完前不读其他模型的答案。
- 结束后写 `synthesis.md`：共识、分歧表（议题 | 各方立场 | 你的判断和理由；依据是代码和约束，不是多数票）、值得吸收的想法、推荐结论、需要用户拍板的问题。
- agy 为接力模式时，输出里会给出接力的话（“参与会审 <目录>”），转告用户；agy 的结果同样写在 `agy.md`。
- 用户想深入：`council.sh critique <目录>`，各模型挑战 synthesis，输出 `*-critique.md`；据此修订并说明改了什么。

## 7. 审查当前工作区（非任务）

`council.sh review [--base <分支>] [--uncommitted] [--focus "<重点>"]`：在功能分支上默认对比默认分支（含未提交改动），在默认分支上审查未提交改动。结果同样逐条核实后再汇报和修复。

## 8. 汇报

派活、审查、合并后都用一张表汇报，不贴报告全文：

| 任务 | 执行者 | 轮次 | 结果 | 审查意见 | 是否已合并 |
|---|---|---|---|---|---|

审查意见一栏写“必须修 N / 可选 N / 不成立 N”。会审只汇报结论、分歧表、待拍板问题和目录路径。

## 9. 合规与安全边界

- **agy**：依据 Antigravity FAQ 和附加服务条款第 6 条（2026-11-30 读取），个人订阅下无头运行未修改的 `agy -p`、被其他工具当作子代理调用，都是允许的。
- **Claude**：依据 Claude Code 官方说明（2026-12-17 读取），用户用自己的订阅登录未修改的 Claude Code、以无头模式运行是允许的；套餐额度按普通的个人使用设计。council 调用时去掉 `ANTHROPIC_API_KEY`，保证用的是订阅登录。
- 只通过 `council.sh` 调用各家官方命令，不改它们、不绕过它们；不读取、不复制、不转交任何登录凭证。
- 不把执行者当作单纯的文本生成接口：给它们的始终是“在仓库里完成任务”的提示词。
- agy 和 claude 的写入边界由外层 `sandbox-exec` 保证，codex 用它自己的沙箱。系统沙箱不可用时脚本会拒绝自动运行，这时改派别的模型，**不要想办法绕过**。

## 10. 失败处理

- 模型默认值：Codex `gpt-6.3-astra`（推理强度 `max`），agy `gemini-4-neon-high`，Claude `claude-opus-5-5`（推理强度 `high`）。只想换当次调用时，用 `COUNCIL_CODEX_CODE_MODEL`、`COUNCIL_CODEX_DESIGN_MODEL`（及 `_EFFORT`）、`COUNCIL_AGY_CODE_MODEL`、`COUNCIL_AGY_DESIGN_MODEL`、`COUNCIL_CLAUDE_CODE_MODEL`、`COUNCIL_CLAUDE_DESIGN_MODEL`、`COUNCIL_CLAUDE_EFFORT` 覆盖，不要改各 CLI 的配置文件。
- 用户说“换成最新模型”（改默认值）时：改 `council.sh` 开头的默认值，同步 README 的环境变量表、本节和 `tests/run.sh` 里的模型断言，跑 `bash tests/run.sh` 和 `council.sh doctor`，确认新模型在列表里、推理强度支持。
- 在新机器或新仓库第一次用、或派活失败原因不明时，先跑 `council.sh doctor`：它核对命令、登录、默认模型、系统沙箱和 skill 安装，`✗` 项按说明处理。
- 找不到命令：`COUNCIL_CODEX_BIN` / `COUNCIL_AGY_BIN` / `COUNCIL_CLAUDE_BIN` 指定路径。
- 没登录或额度用尽：日志里会有提示，请用户自己登录（`codex login`、交互式运行一次 `agy` 或 `claude`）。
- 测试需要写 worktree 以外的目录（如 `~/.npm` 缓存）：请用户在 `.council/config.sh` 里用 `COUNCIL_AGY_WRITABLE=(…)` 放行（agy 和 claude 共用），不要自己加。
- 超时：调大 `COUNCIL_TIMEOUT`（秒）；超时会结束整个进程组。
- “任务正被其他进程操作”：同一任务已有命令在运行，等它结束（`council.sh wait <id>`）；确认没有在运行时，按提示删除锁目录。
- 永远不要使用 `--dangerously-bypass-approvals-and-sandbox`、`--dangerously-skip-permissions`，也不要手动改 `~/.codex`、`~/.gemini`、`~/.claude` 下的配置。
