#!/usr/bin/env bash
# council.sh：主线程（Claude / Codex / agy 任一个）派活给另一个模型，或请它们只读会审、审查。
# 所有确定性操作（worktree、加锁、超时、范围检查、提交、合并、清理）都在这里完成。
#
# 派活与收尾：
#   council.sh task     codex|agy|claude <任务> [--bg]  全自动派活（新任务或返工）；--bg 派出后立即返回
#   council.sh wait     <任务>                   等后台的 task / review 结束，打印结果
#   council.sh prepare  agy   <任务>             接力（可选）：准备 worktree 和任务副本，打印接任务的话
#   council.sh finish   <任务>                   收尾：收报告、范围检查、提交
#   council.sh tasks                             列出所有任务及状态
#   council.sh review   --task <任务> [--bg]     合并前审查任务分支（跳过执行者和主线程 COUNCIL_MAIN）
#   council.sh merge    <任务> [--into 分支] [--self-reviewed] [--skip-test]
#                                                在最新目标分支上测试通过后 squash 合并
#   council.sh clean    <任务> [--force]         删除 worktree 和分支（默认要求已合并）
# 只读会审与审查：
#   council.sh review   [--base 分支] [--uncommitted] [--focus 重点] [--out 目录]
#   council.sh design   <目录>                   方案会审：目录里要有 brief.md
#   council.sh design   [<目录>] --doc <文件>     评审现成文档：找问题、提修改建议
#   council.sh critique <目录>                   挑战 synthesis.md
# 自检：
#   council.sh doctor                            命令、登录、默认模型、系统沙箱、skill 安装
#
# <任务> 可以是任务目录路径，也可以是 .council/tasks/ 下的任务 id。
# 环境变量见 README.md（COUNCIL_AGENTS、COUNCIL_AGY_MODE、COUNCIL_TIMEOUT 等）。

set -uo pipefail

SELF=$0
AGENTS=${COUNCIL_AGENTS:-codex agy claude}
# 主线程是谁（claude / codex / agy）：自动审查和会审会跳过它，它自己审
MAIN=${COUNCIL_MAIN:-}
AGY_MODE=${COUNCIL_AGY_MODE:-auto}
KILL_GRACE=${COUNCIL_KILL_GRACE:-5}
MAX_DIFF=${COUNCIL_MAX_DIFF_BYTES:-200000}
CODEX_ARGS=${COUNCIL_CODEX_ARGS:-}
# 按用途选 Codex 模型和推理强度；设为空字符串表示沿用 ~/.codex/config.toml 的默认值。
# 默认用各家最新的模型；用户说换模型时改这里，同步 README、SKILL.md 和 tests/run.sh，再跑 doctor 核对
CODE_MODEL=${COUNCIL_CODEX_CODE_MODEL-gpt-6.3-astra}
CODE_EFFORT=${COUNCIL_CODEX_CODE_EFFORT-max}
DESIGN_MODEL=${COUNCIL_CODEX_DESIGN_MODEL-gpt-6.3-astra}
DESIGN_EFFORT=${COUNCIL_CODEX_DESIGN_EFFORT-max}
codex_model_args() { # code|design → -c model=... -c model_reasoning_effort=...
  local m e
  if [ "$1" = design ]; then m=$DESIGN_MODEL e=$DESIGN_EFFORT; else m=$CODE_MODEL e=$CODE_EFFORT; fi
  [ -n "$m" ] && printf -- "-c model=\"%s\" " "$m"
  [ -n "$e" ] && printf -- "-c model_reasoning_effort=\"%s\" " "$e"
  return 0
}
AGY_ARGS=${COUNCIL_AGY_ARGS:-}
AGY_SETTINGS=${COUNCIL_AGY_SETTINGS:-}
# agy 按用途选模型；设为空字符串表示不传 --model，沿用 agy 全局默认
AGY_CODE_MODEL=${COUNCIL_AGY_CODE_MODEL-gemini-4-neon-high}
AGY_DESIGN_MODEL=${COUNCIL_AGY_DESIGN_MODEL-gemini-4-neon-high}
AGY_AUTH_PATTERN=${COUNCIL_AGY_AUTH_PATTERN:-'(?i)api[ _-]?key'}
# Claude Code 当执行者 / 审查者（claude -p，用你自己的订阅登录）；模型设为空字符串表示沿用 Claude Code 的默认
CLAUDE_CODE_MODEL=${COUNCIL_CLAUDE_CODE_MODEL-claude-opus-5-5}
CLAUDE_DESIGN_MODEL=${COUNCIL_CLAUDE_DESIGN_MODEL-claude-opus-5-5}
CLAUDE_EFFORT=${COUNCIL_CLAUDE_EFFORT-high}
CLAUDE_ARGS=${COUNCIL_CLAUDE_ARGS:-}
CLAUDE_SETTINGS=${COUNCIL_CLAUDE_SETTINGS:-}

