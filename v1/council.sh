#!/usr/bin/env bash
# council.sh: 让其他模型的官方 CLI（Codex / Gemini / Claude Code）以只读方式
# 参与方案会审和代码审查。上下文通过文件传入，结果写回文件，由主 agent 汇总。
#
# 用法：
#   council.sh design   <run-dir>   # run-dir 里要有 brief.md，输出 <模型>.md
#   council.sh critique <run-dir>   # 第二轮：各模型挑战 synthesis.md，输出 <模型>-critique.md
#   council.sh review   [--base <分支>] [--uncommitted] [--focus "<重点>"] [--out <目录>]
#
# 环境变量：
#   COUNCIL_AGENTS          参与的模型，默认 "codex gemini"，可加 claude
#                           （主 agent 不是 Claude 时才需要；claude -p 走 Anthropic 的程序化额度）
#   COUNCIL_TIMEOUT         每个模型的超时秒数，默认 900，0 表示不限（需要 timeout 或 gtimeout）
#   COUNCIL_MAX_DIFF_BYTES  嵌入提示词的 diff 上限，默认 200000
#   COUNCIL_CODEX_ARGS / COUNCIL_GEMINI_ARGS / COUNCIL_CLAUDE_ARGS
#                           传给各 CLI 的额外参数，例如 COUNCIL_GEMINI_ARGS="-m <模型名>"

set -uo pipefail

AGENTS=${COUNCIL_AGENTS:-"codex gemini"}
TIMEOUT_SECS=${COUNCIL_TIMEOUT:-900}
MAX_DIFF=${COUNCIL_MAX_DIFF_BYTES:-200000}
CODEX_ARGS=${COUNCIL_CODEX_ARGS:-}
GEMINI_ARGS=${COUNCIL_GEMINI_ARGS:-}
CLAUDE_ARGS=${COUNCIL_CLAUDE_ARGS:-}

MODE="" DIR="" PROMPT="" SUFFIX=""
BASE="" MERGE_BASE="" UNCOMMITTED=0 FOCUS="" OUT="" TARGET_DESC=""

die() { echo "council: $*" >&2; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }
usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

TO_CMD=""
if [ "$TIMEOUT_SECS" != "0" ]; then
  if have timeout; then TO_CMD=timeout; elif have gtimeout; then TO_CMD=gtimeout; fi
fi
with_timeout() {
  if [ -n "$TO_CMD" ]; then "$TO_CMD" "$TIMEOUT_SECS" "$@"; else "$@"; fi
}

# ---------- 参数 ----------
MODE=${1:-}
[ -n "$MODE" ] || usage
shift
case "$MODE" in
  design|critique)
    [ $# -ge 1 ] || die "用法：council.sh $MODE <run-dir>"
    [ -d "$1" ] || die "目录不存在：$1"
    DIR=$(cd "$1" && pwd)
    [ -f "$DIR/brief.md" ] || die "缺少 $DIR/brief.md"
    if [ "$MODE" = critique ]; then
      [ -f "$DIR/synthesis.md" ] || die "critique 需要先写好 $DIR/synthesis.md"
      SUFFIX="-critique"
    fi
    ;;
  review)
    while [ $# -gt 0 ]; do
      case "$1" in
        --base)        [ $# -ge 2 ] || die "--base 需要分支名"; BASE=$2; shift 2 ;;
        --uncommitted) UNCOMMITTED=1; shift ;;
        --focus)       [ $# -ge 2 ] || die "--focus 需要内容"; FOCUS=$2; shift 2 ;;
        --out)         [ $# -ge 2 ] || die "--out 需要目录"; OUT=$2; shift 2 ;;
        -h|--help)     usage ;;
        *)             die "未知参数：$1" ;;
      esac
    done
    [ -n "$BASE" ] && [ "$UNCOMMITTED" = 1 ] && die "--base 和 --uncommitted 只能选一个"
    if [ -n "$OUT" ]; then mkdir -p "$OUT" && OUT=$(cd "$OUT" && pwd); fi
    ;;
  -h|--help|help) usage ;;
  *) die "未知模式：$MODE（可选 design / critique / review）" ;;
esac

