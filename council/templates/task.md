---
id: 20261120-login-form
agent: codex            # codex | agy | claude
scope:                  # 允许改动的路径前缀，每项一行
  - web/src/login/
  - web/tests/login/
contract:               # 只读，不许改（契约优先于范围）；没有就删掉这一段
  - api/openapi.yaml
test: npm test -- web/tests/login
---
## 目标

（一两句话：要做成什么。合并时第一行会用作提交标题。）

## 验收标准

- （可检查的条件，审查者按这里逐条核对）
- 测试命令 `test` 全部通过

## 背景与约束（对话里定下的接口和约束，必须写回这里）

- 相关文件：
- 已确定的接口 / 数据结构：
- 明确不做的事：

<!--
头部格式严格限定（脚本只解析这几个字段）：
- 只允许 id / agent / scope / contract / test 五个字段
- scope、contract 必须写成列表，每项一行："  - 路径"
- 路径是相对仓库根目录的路径，不能以 / 开头，不能含 ..
- id 只能用字母、数字、. _ -，并且必须和任务目录名相同（.council/tasks/<id>/task.md）
- 行尾 "  # 注释" 会被忽略
-->