die() { echo "council: $*" >&2; exit 2; }
warn() { echo "council: $*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
usage() { sed -n '2,26p' "$SELF" | sed 's/^# \{0,1\}//'; exit 2; }
now() { date '+%Y-%m-%dT%H:%M:%S%z'; }

find_bin() { # <覆盖变量值> <命令名> <备选路径...>
  local v=$1 name=$2; shift 2
  if [ -n "$v" ]; then echo "$v"; return; fi
  if have "$name"; then command -v "$name"; return; fi
  local p; for p in "$@"; do [ -x "$p" ] && { echo "$p"; return; }; done
  echo ""
}
CODEX_BIN=$(find_bin "${COUNCIL_CODEX_BIN:-}" codex "$HOME/miniconda3/bin/codex" /opt/homebrew/bin/codex /usr/local/bin/codex)
AGY_BIN=$(find_bin "${COUNCIL_AGY_BIN:-}" agy "$HOME/.local/bin/agy")
SANDBOX_BIN=$(find_bin "${COUNCIL_SANDBOX_BIN:-}" sandbox-exec /usr/bin/sandbox-exec)
CLAUDE_BIN=$(find_bin "${COUNCIL_CLAUDE_BIN:-}" claude "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude)

# ======================================================================
# 超时：perl 实现，子进程放进独立进程组；超时先 TERM 整组，宽限后 KILL；超时退出码 124
# ======================================================================
PERL_TIMEOUT='
use strict; use POSIX ":sys_wait_h";
my ($t, $grace) = splice(@ARGV, 0, 2);
my $pid = fork; die "fork: $!" unless defined $pid;
if (!$pid) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV; print STDERR "无法执行 $ARGV[0]: $!\n"; POSIX::_exit(127); }
setpgrp($pid, $pid);
my $sig = "";
$SIG{TERM} = sub { $sig = "TERM" }; $SIG{INT} = sub { $sig = "INT" }; $SIG{HUP} = sub { $sig = "HUP" };
sub stop_group {
  kill "TERM", -$pid;
  my $end = time + $grace; my $reaped = 0;
  while (time < $end) {
    $reaped = 1 if !$reaped && waitpid($pid, WNOHANG) == $pid;
    last if $reaped && !kill(0, -$pid);
    select(undef, undef, undef, 0.2);
  }
  kill "KILL", -$pid; waitpid($pid, 0) unless $reaped;
}
my $deadline = $t > 0 ? time + $t : 0; my $st;
while (1) {
  my $r = waitpid($pid, WNOHANG);
  if ($r == $pid) { $st = $?; last }
  if ($sig) { stop_group(); exit 130 }
  if ($deadline && time >= $deadline) { print STDERR "\n[council] 超时 ${t}s，结束进程组\n"; stop_group(); exit 124 }
  select(undef, undef, undef, 0.2);
}
kill "TERM", -$pid;   # 领头进程已退出，清理它留下的后台进程
exit(($st & 127) ? 128 + ($st & 127) : $st >> 8);
'
CHILD=""
ON_ABORT=""
# run_to <超时秒> <stdin 文件> <stdout 文件> <stderr 文件(或 "-" 表示同 stdout)> <命令...>
run_to() {
  local t=$1 in=$2 out=$3 err=$4; shift 4
  if [ "$err" = - ]; then
    perl -e "$PERL_TIMEOUT" "$t" "$KILL_GRACE" "$@" < "$in" >> "$out" 2>&1 &
  else
    perl -e "$PERL_TIMEOUT" "$t" "$KILL_GRACE" "$@" < "$in" > "$out" 2>> "$err" &
  fi
  CHILD=$!
  wait "$CHILD"; local rc=$?
  CHILD=""
  return $rc
}

LOCKS=""
TMP_WTS=""
release_all() {
  local d
  for d in $TMP_WTS; do
    git -C "$ROOT" worktree remove --force "$d" >/dev/null 2>&1 || rm -rf "$d"
  done
  [ -n "$TMP_WTS" ] && git -C "$ROOT" worktree prune >/dev/null 2>&1
  TMP_WTS=""
  for d in $LOCKS; do
    [ "$(cat "$d/pid" 2>/dev/null)" = "$$" ] && rm -rf "$d"
  done
  LOCKS=""
}
on_signal() {
  if [ -n "$CHILD" ]; then kill -TERM "$CHILD" 2>/dev/null; wait "$CHILD" 2>/dev/null; fi
  if [ -n "$ON_ABORT" ]; then eval "$ON_ABORT"; fi
  release_all
  echo "council: 被中断" >&2
  exit 130
}
trap release_all EXIT
trap on_signal INT TERM HUP

acquire_lock() { # <目录>
  local d=$1/.lock pid age
  if ! mkdir "$d" 2>/dev/null; then
    pid=$(cat "$d/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      die "任务正被其他进程操作（pid ${pid}）；确认没有在运行后可删除 $d"
    fi
    if [ -z "$pid" ]; then
      age=$(perl -e 'print time - (stat shift)[9]' "$d" 2>/dev/null || echo 999)
      [ "$age" -lt 10 ] && die "任务正被其他进程操作（锁刚创建）"
    fi
    warn "发现残留的锁（pid ${pid:-?} 已不在），接管"
    rm -rf "$d"
    mkdir "$d" 2>/dev/null || die "加锁失败：$d"
  fi
  echo "$$" > "$d/pid"
  LOCKS="$LOCKS $d"
}

# ======================================================================
# status.json（perl JSON::PP 读写，原子替换）
# ======================================================================
sget() { # <字段>；数组按行输出
  [ -f "$TASK_DIR/status.json" ] || return 0
  F=$1 perl -MJSON::PP -0777 -ne 'my $j = eval { JSON::PP->new->utf8(0)->decode($_) } || {}; my $v = $j->{$ENV{F}};
    print ref($v) eq "ARRAY" ? join("\n", @$v) : (defined $v ? $v : "")' "$TASK_DIR/status.json"
}
sset() { # key=value ...（整数存成数字）；key@=文件 表示数组（文件每行一项）
  perl -MJSON::PP -MPOSIX -e '
    my $f = shift; my $j = {};
    if (-s $f) { local $/; open my $h, "<", $f or die; $j = eval { JSON::PP->new->utf8(0)->decode(scalar <$h>) } || {}; }
    for my $kv (@ARGV) {
      my ($k, $v) = split /=/, $kv, 2;
      if ($k =~ s/\@$//) { my @a; if (open my $h, "<", $v) { @a = map { chomp; $_ } grep { /\S/ } <$h>; } $j->{$k} = \@a; next }
      $j->{$k} = ($v =~ /^-?\d{1,15}$/ && $v !~ /^-?0\d/) ? $v + 0 : $v;
    }
    my @t = localtime; $j->{updated_at} = POSIX::strftime("%Y-%m-%dT%H:%M:%S%z", @t);
    open my $o, ">", "$f.tmp" or die "写 $f.tmp 失败: $!";
    print $o JSON::PP->new->utf8(0)->canonical->pretty->encode($j);
    close $o; rename "$f.tmp", $f or die;
  ' "$TASK_DIR/status.json" "$@" || die "写 status.json 失败"
}
perl -MPOSIX -e1 2>/dev/null || die "需要 perl"

# ======================================================================
# 仓库与配置
# ======================================================================
IN_GIT=1
ROOT=""
if GCD=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
  ROOT=$(cd "$GCD/.." && pwd -P)
else
  IN_GIT=0
  ROOT=$(pwd -P)
fi
COUNCIL_DIR="$ROOT/.council"
# worktree 默认建在项目所在磁盘：<项目上一级目录>/council-worktrees/（不放到内置盘的 HOME 下）
WT_ROOT=${COUNCIL_WORKTREE_ROOT:-$(dirname "$ROOT")/council-worktrees}
# 合并重复的 /、去掉末尾的 /：TMPDIR 这类以 / 结尾的路径拼出来会带 //，记录的路径就和工具看到的对不上
WT_ROOT=$(printf '%s' "$WT_ROOT" | tr -s /); [ "$WT_ROOT" = / ] || WT_ROOT=${WT_ROOT%/}
COUNCIL_INIT_CMD=""
COUNCIL_COPY_FILES=()
COUNCIL_AGY_WRITABLE=()
load_config() {
  if [ -f "$COUNCIL_DIR/config.sh" ]; then
    # shellcheck disable=SC1091
    . "$COUNCIL_DIR/config.sh" || die "加载 $COUNCIL_DIR/config.sh 失败"
  fi
}
ensure_exclude() {
  local ex; ex=$(git -C "$ROOT" rev-parse --path-format=absolute --git-path info/exclude) || return
  mkdir -p "$(dirname "$ex")"; touch "$ex"
  local p; for p in .council/ .council-task/; do
    grep -qxF "$p" "$ex" || printf '%s\n' "$p" >> "$ex"
  done
}
need_git() {
  [ "$IN_GIT" = 1 ] || die "需要在 git 仓库里运行"
  git -C "$ROOT" rev-parse --verify --quiet HEAD >/dev/null || die "仓库还没有提交"
  mkdir -p "$COUNCIL_DIR"
  ensure_exclude
}
repo_slug() { printf '%s-%s' "$(basename "$ROOT")" "$(printf '%s' "$ROOT" | shasum | cut -c1-8)"; }

# ======================================================================
# 任务单
# ======================================================================
TASK_DIR="" ID="" T_AGENT="" T_TEST="" T_SCOPE=() T_CONTRACT=() T_BODY=""
resolve_task() { # <路径或 id>
  local a=$1
  if [ -d "$a" ]; then TASK_DIR=$(cd "$a" && pwd -P)
  elif [ -d "$COUNCIL_DIR/tasks/$a" ]; then TASK_DIR=$(cd "$COUNCIL_DIR/tasks/$a" && pwd -P)
  else die "找不到任务：$a"; fi
}
PERL_PARSE='
use strict;
my $f = shift; open my $h, "<", $f or die "读不了 $f\n";
my @l = <$h>; chomp @l; s/\r$// for @l;
die "第一行必须是 ---\n" unless @l && $l[0] eq "---";
sub strip { my $s = shift; $s =~ s/(?:^|\s+)#.*$//; $s =~ s/^\s+|\s+$//g;
  $s = $1 if $s =~ /^"(.*)"$/ || $s =~ /^\x27(.*)\x27$/; return $s }
my ($i, $cur, %seen);
for ($i = 1; $i < @l; $i++) {
  my $x = $l[$i];
  last if $x eq "---";
  next if $x =~ /^\s*$/ || $x =~ /^\s*#/;
  if ($x =~ /^\s+-\s+(.*)$/) {
    die "列表项必须写在 scope: 或 contract: 下面：$x\n" unless $cur;
    my $v = strip($1); die "空的列表项：$x\n" if $v eq "";
    print "$cur\t$v\n"; next;
  }
  if ($x =~ /^([A-Za-z_]+):(?:\s+(.*))?$/) {
    my ($k, $v) = ($1, strip(defined $2 ? $2 : ""));
    die "未知字段：${k}（只支持 id / agent / scope / contract / test）\n" unless $k =~ /^(id|agent|scope|contract|test)$/;
    die "字段重复：$k\n" if $seen{$k}++;
    if ($k eq "scope" || $k eq "contract") {
      die "$k 必须写成列表，每项一行（  - 路径）\n" if $v ne ""; $cur = $k;
    } else { $cur = undef; print "$k\t$v\n" }
    next;
  }
  die "无法解析的头部行：$x\n";
}
die "头部缺少结束的 ---\n" if $i >= @l;
'
valid_path() { # 范围项、契约项、复制文件：相对路径，不含 ..
  case "$1" in
    /*|..|../*|*/..|*/../*|'') return 1 ;;
    .council-task|.council-task/*|.git|.git/*) return 1 ;;
  esac
  return 0
}
parse_task() { # <task.md> → 全局 T_*
  local f=$1 out k v
  [ -f "$f" ] || die "缺少任务单：$f"
  out=$(perl -e "$PERL_PARSE" "$f" 2>&1) || die "任务单头部格式错误（${f}）：$out"
  ID="" T_AGENT="" T_TEST="" T_SCOPE=() T_CONTRACT=()
  while IFS=$'\t' read -r k v; do
    case "$k" in
      id) ID=$v ;;
      agent) T_AGENT=$v ;;
      test) T_TEST=$v ;;
      scope) v=${v#./}; valid_path "$v" || die "scope 路径不合法：$v"; T_SCOPE+=("$v") ;;
      contract) v=${v#./}; valid_path "$v" || die "contract 路径不合法：$v"; T_CONTRACT+=("$v") ;;
    esac
  done <<EOF
$out
EOF
  [ -n "$ID" ] || die "任务单缺少 id"
  case "$ID" in *[!A-Za-z0-9._-]*|.*) die "id 只能包含字母、数字、. _ -：$ID" ;; esac
  [ "$ID" = "$(basename "$(dirname "$f")")" ] || [ "$(basename "$f")" != task.md ] \
    || die "任务单 id（${ID}）和目录名（$(basename "$(dirname "$f")")）不一致"
  case "$T_AGENT" in codex|agy|claude) ;; *) die "agent 必须是 codex / agy / claude：${T_AGENT:-空}" ;; esac
  [ ${#T_SCOPE[@]} -gt 0 ] || die "任务单缺少 scope（至少一项）"
}
task_body() { # 任务单头部之后的正文
  awk 'NR==1 && $0=="---"{h=1; next} h && $0=="---"{h=0; b=1; next} b{print}' "$1"
}

WT="" BR=""
load_task() { # <任务参数> → TASK_DIR、ID、WT、BR，读快照之外的 task.md
  resolve_task "$1"
  parse_task "$TASK_DIR/task.md"
  BR="council/$ID"
  WT=$(sget worktree)
  [ -n "$WT" ] || WT="$WT_ROOT/$(repo_slug)/$ID"
}
load_snapshot() { # 范围检查只认快照
  [ -f "$TASK_DIR/task.snapshot.md" ] || die "缺少 task.snapshot.md（任务还没派出过？）"
  parse_task "$TASK_DIR/task.snapshot.md"
}

# ======================================================================
# worktree 准备：新建或复用；新建时复制配置文件、运行初始化命令
# ======================================================================
setup_tree() { # <目录> <日志> → 复制文件、跑初始化；把此时所有脏路径写进 <目录>/.. 外的列表（由调用方决定）
  local dir=$1 log=$2 f
  local n=${#COUNCIL_COPY_FILES[@]}
  if [ "$n" -gt 0 ]; then
    for f in "${COUNCIL_COPY_FILES[@]}"; do
      valid_path "$f" || { warn "跳过不合法的复制路径：$f"; continue; }
      if git -C "$dir" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then
        warn "跳过复制 ${f}：它已被 git 跟踪，worktree 里已有提交的版本"; continue
      fi
      [ -e "$ROOT/$f" ] || { warn "跳过复制 ${f}：主仓库里不存在"; continue; }
      mkdir -p "$dir/$(dirname "$f")"
      cp -Rp "$ROOT/$f" "$dir/$f"
    done
  fi
  if [ -n "$COUNCIL_INIT_CMD" ]; then
    echo "[council] 初始化：$COUNCIL_INIT_CMD" >> "$log"
    (cd "$dir" && bash -c "$COUNCIL_INIT_CMD") >> "$log" 2>&1 || return 1
  fi
  return 0
}
dirty_paths() { # <目录> → 以 NUL 分隔的所有脏路径（含重命名两侧）
  git -C "$1" status --porcelain=v1 -z -uall | perl -0 -ne '
    chomp; if ($skip) { $skip = 0; print "$_\0"; next }
    my $xy = substr($_, 0, 2); print substr($_, 3), "\0"; $skip = 1 if $xy =~ /[RC]/;'
}
prepare_worktree() { # 设置 WT、BR；新建时记录 base 和 target
  local log=$1 target base
  BR="council/$ID"
  if [ -d "$WT" ] && git -C "$WT" rev-parse --git-dir >/dev/null 2>&1; then
    local cur; cur=$(git -C "$WT" symbolic-ref -q --short HEAD || true)
    [ "$cur" = "$BR" ] || die "worktree $WT 不在分支 $BR 上（当前：${cur:-分离 HEAD}），请主线程处理"
    return 0
  fi
  [ -e "$WT" ] && die "$WT 已存在但不是 git worktree"
  git -C "$ROOT" worktree prune
  mkdir -p "$(dirname "$WT")"
  if git -C "$ROOT" show-ref --verify --quiet "refs/heads/$BR"; then
    [ -n "$(sget base)" ] || die "分支 $BR 已存在，但不是 council 为这个任务建的"
    warn "worktree 不在了，从已有分支 $BR 重建"
    git -C "$ROOT" worktree add -q "$WT" "$BR" >> "$log" 2>&1 || die "git worktree add 失败，见 $log"
  else
    target=$(git -C "$ROOT" symbolic-ref -q --short HEAD) || die "主仓库处于分离 HEAD，无法确定目标分支"
    base=$(git -C "$ROOT" rev-parse --verify "refs/heads/$target^{commit}")
    git -C "$ROOT" worktree add -q -b "$BR" "$WT" "$base" >> "$log" 2>&1 || die "git worktree add 失败，见 $log"
    sset "target=$target" "base=$base" "branch=$BR" "worktree=$WT" "created_at=$(now)"
  fi
  setup_tree "$WT" "$log" || { sset state=failed "result=初始化命令失败"; echo "状态：failed（初始化命令失败，日志：${log}）"; exit 1; }
  # 初始化之后的脏文件（复制进来的配置、生成物）记为排除项：不参与范围检查，也不提交
  dirty_paths "$WT" > "$TASK_DIR/.excluded"
}

# 计算下一轮次，检查状态是否允许派活
next_round() {
  local state round
  state=$(sget state); round=$(sget round); round=${round:-0}
  case "$state" in
    "") ROUND=1 ;;
    finished|reviewed|review-pending)
      [ -f "$TASK_DIR/feedback-r$round.md" ] \
        || die "第 $round 轮已完成；返工前先写返工意见 $TASK_DIR/feedback-r$round.md"
      ROUND=$((round + 1)) ;;
    failed|timeout|no-changes|stale-report|out-of-scope|prepared|done|running)
      ROUND=$((round + 1)) ;;
    merged|cleaned) die "任务已 ${state}，不能再派活" ;;
    *) die "未知状态：$state" ;;
  esac
}

# 派活共用：快照、worktree、任务副本
dispatch_common() { # <agent>
  local agent=$1 log
  [ "$T_AGENT" = "$agent" ] || die "任务单里 agent 是 ${T_AGENT}，不是 ${agent}；先改 task.md"
  next_round
  log="$TASK_DIR/.$agent-r$ROUND.log"
  : > "$log"
  cp "$TASK_DIR/task.md" "$TASK_DIR/task.snapshot.md"
  prepare_worktree "$log"
  local rb; rb=$(git -C "$WT" rev-parse HEAD)
  mkdir -p "$WT/.council-task"
  cp "$TASK_DIR/task.snapshot.md" "$WT/.council-task/task.md"
  local f; for f in "$TASK_DIR"/feedback-r*.md; do [ -f "$f" ] && cp "$f" "$WT/.council-task/"; done
  # 上一轮的报告归档，避免被当成本轮报告
  for f in "$WT/.council-task/$agent"-report-r*.md; do
    [ -f "$f" ] || continue
    mkdir -p "$WT/.council-task/archive"; mv -f "$f" "$WT/.council-task/archive/"
  done
  sset "id=$ID" "agent=$agent" "round=$ROUND" "round_base=$rb" "worktree=$WT" "branch=$BR" \
       "dispatched_at=$(now)" "dispatched_epoch=$(date +%s)" "exit_code=" "result=" "reviewed_head=" "review="
  LOG=$log
}

# ======================================================================
# 范围检查（基准提交以来的全部改动：已提交 + 未提交，重命名两侧都查）
# 输出：C<TAB>路径（改了契约）/ O<TAB>路径（超出范围）
# ======================================================================
PERL_SCOPE='
use strict;
my ($scopef, $contractf, $exclf, $difff, $statf) = @ARGV;
sub lines { my $f = shift; open my $h, "<", $f or return (); local $/ = "\n"; my @a = map { chomp; $_ } grep { length > 1 } <$h>; @a }
sub nul { my $f = shift; open my $h, "<", $f or return (); local $/; my $s = <$h>; $s = "" unless defined $s; split /\0/, $s }
my @scope = lines($scopef); my @contract = lines($contractf);
my %excl = map { $_ => 1 } grep { length } nul($exclf);
sub hit { my ($p, @list) = @_; for my $e (@list) { (my $d = $e) =~ s{/+$}{}; return 1 if $p eq $d || index($p, "$d/") == 0 } 0 }
my %paths;
my @d = nul($difff);
for (my $i = 0; $i < @d; ) { my $s = $d[$i++]; if ($s =~ /^[RC]/) { $paths{$d[$i++]} = 1; $paths{$d[$i++]} = 1 } else { $paths{$d[$i++]} = 1 } }
my @s = nul($statf);
for (my $i = 0; $i < @s; ) { my $e = $s[$i++]; next unless length($e) > 3; my $xy = substr($e, 0, 2); $paths{substr($e, 3)} = 1; $paths{$s[$i++]} = 1 if $xy =~ /[RC]/ }
for my $p (sort keys %paths) {
  next if !defined $p || $p eq "" || $excl{$p} || $p =~ m{^\.council-task(/|$)};
  if (hit($p, @contract)) { print "C\t$p\n" } elsif (!hit($p, @scope)) { print "O\t$p\n" }
}
'
scope_check() { # → $TASK_DIR/.scope-result
  local base tmp=$TASK_DIR/.scope
  base=$(sget base)
  mkdir -p "$tmp"
  printf '%s\n' "${T_SCOPE[@]}" > "$tmp/scope"
  if [ ${#T_CONTRACT[@]} -gt 0 ]; then printf '%s\n' "${T_CONTRACT[@]}" > "$tmp/contract"; else : > "$tmp/contract"; fi
  git -C "$WT" diff --name-status -z -M "$base" HEAD > "$tmp/diff" || die "git diff 失败"
  git -C "$WT" status --porcelain=v1 -z -uall > "$tmp/status" || die "git status 失败"
  touch "$TASK_DIR/.excluded"
  perl -e "$PERL_SCOPE" "$tmp/scope" "$tmp/contract" "$TASK_DIR/.excluded" "$tmp/diff" "$tmp/status" > "$TASK_DIR/.scope-result"
}

# ======================================================================
# 收尾：范围检查 → 提交（task 和 finish 共用）
# ======================================================================
print_summary() { # <状态> [说明]
  echo "任务：$ID  执行者：$(sget agent)  轮次：$(sget round)"
  echo "状态：$1${2:+（$2）}"
  [ -e "$TASK_DIR/report-latest.md" ] && echo "报告：$TASK_DIR/report-latest.md"
  echo "分支：$BR  worktree：$WT"
}
collect_and_commit() {
  local agent round base rb head
  agent=$(sget agent); round=$(sget round); base=$(sget base); rb=$(sget round_base)
  load_snapshot
  local cur; cur=$(git -C "$WT" symbolic-ref -q --short HEAD || true)
  if [ "$cur" != "$BR" ]; then
    sset state=failed "result=执行者切换了分支（当前：${cur:-分离 HEAD}）"
    print_summary failed "执行者切换了分支，请主线程处理"; return 1
  fi
  if ! git -C "$WT" merge-base --is-ancestor "$base" HEAD; then
    sset state=failed "result=任务分支不再包含基准提交"
    print_summary failed "任务分支不再包含基准提交 ${base:0:12}，请主线程处理"; return 1
  fi
  scope_check
  if [ -s "$TASK_DIR/.scope-result" ]; then
    cut -f2- "$TASK_DIR/.scope-result" > "$TASK_DIR/.scope/oos"
    sset state=out-of-scope "out_of_scope@=$TASK_DIR/.scope/oos" "result=越界或改了契约，未提交"
    print_summary out-of-scope "未提交，现场已保留"
    local k p
    while IFS=$'\t' read -r k p; do
      if [ "$k" = C ]; then echo "  改了契约：$p"; else echo "  越界：$p"; fi
    done < "$TASK_DIR/.scope-result"
    return 1
  fi
  : > "$TASK_DIR/.scope/oos"
  sset "out_of_scope@=$TASK_DIR/.scope/oos"
  # 提交：把执行者自己的提交（如果有）连同未提交改动合成本轮的一个提交
  head=$(git -C "$WT" rev-parse HEAD)
  [ "$head" != "$rb" ] && git -C "$WT" reset -q --soft "$rb"
  git -C "$WT" add -A
  if [ -s "$TASK_DIR/.excluded" ]; then
    git -C "$WT" reset -q --pathspec-from-file="$TASK_DIR/.excluded" --pathspec-file-nul 2>/dev/null || true
  fi
  if git -C "$WT" diff --cached --quiet; then
    sset state=no-changes "result=本轮没有任何改动"
    print_summary no-changes; return 1
  fi
  git -C "$WT" commit -q --no-verify -m "council($ID): $agent 第 $round 轮" \
    -m "执行者：$agent
轮次：$round
任务：$ID" >> "$TASK_DIR/.$agent-r$round.log" 2>&1 \
    || { sset state=failed "result=提交失败"; print_summary failed "提交失败，见 $TASK_DIR/.$agent-r$round.log"; return 1; }
  sset state=finished "head=$(git -C "$WT" rev-parse HEAD)" "finished_at=$(now)" "result=已提交"
  # 脚本自己复跑一次测试，不依赖执行者的自述；结果只用于汇报，不改变状态（合并时还会在最新代码上再跑）
  local tr=""
  if [ -n "$T_TEST" ] && [ "${COUNCIL_POSTCHECK:-1}" = 1 ]; then
    local tl="$TASK_DIR/.test-r$round.log" trc
    : > "$tl"
    ( cd "$WT" && run_to "${COUNCIL_TIMEOUT:-1800}" /dev/null "$tl" - bash -c "$T_TEST" )
    trc=$?
    if [ "$trc" = 0 ]; then tr="通过"; else tr="失败（退出码 ${trc}，日志 ${tl}）"; fi
    sset "test_result=$tr"
  fi
  print_summary finished
  [ -n "$tr" ] && echo "脚本复跑测试：$tr"
  return 0
}
link_report() { # <文件名>
  ln -sfn "$1" "$TASK_DIR/report-latest.md"
}

# ======================================================================
# agy API key 模式：防误用检查（所有自动调用 agy 的入口共用）
# ======================================================================
AGY_GUARD_REASON=""
agy_guard() {
  AGY_GUARD_REASON=""
  [ "$AGY_MODE" = apikey ] || { AGY_GUARD_REASON="COUNCIL_AGY_MODE 不是 apikey"; return 1; }
  [ -n "$AGY_BIN" ] || { AGY_GUARD_REASON="找不到 agy 命令"; return 1; }
  [ -n "${GEMINI_API_KEY:-}" ] || { AGY_GUARD_REASON="GEMINI_API_KEY 为空，拒绝运行（不会回落到个人账号）"; return 1; }
  local v
  for v in $(compgen -e); do
    case "$v" in
      GOOGLE_GENAI_USE_VERTEXAI|GOOGLE_GENAI_USE_GCA|CODE_ASSIST_ENDPOINT|GOOGLE_VERTEX_BASE_URL)
        AGY_GUARD_REASON="检测到会改道请求的变量 ${v}，拒绝运行"; return 1 ;;
      GEMINI_*|GOOGLE_*|ANTIGRAVITY_*|AGY_*|CLOUDCODE_*)
        case "$v" in *BASE_URL*|*ENDPOINT*|*API_BASE*|*_HOST|*_URL)
          AGY_GUARD_REASON="检测到会改道请求的变量 ${v}，拒绝运行"; return 1 ;;
        esac ;;
    esac
  done
  return 0
}
agy_auth_ok() { # <日志...>：日志里必须能看出使用了 API 认证
  local f
  for f in "$@"; do
    [ -f "$f" ] || continue
    P=$AGY_AUTH_PATTERN perl -e 'local $/; my $s = <STDIN>; $s = "" unless defined $s; exit($s =~ /$ENV{P}/ ? 0 : 1)' < "$f" && return 0
  done
  return 1
}
# ======================================================================
# agy 自动调用（auto / apikey 模式）：外层 macOS 系统沙箱 + 当次 --settings
# 写入边界由 sandbox-exec 保证，不依赖 agy 自己的权限设置（第 3.2、11.2 节）
# ======================================================================
sbq() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; printf '"%s"' "$s"; }
realdir() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
agy_profile() { # <输出文件> <可写目录（空 = 只读）> [给谁：agy（默认）| claude]
  local out=$1 w=$2 who=${3:-agy} h p
  h=$(realdir "$HOME")
  {
    echo '(version 1)'
    echo '(allow default)'
    echo '(deny file-write*)'
    echo '(allow file-write*'
    if [ -n "$w" ]; then
      local rw; rw=$(realdir "$w")
      echo "  (subpath $(sbq "$rw"))"
      # 外置盘上的原子写入（先写临时文件再替换）用的是该卷根目录下的 .TemporaryItems
      case "$rw" in /Volumes/*/*) local vol=${rw#/Volumes/}; vol=${vol%%/*}; echo "  (subpath $(sbq "/Volumes/$vol/.TemporaryItems"))" ;; esac
    fi
    for p in "$h/.gemini" "$h/Library/Caches" "$h/Library/Application Support" /private/var/folders /private/tmp; do
      echo "  (subpath $(sbq "$p"))"
    done
    # Claude Code 要写会话记录和 ~/.claude.json（含原子写入的临时文件）
    if [ "$who" = claude ]; then
      echo "  (subpath $(sbq "$h/.claude"))"
      echo "  (regex #\"^$(printf '%s' "$h" | sed 's/[.[\*^$()+?{|]/\\&/g')/\\.claude\\.json\")"
    fi
    if [ ${#COUNCIL_AGY_WRITABLE[@]} -gt 0 ]; then
      for p in "${COUNCIL_AGY_WRITABLE[@]}"; do
        case "$p" in "~/"*) p="$h/${p#\~/}" ;; esac
        case "$p" in /*) echo "  (subpath $(sbq "$(realdir "$p")"))" ;; *) warn "COUNCIL_AGY_WRITABLE 只接受绝对路径或 ~/ 开头：$p" ;; esac
      done
    fi
    echo '  (regex #"^/dev/"))'
    echo "(deny file-write* (literal $(sbq "$h/.gemini/antigravity-cli/settings.json")) (literal $(sbq "$h/.claude/settings.json")) (literal $(sbq "$h/.claude/settings.local.json")))"
    echo "(deny file-read* file-write* (subpath $(sbq "$h/.ssh")) (subpath $(sbq "$h/.aws")) (subpath $(sbq "$h/.gnupg")))"
  } > "$out"
}
sandbox_ok() {
  [ -n "$SANDBOX_BIN" ] || return 1
  local p rc
  p=$(mktemp "${TMPDIR:-/tmp}/council-sb.XXXXXX") || return 1
  agy_profile "$p" ""
  "$SANDBOX_BIN" -f "$p" /usr/bin/true >/dev/null 2>&1; rc=$?
  rm -f "$p"
  return $rc
}
AGY_REASON=""
agy_available() { # auto / apikey 模式下能否自动调用 agy；原因放 AGY_REASON
  AGY_REASON=""
  case "$AGY_MODE" in
    relay) AGY_REASON="接力模式下不自动调用 agy"; return 1 ;;
    apikey) agy_guard || { AGY_REASON="API key 模式防误用检查未通过：$AGY_GUARD_REASON"; return 1; } ;;
    auto) [ -n "$AGY_BIN" ] || { AGY_REASON="找不到 agy 命令（可设 COUNCIL_AGY_BIN）"; return 1; } ;;
    *) AGY_REASON="COUNCIL_AGY_MODE 只能是 auto / relay / apikey"; return 1 ;;
  esac
  sandbox_ok || { AGY_REASON="系统沙箱 sandbox-exec 不可用，不能自动运行 agy"; return 1; }
  return 0
}
agy_settings_json() { # <用途 code|review|design> → 当次 --settings 的 JSON
  U=$1 TESTCMD=${T_TEST:-} MODE=$AGY_MODE EXTRA=$AGY_SETTINGS perl -MJSON::PP -e '
    my @allow = map { "command($_)" } ("git status", "git diff", "git log", "git show");
    push @allow, "command($ENV{TESTCMD})" if $ENV{U} eq "code" && length $ENV{TESTCMD};
    my $s = { enableTerminalSandbox => JSON::PP::false, permissions => { allow => \@allow } };
    $s->{modelProvider} = "gemini" if $ENV{MODE} eq "apikey";
    if (length $ENV{EXTRA}) {
      my $e = eval { JSON::PP->new->utf8(0)->decode($ENV{EXTRA}) };
      die "COUNCIL_AGY_SETTINGS 不是合法的 JSON 对象\n" unless ref $e eq "HASH";
      for my $k (keys %$e) {
        if ($k eq "permissions" && ref $e->{$k} eq "HASH") {
          push @{ $s->{permissions}{$_} }, @{ $e->{$k}{$_} } for keys %{ $e->{$k} };
        } else { $s->{$k} = $e->{$k} }
      }
    }
    print JSON::PP->new->utf8(0)->canonical->encode($s);'
}
PERL_AGY_JSON='
use strict; use JSON::PP;
my ($in, $out) = @ARGV;
open my $h, "<", $in or do { print STDERR "[council] 没有 agy 输出\n"; exit 1 };
local $/; my $raw = <$h>; $raw = "" unless defined $raw;
my $j = eval { JSON::PP->new->utf8(0)->decode($raw) };
if (!$j) { for my $l (reverse split /\n/, $raw) { next unless $l =~ /^\s*\{/; $j = eval { JSON::PP->new->utf8(0)->decode($l) }; last if $j } }
if (ref $j ne "HASH") { print STDERR "[council] agy 输出不是 JSON\n"; exit 1 }
my $st = defined $j->{status} ? $j->{status} : "";
my $r = defined $j->{response} ? $j->{response} : "";
if ($st ne "SUCCESS") { print STDERR "[council] agy status=$st", ($j->{error} ? " error=" . (ref $j->{error} ? encode_json($j->{error}) : $j->{error}) : ""), "\n"; exit 1 }
if ($r !~ /\S/) { print STDERR "[council] agy 回复为空（常见原因：需要的权限在无头模式下被自动拒绝）\n"; exit 1 }
open my $o, ">", $out or die; print $o $r; print $o "\n" unless $r =~ /\n\z/; close $o;
'
# run_agy <用途 code|review|design> <超时> <工作目录> <prompt 文件> <输出> <日志> <可写目录（空 = 只读）>
# 退出码：0 成功；124 超时；86 看不出用了 API key；87 系统沙箱不可用；88 agy 没给出有效结果
run_agy() {
  local use=$1 t=$2 dir=$3 pf=$4 out=$5 log=$6 wdir=$7 rc model settings prof json clilog=""
  prof="$log.sb"; json="$log.json"
  : >> "$log"
  agy_profile "$prof" "$wdir"
  if ! "$SANDBOX_BIN" -f "$prof" /usr/bin/true >/dev/null 2>&1; then
    echo "[council] sandbox-exec 不可用，拒绝在没有系统沙箱的情况下运行 agy" >> "$log"; return 87
  fi
  settings=$(agy_settings_json "$use" 2>>"$log") || return 88
  if [ "$use" = design ]; then model=$AGY_DESIGN_MODEL; else model=$AGY_CODE_MODEL; fi
  set -- "$AGY_BIN" -p "$(cat "$pf")"
  [ -n "$model" ] && set -- "$@" --model "$model"
  set -- "$@" --settings "$settings" --output-format json
  if [ "$AGY_MODE" = apikey ]; then
    clilog=$(mktemp "${TMPDIR:-/tmp}/council-agy-log.XXXXXX")
    set -- "$@" --log-file "$clilog"
  fi
  rm -f "$out"
  # shellcheck disable=SC2086
  ( cd "$dir" && export GIT_OPTIONAL_LOCKS=0 COUNCIL_SANDBOX=1 COUNCIL_AGY_SANDBOX=1 && run_to "$t" /dev/null "$json" "$log" "$SANDBOX_BIN" -f "$prof" "$@" $AGY_ARGS )
  rc=$?
  if [ -n "$clilog" ]; then
    if [ "$rc" = 0 ] && ! agy_auth_ok "$log" "$clilog"; then
      echo "[council] 日志里看不出使用了 API key 认证，判为失败" >> "$log"; rc=86
    fi
    cat "$clilog" >> "$log" 2>/dev/null; rm -f "$clilog"
  fi
  [ "$rc" = 0 ] || return "$rc"
  perl -e "$PERL_AGY_JSON" "$json" "$out" 2>> "$log" || return 88
  return 0
}
agy_fail_reason() { # <退出码> <日志> → 一句话
  case "$1" in
    86) echo "日志里看不出使用了 API key 认证" ;;
    87) echo "系统沙箱 sandbox-exec 不可用" ;;
    88) echo "没有给出有效结果（出错或回复为空）" ;;
    *) echo "退出码 $1" ;;
  esac
}

# ======================================================================
# Claude Code 自动调用（claude -p，用你自己的订阅登录）：外层系统沙箱 + 当次 --settings
# 官方说明允许用自己的订阅登录未修改的 Claude Code 无头运行；和交互使用共用订阅额度
# ======================================================================
CLAUDE_REASON=""
claude_available() {
  CLAUDE_REASON=""
  [ -n "$CLAUDE_BIN" ] || { CLAUDE_REASON="找不到 claude 命令（可设 COUNCIL_CLAUDE_BIN）"; return 1; }
  sandbox_ok || { CLAUDE_REASON="系统沙箱 sandbox-exec 不可用，不能自动运行 claude"; return 1; }
  return 0
}
claude_settings_json() { # → 当次 --settings：关掉 Claude Code 自己的沙箱（外层已有，嵌套起不来），禁止写工作目录外
  EXTRA=$CLAUDE_SETTINGS perl -MJSON::PP -e '
    my $s = { sandbox => { enabled => JSON::PP::false },
              permissions => { blockWritesOutsideWorkingDirectories => JSON::PP::true } };
    if (length $ENV{EXTRA}) {
      my $e = eval { JSON::PP->new->utf8(0)->decode($ENV{EXTRA}) };
      die "COUNCIL_CLAUDE_SETTINGS 不是合法的 JSON 对象\n" unless ref $e eq "HASH";
      for my $k (keys %$e) {
        if (ref $e->{$k} eq "HASH" && ref $s->{$k} eq "HASH") { $s->{$k}{$_} = $e->{$k}{$_} for keys %{ $e->{$k} } }
        else { $s->{$k} = $e->{$k} }
      }
    }
    print JSON::PP->new->utf8(0)->canonical->encode($s);'
}
PERL_CLAUDE_JSON='
use strict; use JSON::PP;
my ($in, $out) = @ARGV;
open my $h, "<", $in or do { print STDERR "[council] 没有 claude 输出\n"; exit 1 };
local $/; my $raw = <$h>; $raw = "" unless defined $raw;
my $j = eval { JSON::PP->new->utf8(0)->decode($raw) };
if (!$j) { for my $l (reverse split /\n/, $raw) { next unless $l =~ /^\s*\{/; $j = eval { JSON::PP->new->utf8(0)->decode($l) }; last if $j } }
if (ref $j ne "HASH") { print STDERR "[council] claude 输出不是 JSON\n"; exit 1 }
my $r = defined $j->{result} ? $j->{result} : "";
if ($j->{is_error}) { print STDERR "[council] claude is_error=true：", substr($r, 0, 300), "\n"; exit 1 }
if ($r !~ /\S/) { print STDERR "[council] claude 回复为空\n"; exit 1 }
open my $o, ">", $out or die; print $o $r; print $o "\n" unless $r =~ /\n\z/; close $o;
'
# run_claude <用途 code|review|design> <超时> <工作目录> <prompt 文件> <输出> <日志> <可写目录（空 = 只读）>
# 退出码：0 成功；124 超时；87 系统沙箱不可用；88 没给出有效结果
run_claude() {
  local use=$1 t=$2 dir=$3 pf=$4 out=$5 log=$6 wdir=$7 rc model settings prof json
  prof="$log.sb"; json="$log.json"
  : >> "$log"
  agy_profile "$prof" "$wdir" claude
  if ! "$SANDBOX_BIN" -f "$prof" /usr/bin/true >/dev/null 2>&1; then
    echo "[council] sandbox-exec 不可用，拒绝在没有系统沙箱的情况下运行 claude" >> "$log"; return 87
  fi
  settings=$(claude_settings_json 2>>"$log") || return 88
  if [ "$use" = design ]; then model=$CLAUDE_DESIGN_MODEL; else model=$CLAUDE_CODE_MODEL; fi
  set -- "$CLAUDE_BIN" -p "$(cat "$pf")" --permission-mode dontAsk --output-format json --settings "$settings"
  [ -n "$model" ] && set -- "$@" --model "$model"
  [ -n "$CLAUDE_EFFORT" ] && set -- "$@" --effort "$CLAUDE_EFFORT"
  # 只放行需要的工具；写代码时才给 Edit / Write 和任务单的测试命令
  set -- "$@" --allowedTools Read Glob Grep "Bash(git status *)" "Bash(git diff *)" "Bash(git log *)" "Bash(git show *)"
  if [ "$use" = code ]; then
    set -- "$@" Edit MultiEdit Write
    [ -n "${T_TEST:-}" ] && set -- "$@" "Bash($T_TEST)"
  fi
  rm -f "$out"
  # shellcheck disable=SC2086
  ( cd "$dir" && unset ANTHROPIC_API_KEY && export GIT_OPTIONAL_LOCKS=0 COUNCIL_SANDBOX=1 COUNCIL_AGY_SANDBOX=1 \
      && run_to "$t" /dev/null "$json" "$log" "$SANDBOX_BIN" -f "$prof" "$@" $CLAUDE_ARGS )
  rc=$?
  [ "$rc" = 0 ] || { [ -s "$json" ] && perl -e "$PERL_CLAUDE_JSON" "$json" /dev/null 2>> "$log"; return "$rc"; }
  perl -e "$PERL_CLAUDE_JSON" "$json" "$out" 2>> "$log" || return 88
  return 0
}
# 主线程和执行者各自不同；审查、会审跳过它们
worker_available() { # <codex|agy|claude> → 0/1，原因放 WORKER_REASON
  WORKER_REASON=""
  case "$1" in
    codex) [ -n "$CODEX_BIN" ] || { WORKER_REASON="找不到 codex 命令"; return 1; } ;;
    agy) agy_available || { WORKER_REASON=$AGY_REASON; return 1; } ;;
    claude) claude_available || { WORKER_REASON=$CLAUDE_REASON; return 1; } ;;
    *) WORKER_REASON="不支持（可选 codex / agy / claude）"; return 1 ;;
  esac
}

# ======================================================================
# 命令：task / prepare / finish
# ======================================================================
build_task_prompt() { # <agent>
  local agent=$1 prev=$((ROUND - 1))
  cat <<EOF
你是 council 派活的执行者（${agent}）。任务 id：${ID}，当前是第 $ROUND 轮。
当前工作目录是这个任务专用的 git worktree（分支 ${BR}）。任务单副本在 .council-task/task.md，内容也附在下方。

规则：
1. 只修改任务单 scope 列出的路径；contract 列出的文件只读，不许改（即使它位于 scope 之内）。
2. 不要 git commit，不要切换分支，不要改动 .council-task/ 里的任务单和反馈文件。提交由脚本完成。
3. 完成后运行任务单 test 字段的测试命令${T_TEST:+：$T_TEST}，修到通过为止；确实无法通过时在报告里说明。
4. 你最后的回复就是本轮报告。第一行写"任务 $ID 第 $ROUND 轮"，然后写：改了什么、测试结果、未解决的问题、对契约的疑问。
EOF
  if [ "$agent" != codex ]; then
    echo "   这是无头调用，不会有人回答你的问题，不要等待确认；遇到问题写进报告后结束。"
    [ "$agent" = agy ] && echo "   同时把同样的报告写入 .council-task/agy-report-r$ROUND.md。"
    echo "5. 运行环境：你已经在系统沙箱里，只能写当前 worktree；不要使用子 agent，不要新建 worktree。"
    [ "$agent" = agy ] && echo "   运行命令时不要再用终端沙箱（BypassSandbox: true），否则会报 sandbox_apply: Operation not permitted。"
    echo "   只有这些命令会被允许：${T_TEST:+测试命令 \`$T_TEST\`（必须原样运行，不要加参数或改写）、}git status、git diff、git log、git show。读文件请用读文件工具。"
  fi
  if [ "$ROUND" -gt 1 ] && [ -f "$TASK_DIR/feedback-r$prev.md" ]; then
    cat <<EOF
5. 这是返工。只修下面返工意见（.council-task/feedback-r$prev.md）提到的问题，并在报告里逐条回应。

===== 返工意见 feedback-r$prev.md =====
EOF
    cat "$TASK_DIR/feedback-r$prev.md"
  elif [ "$ROUND" -gt 1 ]; then
    printf '5. 上一轮没有正常完成（%s），工作区里可能留有上一轮的改动，请检查后继续。\n' "$(sget result)"
  fi
  printf '\n===== 任务单 task.md =====\n'
  cat "$TASK_DIR/task.snapshot.md"
}

cmd_task() {
  local bg=0 a args=()
  for a in "$@"; do if [ "$a" = --bg ]; then bg=1; else args+=("$a"); fi; done
  [ ${#args[@]} -ge 2 ] || die "用法：council.sh task codex|agy|claude <任务> [--bg]"
  set -- "${args[@]}"
  local agent=$1; shift
  need_git; load_config
  case "$agent" in
    codex) [ -n "$CODEX_BIN" ] || die "找不到 codex 命令（可设 COUNCIL_CODEX_BIN）" ;;
    agy)
      [ "$AGY_MODE" != relay ] || die "接力模式下 agy 不能自动运行；请用 council.sh prepare agy <任务>"
      agy_available || die "不能自动运行 agy：${AGY_REASON}。可以用 council.sh prepare agy <任务> 接力，或改派给 codex" ;;
    claude) claude_available || die "不能自动运行 claude：${CLAUDE_REASON}。可以改派给 codex 或 agy" ;;
    *) die "未知执行者：${agent}（可选 codex / agy / claude）" ;;
  esac
  load_task "$1"
  [ "$bg" = 1 ] && start_bg task "$agent" "$1"
  acquire_lock "$TASK_DIR"
  dispatch_common "$agent"
  local t=${COUNCIL_TIMEOUT:-1800} pf="$TASK_DIR/.prompt-r$ROUND.md" rep="$agent-report-r$ROUND.md" rc
  build_task_prompt "$agent" > "$pf"
  sset state=running "started_at=$(now)"
  ON_ABORT='sset state=failed "result=被中断"'
  echo "已派给 ${agent}：任务 $ID 第 $ROUND 轮（超时 ${t}s，日志 ${LOG}）"
  rm -f "$TASK_DIR/$rep"
  if [ "$agent" = codex ]; then
    local net=""
    [ "${COUNCIL_CODEX_NETWORK:-0}" = 1 ] && net="-c sandbox_workspace_write.network_access=true"
    # shellcheck disable=SC2086
    run_to "$t" "$pf" "$LOG" - "$CODEX_BIN" exec -s workspace-write -C "$WT" -o "$TASK_DIR/$rep" $net $(codex_model_args code) $CODEX_ARGS -
    rc=$?
  elif [ "$agent" = claude ]; then
    run_claude code "$t" "$WT" "$pf" "$TASK_DIR/$rep" "$LOG" "$WT"
    rc=$?
  else
    run_agy code "$t" "$WT" "$pf" "$TASK_DIR/$rep" "$LOG" "$WT"
    rc=$?
    # 优先收 agy 按 skill 写的报告文件（开头的 id 和轮次要对），否则用它的最终回复
    local rf="$WT/.council-task/agy-report-r$ROUND.md"
    if [ "$rc" = 0 ]; then
      if [ -s "$rf" ] && perl -e "$PERL_REPORT_HDR" "$rf" "$ID" "$ROUND"; then
        cp "$rf" "$TASK_DIR/$rep"
      else
        echo "[council] 没有有效的 .council-task/agy-report-r$ROUND.md，改用最终回复作为报告" >> "$LOG"
      fi
    fi
  fi
  ON_ABORT=""
  sset "exit_code=$rc" "ended_at=$(now)"
  if [ "$rc" = 124 ]; then
    sset state=timeout "result=超时 ${t}s"; print_summary timeout "超时 ${t}s，进程组已结束；日志 $LOG"; return 1
  elif [ "$agent" != codex ] && [ "$rc" != 0 ]; then
    local why; why=$(agy_fail_reason "$rc")
    sset state=failed "result=$why"; print_summary failed "${why}；日志 $LOG"
    grep -h 'auto-denied\|^\[council\]' "$LOG" 2>/dev/null | tail -n 3 | sed 's/^/    /'; return 1
  elif [ "$rc" != 0 ]; then
    sset state=failed "result=退出码 $rc"; print_summary failed "退出码 ${rc}；日志 $LOG"
    tail -n 5 "$LOG" | sed 's/^/    /'; return 1
  fi
  if [ ! -s "$TASK_DIR/$rep" ]; then
    sset state=failed "result=报告缺失"; print_summary failed "报告缺失，记为未完成；日志 $LOG"; return 1
  fi
  link_report "$rep"
  sset state=done "report=$TASK_DIR/$rep"
  if [ "$agent" = agy ] && grep -q 'auto-denied' "$LOG" 2>/dev/null; then
    echo "注意：agy 有工具调用在无头模式下被自动拒绝，见日志 $LOG"
  fi
  collect_and_commit
}

cmd_prepare() {
  [ $# -ge 2 ] || die "用法：council.sh prepare agy <任务>"
  [ "$1" = agy ] || die "prepare 只用于 agy 接力"
  need_git; load_config
  load_task "$2"
  acquire_lock "$TASK_DIR"
  dispatch_common agy
  sset state=prepared "prepared_at=$(now)"
  echo "任务：$ID  执行者：agy（接力）  轮次：$ROUND"
  echo "状态：prepared"
  echo "worktree：$WT"
  echo "终端用：cd $WT && agy"
  if [ "$ROUND" -gt 1 ] && [ -f "$TASK_DIR/feedback-r$((ROUND - 1)).md" ]; then
    echo "对 Antigravity 说：接任务 $ID 第 $ROUND 轮，按 feedback 修改"
  else
    echo "对 Antigravity 说：接任务 $ID 第 $ROUND 轮"
  fi
  echo "做完后回到 Claude 说\"agy 做完了\"，主线程运行：council.sh finish $ID"
}

PERL_REPORT_HDR='
use strict;
my ($f, $id, $n) = @ARGV;
open my $h, "<", $f or exit 1;
my @l; while (my $x = <$h>) { next unless $x =~ /\S/; push @l, $x; last if @l >= 3 }
my $s = join " ", @l;
my $okid = $s =~ /(?<![A-Za-z0-9._-])\Q$id\E(?![A-Za-z0-9._-])/;
my $okn = $s =~ /第\s*$n\s*轮/ || $s =~ /\bround\s*[:#]?\s*$n\b/i;
my $bad = 0; while ($s =~ /第\s*(\d+)\s*轮/g) { $bad = 1 if $1 != $n }
exit(($okid && $okn && !$bad) ? 0 : 1);
'
cmd_finish() {
  [ $# -ge 1 ] || die "用法：council.sh finish <任务>"
  need_git; load_config
  load_task "$1"
  acquire_lock "$TASK_DIR"
  local state agent round
  state=$(sget state); agent=$(sget agent); round=$(sget round)
  case "$state" in
    prepared|stale-report|out-of-scope|no-changes|done) ;;
    "") die "任务还没派出" ;;
    *) die "当前状态是 ${state}，不能 finish" ;;
  esac
  [ -d "$WT" ] || die "worktree 不存在：$WT"
  if [ "$agent" = agy ] && [ ! -s "$TASK_DIR/agy-report-r$round.md" ]; then
    local rp="$WT/.council-task/agy-report-r$round.md" others
    if [ ! -f "$rp" ]; then
      others=$(cd "$WT/.council-task" 2>/dev/null && ls agy-report-r*.md 2>/dev/null | tr '\n' ' ')
      if [ -n "$others" ]; then
        sset state=stale-report "result=只找到旧报告：$others"
        print_summary stale-report "没有第 $round 轮的报告，只找到旧报告：$others"; return 1
      fi
      print_summary "$state" "报告缺失（${rp}），任务未完成"; return 1
    fi
    local mt de
    mt=$(perl -e 'print +(stat shift)[9]' "$rp"); de=$(sget dispatched_epoch)
    if ! perl -e "$PERL_REPORT_HDR" "$rp" "$ID" "$round"; then
      sset state=stale-report "result=报告开头的任务 id 或轮次不匹配"
      print_summary stale-report "报告开头必须写明“任务 $ID 第 $round 轮”"; return 1
    fi
    if [ -n "$de" ] && [ "$mt" -lt "$de" ]; then
      sset state=stale-report "result=报告早于本轮派活时间"
      print_summary stale-report "报告早于本轮派活时间，是旧报告"; return 1
    fi
    cp "$rp" "$TASK_DIR/agy-report-r$round.md"
    link_report "agy-report-r$round.md"
    sset "report=$TASK_DIR/agy-report-r$round.md"
  elif [ "$agent" = codex ] && [ ! -s "$TASK_DIR/codex-report-r$round.md" ]; then
    print_summary "$state" "报告缺失，任务未完成"; return 1
  fi
  sset state=done
  collect_and_commit
}


# ======================================================================
# 后台运行（--bg）与 wait：给没有后台任务机制的主线程用
# ======================================================================
start_bg() { # <子命令...>：在后台重新运行同一个命令（不带 --bg），立即返回
  local log="$TASK_DIR/.bg.log" pid
  [ -f "$TASK_DIR/.bg.pid" ] && kill -0 "$(cat "$TASK_DIR/.bg.pid")" 2>/dev/null \
    && die "任务 $ID 已有后台命令在运行（pid $(cat "$TASK_DIR/.bg.pid")）；用 council.sh wait $ID 等它结束"
  : > "$log"
  nohup bash "$SELF" "$@" >> "$log" 2>&1 < /dev/null &
  pid=$!
  echo "$pid" > "$TASK_DIR/.bg.pid"
  echo "已在后台运行：council.sh $*（pid ${pid}，输出写到 ${log}）"
  echo "等结果：council.sh wait $ID"
  exit 0
}
cmd_wait() {
  [ $# -ge 1 ] || die "用法：council.sh wait <任务> [--timeout 秒]"
  local arg=$1 limit=${COUNCIL_TIMEOUT:-1800} start pid
  [ "${2:-}" = --timeout ] && limit=${3:-$limit}
  need_git
  resolve_task "$arg"
  ID=$(basename "$TASK_DIR")
  start=$(date +%s)
  pid=$(cat "$TASK_DIR/.bg.pid" 2>/dev/null || true)
  if [ -n "$pid" ]; then
    while kill -0 "$pid" 2>/dev/null; do
      [ $(( $(date +%s) - start )) -ge $((limit + 300)) ] && die "等了 $((limit + 300))s 还没结束（pid ${pid}），稍后再运行 council.sh wait $ID"
      sleep 3
    done
    rm -f "$TASK_DIR/.bg.pid"
    [ -f "$TASK_DIR/.bg.log" ] && cat "$TASK_DIR/.bg.log"
  else
    echo "任务：$ID  执行者：$(sget agent)  轮次：$(sget round)"
    echo "状态：$(sget state)${TASK_DIR:+}"
    [ -e "$TASK_DIR/report-latest.md" ] && echo "报告：$TASK_DIR/report-latest.md"
  fi
  case "$(sget state)" in failed|timeout|no-changes|out-of-scope|stale-report|review-pending) return 1 ;; esac
  return 0
}
# ======================================================================
# 命令：tasks
# ======================================================================
cmd_tasks() {
  need_git
  local d n=0 st
  printf '%-30s %-6s %-4s %-15s %s\n' 任务 执行者 轮次 状态 更新时间
  for d in "$COUNCIL_DIR"/tasks/*/; do
    [ -d "$d" ] || continue
    TASK_DIR=${d%/}
    st=$(sget state); st=${st:-new}
    if [ "$st" = running ]; then
      local pid; pid=$(cat "$TASK_DIR/.lock/pid" 2>/dev/null || true)
      { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || st="running(进程已不在)"
    fi
    printf '%-30s %-6s %-4s %-15s %s\n' "$(basename "$TASK_DIR")" "$(sget agent)" "$(sget round)" "$st" "$(sget updated_at)"
    n=$((n + 1))
  done
  [ "$n" -gt 0 ] || echo "（没有任务）"
}

# ======================================================================
# 命令：review --task
# ======================================================================
build_task_review_prompt() { # <base> <head> <给谁：auto|relay>
  local base=$1 head=$2 who=$3 size f
  local df="$TASK_DIR/.review-r$ROUND.diff"
  git -C "$ROOT" diff "$base" "$head" > "$df"
  size=$(wc -c < "$df" | tr -d ' ')
  cat <<EOF
你是代码审查员。请审查任务 $ID 第 $ROUND 轮的改动：任务分支 $BR 从基准提交 ${base:0:12} 到 ${head:0:12} 的全部改动。
执行者是 $(sget agent)。只读，不要修改任何文件。需要更多上下文时自行阅读仓库文件。

重点找：是否满足验收标准、正确性 bug、边界条件、错误处理、并发与资源泄漏、安全问题、与仓库现有约定不一致、缺失或无效的测试、是否违背契约。不要报纯代码风格问题。
请用 Markdown 输出按严重程度排序的问题列表，每条包含：严重程度（高/中/低）、文件:行号、问题、触发场景、修改建议。没有发现问题就明确写：未发现问题。
EOF
  if [ "$who" = relay ]; then
    cat <<EOF
把审查结果写到当前 worktree 的 .council-task/agy-review-r$ROUND.md，第一行写"任务 $ID 第 $ROUND 轮 审查"。
EOF
  fi
  printf '\n===== 任务单（目标、验收标准、背景与约束）=====\n'
  task_body "$TASK_DIR/task.snapshot.md"
  if [ ${#T_CONTRACT[@]} -gt 0 ]; then
    for f in "${T_CONTRACT[@]}"; do
      printf '\n===== 契约（只读）：%s =====\n' "$f"
      if git -C "$ROOT" cat-file -e "$head:$f" 2>/dev/null; then
        git -C "$ROOT" show "$head:$f" | head -c 50000
      else
        echo "（目录或不存在于该提交，请自行阅读）"
      fi
    done
  fi
  # 返工轮：附上主线程上一轮的返工意见，让审查者逐条核对是否改到（任务单之外的新要求都写在这里）
  local fb="$TASK_DIR/feedback-r$((ROUND - 1)).md"
  if [ "$ROUND" -gt 1 ] && [ -f "$fb" ]; then
    printf '\n===== 主线程第 %s 轮的返工意见（本轮应逐条落实，请核对每条是否改到、改对）=====\n' "$((ROUND - 1))"
    cat "$fb"
  fi
  if [ -e "$TASK_DIR/report-latest.md" ]; then
    printf '\n===== 执行者报告 =====\n'; cat "$TASK_DIR/report-latest.md"
  fi
  printf '\n===== 改动文件 =====\n'
  git -C "$ROOT" -c core.quotepath=false diff --stat "$base" "$head"
  printf '\n===== diff =====\n'
  head -c "$MAX_DIFF" "$df"
  [ "$size" -gt "$MAX_DIFF" ] && printf '\n[diff 共 %s 字节，已截断；剩余部分请直接阅读改动涉及的文件]\n' "$size"
  return 0
}

cmd_review_task() {
  local bg=0; [ "${2:-}" = --bg ] && bg=1
  need_git; load_config
  load_task "$1"
  [ "$bg" = 1 ] && start_bg review --task "$1"
  acquire_lock "$TASK_DIR"
  load_snapshot
  local state agent base head
  state=$(sget state); agent=$(sget agent); ROUND=$(sget round); base=$(sget base)
  case "$state" in finished|reviewed|review-pending) ;; *) die "当前状态是 ${state:-未派出}，不能审查（需要 finished）" ;; esac
  head=$(git -C "$ROOT" rev-parse --verify "refs/heads/$BR") || die "找不到分支 $BR"
  [ "$head" = "$(sget head)" ] || warn "任务分支在 finish 之后有新提交（${head:0:12}），审查以当前分支为准"

  # 接力审查已完成：收回结果
  local relay_out="$WT/.council-task/agy-review-r$ROUND.md"
  if [ "$state" = review-pending ] && [ -s "$relay_out" ]; then
    if [ "$head" != "$(sget pending_head)" ]; then
      die "审查提示生成后任务分支又有新提交，接力审查结果作废；请重新运行 review --task"
    fi
    cp "$relay_out" "$TASK_DIR/agy-review-r$ROUND.md"
    sset state=reviewed "reviewed_head=$head" "review=agy(接力)" "reviewed_at=$(now)"
    echo "任务：$ID  轮次：$ROUND"
    echo "状态：reviewed（agy 接力审查）"
    echo "审查结果：$TASK_DIR/agy-review-r$ROUND.md"
    return 0
  fi

  local auto="" a
  for a in $AGENTS; do
    [ "$a" = "$agent" ] && continue           # 不审自己写的代码
    [ -n "$MAIN" ] && [ "$a" = "$MAIN" ] && continue   # 主线程自己会审，不重复调用
    case "$a" in
      codex) [ -n "$CODEX_BIN" ] && auto="$auto codex" || warn "找不到 codex 命令，跳过" ;;
      agy) if agy_available; then auto="$auto agy"; elif [ "$AGY_MODE" != relay ]; then warn "agy 跳过：$AGY_REASON"; fi ;;
      claude) if claude_available; then auto="$auto claude"; else warn "claude 跳过：$CLAUDE_REASON"; fi ;;
      *) warn "跳过不支持的审查者：$a" ;;
    esac
  done

  if [ -z "$auto" ]; then
    local p="$TASK_DIR/agy-review-prompt-r$ROUND.md"
    build_task_review_prompt "$base" "$head" relay > "$p"
    cp "$p" "$WT/.council-task/review-prompt-r$ROUND.md"
    sset state=review-pending "pending_head=$head" "review="
    echo "任务：$ID  轮次：$ROUND"
    echo "状态：review-pending（跳过执行者 $agent${MAIN:+ 和主线程 $MAIN} 后没有可自动调用的审查者；这不算审查通过）"
    echo "审查提示：$p"
    if [ "$AGY_MODE" = relay ] && [ "$agent" != agy ]; then
      echo "交给 agy：在该任务的 worktree（${WT}）里对 Antigravity 说：审查任务 $ID"
      echo "agy 写完后再运行 council.sh review --task $ID 收回；或由主线程自己审，合并时加 --self-reviewed"
    else
      echo "由主线程自己审，合并时加 --self-reviewed；另一个模型恢复可用后也可以重新运行 review --task"
    fi
    return 1
  fi

  local pf="$TASK_DIR/.review-prompt-r$ROUND.md" t=${COUNCIL_TIMEOUT:-900}
  build_task_review_prompt "$base" "$head" auto > "$pf"
  echo "审查任务 $ID 第 $ROUND 轮：${auto}（超时 ${t}s）"
  for a in $auto; do
    local out="$TASK_DIR/review-r$ROUND-$a.md" log="$TASK_DIR/.review-r$ROUND-$a.log"
    rm -f "$out"
    (
      if [ "$a" = codex ]; then
        # shellcheck disable=SC2086
        run_to "$t" "$pf" "$log" - "$CODEX_BIN" exec -s read-only -C "$WT" -o "$out" $(codex_model_args code) $CODEX_ARGS -
      elif [ "$a" = claude ]; then
        run_claude review "$t" "$WT" "$pf" "$out" "$log" ""
      else
        run_agy review "$t" "$WT" "$pf" "$out" "$log" ""
      fi
      echo $? > "$log.status"
    ) &
  done
  wait
  local okr=""
  for a in $auto; do
    local out="$TASK_DIR/review-r$ROUND-$a.md" log="$TASK_DIR/.review-r$ROUND-$a.log" s
    s=$(cat "$log.status" 2>/dev/null || echo "?")
    if [ "$s" = 0 ] && [ -s "$out" ]; then okr="$okr $a"; echo "  ✓ $a → $out"
    else echo "  ✗ $a 失败（退出码 ${s}），日志：$log"; tail -n 3 "$log" 2>/dev/null | sed 's/^/      /'; fi
  done
  if [ -z "$okr" ]; then
    echo "状态：${state}（审查全部失败，状态不变）"; return 1
  fi
  sset state=reviewed "reviewed_head=$head" "review=${okr# }" "reviewed_at=$(now)"
  echo "状态：reviewed（审查者：${okr# }；结论需主线程逐条核实）"
}

# ======================================================================
# 命令：merge（在最新目标分支上测试通过后再 squash 更新分支）
# ======================================================================
cmd_merge() {
  local into="" self=0 skip=0 arg=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --into) [ $# -ge 2 ] || die "--into 需要分支名"; into=$2; shift 2 ;;
      --self-reviewed) self=1; shift ;;
      --skip-test) skip=1; shift ;;
      -*) die "未知参数：$1" ;;
      *) arg=$1; shift ;;
    esac
  done
  [ -n "$arg" ] || die "用法：council.sh merge <任务> [--into 分支] [--self-reviewed] [--skip-test]"
  need_git; load_config
  load_task "$arg"
  acquire_lock "$TASK_DIR"
  acquire_lock "$COUNCIL_DIR"
  load_snapshot
  local state tip target old review
  state=$(sget state)
  tip=$(git -C "$ROOT" rev-parse --verify "refs/heads/$BR") || die "找不到分支 $BR"
  case "$state" in
    reviewed)
      [ "$tip" = "$(sget reviewed_head)" ] || die "审查之后任务分支有新提交（审查时 $(sget reviewed_head | cut -c1-12)，现在 ${tip:0:12}）；请重新审查"
      review=$(sget review) ;;
    finished|review-pending)
      [ "$self" = 1 ] || die "任务状态是 ${state}，没有通过审查；先 review --task，或由主线程审查后加 --self-reviewed"
      review="主线程自审"; sset "reviewed_head=$tip" ;;
    *) die "当前状态是 ${state:-未派出}，不能合并" ;;
  esac
  [ -z "$(git -C "$WT" status --porcelain -uno 2>/dev/null)" ] || warn "任务 worktree 里有未提交的已跟踪改动，它们不会被合并"
  target=${into:-$(sget target)}
  old=$(git -C "$ROOT" rev-parse --verify "refs/heads/$target") || die "找不到目标分支 $target"
  if [ -z "$T_TEST" ] && [ "$skip" = 0 ]; then die "任务单没有 test 命令；确认不需要测试时加 --skip-test"; fi

  local tmp log="$TASK_DIR/.merge.log"
  : > "$log"
  mkdir -p "$WT_ROOT/$(repo_slug)"
  tmp=$(mktemp -d "$WT_ROOT/$(repo_slug)/.merge-$ID.XXXXXX")
  rmdir "$tmp"
  TMP_WTS="$TMP_WTS $tmp"
  git -C "$ROOT" worktree add -q --detach "$tmp" "$old" >> "$log" 2>&1 || die "建临时 worktree 失败，见 $log"
  echo "合并任务 ${ID}：在 $target 最新提交 ${old:0:12} 上应用 ${BR}（${tip:0:12}）"
  if ! git -C "$tmp" merge --squash "$tip" >> "$log" 2>&1; then
    echo "状态：${state}（与 $target 冲突，未合并；请主线程解决冲突，见 ${log}）"
    git -C "$tmp" diff --name-only --diff-filter=U | sed 's/^/  冲突：/'
    return 1
  fi
  if git -C "$tmp" diff --cached --quiet; then
    die "任务分支相对 $target 没有可合并的改动"
  fi
  if [ "$skip" = 0 ]; then
    setup_tree "$tmp" "$log" || { echo "状态：${state}（临时 worktree 初始化失败，未合并；见 ${log}）"; return 1; }
    echo "运行测试：$T_TEST"
    local rc
    ( cd "$tmp" && run_to "${COUNCIL_TIMEOUT:-1800}" /dev/null "$log" - bash -c "$T_TEST" )
    rc=$?
    if [ "$rc" != 0 ]; then
      echo "状态：${state}（测试失败，退出码 ${rc}；$target 未更新；日志 ${log}）"
      tail -n 10 "$log" | sed 's/^/    /'
      return 1
    fi
  fi
  local goal msg
  goal=$(task_body "$TASK_DIR/task.snapshot.md" | awk '/^## *目标/{f=1; next} /^## /{f=0} f && NF {print; exit}')
  msg="${goal:-council 任务 $ID}"
  if ! git -C "$tmp" commit -q -m "$msg" -m "council 任务：$ID