IN_GIT=1
ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { IN_GIT=0; ROOT=$PWD; }
cd "$ROOT" || die "无法进入 $ROOT"
SKIPGIT=""
[ "$IN_GIT" = 1 ] || SKIPGIT="--skip-git-repo-check"

mkdir -p "$ROOT/.council"
[ -f "$ROOT/.council/.gitignore" ] || printf '*\n' > "$ROOT/.council/.gitignore"

# ---------- 审查范围 ----------
default_branch() {
  local b
  if b=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null); then
    echo "${b#origin/}"; return
  fi
  for b in main master; do
    if git show-ref --verify --quiet "refs/heads/$b"; then echo "$b"; return; fi
  done
}

if [ "$MODE" = review ]; then
  [ "$IN_GIT" = 1 ] || die "review 需要在 git 仓库里运行"
  git rev-parse --verify --quiet HEAD >/dev/null || die "仓库还没有提交，无法确定审查范围"
  if [ -z "$BASE" ] && [ "$UNCOMMITTED" = 0 ]; then
    DEF=$(default_branch)
    CUR=$(git rev-parse --abbrev-ref HEAD)
    if [ -n "$DEF" ] && [ "$CUR" != "$DEF" ]; then BASE=$DEF; fi
  fi
  if [ -n "$BASE" ]; then
    MERGE_BASE=$(git merge-base "$BASE" HEAD) || die "找不到 $BASE 和 HEAD 的共同祖先"
    TARGET_DESC="当前工作区相对 $BASE 分支（merge-base ${MERGE_BASE:0:12}）的全部改动，包括未提交的部分"
    if git diff --quiet "$MERGE_BASE" && [ -z "$(git ls-files --others --exclude-standard)" ]; then
      die "相对 $BASE 没有改动"
    fi
  else
    TARGET_DESC="尚未提交的改动（已暂存、未暂存和未跟踪的文件）"
    [ -n "$(git status --porcelain)" ] || die "没有未提交的改动；在功能分支上可用 --base <分支>"
  fi
  DIR=${OUT:-"$ROOT/.council/review-$(date +%Y%m%d-%H%M%S)"}
  mkdir -p "$DIR"
fi

# ---------- 提示词 ----------
build_design_prompt() {
  cat <<'EOF'
你是“多模型方案会审”中的一位独立评审。其他模型会各自给出方案，你看不到它们的答案。

任务：阅读下面的需求简报，按需自行阅读本仓库中的相关代码，然后给出你的设计方案。
规则：只读，不要修改任何文件；用简报所用的语言作答；信息不足时先写明你的假设再继续。

请用 Markdown 输出：
1. 你对问题的理解（3–5 句）
2. 推荐方案：整体思路、关键模块与接口、数据流，列出需要改动或新增的文件
3. 考虑过但放弃的方案，以及放弃的原因
4. 风险与权衡（复杂度、性能、迁移、兼容性、可测试性）
5. 需要向需求方确认的问题

===== 需求简报 =====
EOF
  cat "$DIR/brief.md"
}

