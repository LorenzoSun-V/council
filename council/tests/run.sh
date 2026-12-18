#!/usr/bin/env bash
# council.sh 的模拟 CLI 测试（第 12 节）。
# 用法：bash tests/run.sh [测试名过滤词...]
# 全部在临时目录里运行：临时 HOME、临时仓库、临时 worktree 根目录、模拟的 codex / agy。
# 不会调用真实的 codex / agy，也不会读写真实的 ~/.codex、~/.gemini。

set -u
# 默认在 UTF-8 下跑：Orca 和终端启动的进程通常是 UTF-8，macOS 自带的 bash 3.2 这时会把紧跟中文的
# 变量名读错（变量后面紧跟中文时会把半个中文字符读进变量名，set -u 下报 unbound variable）。
# 想按没有语言设置的环境再跑一遍：COUNCIL_TEST_LOCALE=C bash tests/run.sh
export LC_ALL="${COUNCIL_TEST_LOCALE:-en_US.UTF-8}"
TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
COUNCIL="$(cd "$TESTS_DIR/.." && pwd)/council.sh"
MOCKS="$TESTS_DIR/mock"
chmod +x "$MOCKS/codex" "$MOCKS/agy" "$MOCKS/sandbox-exec" "$MOCKS/claude"
TMPROOT=${TMPDIR:-/tmp}; TMPROOT=${TMPROOT%/}   # macOS 的 TMPDIR 以 / 结尾，拼出来会带 //
ROOT_TMP=$(mktemp -d "$TMPROOT/council-tests.XXXXXX")
REAL_HOME=$HOME

# 清掉可能影响结果的外部变量
for v in $(env | sed -n 's/^\(COUNCIL_[A-Z_]*\)=.*/\1/p; s/^\(GEMINI_[A-Z_]*\)=.*/\1/p; s/^\(GOOGLE_[A-Z_]*\)=.*/\1/p'); do
  unset "$v"
done
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=tester@example.com
export GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=tester@example.com
export GIT_CONFIG_NOSYSTEM=1
export PATH="$MOCKS:$PATH"
export COUNCIL_CODEX_BIN="$MOCKS/codex" COUNCIL_AGY_BIN="$MOCKS/agy" COUNCIL_SANDBOX_BIN="$MOCKS/sandbox-exec" COUNCIL_CLAUDE_BIN="$MOCKS/claude"
# 旧测试按“codex agy 互审”写断言；用到 claude 审查的测试自己设 COUNCIL_AGENTS
export COUNCIL_AGENTS="codex agy"
REAL_SANDBOX=""; [ -x /usr/bin/sandbox-exec ] && REAL_SANDBOX=/usr/bin/sandbox-exec   # 不能用 command -v：PATH 里排在前面的是模拟的

# ---------------- 断言与工具 ----------------
fail() { echo "    ✗ $*"; echo "    --- 最近输出 ---"; sed 's/^/    | /' "$T/out" 2>/dev/null | tail -n 25; exit 1; }
ok() { :; }
assert_eq() { [ "$1" = "$2" ] || fail "${3:-断言失败}：期望 [$2]，实际 [$1]"; }
assert_ne() { [ "$1" != "$2" ] || fail "${3:-断言失败}：不应等于 [$2]"; }
assert_rc() { [ "$RC" = "$1" ] || fail "退出码期望 $1，实际 $RC"; }
assert_rc_nonzero() { [ "$RC" != 0 ] || fail "期望失败退出，实际 0"; }
assert_out() { grep -qF -- "$1" "$T/out" || fail "输出里缺少：$1"; }
assert_not_out() { ! grep -qF -- "$1" "$T/out" || fail "输出里不应出现：$1"; }
assert_file() { [ -e "$1" ] || fail "缺少文件：$1"; }
assert_no_file() { [ ! -e "$1" ] || fail "不应存在：$1"; }
assert_contains() { grep -qF -- "$2" "$1" 2>/dev/null || fail "$1 里缺少：$2"; }
assert_not_contains() { ! grep -qF -- "$2" "$1" 2>/dev/null || fail "$1 里不应出现：$2"; }

# 读 status.json 字段；数组按行输出
st() {
  F=$2 perl -MJSON::PP -0777 -ne 'my $j=decode_json($_); my $v=$j->{$ENV{F}};
    print ref($v) eq "ARRAY" ? join("\n",@$v) : (defined $v ? $v : "")' "$1/status.json" 2>/dev/null
}
tdir() { echo "$REPO/.council/tasks/$1"; }
wt() { st "$(tdir "$1")" worktree; }
codex_calls() { cat "$MOCK_STATE/calls.log" 2>/dev/null | awk '/^codex/{n++} END{print n+0}'; }
agy_calls() { cat "$MOCK_STATE/calls.log" 2>/dev/null | awk '/^agy/{n++} END{print n+0}'; }

# 运行 council.sh（在仓库根目录），输出写到 $T/out，退出码放 RC
c() { (cd "$REPO" && bash "$COUNCIL" "$@") > "$T/out" 2>&1; RC=$?; }

setup() {
  T=$(mktemp -d "$ROOT_TMP/t.XXXXXX")
  export HOME="$T/home"; mkdir -p "$HOME"
  export COUNCIL_WORKTREE_ROOT="$T/worktrees"
  export MOCK_STATE="$T/mock"; mkdir -p "$MOCK_STATE"
  unset MOCK_CODEX_ACTION MOCK_CODEX_REPORT MOCK_CODEX_EXIT MOCK_AGY_ACTION MOCK_AGY_REPORT MOCK_AGY_AUTH_LINE MOCK_AGY_EXIT MOCK_AGY_STATUS MOCK_SANDBOX_FAIL MOCK_CLAUDE_ACTION MOCK_CLAUDE_REPORT MOCK_CLAUDE_IS_ERROR MOCK_CLAUDE_EXIT COUNCIL_MAIN
  REPO="$T/repo"; mkdir -p "$REPO"
  (
    cd "$REPO" || exit 1
    git init -q -b main
    git config commit.gpgsign false
    mkdir -p web/src/login web/tests/login api "docs/中文 目录" a b
    echo 'export const a = 1' > web/src/login/a.js
    echo 'old' > web/src/login/old.js
    echo 'openapi: 3.0.0' > web/src/login/api.yaml
    echo 'other' > web/src/other.js
    echo 'openapi: 3.0.0' > api/openapi.yaml
    echo '说明' > "docs/中文 目录/说明.md"
    echo 'readme v1' > README.md
    echo keep > a/.keep; echo keep > b/.keep
    git add -A && git commit -qm init
  ) || { echo "setup 失败"; exit 1; }
}

