# 复制到 <仓库>/.council/config.sh 后按项目修改。
# 这个文件由 council.sh 用 bash source 加载，命令以你的权限运行：只放你审过的命令。

# 新建 worktree（以及合并前的临时 worktree）后运行的初始化命令，在 worktree 根目录执行。
# 依赖重的项目尽量用能复用缓存的方式安装。
COUNCIL_INIT_CMD='pnpm install --frozen-lockfile --prefer-offline'
# COUNCIL_INIT_CMD='uv sync --frozen'
# COUNCIL_INIT_CMD=''

# 从主仓库复制到 worktree 的文件（相对仓库根目录）。
# - 只复制示例配置或测试专用配置，不要复制真实的 .env
# - 已被 git 跟踪的文件会被跳过（worktree 里已经有提交的版本）
# - 复制进来的文件和初始化生成的未忽略文件，都不参与范围检查，也不会被提交
COUNCIL_COPY_FILES=(
  .env.example
  web/.env.test
)

# agy（auto 模式）运行在系统沙箱里，只能写 worktree。测试需要写别的目录时在这里放行，
# 只接受绝对路径或 ~/ 开头。默认不放行任何额外目录。
# COUNCIL_AGY_WRITABLE=(~/.npm ~/.cache/pip)