执行者：$(sget agent)，共 $(sget round) 轮
任务分支：$BR @ $tip
审查：$review" >> "$log" 2>&1; then
    echo "状态：${state}（提交失败，可能是钩子拒绝；$target 未更新；见 ${log}）"; tail -n 10 "$log" | sed 's/^/    /'; return 1
  fi
  local new; new=$(git -C "$tmp" rev-parse HEAD)
  # 更新目标分支：若它被某个工作区检出，用 ff-only 同步该工作区；否则带旧值校验地更新引用
  local co
  co=$(git -C "$ROOT" worktree list --porcelain | awk -v b="branch refs/heads/$target" '/^worktree /{w=substr($0,10)} $0==b{print w; exit}')
  if [ -n "$co" ]; then
    git -C "$co" merge --ff-only -q "$new" >> "$log" 2>&1 \
      || { echo "状态：${state}（无法快进 $co 里的 ${target}：分支已前进或工作区有冲突的未提交改动；未合并，见 ${log}）"; return 1; }
  else
    git -C "$ROOT" update-ref "refs/heads/$target" "$new" "$old" \
      || { echo "状态：${state}（$target 在合并期间被更新，未合并，请重试）"; return 1; }
  fi
  sset state=merged "squash=$new" "head=$tip" "merged_into=$target" "target=$target" "merged_at=$(now)" "review=$review"
  echo "状态：merged"
  echo "$target → ${new:0:12}（squash 自 $BR @ ${tip:0:12}，审查：${review}）"
}