# mk_task <id> <agent> <test命令或空> <scope...> [-- <contract...>]
mk_task() {
  local id=$1 agent=$2 test=$3; shift 3
  local d; d=$(tdir "$id"); mkdir -p "$d"
  {
    echo '---'
    echo "id: $id"
    echo "agent: $agent            # codex | agy | claude"
    echo 'scope:                  # 允许改动的路径前缀'
    while [ $# -gt 0 ] && [ "$1" != -- ]; do echo "  - $1"; shift; done
    if [ "${1:-}" = -- ]; then
      shift
      echo 'contract:'
      for x in "$@"; do echo "  - $x"; done
    fi
    [ -n "$test" ] && echo "test: $test"
    echo '---'
    echo '## 目标'
    echo "测试任务 $id"
    echo '## 验收标准'
    echo "- 验收标准-$id"
    echo '## 背景与约束'
    echo '无'
  } > "$d/task.md"
}

# ---------------- 测试 ----------------

# 静态检查：变量后面紧跟中文（或其他非 ASCII 字符）时必须写成 ${x}，见文件开头 LC_ALL 的说明。
# 只靠运行测试查不全：出错分支里的提示语平时走不到。
t_vars_before_multibyte_braced() {
  T=$(mktemp -d "$ROOT_TMP/t.XXXXXX")
  (cd "$TESTS_DIR/.." && perl -ne 'print "$ARGV:$.: $_" if /\$[A-Za-z_][A-Za-z0-9_]*[\x80-\xFF]/; close ARGV if eof' \
    council.sh orca/agy-sandboxed tests/run.sh tests/mock/* examples/config.sh) > "$T/out"
  [ ! -s "$T/out" ] || fail "这些变量后面紧跟非 ASCII 字符，要写成 \${变量}"
}

t_header_parse_strict() {
  setup
  mkdir -p "$(tdir bad)"
  printf -- '---\nid: bad\nagent: codex\nscope: web/\n---\n' > "$(tdir bad)/task.md"
  c task codex .council/tasks/bad
  assert_rc 2; assert_out "scope"
  printf -- '---\nid: other\nagent: codex\nscope:\n  - web/\n---\n' > "$(tdir bad)/task.md"
  c task codex .council/tasks/bad
  assert_rc 2; assert_out "id"
  printf -- '---\nid: bad\nagent: codex\nscope:\n  - ../x/\n---\n' > "$(tdir bad)/task.md"
  c task codex .council/tasks/bad
  assert_rc 2
  printf -- '---\nid: bad\nagent: codex\nfoo: 1\nscope:\n  - web/\n---\n' > "$(tdir bad)/task.md"
  c task codex .council/tasks/bad
  assert_rc 2; assert_out "foo"
  assert_eq "$(codex_calls)" 0 "格式错误时不应调用 codex"
}

t_codex_basic_and_exclude() {
  setup
  mk_task t1 codex 'test -f web/src/login/new.js' web/src/login/ -- api/openapi.yaml
  export MOCK_CODEX_ACTION='echo new > web/src/login/new.js'
  c task codex .council/tasks/t1
  assert_rc 0; assert_out "finished"
  local d; d=$(tdir t1)
  assert_eq "$(st "$d" state)" finished
  assert_eq "$(st "$d" round)" 1
  assert_eq "$(st "$d" branch)" council/t1
  assert_eq "$(st "$d" test_result)" "通过" "脚本应在 worktree 里复跑测试"
  local w; w=$(wt t1)
  case "$w" in "$COUNCIL_WORKTREE_ROOT"/repo-*/t1) ;; *) fail "worktree 路径不对：$w" ;; esac
  assert_file "$w/.council-task/task.md"
  cmp -s "$d/task.md" "$w/.council-task/task.md" || fail "任务副本不一致"
  assert_file "$d/task.snapshot.md"
  assert_file "$d/codex-report-r1.md"
  assert_eq "$(cat "$d/report-latest.md")" "mock codex report"
  assert_contains "$REPO/.git/info/exclude" ".council/"
  assert_contains "$REPO/.git/info/exclude" ".council-task/"
  [ -z "$(git -C "$w" status --porcelain)" ] || fail "提交后 worktree 应干净"
  [ -z "$(git -C "$REPO" status --porcelain)" ] || fail "主仓库不应出现 .council 改动"
  git -C "$REPO" log -1 --format=%B council/t1 | grep -q "codex" || fail "提交说明缺少执行者"
  git -C "$REPO" log -1 --format=%B council/t1 | grep -q "第 1 轮" || fail "提交说明缺少轮次"
  assert_eq "$(st "$d" base)" "$(git -C "$REPO" rev-parse main)"
  assert_eq "$(st "$d" head)" "$(git -C "$REPO" rev-parse council/t1)"
  grep -q 'workspace-write' "$MOCK_STATE/codex-mode-1.txt" || fail "派活应使用 workspace-write"
  assert_contains "$MOCK_STATE/codex-prompt-1.txt" "测试任务 t1"
  assert_contains "$MOCK_STATE/calls.log" "[-C] [$w]"
  [ -d "$d/.lock" ] && fail "结束后锁应释放"
  ok
}

t_lock() {
  setup
  mk_task lk codex '' web/src/login/
  local d; d=$(tdir lk)
  sleep 30 & local holder=$!
  mkdir -p "$d/.lock"; echo "$holder" > "$d/.lock/pid"
  c task codex .council/tasks/lk
  assert_rc 2; assert_out "正被"
  assert_eq "$(codex_calls)" 0
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  # 持锁进程已退出 → 视为残留锁，接管
  export MOCK_CODEX_ACTION='echo x > web/src/login/x.js'
  c task codex .council/tasks/lk
  assert_rc 0; assert_out "残留"
  assert_no_file "$d/.lock"
  # 真并发：第一个运行中时第二个被拒
  printf 'x\n' > "$d/feedback-r1.md"
  export MOCK_CODEX_ACTION='sleep 2; echo y > web/src/login/y.js'
  (cd "$REPO" && bash "$COUNCIL" task codex .council/tasks/lk > "$T/out1" 2>&1) &
  local bg=$!
  sleep 0.7
  c task codex .council/tasks/lk
  assert_rc 2; assert_out "正被"
  wait "$bg"; assert_eq "$?" 0 "第一个进程应成功"
  assert_eq "$(st "$d" round)" 2
}

t_rework_and_reuse() {
  setup
  mk_task rw codex '' web/src/login/
  local d; d=$(tdir rw)
  export MOCK_CODEX_ACTION='echo r1 > web/src/login/r.js'
  c task codex .council/tasks/rw; assert_rc 0
  local w1; w1=$(wt rw)
  local c1; c1=$(git -C "$REPO" rev-parse council/rw)
  # 没写 feedback 不能返工
  c task codex .council/tasks/rw
  assert_rc 2; assert_out "feedback-r1.md"
  printf '请把 r1 改成 r2\n' > "$d/feedback-r1.md"
  export MOCK_CODEX_ACTION='echo r2 > web/src/login/r.js'
  export MOCK_CODEX_REPORT='round two report'
  c task codex .council/tasks/rw; assert_rc 0
  assert_eq "$(st "$d" round)" 2
  assert_eq "$(wt rw)" "$w1" "返工应复用 worktree"
  assert_file "$w1/.council-task/feedback-r1.md"
  assert_contains "$MOCK_STATE/codex-prompt-last.txt" "请把 r1 改成 r2"
  assert_contains "$MOCK_STATE/codex-prompt-last.txt" "第 2 轮"
  assert_file "$d/codex-report-r1.md"; assert_file "$d/codex-report-r2.md"
  assert_eq "$(cat "$d/report-latest.md")" "round two report"
  assert_eq "$(git -C "$REPO" rev-parse council/rw~1)" "$c1" "第二轮应提交在第一轮之上"
  assert_eq "$(st "$d" base)" "$(git -C "$REPO" rev-parse main)" "基准提交不应随轮次变化"
  assert_eq "$(st "$d" round_base)" "$c1"
  # 返工后的交叉审查要带上上一轮的返工意见
  c review --task .council/tasks/rw; assert_rc 0
  assert_contains "$MOCK_STATE/agy-prompt-last.txt" "第 1 轮的返工意见"
  assert_contains "$MOCK_STATE/agy-prompt-last.txt" "请把 r1 改成 r2"
}

# 依次跑多个范围检查用例。scope：web/src/login/ 和中文目录；契约位于 scope 内
scope_case() { # <名字> <期望状态> <action> [期望出现在越界列表的路径...]
  local name=$1 want=$2 action=$3; shift 3
  mk_task "$name" codex '' web/src/login/ "docs/中文 目录/" -- web/src/login/api.yaml
  export MOCK_CODEX_ACTION="$action"
  c task codex ".council/tasks/$name"
  local d; d=$(tdir "$name")
  [ "$(st "$d" state)" = "$want" ] || fail "[$name] 状态期望 ${want}，实际 $(st "$d" state)"
  local p
  for p in "$@"; do
    st "$d" out_of_scope | grep -qxF -- "$p" || fail "[$name] 越界列表缺少 [$p]，实际：$(st "$d" out_of_scope | tr '\n' '|')"
  done
  if [ "$want" = finished ]; then
    assert_rc 0
    [ -z "$(st "$d" out_of_scope)" ] || fail "[$name] 不应有越界文件"
  else
    assert_rc 1
  fi
}

t_scope_checks() {
  setup
  scope_case s-add finished 'echo n > web/src/login/new.js'
  scope_case s-newdir finished 'mkdir -p web/src/login/sub/deep && echo n > web/src/login/sub/deep/x.js'
  git -C "$REPO" show --name-only --format= council/s-newdir | grep -qx 'web/src/login/sub/deep/x.js' || fail "新目录里的文件应被提交"
  scope_case s-del finished 'rm web/src/login/old.js'
  scope_case s-ren-in finished 'git mv web/src/login/old.js web/src/login/renamed.js'
  scope_case s-cn-in finished 'echo 内容 > "docs/中文 目录/说明 文件.md"'
  git -C "$REPO" -c core.quotepath=false show --name-only --format= council/s-cn-in | grep -qxF 'docs/中文 目录/说明 文件.md' || fail "中文路径应被提交"
  scope_case s-out-add out-of-scope 'echo n > web/src/other2.js' web/src/other2.js
  scope_case s-out-untracked-dir out-of-scope 'mkdir -p newdir/a && echo n > newdir/a/b.txt' newdir/a/b.txt
  scope_case s-out-del out-of-scope 'rm web/src/other.js' web/src/other.js
  scope_case s-ren-in-out out-of-scope 'git mv web/src/login/old.js web/old.js' web/old.js
  scope_case s-ren-out-in out-of-scope 'git mv web/src/other.js web/src/login/other.js' web/src/other.js
  scope_case s-prefix out-of-scope 'mkdir -p web/src/login-admin && echo n > web/src/login-admin/x.js' web/src/login-admin/x.js
  scope_case s-cn-out out-of-scope 'mkdir -p "其他 目录" && echo n > "其他 目录/文件 名.md"' "其他 目录/文件 名.md"
  scope_case s-contract out-of-scope 'echo changed >> web/src/login/api.yaml' web/src/login/api.yaml
  assert_out "契约"
  # 范围项不带结尾斜杠，同样不能误放行 login-admin
  mk_task s-noslash codex '' web/src/login
  export MOCK_CODEX_ACTION='mkdir -p web/src/login-admin && echo n > web/src/login-admin/y.js; echo ok > web/src/login/ok.js'
  c task codex .council/tasks/s-noslash
  assert_rc 1
  st "$(tdir s-noslash)" out_of_scope | grep -qx web/src/login-admin/y.js || fail "无斜杠范围项误放行"
  st "$(tdir s-noslash)" out_of_scope | grep -qx web/src/login/ok.js && fail "范围内文件被误判"
  true
}

