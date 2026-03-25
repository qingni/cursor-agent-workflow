---
name: cursor-agent-workflow
description: >-
  This skill should be used when the user wants to orchestrate multi-step
  development workflows using cursor-agent CLI. It enables AI-driven workflow
  planning where the user provides a task description, and the system
  automatically plans the workflow steps (e.g., design → implement → review → fix),
  generates a structured workflow definition, and executes it via cursor-agent
  with appropriate models for each step. Supports parallel execution of
  independent steps, automatic context propagation between steps, and
  interactive breakpoints for user intervention. Trigger phrases include "工作流",
  "workflow", "cursor-agent", "编码流程", "代码审查流程", "开发流程",
  "自动化开发", or any request that involves multi-step coding tasks
  with planning, implementation, review, and fix cycles.
---

# Cursor Agent 动态工作流编排器 v2

## 概述

本 Skill 将 cursor-agent CLI 编排为一个**AI 驱动的动态工作流系统**。与固化的流程不同，工作流的步骤由 AI 根据用户的任务描述动态规划，然后由执行引擎逐步调度 cursor-agent 完成。

核心理念：**用 AI 规划工作流，用 AI 执行每一步。**

### v2 新能力

1. **步骤间上下文增强** — 前一步的输出摘要自动注入后一步的 prompt，步骤间信息无缝传递
2. **并行步骤执行** — 无依赖关系的步骤自动并发执行，大幅缩短总耗时
3. **交互式中断** — 执行过程中可暂停，接收用户修改意见并注入后续步骤

## 整体流程

```
用户输入任务描述
       ↓
WorkBuddy 规划工作流（生成 workflow.json）
       ↓
workflow_engine.sh 读取并解析依赖关系
       ↓
拓扑排序 → 生成执行层（同层步骤可并行）
       ↓
逐层执行：每步调用 cursor-agent --trust --model <model> -p <prompt>
       ↓
每步执行后自动生成摘要 → 注入下一步 prompt（上下文增强）
       ↓
交互式中断点（可选）：用户可插入修改意见
       ↓
review 步骤自动判定 pass/fail，fail 时循环修复
       ↓
输出总结报告
```

## 使用流程

### Phase 1：理解任务并规划工作流

收到用户任务后，按以下步骤操作：

1. **理解需求**：分析用户的任务描述，明确要做什么
2. **确认工作目录**：询问或确认 cursor-agent 应在哪个目录下执行（--workspace）
3. **规划步骤**：根据任务复杂度规划工作流步骤
4. **识别并行机会**：分析步骤间的依赖关系，找出可以并行的步骤

#### 规划原则

- 每个步骤应有明确的、单一的职责
- 选择合适的模型：
  - **编码/实现/修复类任务** → `gpt-5.3-codex-xhigh`（强编码能力）
  - **规划/设计/审查类任务** → `opus-4.6`（强推理和分析能力）
  - 用户指定了其他模型时，尊重用户选择
- Review 步骤必须设置 `on_fail` 指向修复步骤，形成自动修复循环
- 步骤数量通常 3-6 个，避免过多碎片化
- **主动寻找并行机会**：前后端开发、测试编写与实现、多模块开发等场景天然适合并行

#### 依赖关系规划

- **不声明 `depends_on`**：隐式依赖前一个步骤（向后兼容，串行执行）
- **声明 `depends_on: "step_id"`**：显式依赖某个步骤
- **声明 `depends_on: ["a", "b"]`**：依赖多个步骤（它们全部完成后才执行）
- **声明 `depends_on: []`**：无依赖，可与同样无依赖的步骤并行

#### 常见工作流模式

**模式 A：标准开发流程（串行）**
设计 → 实现 → Review → Fix

**模式 B：测试驱动**
设计 → 编写测试 → 实现 → Review → Fix

**模式 C：前后端并行**
设计 → [前端实现 ⚡ 后端实现] → 集成审查 → Fix

**模式 D：多模块并行**
架构设计 → [模块A ⚡ 模块B ⚡ 模块C] → 集成 Review → Fix

**模式 E：重构**
分析现状 → 制定重构方案 → 执行重构 → Review → Fix

**模式 F：Bug 修复**
问题分析 → 修复 → Review → 验证

用户也可以自定义流程，规划时参考 `references/workflow_schema.md` 中的 JSON 结构。

### Phase 2：生成 workflow.json

根据规划结果，在工作目录下生成 `workflow.json` 文件。

读取 `references/workflow_schema.md` 了解完整的 JSON 结构定义。

关键要点：