# ======================================================================
# 命令：clean
# ======================================================================
cmd_clean() {
  local force=0 arg=""
  while [ $# -gt 0 ]; do
    case "$1" in --force) force=1; shift ;; -*) die "未知参数：$1" ;; *) arg=$1; shift ;; esac
  done
  [ -n "$arg" ] || die "用法：council.sh clean <任务> [--force]"
  need_git
  load_task "$arg"
  acquire_lock "$TASK_DIR"
  local state squash target tip
  state=$(sget state); squash=$(sget squash); target=$(sget target)
  [ "$state" = cleaned ] && die "任务已清理"
  tip=$(git -C "$ROOT" rev-parse --verify -q "refs/heads/$BR" || true)
  if [ "$force" = 0 ]; then
    [ "$state" = merged ] || die "任务状态是 ${state:-未派出}，还没合并；确认要丢弃时加 --force"
    git -C "$ROOT" merge-base --is-ancestor "$squash" "refs/heads/$target" 2>/dev/null \
      || die "记录的 squash 提交 ${squash:0:12} 不在 $target 上；确认后加 --force"
    [ -z "$tip" ] || [ "$tip" = "$(sget head)" ] \
      || die "合并之后任务分支 $BR 又有新提交（${tip:0:12}）；确认后加 --force"
    if [ -d "$WT" ]; then
      dirty_paths "$WT" > "$TASK_DIR/.dirty"
      if perl -0 -e 'my %e; if (open my $h, "<", $ARGV[0]) { local $/="\0"; while(<$h>){chomp; $e{$_}=1} }
          open my $d, "<", $ARGV[1] or exit 1; local $/="\0"; while(<$d>){chomp; next if $e{$_} || m{^\.council-task(/|$)}; exit 0} exit 1' \
          "$TASK_DIR/.excluded" "$TASK_DIR/.dirty"; then
        die "worktree 里有未提交的改动；确认后加 --force"
      fi
    fi
  fi
  if [ -d "$WT" ]; then
    git -C "$ROOT" worktree remove --force "$WT" || die "删除 worktree 失败：$WT"
  fi
  git -C "$ROOT" worktree prune
  [ -n "$tip" ] && git -C "$ROOT" branch -q -D "$BR"
  sset state=cleaned "cleaned_at=$(now)"
  echo "状态：cleaned（已删除 worktree 和分支 ${BR}；任务目录保留在 ${TASK_DIR}）"
}

