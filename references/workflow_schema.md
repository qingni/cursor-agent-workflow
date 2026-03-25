# Workflow JSON Schema 参考

动态工作流使用 JSON 格式定义，由 AI 规划生成、引擎解析执行。

## 完整结构

```json
{
  "name": "工作流名称",
  "description": "工作流描述",
  "steps": [
    {
      "id": "唯一标识",
      "name": "步骤显示名",
      "type": "execute | review",
      "model": "模型名称",
      "prompt": "该步骤的完整 prompt",
      "depends_on": "前置步骤 id 或 id 数组（可选）",
      "on_fail": "失败时跳转到的步骤 id（仅 review 类型）"
    }
  ]
}
```

## 字段说明

### 顶层

| 字段 | 类型 | 必填 | 说明 |
|------|------|------|------|
| `name` | string | 是 | 工作流名称 |
| `description` | string | 是 | 一句话描述 |
| `steps` | array | 是 | 步骤列表 |

### 步骤 (step)

| 字段 | 类型 | 必填 | 说明 |
|------|------|------|------|
| `id` | string | 是 | 唯一标识符，使用 snake_case |
| `name` | string | 是 | 人类可读的步骤名 |
| `type` | string | 是 | `execute` = 执行型（编码/设计/测试等），`review` = 审查型（自动判定 pass/fail） |
| `model` | string | 是 | cursor-agent 使用的模型 |
| `prompt` | string | 是 | 发送给模型的完整 prompt |
| `depends_on` | string \| array | 否 | 前置步骤依赖。支持单个 id（string）或多个 id（array）。**不声明则隐式依赖前一个步骤**。声明为空数组 `[]` 表示无依赖（可与其他无依赖步骤并行） |
| `on_fail` | string | 否 | review 步骤失败时跳转到的修复步骤 id，形成 review → fix → re-review 循环 |

## 步骤类型详解

### `execute` 类型
常规执行步骤，如方案设计、编码实现、编写测试等。执行完毕即进入下一步。

### `review` 类型
代码审查步骤。prompt 中**必须**要求模型在输出末尾标记：
- `REVIEW_RESULT:PASS` — 审查通过
- `REVIEW_RESULT:FAIL` — 审查未通过

配合 `on_fail` 字段可形成自动修复循环（最多 3 轮）。

## 并行执行与依赖关系 (v2 新增)

引擎使用拓扑排序将步骤组织为多个**执行层 (Layer)**：
- **同一层的步骤没有相互依赖**，会被并行执行
- **不同层之间严格按顺序执行**，前一层全部完成后才开始下一层
- 如果步骤没有声明 `depends_on`，默认隐式依赖前一个步骤（向后兼容）

### 依赖声明方式

```json
// 方式 1：不声明（隐式依赖前一步，串行执行）
{ "id": "step_b", "prompt": "..." }

// 方式 2：显式依赖单个步骤
{ "id": "step_c", "depends_on": "step_a", "prompt": "..." }

// 方式 3：显式依赖多个步骤
{ "id": "step_d", "depends_on": ["step_a", "step_b"], "prompt": "..." }

// 方式 4：无依赖（可并行）
{ "id": "step_e", "depends_on": [], "prompt": "..." }
```

### 并行执行示例

```json
{
  "name": "前后端并行开发",
  "description": "设计完成后，前后端并行实现，最后集成测试",
  "steps": [
    {
      "id": "design",
      "name": "架构设计",
      "type": "execute",
      "model": "opus-4.6",
      "prompt": "请设计整体架构...",
      "depends_on": []
    },
    {
      "id": "frontend",
      "name": "前端实现",
      "type": "execute",
      "model": "gpt-5.3-codex-xhigh",
      "prompt": "实现前端页面...",
      "depends_on": "design"
    },
    {
      "id": "backend",
      "name": "后端实现",
      "type": "execute",
      "model": "gpt-5.3-codex-xhigh",
      "prompt": "实现后端 API...",
      "depends_on": "design"
    },
    {
      "id": "review",
      "name": "集成审查",
      "type": "review",
      "model": "opus-4.6",
      "prompt": "审查前后端集成...",
      "depends_on": ["frontend", "backend"],
      "on_fail": "fix"
    },
    {
      "id": "fix",
      "name": "问题修复",
      "type": "execute",
      "model": "gpt-5.3-codex-xhigh",
      "prompt": "修复集成问题...",
      "depends_on": "review"
    }
  ]
}
```

上面的例子会被解析为 3 个执行层：
```
Layer 1: [design]              ← 串行
Layer 2: [frontend, backend]   ← 并行 ⚡
Layer 3: [review]              ← 串行（等 frontend + backend 都完成）
```

## 步骤间上下文增强 (v2 新增)

引擎会自动为每个执行完的步骤生成**输出摘要**，并注入后续步骤的 prompt 中。

- 摘要包含：文件操作记录、关键输出内容（最后 120 行有意义内容）
- 摘要自动追加在后续步骤 prompt 的末尾，以 `━━━ 前置步骤上下文 ━━━` 标记包裹
- 使用 `--no-context` 参数可禁用此功能
- 摘要文件存放在 `.agent-workflow/runs/<run_id>/.context/` 目录下

这意味着编写 prompt 时**不再需要**完全自洽——引擎会自动把前一步的产出信息传递给下一步。

## 交互式中断 (v2 新增)

使用 `--interactive` 或 `-i` 参数启用交互式中断：

- 每个执行层之间会暂停，等待用户输入
- 用户可以：
  - 按 `Enter` 继续执行
  - 输入修改意见 → 自动注入下一步 prompt
  - 输入 `skip` → 跳过下一步
  - 输入 `abort` → 终止工作流
- 超时 30 秒自动继续

也支持**文件方式**控制（适用于非终端场景）：
- 创建 `.agent-workflow/runs/<run_id>/.interact/pause` 文件 → 引擎暂停
- 删除该文件 → 继续执行
- 写入 `.interact/feedback.txt` → 内容注入下一步 prompt

## 示例：标准开发工作流

```json
{
  "name": "标准开发工作流",
  "description": "方案设计 → 编码实现 → Code Review → 修复",
  "steps": [
    {
      "id": "design",
      "name": "方案设计",
      "type": "execute",
      "model": "opus-4.6",
      "prompt": "请为以下需求进行技术方案设计..."
    },
    {
      "id": "implement",
      "name": "编码实现",
      "type": "execute",
      "model": "gpt-5.3-codex-xhigh",
      "prompt": "基于已有的技术方案，请实现代码..."
    },
    {
      "id": "review",
      "name": "代码审查",
      "type": "review",
      "model": "opus-4.6",
      "prompt": "请审查最近的代码改动... 最后一行输出 REVIEW_RESULT:PASS 或 REVIEW_RESULT:FAIL",
      "on_fail": "fix"
    },
    {
      "id": "fix",
      "name": "问题修复",
      "type": "execute",
      "model": "gpt-5.3-codex-xhigh",
      "prompt": "请根据审查反馈修复所有问题..."
    }
  ]
}
```

## 可用模型参考

以下为常用模型及其推荐用途：

| 模型 | 推荐用途 |
|------|---------|
| `gpt-5.3-codex-xhigh` | 编码实现、问题修复、测试编写 |
| `opus-4.6` | 方案设计、代码审查、架构评审 |
| `sonnet-4` | 轻量级任务、快速问答 |

用户可通过 `cursor-agent --list-models` 查看完整模型列表。