t_out_of_scope_pauses() {
  setup
  mk_task oos codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo a > web/src/login/in.js; echo b > web/src/other.js'
  c task codex .council/tasks/oos
  assert_rc 1; assert_out "out-of-scope"; assert_out "web/src/other.js"
  local w; w=$(wt oos)
  assert_eq "$(git -C "$REPO" rev-parse council/oos)" "$(git -C "$REPO" rev-parse main)" "越界时不应提交"
  assert_file "$w/web/src/login/in.js"
  assert_eq "$(cat "$w/web/src/other.js")" b "应保留现场"
  # 主线程处理后（撤销越界文件）可以重新 finish
  git -C "$w" checkout -q -- web/src/other.js
  c finish .council/tasks/oos
  assert_rc 0; assert_eq "$(st "$(tdir oos)" state)" finished
}

t_scenario1_committed_out_of_scope() {
  setup
  # Codex 执行者偷偷提交越界改动，porcelain 为空
  mk_task sc1 codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo b > web/src/other.js; echo a > web/src/login/in.js; git add -A; git commit -qm sneaky --no-verify'
  c task codex .council/tasks/sc1
  assert_rc 1
  local d w; d=$(tdir sc1); w=$(wt sc1)
  assert_eq "$(st "$d" state)" out-of-scope
  st "$d" out_of_scope | grep -qx web/src/other.js || fail "已提交的越界文件没查出来"
  assert_eq "$(git -C "$REPO" log -1 --format=%s council/sc1)" sneaky "不应移动分支"
  # agy 接力同样
  mk_task sc1b agy '' web/src/login/
  c prepare agy .council/tasks/sc1b; assert_rc 0
  w=$(wt sc1b)
  ( cd "$w" && echo b > web/src/other.js && git add -A && git commit -qm sneaky2 --no-verify \
    && printf '任务 sc1b 第 1 轮\n\n改了 other\n' > .council-task/agy-report-r1.md )
  [ -z "$(git -C "$w" status --porcelain)" ] || fail "前提：porcelain 应为空"
  c finish .council/tasks/sc1b
  assert_rc 1
  assert_eq "$(st "$(tdir sc1b)" state)" out-of-scope
  assert_eq "$(git -C "$REPO" log -1 --format=%s council/sc1b)" sneaky2
}

t_no_changes() {
  setup
  mk_task nc codex '' web/src/login/
  export MOCK_CODEX_ACTION=':'
  c task codex .council/tasks/nc
  assert_rc 1; assert_eq "$(st "$(tdir nc)" state)" no-changes
}

t_copy_and_init_excluded() {
  setup
  mkdir -p "$REPO/.council" "$REPO/conf"
  echo 'SECRET=test' > "$REPO/.env.test"
  echo '{}' > "$REPO/conf/本地 配置.json"
  echo 'REAL=1' > "$REPO/.env"
  echo 'readme local edit' > "$REPO/README.md"
  cat > "$REPO/.council/config.sh" <<'EOF'
COUNCIL_INIT_CMD='touch .initialized && mkdir -p build && touch build/out.o'
COUNCIL_COPY_FILES=(.env.test "conf/本地 配置.json" README.md)
EOF
  mk_task cp codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js'
  c task codex .council/tasks/cp
  assert_rc 0
  local w; w=$(wt cp)
  assert_file "$w/.env.test"; assert_file "$w/conf/本地 配置.json"; assert_file "$w/.initialized"
  assert_no_file "$w/.env"
  assert_eq "$(cat "$w/README.md")" "readme v1" "已跟踪文件不应被覆盖"
  local files; files=$(git -C "$REPO" -c core.quotepath=false show --name-only --format= council/cp)
  assert_eq "$files" "web/src/login/n.js" "只应提交执行者的改动"
}

t_timeout_kills_group() {
  setup
  mk_task to codex '' web/src/login/
  export COUNCIL_TIMEOUT=1 COUNCIL_KILL_GRACE=1
  export MOCK_CODEX_ACTION='sleep 300 & echo $! > "$MOCK_STATE/gc.pid"; sleep 300'
  local t0; t0=$(date +%s)
  c task codex .council/tasks/to
  local t1; t1=$(date +%s)
  unset COUNCIL_TIMEOUT COUNCIL_KILL_GRACE
  assert_rc 1
  [ $((t1 - t0)) -lt 15 ] || fail "超时没生效（用了 $((t1 - t0))s）"
  assert_eq "$(st "$(tdir to)" state)" timeout
  assert_eq "$(st "$(tdir to)" exit_code)" 124
  local gc; gc=$(cat "$MOCK_STATE/gc.pid")
  sleep 0.3
  if kill -0 "$gc" 2>/dev/null; then kill "$gc"; fail "孙进程没被杀掉"; fi
}

t_codex_failure_and_missing_report() {
  setup
  mk_task cf codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js' MOCK_CODEX_EXIT=3
  c task codex .council/tasks/cf
  assert_rc 1; assert_eq "$(st "$(tdir cf)" state)" failed; assert_eq "$(st "$(tdir cf)" exit_code)" 3
  assert_eq "$(git -C "$REPO" rev-parse council/cf)" "$(git -C "$REPO" rev-parse main)"
  export MOCK_CODEX_EXIT=0 MOCK_CODEX_REPORT=__NONE__
  c task codex .council/tasks/cf
  assert_rc 1; assert_eq "$(st "$(tdir cf)" state)" failed; assert_out "报告"
}

t_tasks_list() {
  setup
  mk_task la codex '' web/src/login/
  mk_task lb agy '' web/src/login/
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js'
  c task codex .council/tasks/la
  c prepare agy .council/tasks/lb
  c tasks
  assert_rc 0
  grep -E 'la +.*codex +.*1 +.*finished' "$T/out" >/dev/null || fail "tasks 缺少 la"
  grep -E 'lb +.*agy +.*1 +.*prepared' "$T/out" >/dev/null || fail "tasks 缺少 lb"
  # 从子目录运行也能找到
  (cd "$REPO/web/src" && bash "$COUNCIL" tasks) > "$T/out" 2>&1
  assert_out "la"
}

t_prepare_finish_flow() {
  setup
  mk_task rl agy 'test -f web/src/login/r.js' web/src/login/ -- api/openapi.yaml
  local d; d=$(tdir rl)
  c prepare agy .council/tasks/rl
  assert_rc 0
  local w; w=$(wt rl)
  assert_out "接任务 rl 第 1 轮"
  assert_out "cd $w && agy"
  assert_eq "$(st "$d" state)" prepared
  assert_eq "$(agy_calls)" 0 "接力模式不应自动调用 agy"
  assert_file "$w/.council-task/task.md"
  # 报告缺失：未完成，状态不变
  c finish .council/tasks/rl
  assert_rc 1; assert_out "报告"; assert_eq "$(st "$d" state)" prepared
  # agy 干活
  ( cd "$w" && echo r1 > web/src/login/r.js && printf '# 任务 rl 第 1 轮\n\n新增 r.js\n' > .council-task/agy-report-r1.md )
  c finish .council/tasks/rl
  assert_rc 0; assert_eq "$(st "$d" state)" finished
  assert_file "$d/agy-report-r1.md"
  git -C "$REPO" log -1 --format=%B council/rl | grep -q "agy 第 1 轮" || fail "提交说明不对"
  # finish 不再接受重复调用
  c finish .council/tasks/rl
  assert_rc 2
  # 返工
  printf '请改成 r2\n' > "$d/feedback-r1.md"
  c prepare agy .council/tasks/rl
  assert_rc 0; assert_out "接任务 rl 第 2 轮"; assert_out "按 feedback 修改"
  assert_eq "$(wt rl)" "$w"
  assert_file "$w/.council-task/feedback-r1.md"
  assert_no_file "$w/.council-task/agy-report-r1.md"
  assert_file "$w/.council-task/archive/agy-report-r1.md"
  ( cd "$w" && echo r2 > web/src/login/r.js && printf '任务 rl 第 2 轮\n\n已按 feedback 修改\n' > .council-task/agy-report-r2.md )
  c finish .council/tasks/rl
  assert_rc 0; assert_eq "$(st "$d" round)" 2; assert_eq "$(st "$d" state)" finished
  assert_eq "$(head -1 "$d/report-latest.md")" "任务 rl 第 2 轮"
}