# ======================================================================
# 只读：design / critique / review（工作区）
# ======================================================================
DIR="" DOC="" SUFFIX="" BASE="" MERGE_BASE="" UNCOMMITTED=0 FOCUS="" OUT="" TARGET_DESC="" MODE=""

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
build_doc_review_prompt() {
  cat <<EOF
你是“多模型文档评审”中的一位独立评审。其他模型会各自评审同一份文档，你看不到它们的答案。

任务：评审下面这份现成的文档（原路径：$(cat "$DIR/.doc-source")），找出其中的问题，并提出具体的修改建议。
需要核实时，自行阅读本仓库中的相关代码。

规则：
- 只读，不要修改任何文件；用文档所用的语言作答。
- 目标是改进这份文档，不是另写一份。不要重写全文，也不要另起一套方案；只有当文档的方向根本错误时，才说明理由并简述替代方向。
- 每条意见都要具体到位置，并给出可以直接落地的改法。

重点找：
- 事实错误，或与仓库代码、现有约定不符的描述
- 逻辑漏洞、前后矛盾、隐含但没写出的假设
- 遗漏的场景、边界条件、失败处理
- 只列出风险却没有对策，或对策不可行
- 表述含糊、无法执行或无法验收的地方

请用 Markdown 输出：
1. 总体评价（3–5 句）：文档要解决什么问题，整体是否成立
2. 问题清单，按严重程度排序。每条包含：严重程度（高/中/低）、位置（章节或引用原文）、问题、理由、修改建议（尽量给出可直接替换的文字）
3. 做得好、修改时应保留的部分（简短）
4. 需要作者确认的问题
EOF
  if [ -f "$DIR/brief.md" ]; then
    printf '\n===== 补充背景 =====\n'; cat "$DIR/brief.md"
  fi
  printf '\n===== 待评审文档 =====\n'
  cat "$DIR/.document.md"
}
build_critique_prompt() {
  if [ -f "$DIR/.document.md" ]; then
    cat <<'EOF'
你是“多模型文档评审”第二轮的评审。下面依次是：被评审的文档、各模型的独立评审意见、主持人写的汇总结论。
EOF
  else
    cat <<'EOF'
你是“多模型方案会审”第二轮的评审。下面依次是：需求简报、各模型的独立方案、主持人写的汇总结论。
EOF
  fi
  cat <<'EOF'

任务：挑战这份汇总结论，而不是复述它。只读，不要修改任何文件；用原文所用的语言作答。
请用 Markdown 输出：
1. 汇总里判断错误或证据不足的地方，说明理由，必要时引用代码
2. 被遗漏或低估的风险
3. 你仍然坚持、但没被采纳的观点，以及理由
4. 你同意的部分，一句话带过即可
EOF
  if [ -f "$DIR/brief.md" ]; then printf '\n===== 需求简报 / 补充背景 =====\n'; cat "$DIR/brief.md"; fi
  if [ -f "$DIR/.document.md" ]; then printf '\n===== 被评审的文档 =====\n'; cat "$DIR/.document.md"; fi
  local f name
  for f in "$DIR"/*.md; do
    [ -f "$f" ] || continue
    name=$(basename "$f" .md)
    case "$name" in brief|synthesis|*-critique|*prompt*) continue ;; esac
    printf '\n===== 方案：%s =====\n' "$name"
    cat "$f"
  done
  printf '\n===== 汇总结论 =====\n'
  cat "$DIR/synthesis.md"
}
default_branch() {
  local b
  if b=$(git -C "$ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null); then echo "${b#origin/}"; return; fi
  for b in main master; do
    git -C "$ROOT" show-ref --verify --quiet "refs/heads/$b" && { echo "$b"; return; }
  done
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
  [ "$size" -gt "$MAX_DIFF" ] && printf '\n[diff 共 %s 字节，已截断；剩余部分请直接阅读改动涉及的文件]\n' "$size"
  return 0
}

readonly_run() { # 并行调用各模型（只读），结果写到 $DIR/<模型>$SUFFIX.md
  local prompt=$1 t=${COUNCIL_TIMEOUT:-900} a launched="" skipgit=""
  [ "$IN_GIT" = 1 ] || skipgit="--skip-git-repo-check"
  for a in $AGENTS; do
    local out="$DIR/$a$SUFFIX.md" log="$DIR/.$a$SUFFIX.log"
    if [ -n "$MAIN" ] && [ "$a" = "$MAIN" ]; then echo "跳过 ${a}：它是主线程，自己写意见"; continue; fi
    case "$a" in
      codex)
        [ -n "$CODEX_BIN" ] || { echo "跳过 codex：找不到命令"; continue; }
        rm -f "$out" "$log.status"
        (
          if [ "$MODE" != review ]; then
            # shellcheck disable=SC2086
            run_to "$t" "$prompt" "$log" - "$CODEX_BIN" exec -s read-only $skipgit -C "$ROOT" -o "$out" $(codex_model_args design) $CODEX_ARGS -
          elif [ -n "$FOCUS" ]; then
            # codex exec review 不允许 --base 和自定义说明同时出现，有重点时改用完整提示词
            # shellcheck disable=SC2086
            run_to "$t" "$prompt" "$log" - "$CODEX_BIN" exec review $(codex_model_args code) $CODEX_ARGS -o "$out" -
          elif [ -n "$BASE" ]; then
            # shellcheck disable=SC2086
            run_to "$t" /dev/null "$log" - "$CODEX_BIN" exec review $(codex_model_args code) $CODEX_ARGS --base "$BASE" -o "$out"
          else
            # shellcheck disable=SC2086
            run_to "$t" /dev/null "$log" - "$CODEX_BIN" exec review $(codex_model_args code) $CODEX_ARGS --uncommitted -o "$out"
          fi
          echo $? > "$log.status"
        ) &
        launched="$launched codex"; echo "已启动 codex" ;;
      agy)
        if ! agy_available; then
          if [ "$AGY_MODE" != relay ] || [ "$MODE" = review ]; then echo "跳过 agy：$AGY_REASON"; fi
          continue
        fi
        rm -f "$out" "$log.status"
        local use=design; [ "$MODE" = review ] && use=review
        ( run_agy "$use" "$t" "$ROOT" "$prompt" "$out" "$log" ""; echo $? > "$log.status" ) &
        launched="$launched agy"; echo "已启动 agy（$AGY_MODE 模式，只读）" ;;
      claude)
        if ! claude_available; then echo "跳过 claude：$CLAUDE_REASON"; continue; fi
        rm -f "$out" "$log.status"
        local cuse=design; [ "$MODE" = review ] && cuse=review
        ( run_claude "$cuse" "$t" "$ROOT" "$prompt" "$out" "$log" ""; echo $? > "$log.status" ) &
        launched="$launched claude"; echo "已启动 claude（只读）" ;;
      *) echo "跳过 ${a}：不支持（可选 codex / agy / claude）" ;;
    esac
  done
  if [ -z "$launched" ]; then
    echo "没有自动调用的模型（COUNCIL_AGENTS=\"$AGENTS\"）"
    return 1
  fi
  echo "等待结果（每个最多 ${t}s）…"
  wait
  local ok=0
  echo; echo "结果目录：$DIR"
  for a in $launched; do
    local out="$DIR/$a$SUFFIX.md" log="$DIR/.$a$SUFFIX.log" s
    s=$(cat "$log.status" 2>/dev/null || echo "?")
    if [ "$s" = 0 ] && [ -s "$out" ]; then echo "  ✓ $a → $out"; ok=$((ok + 1))
    else
      [ "$s" = 124 ] && s="124，超时"
      case "$s" in 86|87|88) [ "$a" = agy ] && s="${s}，$(agy_fail_reason "$s")" ;; esac
      echo "  ✗ $a 失败（退出码 ${s}），日志：$log"
      tail -n 5 "$log" 2>/dev/null | sed 's/^/      /'
    fi
  done
  [ "$ok" -gt 0 ]
}

write_agy_relay_prompt() { # <prompt 文件> <接力 prompt 文件> <结果文件名>
  { cat "$1"
    printf '\n===== 输出要求（接力）=====\n把你的完整答复写入文件：%s\n' "$DIR/$3"
  } > "$DIR/$2"
}

cmd_design_like() {
  MODE=$1; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --doc) [ "$MODE" = design ] || die "--doc 只用于 design"; [ $# -ge 2 ] || die "--doc 需要文件"; DOC=$2; shift 2 ;;
      -h|--help) usage ;;
      -*) die "未知参数：$1" ;;
      *) [ -z "$DIR" ] || die "多余的参数：$1"; DIR=$1; shift ;;
    esac
  done
  [ "$IN_GIT" = 1 ] && ensure_exclude
  if [ -n "$DOC" ]; then
    [ -f "$DOC" ] || die "文档不存在：$DOC"
    local docabs; docabs="$(cd "$(dirname "$DOC")" && pwd -P)/$(basename "$DOC")"
    if [ -z "$DIR" ]; then
      local b; b=$(basename "$DOC"); b=${b%.*}
      DIR="$COUNCIL_DIR/review-doc-$(date +%Y%m%d-%H%M%S)-$b"
    fi
    mkdir -p "$DIR" || die "无法创建目录：$DIR"
    DIR=$(cd "$DIR" && pwd -P)
    cp "$docabs" "$DIR/.document.md"
    printf '%s\n' "$docabs" > "$DIR/.doc-source"
  else
    [ -n "$DIR" ] || die "用法：council.sh $MODE <目录>（design 也可以 --doc <文件>）"
    [ -d "$DIR" ] || die "目录不存在：$DIR"
    DIR=$(cd "$DIR" && pwd -P)
  fi
  local prompt="$DIR/.prompt-$MODE.md"
  if [ "$MODE" = design ]; then
    if [ -n "$DOC" ]; then build_doc_review_prompt > "$prompt"
    else
      [ -f "$DIR/brief.md" ] || die "缺少 $DIR/brief.md（评审现成文档请用 --doc <文件>）"
      build_design_prompt > "$prompt"
    fi
    [ "$AGY_MODE" = relay ] && write_agy_relay_prompt "$prompt" agy-prompt.md agy.md
    SUFFIX=""
  else
    [ -f "$DIR/synthesis.md" ] || die "critique 需要先写好 $DIR/synthesis.md"
    [ -f "$DIR/brief.md" ] || [ -f "$DIR/.document.md" ] || die "缺少 $DIR/brief.md"
    build_critique_prompt > "$prompt"
    [ "$AGY_MODE" = relay ] && write_agy_relay_prompt "$prompt" agy-critique-prompt.md agy-critique.md
    SUFFIX="-critique"
  fi
  local rc=0
  readonly_run "$prompt" || rc=$?
  if [ "$AGY_MODE" = relay ] && case " $AGENTS " in *" agy "*) true ;; *) false ;; esac; then
    if [ "$MODE" = design ]; then
      echo "agy 想参与会审：在 Antigravity 里打开本仓库，说“参与会审 ${DIR}”（提示文件 $DIR/agy-prompt.md）"
    else
      echo "agy 想参与第二轮：在 Antigravity 里说“参与会审第二轮 ${DIR}”（提示文件 $DIR/agy-critique-prompt.md）"
    fi
  fi
  return $rc
}

cmd_review_tree() {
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
  MODE=review
  [ -n "$BASE" ] && [ "$UNCOMMITTED" = 1 ] && die "--base 和 --uncommitted 只能选一个"
  need_git
  cd "$ROOT" || die "无法进入 $ROOT"
  if [ -z "$BASE" ] && [ "$UNCOMMITTED" = 0 ]; then
    local def cur
    def=$(default_branch); cur=$(git rev-parse --abbrev-ref HEAD)
    if [ -n "$def" ] && [ "$cur" != "$def" ]; then BASE=$def; fi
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
  if [ -n "$OUT" ]; then mkdir -p "$OUT" && DIR=$(cd "$OUT" && pwd -P)
  else DIR="$COUNCIL_DIR/review-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$DIR"; fi
  local prompt="$DIR/.prompt-review.md"
  build_review_prompt > "$prompt"
  readonly_run "$prompt"
}

# ======================================================================
# 自检：命令、登录、默认模型、系统沙箱、skill 安装（只读，不碰 ~/.codex、~/.gemini 里的文件）
# ======================================================================
DOC_BAD=0
doc_line() { # ok|warn|bad <项目> <说明>
  local mark
  case "$1" in ok) mark="✓" ;; warn) mark="!" ;; *) mark="✗"; DOC_BAD=1 ;; esac
  printf '%s %s：%s\n' "$mark" "$2" "$3"
}
doc_sev() { case " $AGENTS " in *" $1 "*) echo bad ;; *) echo warn ;; esac; } # 没配的模型只提示
doc_run() { : > "$1"; local out=$1; shift; run_to 60 /dev/null "$out" - "$@"; }
doc_link() { # <名称> <链接> <应指向的目录>
  if [ ! -e "$2" ]; then doc_line warn "$1" "未安装（见 README「安装」）"
  elif [ "$(realdir "$2")" = "$(realdir "$3")" ]; then doc_line ok "$1" "$2"
  else doc_line warn "$1" "$2 指向 $(realdir "$2")，不是 $(realdir "$3")"; fi
}
cmd_doctor() {
  local tmp here gv use m e r
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/council-doctor.XXXXXX") || die "建不了临时目录"
  here=$(cd "$(dirname "$SELF")" && pwd -P)
  [ "$IN_GIT" = 1 ] && load_config
  gv=$(git --version 2>/dev/null | sed -n 's/^git version \([0-9]*\.[0-9]*\).*/\1/p')
  if [ -z "$gv" ]; then doc_line bad git "找不到 git"
  elif [ "$(printf '%s\n2.31\n' "$gv" | sort -t. -k1,1n -k2,2n | head -1)" = 2.31 ]; then doc_line ok git "$gv"
  else doc_line bad git "${gv}，需要 2.31 以上"; fi
  # Codex：命令、登录、默认模型和推理强度在 codex debug models 里
  if [ -z "$CODEX_BIN" ]; then doc_line "$(doc_sev codex)" codex "找不到 codex 命令（可设 COUNCIL_CODEX_BIN）"
  else
    doc_run "$tmp/cv" "$CODEX_BIN" --version
    doc_line ok codex "$(head -1 "$tmp/cv") · $CODEX_BIN"
    if doc_run "$tmp/cl" "$CODEX_BIN" login status; then doc_line ok "codex 登录" "$(head -1 "$tmp/cl")"
    else doc_line "$(doc_sev codex)" "codex 登录" "没登录：请在终端运行 codex login"; fi
    if doc_run "$tmp/cm" "$CODEX_BIN" debug models; then
      for use in code design; do
        if [ $use = design ]; then m=$DESIGN_MODEL e=$DESIGN_EFFORT; else m=$CODE_MODEL e=$CODE_EFFORT; fi
        if [ $use = design ]; then use="Codex 会审"; else use="Codex 写代码/审查"; fi
        [ -n "$m" ] || { doc_line ok "$use" "沿用 ~/.codex 的默认模型"; continue; }
        r=$(M=$m E=$e perl -MJSON::PP -0777 -ne 's/^[^{]*//s; my $j = eval { JSON::PP->new->utf8->decode($_) } or do { print "parse"; exit };
          my ($x) = grep { $_->{slug} eq $ENV{M} } @{$j->{models} || []};
          print !$x ? "missing" : ($ENV{E} eq "" || grep { $_->{effort} eq $ENV{E} } @{$x->{supported_reasoning_levels} || []}) ? "ok" : "effort"' "$tmp/cm")
        case "$r" in
          ok) doc_line ok "$use" "$m / ${e:-默认强度}" ;;
          missing) doc_line "$(doc_sev codex)" "$use" "$m 不在 codex debug models 列表里" ;;
          effort) doc_line "$(doc_sev codex)" "$use" "$m 不支持推理强度 $e" ;;
          *) doc_line warn "$use" "读不懂 codex debug models 的输出，没有核对 $m" ;;
        esac
      done
    else doc_line warn "Codex 模型" "codex debug models 失败，没有核对默认模型"; fi
  fi
  # agy：命令、默认模型（agy models 需要已登录）、外层系统沙箱
  if [ -z "$AGY_BIN" ]; then doc_line "$(doc_sev agy)" agy "找不到 agy 命令（可设 COUNCIL_AGY_BIN）"
  else
    doc_run "$tmp/av" "$AGY_BIN" --version
    doc_line ok agy "$(head -1 "$tmp/av") · $AGY_BIN · 模式 $AGY_MODE"
    if doc_run "$tmp/am" "$AGY_BIN" models; then
      for use in code design; do
        if [ $use = design ]; then m=$AGY_DESIGN_MODEL use="agy 会审"; else m=$AGY_CODE_MODEL use="agy 写代码/审查"; fi
        if [ -z "$m" ]; then doc_line ok "$use" "沿用 agy 的全局默认模型"
        elif awk -v m="$m" '$1 == m { f = 1 } END { exit !f }' "$tmp/am"; then doc_line ok "$use" "$m"
        else doc_line "$(doc_sev agy)" "$use" "$m 不在 agy models 列表里"; fi
      done
    else doc_line "$(doc_sev agy)" "agy 登录" "agy models 失败：可能没登录，交互式运行一次 agy 完成登录"; fi
  fi
  # Claude Code：当执行者 / 审查者时用 claude -p，用你自己的订阅登录
  if [ -z "$CLAUDE_BIN" ]; then doc_line "$(doc_sev claude)" claude "找不到 claude 命令（可设 COUNCIL_CLAUDE_BIN）"
  else
    doc_run "$tmp/clv" "$CLAUDE_BIN" --version
    doc_line ok claude "$(head -1 "$tmp/clv") · $CLAUDE_BIN · 模型 ${CLAUDE_CODE_MODEL:-默认}"
    [ -n "${ANTHROPIC_API_KEY:-}" ] && doc_line warn "claude 认证" "环境里有 ANTHROPIC_API_KEY；council 调用 claude 时会去掉它，改用你的订阅登录"
  fi
  if [ "$AGY_MODE" = relay ]; then doc_line ok "系统沙箱" "接力模式不需要"
  elif sandbox_ok; then doc_line ok "系统沙箱" "$SANDBOX_BIN"
  else doc_line "$(doc_sev agy)" "系统沙箱" "sandbox-exec 不可用，agy 不能自动运行"; fi
  doc_link "Claude skill" "$HOME/.claude/skills/council" "$here"
  doc_link "agy skill" "$HOME/.gemini/config/skills/council-worker" "$here/../council-worker"
  if [ "$IN_GIT" = 1 ]; then
    doc_line ok "仓库" "${ROOT}（worktree 放在 ${WT_ROOT}）"
    [ -f "$COUNCIL_DIR/config.sh" ] && doc_line ok "项目配置" "$COUNCIL_DIR/config.sh" || doc_line ok "项目配置" "没有 .council/config.sh（可选）"
  else doc_line warn "仓库" "不在 git 仓库里：只能用 design --doc"; fi
  rm -rf "$tmp"
  echo
  if [ "$DOC_BAD" = 0 ]; then echo "自检通过（! 是提示，不影响使用）"; else echo "有 ✗ 项，按说明处理后再派活"; return 1; fi
}

# ======================================================================
# 入口
# ======================================================================
CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in
  task)     cmd_task "$@" ;;
  prepare)  cmd_prepare "$@" ;;
  finish)   cmd_finish "$@" ;;
  tasks)    cmd_tasks ;;
  wait)     cmd_wait "$@" ;;
  merge)    cmd_merge "$@" ;;
  clean)    cmd_clean "$@" ;;
  review)
    if [ "${1:-}" = --task ]; then
      [ $# -ge 2 ] || die "用法：council.sh review --task <任务>"
      cmd_review_task "$2" "${3:-}"
    else
      cmd_review_tree "$@"
    fi ;;
  design|critique) cmd_design_like "$CMD" "$@" ;;
  doctor)   cmd_doctor ;;
  __agy-profile)  # 内部：生成 agy 的系统沙箱配置（测试用）<输出> <可写目录或空>
    [ $# -ge 1 ] || die "用法：council.sh __agy-profile <输出> [可写目录]"
    [ "$IN_GIT" = 1 ] && load_config
    agy_profile "$1" "${2:-}" "${3:-agy}" ;;
  -h|--help|help) usage ;;
  *) die "未知命令：$CMD" ;;
esac