1. 每个步骤的 `prompt` 应提供基本上下文，但**不需要完全自洽**——引擎会自动注入前置步骤的输出摘要（上下文增强）
2. Review 步骤的 prompt **必须包含**以下要求：
   ```
   ⚠️ 重要：在你的回复最后一行，必须输出以下标记之一：
   - 如果代码质量合格，没有需要修复的问题：REVIEW_RESULT:PASS
   - 如果发现需要修复的问题：REVIEW_RESULT:FAIL
   ```
3. 修复步骤的 prompt 应说明"根据审查反馈修复"，引擎会自动注入 review 反馈内容
4. 步骤 id 使用 snake_case，保持简洁有意义
5. **并行步骤**：通过 `depends_on` 声明依赖关系，同一依赖层的步骤会自动并行执行
6. 并行步骤要注意**避免文件冲突**——确保并行的步骤操作不同的文件

### Phase 3：执行工作流

生成 workflow.json 后，使用引擎脚本执行：

```bash
bash <SKILL_DIR>/scripts/workflow_engine.sh <path/to/workflow.json> \
    --workspace <工作目录> \
    [--verbose] \
    [--dry-run] \
    [--interactive] \
    [--no-context] \
    [--max-retries <N>]
```

其中 `<SKILL_DIR>` 是本 Skill 的安装目录。

**参数说明**：

| 参数 | 简写 | 说明 | 默认值 |
|------|------|------|--------|
| `--workspace` | `-w` | 工作目录 | 当前目录 |
| `--dry-run` | | 模拟运行，不实际执行 | 禁用 |
| `--verbose` | `-v` | 详细输出 | 禁用 |
| `--interactive` | `-i` | 启用交互式中断 | 禁用 |
| `--no-context` | | 禁用步骤间上下文增强 | 启用增强 |
| `--max-retries` | `-r` | review 最大修复轮次 | 3 |

**执行前建议**：
- 先用 `--dry-run` 让用户确认执行计划（会展示执行层和并行关系）
- 确认后去掉 `--dry-run` 正式执行
- 如果用户想在过程中介入，加上 `--interactive`

### Phase 4：报告结果

执行完成后：
1. 读取生成的 `summary.md` 报告
2. 向用户汇总关键信息：哪些步骤通过、是否有并行执行、是否有修复循环、最终结果
3. 如果有步骤失败，提供建议下一步操作
4. 上下文摘要文件在 `.context/` 目录下，可供回溯参考

## Prompt 编写指南

为每个步骤编写 prompt 时，遵循以下原则：

> **v2 提示**：由于引擎会自动注入前置步骤的上下文摘要，prompt 不再需要重复描述前置步骤应该产出什么。聚焦于描述当前步骤的任务本身即可。

### 编码步骤
```
你是一位高级软件工程师。请完成以下任务：

[具体任务描述]

要求：
1. 编写高质量、可维护的代码
2. 添加必要的注释和文档
3. 考虑边界条件和错误处理
4. 遵循项目现有的代码风格和规范
```

### 设计步骤
```
你是一位资深架构师。请为以下需求进行技术方案设计：

[需求描述]

请输出：
1. 整体架构设计
2. 核心数据结构/接口定义
3. 关键流程说明
4. 需要注意的技术点

将设计文档写入项目中（如 docs/design.md），供后续编码步骤参考。
```

### Review 步骤
```
你是一位资深代码审查专家。请对当前工作区中最近修改的代码进行全面审查。

审查维度：
1. 正确性：逻辑是否正确，是否有 bug
2. 安全性：是否有安全漏洞
3. 性能：是否有明显的性能问题
4. 可维护性：代码是否清晰，命名是否合理
5. 错误处理：异常处理是否完善
6. 测试覆盖：是否有充分的测试

使用 git diff 或查看最近修改的文件来审查。

⚠️ 重要：在你的回复最后一行，必须输出以下标记之一：
- 如果代码质量合格：REVIEW_RESULT:PASS
- 如果发现需要修复的问题：REVIEW_RESULT:FAIL
```

### 修复步骤
```
你是一位高级软件工程师。请根据代码审查的反馈逐一修复所有问题。

要求：
1. 仔细阅读每条审查意见
2. 逐一修复所有发现的问题
3. 确保修复不会引入新问题
4. 对修复添加简短注释说明
```

## 注意事项

- cursor-agent 需要已认证（`cursor-agent login`）
- **上下文增强**会自动传递前置步骤信息，但步骤的 prompt 仍应提供基本的任务描述
- **并行步骤**操作的文件应尽量不重叠，避免写入冲突
- **交互式中断**在终端模式下通过标准输入交互，在非终端场景下通过文件控制
- 步骤间的上下文传递依赖文件系统（项目文件、git diff、摘要文件等）
- Review 循环最多 3 轮（可通过 `--max-retries` 调整），超过后建议用户人工介入
- `--trust` 标志允许 cursor-agent 在无人值守模式下信任工作区