t_scenario2_stale_report() {
  setup
  mk_task st2 agy '' web/src/login/
  local d; d=$(tdir st2)
  c prepare agy .council/tasks/st2
  local w; w=$(wt st2)
  ( cd "$w" && echo r1 > web/src/login/r.js && printf '任务 st2 第 1 轮\n' > .council-task/agy-report-r1.md )
  c finish .council/tasks/st2; assert_rc 0
  printf '再改\n' > "$d/feedback-r1.md"
  c prepare agy .council/tasks/st2; assert_rc 0
  # 情况 a：旧报告还在（agy 又写回了第 1 轮的文件名）
  ( cd "$w" && echo r2 > web/src/login/r.js && cp .council-task/archive/agy-report-r1.md .council-task/agy-report-r1.md )
  c finish .council/tasks/st2
  assert_rc 1; assert_eq "$(st "$d" state)" stale-report
  assert_eq "$(git -C "$REPO" rev-parse council/st2)" "$(st "$d" round_base)" "stale 时不应提交"
  # 情况 b：文件名对，但开头写的是第 1 轮
  rm "$w/.council-task/agy-report-r1.md"
  printf '任务 st2 第 1 轮\n' > "$w/.council-task/agy-report-r2.md"
  c finish .council/tasks/st2
  assert_rc 1; assert_eq "$(st "$d" state)" stale-report
  # 情况 c：轮次对，任务 id 不对
  printf '任务 other 第 2 轮\n' > "$w/.council-task/agy-report-r2.md"
  c finish .council/tasks/st2
  assert_rc 1; assert_eq "$(st "$d" state)" stale-report
  # 修正后可以收
  printf '任务 st2 第 2 轮\n\n完成\n' > "$w/.council-task/agy-report-r2.md"
  c finish .council/tasks/st2
  assert_rc 0; assert_eq "$(st "$d" state)" finished
}

t_scenario3_review_pending() {
  setup
  export COUNCIL_AGY_MODE=relay   # agy 接力模式：跳过执行者 codex 后没有可自动调用的审查者
  mk_task rv codex '' web/src/login/ -- api/openapi.yaml
  local d; d=$(tdir rv)
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js'
  c task codex .council/tasks/rv; assert_rc 0
  c review --task .council/tasks/rv
  assert_rc 1
  assert_eq "$(st "$d" state)" review-pending
  assert_not_out "Wide character"
  assert_eq "$(st "$d" result)" "已提交" "中文字段不应被重复编码"
  assert_eq "$(codex_calls)" 1 "执行者 codex 不应审查自己"
  assert_out "审查任务 rv"
  local p="$d/agy-review-prompt-r1.md"
  assert_file "$p"
  assert_contains "$p" "web/src/login/n.js"
  assert_contains "$p" "openapi: 3.0.0"
  assert_contains "$p" "验收标准-rv"
  assert_file "$(wt rv)/.council-task/review-prompt-r1.md"
  local main0; main0=$(git -C "$REPO" rev-parse main)
  c merge .council/tasks/rv --skip-test
  assert_rc 2; assert_out "review-pending"
  assert_eq "$(git -C "$REPO" rev-parse main)" "$main0" "review-pending 不能合并"
  # agy 接力审查完成后，再跑 review --task 收回
  printf '任务 rv 第 1 轮 审查\n\n未发现问题\n' > "$(wt rv)/.council-task/agy-review-r1.md"
  c review --task .council/tasks/rv
  assert_rc 0; assert_eq "$(st "$d" state)" reviewed
  assert_file "$d/agy-review-r1.md"
}

t_review_task_by_codex() {
  setup
  mk_task ra agy '' web/src/login/ -- api/openapi.yaml
  local d; d=$(tdir ra)
  c prepare agy .council/tasks/ra
  ( cd "$(wt ra)" && echo n > web/src/login/n.js && printf '任务 ra 第 1 轮\n' > .council-task/agy-report-r1.md )
  c finish .council/tasks/ra; assert_rc 0
  export MOCK_CODEX_REPORT='未发现问题'
  c review --task .council/tasks/ra
  assert_rc 0
  assert_eq "$(st "$d" state)" reviewed
  assert_eq "$(st "$d" reviewed_head)" "$(git -C "$REPO" rev-parse council/ra)"
  assert_file "$d/review-r1-codex.md"
  grep -q 'read-only' "$MOCK_STATE/codex-mode-1.txt" || fail "审查应只读"
  assert_contains "$MOCK_STATE/codex-prompt-1.txt" "web/src/login/n.js"
  assert_contains "$MOCK_STATE/codex-prompt-1.txt" "验收标准-ra"
}

t_scenario4_sequential_merge() {
  setup
  # pre-commit 钩子：合并时应执行，派活提交时不执行
  printf '#!/bin/sh\necho hook >> "%s/hook.log"\n' "$T" > "$REPO/.git/hooks/pre-commit"
  chmod +x "$REPO/.git/hooks/pre-commit"
  mk_task ma codex 'test -f a/a.txt' a/
  mk_task mb codex 'test -f b/b.txt && test -f a/a.txt' b/
  mk_task mc codex 'false' a/
  export MOCK_CODEX_ACTION='echo A > a/a.txt'; c task codex .council/tasks/ma; assert_rc 0
  export MOCK_CODEX_ACTION='echo B > b/b.txt'; c task codex .council/tasks/mb; assert_rc 0
  export MOCK_CODEX_ACTION='echo C > a/c.txt'; c task codex .council/tasks/mc; assert_rc 0
  assert_out "脚本复跑测试：失败"
  assert_eq "$(st "$(tdir mc)" state)" finished "复跑测试失败不改变状态"
  assert_no_file "$T/hook.log"
  local base; base=$(git -C "$REPO" rev-parse main)
  # mb 先合并：此时 main 上没有 a/a.txt，测试应失败，main 不动
  c merge .council/tasks/mb --self-reviewed
  assert_rc 1
  assert_eq "$(git -C "$REPO" rev-parse main)" "$base" "测试失败不应更新分支"
  assert_eq "$(st "$(tdir mb)" state)" finished
  # 正常顺序：ma → mb
  c merge .council/tasks/ma --self-reviewed
  assert_rc 0
  local sa; sa=$(st "$(tdir ma)" squash)
  assert_eq "$(st "$(tdir ma)" state)" merged
  assert_eq "$(git -C "$REPO" rev-parse main)" "$sa"
  assert_eq "$(git -C "$REPO" rev-parse main~1)" "$base"
  assert_file "$REPO/a/a.txt"
  assert_file "$T/hook.log"
  c merge .council/tasks/mb --self-reviewed
  assert_rc 0
  local sb; sb=$(st "$(tdir mb)" squash)
  assert_eq "$(git -C "$REPO" rev-parse main)" "$sb"
  assert_eq "$(git -C "$REPO" rev-parse main~1)" "$sa" "第二个任务应合在第一个之上"
  assert_file "$REPO/b/b.txt"
  [ -z "$(git -C "$REPO" status --porcelain)" ] || fail "合并后主工作区应干净"
  # 测试失败的任务不合并
  c merge .council/tasks/mc --self-reviewed
  assert_rc 1; assert_eq "$(git -C "$REPO" rev-parse main)" "$sb"
  # clean 按 squash 提交号核对
  c clean .council/tasks/ma
  assert_rc 0
  assert_eq "$(st "$(tdir ma)" state)" cleaned
  git -C "$REPO" show-ref --verify --quiet refs/heads/council/ma && fail "分支应已删除"
  [ "$(git -C "$REPO" worktree list | grep -c '/ma$')" = 0 ] || fail "worktree 应已删除"
  [ "$(git -C "$REPO" worktree list | wc -l | tr -d ' ')" = 3 ] || fail "不应残留临时 worktree"
}

t_merge_exactly_reviewed_code() {
  setup
  mk_task ex codex 'test -f a/x.txt' a/
  local d; d=$(tdir ex)
  export MOCK_CODEX_ACTION='echo v1 > a/x.txt'; c task codex .council/tasks/ex; assert_rc 0
  printf '改成 v2\n' > "$d/feedback-r1.md"
  export MOCK_CODEX_ACTION='echo v2 > a/x.txt'; c task codex .council/tasks/ex; assert_rc 0
  export COUNCIL_AGENTS="codex agy" COUNCIL_AGY_MODE=apikey GEMINI_API_KEY=k
  export MOCK_AGY_REPORT='未发现问题'
  c review --task .council/tasks/ex   # 执行者是 codex → 由 agy(API key) 审
  unset COUNCIL_AGENTS COUNCIL_AGY_MODE GEMINI_API_KEY
  assert_rc 0; assert_eq "$(st "$d" state)" reviewed
  local reviewed; reviewed=$(st "$d" reviewed_head)
  # 审查后分支又有新提交 → 拒绝合并
  ( cd "$(wt ex)" && echo v3 > a/x.txt && git commit -qam sneak --no-verify )
  c merge .council/tasks/ex
  assert_rc 2; assert_out "审查"
  git -C "$(wt ex)" reset -q --hard "$reviewed"
  c merge .council/tasks/ex
  assert_rc 0
  assert_eq "$(git -C "$REPO" show main:a/x.txt)" v2
  [ -z "$(git -C "$REPO" diff "$reviewed" main -- a)" ] || fail "合入内容应恰好等于审过的代码"
  assert_eq "$(st "$d" head)" "$reviewed"
}