build_critique_prompt() {
  cat <<'EOF'
你是“多模型方案会审”第二轮的评审。下面依次是：需求简报、各模型的独立方案、主持人写的汇总结论。

任务：挑战这份汇总结论，而不是复述它。只读，不要修改任何文件；用简报所用的语言作答。
请用 Markdown 输出：
1. 汇总里判断错误或证据不足的地方，说明理由，必要时引用代码
2. 被遗漏或低估的风险
3. 你仍然坚持、但没被采纳的观点，以及理由
4. 你同意的部分，一句话带过即可
EOF
  printf '\n===== 需求简报 =====\n'
  cat "$DIR/brief.md"
  local f name
  for f in "$DIR"/*.md; do
    name=$(basename "$f" .md)
    case "$name" in brief|synthesis|*-critique) continue ;; esac
    printf '\n===== 方案：%s =====\n' "$name"
    cat "$f"
  done
  printf '\n===== 汇总结论 =====\n'
  cat "$DIR/synthesis.md"
}

build_review_prompt() {
  local diff_file="$DIR/.diff" size
  if [ -n "$BASE" ]; then git diff "$MERGE_BASE" > "$diff_file"; else git diff HEAD > "$diff_file"; fi
  size=$(wc -c < "$diff_file" | tr -d ' ')
  cat <<EOF
你是代码审查员。请审查本仓库中的这些改动：${TARGET_DESC}。
diff 附在下方。需要更多上下文时，自行阅读相关文件；git status 里标为 ?? 的是新文件，请直接读取。只读，不要修改任何文件。

重点找：正确性 bug、边界条件、错误处理、并发与资源泄漏、安全问题、与仓库现有约定不一致、缺失或无效的测试。不要报纯代码风格问题。
${FOCUS:+额外关注：$FOCUS}

请用 Markdown 输出按严重程度排序的问题列表，每条包含：严重程度（高/中/低）、文件:行号、问题、触发场景、修改建议。没有发现问题就明确写：未发现问题。

===== git status =====
EOF
  git status --short
  printf '\n===== diff =====\n'
  head -c "$MAX_DIFF" "$diff_file"
  if [ "$size" -gt "$MAX_DIFF" ]; then
    printf '\n[diff 共 %s 字节，已截断；剩余部分请直接阅读改动涉及的文件]\n' "$size"
  fi
}

PROMPT="$DIR/.prompt-$MODE.md"
case "$MODE" in
  design)   build_design_prompt   > "$PROMPT" ;;
  critique) build_critique_prompt > "$PROMPT" ;;
  review)   build_review_prompt   > "$PROMPT" ;;
esac

# ---------- 调用各 CLI（全部只读） ----------
# shellcheck disable=SC2086  # *_ARGS 需要按空格拆分
run_codex() {
  if [ "$MODE" != review ]; then
    with_timeout codex exec $CODEX_ARGS -s read-only $SKIPGIT -o "$1" - < "$PROMPT" > "$2" 2>&1
  elif [ -n "$FOCUS" ]; then
    # codex exec review 不允许 --base 和自定义说明同时出现，有重点时改用完整提示词
    with_timeout codex exec review $CODEX_ARGS -o "$1" - < "$PROMPT" > "$2" 2>&1
  elif [ -n "$BASE" ]; then
    with_timeout codex exec review $CODEX_ARGS --base "$BASE" -o "$1" < /dev/null > "$2" 2>&1
  else
    with_timeout codex exec review $CODEX_ARGS --uncommitted -o "$1" < /dev/null > "$2" 2>&1
  fi
}
# shellcheck disable=SC2086
run_gemini() {
  with_timeout gemini $GEMINI_ARGS --approval-mode plan -p "请严格按照上面的要求作答。" \
    < "$PROMPT" > "$1" 2> "$2"
}
# shellcheck disable=SC2086
run_claude() {
  with_timeout claude -p $CLAUDE_ARGS --permission-mode dontAsk --allowedTools Read Grep Glob \
    < "$PROMPT" > "$1" 2> "$2"
}

launched=""
for a in $AGENTS; do
  case "$a" in codex|gemini|claude) ;; *) echo "跳过 $a：不支持（可选 codex / gemini / claude）"; continue ;; esac
  if ! have "$a"; then echo "跳过 $a：找不到命令 $a"; continue; fi
  out="$DIR/$a$SUFFIX.md"
  log="$DIR/.$a$SUFFIX.log"
  status="$DIR/.$a$SUFFIX.status"
  rm -f "$out" "$status"
  ( "run_$a" "$out" "$log"; echo $? > "$status" ) &
  launched="$launched $a"
  echo "已启动 $a"
done
[ -n "$launched" ] || die "没有可用的模型 CLI（COUNCIL_AGENTS=\"$AGENTS\"）"
echo "等待结果（每个最多 ${TIMEOUT_SECS}s）…"
wait

ok=0
echo
echo "结果目录：$DIR"
for a in $launched; do
  out="$DIR/$a$SUFFIX.md"
  log="$DIR/.$a$SUFFIX.log"
  st=$(cat "$DIR/.$a$SUFFIX.status" 2>/dev/null || echo "?")
  if [ "$st" = 0 ] && [ -s "$out" ]; then
    echo "  ✓ $a → $out"
    ok=$((ok + 1))
  else
    [ "$st" = 124 ] && st="124，超时"
    echo "  ✗ $a 失败（退出码 $st），日志：$log"
    tail -n 5 "$log" 2>/dev/null | sed 's/^/      /'
  fi
done
[ "$ok" -gt 0 ]