t_clean_protection() {
  setup
  mk_task cl codex '' a/
  local d; d=$(tdir cl)
  export MOCK_CODEX_ACTION='echo A > a/cl.txt'; c task codex .council/tasks/cl; assert_rc 0
  local w; w=$(wt cl)
  c clean .council/tasks/cl
  assert_rc 2; assert_file "$w"
  c merge .council/tasks/cl --self-reviewed --skip-test; assert_rc 0
  # 合并之后任务分支又有新提交 → 拒绝
  ( cd "$w" && echo more > a/more.txt && git add -A && git commit -qm more --no-verify )
  c clean .council/tasks/cl
  assert_rc 2; assert_file "$w"
  c clean .council/tasks/cl --force
  assert_rc 0; assert_no_file "$w"; assert_eq "$(st "$d" state)" cleaned
  # squash 提交被从目标分支上回退 → 拒绝
  mk_task cl2 codex '' a/
  export MOCK_CODEX_ACTION='echo A > a/cl2.txt'; c task codex .council/tasks/cl2
  c merge .council/tasks/cl2 --self-reviewed --skip-test; assert_rc 0
  git -C "$REPO" reset -q --hard HEAD~1
  c clean .council/tasks/cl2
  assert_rc 2
}

t_apikey_guards() {
  setup
  mkdir -p "$HOME/.gemini/antigravity-cli"
  printf '{"model":"personal"}\n' > "$HOME/.gemini/antigravity-cli/settings.json"
  cp "$HOME/.gemini/antigravity-cli/settings.json" "$T/settings.orig"
  mk_task ak agy '' web/src/login/
  export MOCK_AGY_ACTION='echo n > web/src/login/n.js'
  # 接力模式：task agy 不可用
  COUNCIL_AGY_MODE=relay c task agy .council/tasks/ak
  assert_rc 2; assert_out "prepare"
  export COUNCIL_AGY_MODE=apikey
  c task agy .council/tasks/ak
  assert_rc 2; assert_out "GEMINI_API_KEY"
  export GEMINI_API_KEY=test-key GOOGLE_GEMINI_BASE_URL=https://proxy.example
  c task agy .council/tasks/ak
  assert_rc 2; assert_out "GOOGLE_GEMINI_BASE_URL"
  unset GOOGLE_GEMINI_BASE_URL
  assert_eq "$(agy_calls)" 0 "防误用检查不通过时不应调用 agy"
  # 日志里看不出 API 认证 → 失败
  export MOCK_AGY_AUTH_LINE='signed in as someone@gmail.com'
  c task agy .council/tasks/ak
  assert_rc 1; assert_eq "$(st "$(tdir ak)" state)" failed; assert_out "API"
  # 正常
  unset MOCK_AGY_AUTH_LINE
  printf 'x\n' > "$(tdir ak)/feedback-r1.md"
  c task agy .council/tasks/ak
  assert_rc 0; assert_eq "$(st "$(tdir ak)" state)" finished
  assert_contains "$MOCK_STATE/calls.log" '"modelProvider":"gemini"'
  assert_not_contains "$MOCK_STATE/calls.log" '[--sandbox]'
  assert_contains "$MOCK_STATE/agy-settings-last.json" '"enableTerminalSandbox":false'
  assert_not_contains "$MOCK_STATE/calls.log" 'dangerously'
  assert_contains "$MOCK_STATE/agy-env.txt" "PWD=$(wt ak)"
  cmp -s "$HOME/.gemini/antigravity-cli/settings.json" "$T/settings.orig" || fail "不应修改 agy 全局设置"
  unset COUNCIL_AGY_MODE GEMINI_API_KEY
}

t_design_and_doc_review() {
  setup
  export COUNCIL_AGY_MODE=relay   # 这一项测接力用的 prompt 文件；auto 模式见 t_agy_auto_design
  mkdir -p "$REPO/.council/d1"
  printf '# 需求\n做一个登录表单\n' > "$REPO/.council/d1/brief.md"
  export MOCK_CODEX_REPORT='codex 方案'
  c design .council/d1
  assert_rc 0
  assert_eq "$(cat "$REPO/.council/d1/codex.md")" "codex 方案"
  grep -q 'read-only' "$MOCK_STATE/codex-mode-1.txt" || fail "会审应只读"
  assert_contains "$MOCK_STATE/codex-prompt-1.txt" "做一个登录表单"
  assert_contains "$MOCK_STATE/codex-prompt-1.txt" "设计方案"
  assert_file "$REPO/.council/d1/agy-prompt.md"
  assert_out "参与会审"
  # 评审现成文档
  mkdir -p "$REPO/docs"
  printf '# 方案\n用 cookie 存 token\n' > "$REPO/docs/plan.md"
  c design .council/d2 --doc docs/plan.md
  assert_rc 0
  assert_file "$REPO/.council/d2/codex.md"
  assert_contains "$MOCK_STATE/codex-prompt-2.txt" "用 cookie 存 token"
  assert_contains "$MOCK_STATE/codex-prompt-2.txt" "修改建议"
  assert_not_contains "$MOCK_STATE/codex-prompt-2.txt" "给出你的设计方案"
  assert_contains "$REPO/.council/d2/agy-prompt.md" "用 cookie 存 token"
  # 不给目录时自动建目录
  c design --doc docs/plan.md
  assert_rc 0; assert_out ".council/review-doc-"
  # critique
  printf '# 汇总\n结论\n' > "$REPO/.council/d2/synthesis.md"
  printf 'agy 方案\n' > "$REPO/.council/d2/agy.md"
  c critique .council/d2
  assert_rc 0
  assert_file "$REPO/.council/d2/codex-critique.md"
  local last; last=$(cat "$MOCK_STATE/codex.count")
  assert_contains "$MOCK_STATE/codex-prompt-$last.txt" "用 cookie 存 token"
  assert_contains "$MOCK_STATE/codex-prompt-$last.txt" "agy 方案"
  assert_contains "$MOCK_STATE/codex-prompt-$last.txt" "结论"
  assert_not_contains "$MOCK_STATE/codex-prompt-$last.txt" "===== 方案：agy-prompt"
  # agy 在 API key 模式下没有 key → 不调用，codex 照常
  export COUNCIL_AGENTS="codex agy" COUNCIL_AGY_MODE=apikey
  c design .council/d1
  unset COUNCIL_AGENTS COUNCIL_AGY_MODE
  assert_rc 0; assert_out "GEMINI_API_KEY"
  assert_eq "$(agy_calls)" 0
}

t_review_worktree() {
  setup
  echo change >> "$REPO/web/src/other.js"
  c review
  assert_rc 0
  grep -F "[review]" "$MOCK_STATE/calls.log" | grep -qF "[--uncommitted]" || fail "应调用 codex exec review --uncommitted"
  c review --focus "并发"
  assert_rc 0
  assert_contains "$MOCK_STATE/codex-prompt-last.txt" "并发"
  git -C "$REPO" checkout -q -b feat
  git -C "$REPO" commit -qam feat
  c review
  assert_rc 0
  assert_contains "$MOCK_STATE/calls.log" "[--base] [main]"
}

t_codex_model_selection() {
  setup
  local sol='[-c] [model="gpt-6.3-astra"] [-c] [model_reasoning_effort="max"]'
  local astra=$sol   # 写代码、审查、会审现在都默认 gpt-6.3-astra max
  mk_task md agy '' web/src/login/
  c prepare agy .council/tasks/md
  ( cd "$(wt md)" && echo n > web/src/login/n.js && printf '任务 md 第 1 轮\n' > .council-task/agy-report-r1.md )
  c finish .council/tasks/md; assert_rc 0
  c review --task .council/tasks/md; assert_rc 0
  assert_not_contains "$MOCK_STATE/codex-prompt-last.txt" "返工意见"
  grep -F "$sol" "$MOCK_STATE/calls.log" | grep -qF '[read-only]' || fail "审查应默认用 gpt-6.3-astra max"
  mk_task mc codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo n > web/src/login/m.js'
  c task codex .council/tasks/mc; assert_rc 0
  grep -F "$sol" "$MOCK_STATE/calls.log" | grep -qF '[workspace-write]' || fail "派活应默认用 gpt-6.3-astra max"
  mkdir -p "$REPO/.council/dz"; printf 'brief\n' > "$REPO/.council/dz/brief.md"
  c design .council/dz; assert_rc 0
  grep "^codex" "$MOCK_STATE/calls.log" | tail -1 | grep -qF "$astra" || fail "会审应默认用 gpt-6.3-astra max"
  echo change >> "$REPO/web/src/other.js"
  c review; assert_rc 0
  grep "^codex" "$MOCK_STATE/calls.log" | tail -1 | grep -qF "$sol" || fail "工作区审查应用 gpt-6.3-astra max"
  # 设为空 → 不传，沿用 config.toml；COUNCIL_CODEX_ARGS 仍然追加在后面
  COUNCIL_CODEX_DESIGN_MODEL= COUNCIL_CODEX_DESIGN_EFFORT= COUNCIL_CODEX_ARGS='-c x=1' c design .council/dz
  assert_rc 0
  grep "^codex" "$MOCK_STATE/calls.log" | tail -1 | grep -qF 'model' && fail "设为空时不应传模型参数"
  grep "^codex" "$MOCK_STATE/calls.log" | tail -1 | grep -qF '[-c] [x=1]' || fail "COUNCIL_CODEX_ARGS 应追加"
  # 两个用途的默认值相同，但仍能分别覆盖
  COUNCIL_CODEX_DESIGN_MODEL=gpt-6.1-terra COUNCIL_CODEX_DESIGN_EFFORT=high c design .council/dz; assert_rc 0
  grep "^codex" "$MOCK_STATE/calls.log" | tail -1 | grep -qF '[model="gpt-6.1-terra"] [-c] [model_reasoning_effort="high"]' || fail "会审模型应能单独覆盖"
  COUNCIL_CODEX_DESIGN_MODEL=gpt-6.1-terra c review; assert_rc 0
  grep "^codex" "$MOCK_STATE/calls.log" | tail -1 | grep -qF "$sol" || fail "会审模型的覆盖不应影响审查"
}

t_default_worktree_root_next_to_repo() {
  setup
  unset COUNCIL_WORKTREE_ROOT
  mk_task dw codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js'
  c task codex .council/tasks/dw
  assert_rc 0
  local parent; parent=$(cd "$T" && pwd -P)
  case "$(wt dw)" in "$parent"/council-worktrees/repo-*/dw) ;; *) fail "默认 worktree 应在项目上一级目录：$(wt dw)" ;; esac
  assert_no_file "$HOME/council-worktrees"
}


# 真实沙箱测试用的临时目录：必须不在沙箱放行的目录里（系统临时目录、~/Library/Caches 等），
# 否则"往外写应被拒绝"不成立。默认放在测试目录旁边；仓库本身就在放行目录里时改放到真实 HOME 下。
sbx_tmpdir() {
  local base; base=$(cd "$TESTS_DIR" && pwd -P)
  case "$base" in
    /private/tmp/*|/private/var/folders/*|/tmp/*|"$(cd "$REAL_HOME" && pwd -P)"/Library/*|"$(cd "$REAL_HOME" && pwd -P)"/.gemini/*)
      base=$(cd "$REAL_HOME" && pwd -P) ;;
  esac
  local d; d=$(mktemp -d "$base/.council-sbx.XXXXXX") && (cd "$d" && pwd -P)
}

# ---------------- v3.2：agy auto 模式 ----------------

t_agy_auto_task() {
  setup
  mkdir -p "$HOME/.gemini/antigravity-cli"; printf '{"model":"personal"}\n' > "$HOME/.gemini/antigravity-cli/settings.json"
  cp "$HOME/.gemini/antigravity-cli/settings.json" "$T/settings.orig"
  mk_task au agy 'python3 -m unittest discover -s tests -q' web/src/login/ -- api/openapi.yaml
  local d; d=$(tdir au)
  # agy 按 skill 把报告写进 .council-task/
  export MOCK_AGY_ACTION='echo n > web/src/login/n.js; printf "任务 au 第 1 轮\n\n新增 n.js\n" > .council-task/agy-report-r1.md'
  export MOCK_AGY_REPORT='最终回复'
  c task agy .council/tasks/au
  assert_rc 0; assert_eq "$(st "$d" state)" finished
  assert_eq "$(head -1 "$d/report-latest.md")" "任务 au 第 1 轮" "应优先收报告文件"
  local w wr; w=$(wt au); wr=$(cd "$w" && pwd -P)
  # 调用方式：外层系统沙箱包着 agy，不用 agy 自己的 --sandbox
  grep -qF "[$MOCKS/agy] [-p]" "$MOCK_STATE/sandbox.log" || fail "agy 应在 sandbox-exec 里运行"
  assert_not_contains "$MOCK_STATE/calls.log" '[--sandbox]'
  assert_not_contains "$MOCK_STATE/calls.log" 'dangerously'
  assert_contains "$MOCK_STATE/calls.log" '[--model] [gemini-4-neon-high]'
  assert_contains "$MOCK_STATE/calls.log" '[--output-format] [json]'
  local sj="$MOCK_STATE/agy-settings-last.json"
  assert_contains "$sj" '"enableTerminalSandbox":false'
  assert_contains "$sj" 'command(python3 -m unittest discover -s tests -q)'
  assert_contains "$sj" 'command(git status)'
  assert_not_contains "$sj" 'modelProvider'
  # 沙箱配置：只放行这个任务的 worktree；禁止写 agy 全局设置
  local sb="$MOCK_STATE/sandbox-last.sb"
  assert_contains "$sb" '(deny file-write*)'
  assert_contains "$sb" "(subpath \"$wr\")"
  assert_contains "$sb" "settings.json"
  assert_not_contains "$sb" "(subpath \"$(cd "$REPO" && pwd -P)\")"
  assert_contains "$MOCK_STATE/agy-env.txt" "PWD=$w"
  assert_contains "$MOCK_STATE/agy-env.txt" "GIT_OPTIONAL_LOCKS=0"
  assert_contains "$MOCK_STATE/agy-env.txt" "COUNCIL_AGY_SANDBOX=1"
  assert_contains "$MOCK_STATE/agy-prompt-1.txt" ".council-task/agy-report-r1.md"
  assert_contains "$MOCK_STATE/agy-prompt-1.txt" "BypassSandbox: true"
  assert_contains "$MOCK_STATE/agy-prompt-1.txt" '`python3 -m unittest discover -s tests -q`（必须原样运行'
  assert_out "脚本复跑测试："
  assert_ne "$(st "$d" test_result)" "" "应记录脚本复跑测试的结果"
  cmp -s "$HOME/.gemini/antigravity-cli/settings.json" "$T/settings.orig" || fail "不应修改 agy 全局设置"
  # 返工：没写报告文件时退回用 JSON 里的最终回复
  printf '改一下\n' > "$d/feedback-r1.md"
  export MOCK_AGY_ACTION='echo m > web/src/login/n.js' MOCK_AGY_REPORT='任务 au 第 2 轮 回复'
  c task agy .council/tasks/au
  assert_rc 0; assert_eq "$(st "$d" round)" 2
  assert_eq "$(cat "$d/report-latest.md")" "任务 au 第 2 轮 回复"
  assert_contains "$MOCK_STATE/agy-prompt-last.txt" "改一下"
}

t_agy_auto_failures() {
  setup
  mk_task af agy '' web/src/login/
  local d; d=$(tdir af)
  # 系统沙箱不可用 → 拒绝派活，不调用 agy
  MOCK_SANDBOX_FAIL=1 c task agy .council/tasks/af
  assert_rc 2; assert_out "sandbox-exec"
  assert_eq "$(agy_calls)" 0
  assert_eq "$(st "$d" state)" "" "被拒绝时不应开始派活"
  # agy 返回非 SUCCESS → failed
  export MOCK_AGY_ACTION='echo n > web/src/login/n.js' MOCK_AGY_STATUS=ERROR
  c task agy .council/tasks/af
  assert_rc 1; assert_eq "$(st "$d" state)" failed
  assert_eq "$(git -C "$REPO" rev-parse council/af)" "$(git -C "$REPO" rev-parse main)" "失败时不应提交"
  # 回复为空（权限被拒、整轮无输出）→ failed
  unset MOCK_AGY_STATUS
  export MOCK_AGY_REPORT='' MOCK_AGY_AUTH_LINE='jetski: no output produced — a tool required the "write_file" permission that headless mode cannot prompt for, so it was auto-denied.'
  c task agy .council/tasks/af
  assert_rc 1; assert_eq "$(st "$d" state)" failed; assert_out "auto-denied"
  # agy 越界仍由范围检查兜底
  unset MOCK_AGY_REPORT MOCK_AGY_AUTH_LINE
  export MOCK_AGY_ACTION='echo n > web/src/login/n.js; echo x > web/src/other.js'
  c task agy .council/tasks/af
  assert_rc 1; assert_eq "$(st "$d" state)" out-of-scope
}

t_cross_review_auto() {
  setup
  # Codex 写 → agy 审（只读：沙箱不放行 worktree）
  mk_task xc codex '' web/src/login/ -- api/openapi.yaml
  local d; d=$(tdir xc)
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js' MOCK_AGY_REPORT='agy：未发现问题'
  c task codex .council/tasks/xc; assert_rc 0
  c review --task .council/tasks/xc
  assert_rc 0; assert_eq "$(st "$d" state)" reviewed
  assert_eq "$(st "$d" review)" agy
  assert_eq "$(cat "$d/review-r1-agy.md")" "agy：未发现问题"
  assert_eq "$(codex_calls)" 1 "codex 不应审查自己"
  assert_not_contains "$MOCK_STATE/sandbox-last.sb" "(subpath \"$(cd "$(wt xc)" && pwd -P)\")"
  assert_contains "$MOCK_STATE/agy-prompt-last.txt" "web/src/login/n.js"
  assert_contains "$MOCK_STATE/agy-prompt-last.txt" "验收标准-xc"
  assert_not_contains "$MOCK_STATE/agy-settings-last.json" "command(python3"
  # agy 写 → Codex 审
  mk_task xa agy '' web/src/login/
  export MOCK_AGY_ACTION='echo a > web/src/login/a2.js' MOCK_CODEX_REPORT='codex：未发现问题'
  c task agy .council/tasks/xa; assert_rc 0
  local n0; n0=$(agy_calls)
  c review --task .council/tasks/xa
  assert_rc 0; assert_eq "$(st "$(tdir xa)" review)" codex
  assert_eq "$(agy_calls)" "$n0" "agy 不应审查自己"
  # 只配了一个模型 → review-pending，且不提示接力
  mk_task xp codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo p > web/src/login/p.js'
  c task codex .council/tasks/xp
  COUNCIL_AGENTS=codex c review --task .council/tasks/xp
  assert_rc 1; assert_eq "$(st "$(tdir xp)" state)" review-pending
  assert_not_out "对 Antigravity 说"
  # 系统沙箱不可用 → agy 不可用 → review-pending
  mk_task xs codex '' web/src/login/
  export MOCK_CODEX_ACTION='echo s > web/src/login/s.js'
  c task codex .council/tasks/xs
  MOCK_SANDBOX_FAIL=1 c review --task .council/tasks/xs
  assert_rc 1; assert_eq "$(st "$(tdir xs)" state)" review-pending
}

t_agy_auto_design() {
  setup
  mkdir -p "$REPO/.council/ad"; printf '# 需求\n聚合本地服务\n' > "$REPO/.council/ad/brief.md"
  export MOCK_CODEX_REPORT='codex 方案' MOCK_AGY_REPORT='agy 方案'
  c design .council/ad
  assert_rc 0
  assert_eq "$(cat "$REPO/.council/ad/codex.md")" "codex 方案"
  assert_eq "$(cat "$REPO/.council/ad/agy.md")" "agy 方案"
  assert_no_file "$REPO/.council/ad/agy-prompt.md"
  assert_not_out "参与会审"
  assert_contains "$MOCK_STATE/agy-prompt-last.txt" "聚合本地服务"
  assert_contains "$MOCK_STATE/calls.log" '[--model] [gemini-4-neon-high]'
  # 只读：沙箱配置不放行仓库
  assert_not_contains "$MOCK_STATE/sandbox-last.sb" "(subpath \"$(cd "$REPO" && pwd -P)\")"
  # 换模型
  COUNCIL_AGY_DESIGN_MODEL=gemini-4-hydrogen-high c design .council/ad
  assert_rc 0
  assert_eq "$(cat "$MOCK_STATE/agy-model-$(cat "$MOCK_STATE/agy.count").txt")" gemini-4-hydrogen-high \
    || fail "会审应使用 COUNCIL_AGY_DESIGN_MODEL"
  COUNCIL_AGY_DESIGN_MODEL= c design .council/ad
  assert_eq "$(cat "$MOCK_STATE/agy-model-$(cat "$MOCK_STATE/agy.count").txt")" "" "设为空时不应传 --model"
  true
}

# 用真实的 sandbox-exec 验证生成的配置：不调用 agy，只用 bash 往外写
t_real_sandbox_profile() {
  if [ -z "$REAL_SANDBOX" ]; then echo "    （本机没有 sandbox-exec，跳过）"; return 0; fi
  setup
  # 临时目录必须不在放行列表里（系统临时目录是放行的），所以建在测试目录旁边
  local X; X=$(sbx_tmpdir)
  trap "rm -rf '$X'" EXIT   # 现在就展开：退出时局部变量已经不在了
  mkdir -p "$X/wt" "$HOME/.gemini/antigravity-cli"
  echo '{}' > "$HOME/.gemini/antigravity-cli/settings.json"
  c __agy-profile "$T/w.sb" "$X/wt"
  assert_rc 0
  case "$X" in /Volumes/*/*) v=${X#/Volumes/}; v=${v%%/*}; assert_contains "$T/w.sb" "(subpath \"/Volumes/$v/.TemporaryItems\")" ;; esac
  "$REAL_SANDBOX" -f "$T/w.sb" bash -c "
    echo in > '$X/wt/inside.txt'
    mkdir -p '$X/wt/sub' && echo deep > '$X/wt/sub/deep.txt'
    echo out > '$X/outside.txt'
    mkdir -p '${X}/wt2' && echo sib > '${X}/wt2/sibling.txt'
    echo hack > '$HOME/.gemini/antigravity-cli/settings.json'
    echo ok > '$HOME/.gemini/state.txt'
    true" 2>/dev/null
  assert_file "$X/wt/inside.txt"; assert_file "$X/wt/sub/deep.txt"
  assert_no_file "$X/outside.txt"; assert_no_file "$X/wt2/sibling.txt"
  assert_eq "$(cat "$HOME/.gemini/antigravity-cli/settings.json")" '{}' "不应能改 agy 全局设置"
  assert_file "$HOME/.gemini/state.txt"
  # 只读配置：worktree 也写不了
  c __agy-profile "$T/r.sb" ""
  "$REAL_SANDBOX" -f "$T/r.sb" bash -c "echo x > '$X/wt/ro.txt'" 2>/dev/null
  assert_no_file "$X/wt/ro.txt"
}

t_doctor() {
  setup
  c doctor; assert_rc 0
  assert_out "✓ git："; assert_out "Codex 写代码/审查：gpt-6.3-astra / max"; assert_out "agy 会审：gemini-4-neon-high"
  assert_out "! Claude skill：未安装"; assert_out "自检通过"
  COUNCIL_CODEX_CODE_MODEL=gpt-0-nope c doctor; assert_rc 1; assert_out "gpt-0-nope 不在 codex debug models 列表里"
  COUNCIL_CODEX_DESIGN_EFFORT=ultra c doctor; assert_rc 1; assert_out "不支持推理强度 ultra"
  COUNCIL_CODEX_CODE_MODEL= COUNCIL_CODEX_DESIGN_MODEL= c doctor; assert_rc 0; assert_out "沿用 ~/.codex 的默认模型"
  MOCK_CODEX_LOGGED_OUT=1 c doctor; assert_rc 1; assert_out "codex login"
  COUNCIL_AGY_CODE_MODEL=gemini-0 c doctor; assert_rc 1; assert_out "gemini-0 不在 agy models 列表里"
  MOCK_AGY_MODELS_FAIL=1 c doctor; assert_rc 1; assert_out "交互式运行一次 agy"
  # 只配了 codex 时，agy 的问题只提示、不算失败
  COUNCIL_AGENTS=codex MOCK_AGY_MODELS_FAIL=1 c doctor; assert_rc 0; assert_out "! agy 登录"
  MOCK_SANDBOX_FAIL=1 c doctor; assert_rc 1; assert_out "sandbox-exec 不可用"
  mkdir -p "$HOME/.claude/skills"; ln -s "$(dirname "$COUNCIL")" "$HOME/.claude/skills/council"
  c doctor; assert_rc 0; assert_out "✓ Claude skill："
  # doctor 的只读子命令不算派活调用
  assert_eq "$(codex_calls)" 0; assert_eq "$(agy_calls)" 0
}

# ---------------- Orca 集成：agy 沙箱启动脚本 ----------------
WRAPPER="$(cd "$TESTS_DIR/.." && pwd)/orca/agy-sandboxed"

t_orca_agy_wrapper() {
  setup
  local repo_real; repo_real=$(cd "$REPO" && pwd -P)
  # 在 git 工作区里：套上系统沙箱启动 agy，参数原样转交，写入只放行这个工作区
  (cd "$REPO/web" && bash "$WRAPPER" --mode auto --model gemini-4-neon) > "$T/out" 2>&1; RC=$?
  assert_rc 0
  assert_eq "$(agy_calls)" 1
  assert_contains "$MOCK_STATE/calls.log" '[--mode] [auto] [--model] [gemini-4-neon]'
  assert_contains "$MOCK_STATE/sandbox-last.sb" "(subpath \"$repo_real\")"
  assert_contains "$MOCK_STATE/sandbox-last.sb" '(deny file-write*)'
  assert_contains "$MOCK_STATE/sandbox-last.sb" 'settings.json'
  assert_contains "$MOCK_STATE/agy-env.txt" "COUNCIL_AGY_SANDBOX=1"
  # 不在 git 仓库里 → 拒绝
  mkdir -p "$T/plain"
  (cd "$T/plain" && bash "$WRAPPER" -p hi) > "$T/out" 2>&1; RC=$?
  assert_rc 2; assert_out "当前目录不在 git 仓库里（"; assert_not_out "unbound variable"
  # 工作区就是 home 目录 → 拒绝
  git -C "$HOME" init -q -b main
  (cd "$HOME" && bash "$WRAPPER" -p hi) > "$T/out" 2>&1; RC=$?
  assert_rc 2; assert_out "home"
  # 系统沙箱不可用 → 拒绝，不启动 agy
  (cd "$REPO" && MOCK_SANDBOX_FAIL=1 bash "$WRAPPER" -p hi) > "$T/out" 2>&1; RC=$?
  assert_rc 2; assert_out "sandbox-exec"
  assert_eq "$(agy_calls)" 1 "被拒绝时不应启动 agy"
  # 不留下临时配置文件
  ls "${TMPDIR:-/tmp}"/agy-sandboxed.* >/dev/null 2>&1 && fail "不应留下临时配置文件"
  true
}

# 用真实的 sandbox-exec 端到端验证：把 agy 换成 bash，往工作区外写应被拒
t_orca_agy_wrapper_real_sandbox() {
  if [ -z "$REAL_SANDBOX" ]; then echo "    （本机没有 sandbox-exec，跳过）"; return 0; fi
  setup
  local X; X=$(sbx_tmpdir)
  trap "rm -rf '$X'" EXIT
  mkdir -p "$X/proj" && git -C "$X/proj" init -q -b main
  (cd "$X/proj" && COUNCIL_SANDBOX_BIN="$REAL_SANDBOX" COUNCIL_AGY_BIN=/bin/bash bash "$WRAPPER" -c "
     echo in > '$X/proj/inside.txt'
     echo out > '$X/outside.txt' 2>/dev/null
     echo sib > '${X}/proj2.txt' 2>/dev/null
     true") > "$T/out" 2>&1; RC=$?
  assert_rc 0
  assert_file "$X/proj/inside.txt"
  assert_no_file "$X/outside.txt"
  assert_no_file "$X/proj2.txt"
}

# ---------------- v3.3：模型不限（Claude 执行者、主线程可换、后台派活） ----------------
claude_calls() { cat "$MOCK_STATE/calls.log" 2>/dev/null | awk '/^claude/{n++} END{print n+0}'; }

t_claude_task() {
  setup
  mk_task cl agy 'python3 -m unittest discover -s tests -q' web/src/login/
  sed -i '' 's/^agent: agy /agent: claude /' "$(tdir cl)/task.md"
  local d; d=$(tdir cl)
  export MOCK_CLAUDE_ACTION='echo n > web/src/login/n.js' MOCK_CLAUDE_REPORT='任务 cl 第 1 轮 完成'
  ANTHROPIC_API_KEY=should-not-leak c task claude .council/tasks/cl
  assert_rc 0; assert_eq "$(st "$d" state)" finished
  assert_eq "$(cat "$d/report-latest.md")" "任务 cl 第 1 轮 完成"
  local w wr h; w=$(wt cl); wr=$(cd "$w" && pwd -P); h=$(cd "$HOME" && pwd -P)
  # 外层系统沙箱包着 claude；只放行这个 worktree 和 Claude Code 自己的状态目录
  grep -qF "[$MOCKS/claude] [-p]" "$MOCK_STATE/sandbox.log" || fail "claude 应在 sandbox-exec 里运行"
  local sb="$MOCK_STATE/sandbox-last.sb"
  assert_contains "$sb" "(subpath \"$wr\")"
  assert_contains "$sb" "(subpath \"$h/.claude\")"
  assert_contains "$sb" "\"$h/.claude/settings.json\""
  assert_contains "$sb" '(deny file-write*)'
  # 参数：只放行需要的工具，不问就拒；关掉 Claude Code 自己的沙箱，禁止写工作目录外
  assert_eq "$(cat "$MOCK_STATE/claude-mode-last.txt")" dontAsk
  local tools; tools=$(cat "$MOCK_STATE/claude-tools-last.txt")
  case "$tools" in *"[Edit]"*"[Write]"*) ;; *) fail "写代码时应放行 Edit 和 Write：$tools" ;; esac
  case "$tools" in *"[Bash(python3 -m unittest discover -s tests -q)]"*) ;; *) fail "应放行测试命令：$tools" ;; esac
  case "$tools" in *"[Bash]"*) fail "不应放行全部 Bash" ;; esac
  assert_contains "$MOCK_STATE/claude-settings-last.json" '"blockWritesOutsideWorkingDirectories":true'
  assert_contains "$MOCK_STATE/claude-settings-last.json" '"enabled":false'
  assert_contains "$MOCK_STATE/claude-env.txt" "ANTHROPIC_API_KEY="
  assert_not_contains "$MOCK_STATE/claude-env.txt" "ANTHROPIC_API_KEY=set"
  assert_contains "$MOCK_STATE/claude-env.txt" "COUNCIL_SANDBOX=1"
  assert_contains "$MOCK_STATE/claude-env.txt" "PWD=$w"
  assert_eq "$(cat "$MOCK_STATE/claude-model-last.txt")" claude-opus-5-5
  assert_not_contains "$MOCK_STATE/calls.log" 'dangerously'
  assert_contains "$MOCK_STATE/claude-prompt-last.txt" "无头调用"
  # 出错 → failed，不提交
  printf '再改\n' > "$d/feedback-r1.md"
  export MOCK_CLAUDE_IS_ERROR=1
  c task claude .council/tasks/cl
  assert_rc 1; assert_eq "$(st "$d" state)" failed
  # 系统沙箱不可用 → 拒绝派活
  MOCK_SANDBOX_FAIL=1 c task claude .council/tasks/cl
  assert_rc 2; assert_out "sandbox-exec"
}

t_reviewers_skip_executor_and_main() {
  setup
  export COUNCIL_AGENTS="codex agy claude"
  mk_task rm codex '' web/src/login/
  local d; d=$(tdir rm)
  export MOCK_CODEX_ACTION='echo n > web/src/login/n.js' MOCK_CLAUDE_REPORT='claude：未发现问题'
  c task codex .council/tasks/rm; assert_rc 0
  # 主线程是 agy：跳过执行者 codex 和主线程 agy，只剩 claude
  COUNCIL_MAIN=agy c review --task .council/tasks/rm
  assert_rc 0; assert_eq "$(st "$d" review)" claude
  assert_eq "$(agy_calls)" 0 "主线程不应被自动调用来审查"
  assert_eq "$(cat "$d/review-r1-claude.md")" "claude：未发现问题"
  # 只读：沙箱不放行 worktree，不给 Edit/Write
  assert_not_contains "$MOCK_STATE/sandbox-last.sb" "(subpath \"$(cd "$(wt rm)" && pwd -P)\")"
  case "$(cat "$MOCK_STATE/claude-tools-last.txt")" in *"[Edit]"*|*"[Write]"*) fail "审查不应放行写工具" ;; esac
  # 主线程是 claude、执行者是 codex：由 agy 审
  printf 'x\n' > "$d/feedback-r1.md"
  export MOCK_CODEX_ACTION='echo m > web/src/login/n.js'
  c task codex .council/tasks/rm; assert_rc 0
  COUNCIL_MAIN=claude c review --task .council/tasks/rm
  assert_rc 0; assert_eq "$(st "$d" review)" agy
  # 会审也跳过主线程
  mkdir -p "$REPO/.council/dm"; printf 'brief\n' > "$REPO/.council/dm/brief.md"
  local n0; n0=$(claude_calls)
  COUNCIL_MAIN=claude c design .council/dm
  assert_rc 0; assert_eq "$(claude_calls)" "$n0" "会审不应调用主线程本人"
  assert_file "$REPO/.council/dm/codex.md"; assert_file "$REPO/.council/dm/agy.md"
}

t_bg_and_wait() {
  setup
  mk_task bg codex 'test -f web/src/login/b.js' web/src/login/
  local d; d=$(tdir bg)
  export MOCK_CODEX_ACTION='sleep 2; echo b > web/src/login/b.js'
  local t0; t0=$(date +%s)
  c task codex .council/tasks/bg --bg
  assert_rc 0; assert_out "council.sh wait"
  [ $(( $(date +%s) - t0 )) -lt 2 ] || fail "--bg 应立即返回"
  c wait .council/tasks/bg
  assert_rc 0; assert_out "状态：finished"
  assert_eq "$(st "$d" state)" finished
  # 审查也能后台运行
  export MOCK_AGY_REPORT='agy：未发现问题'
  c review --task .council/tasks/bg --bg
  assert_rc 0
  c wait .council/tasks/bg
  assert_rc 0; assert_out "reviewed"
  # 没有在后台运行的任务：wait 直接报当前状态
  c wait .council/tasks/bg
  assert_rc 0; assert_out "reviewed"
}

# ---------------- 运行 ----------------
ALL=$(declare -F | awk '{print $3}' | grep '^t_')
pass=0 failn=0 failed=""
for t in $ALL; do
  if [ $# -gt 0 ]; then
    m=0; for f in "$@"; do case "$t" in *"$f"*) m=1 ;; esac; done
    [ $m = 1 ] || continue
  fi
  printf '%-40s ' "$t"
  if ( "$t" ) > "$ROOT_TMP/$t.log" 2>&1; then
    echo "通过"; pass=$((pass + 1))
  else
    echo "失败"; failn=$((failn + 1)); failed="$failed $t"
    sed 's/^/  /' "$ROOT_TMP/$t.log"
  fi
done
echo
echo "通过 ${pass}，失败 $failn"
# 清理 worktree 残留的 sleep 等进程后删除临时目录
if [ "$failn" = 0 ]; then rm -rf "$ROOT_TMP"; else echo "临时目录保留：$ROOT_TMP"; fi
HOME=$REAL_HOME
[ "$failn" = 0 ]
