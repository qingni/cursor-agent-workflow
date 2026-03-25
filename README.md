# cursor-agent-workflow

基于 `cursor-agent` CLI 的 **AI 驱动多步骤工作流编排系统**。通过 AI 动态规划工作流步骤，自动调度 `cursor-agent` 执行设计、编码、审查、修复等开发任务，支持并行执行、上下文自动传递和交互式中断。

## 核心特性

- **AI 驱动规划** — AI 根据任务描述自动规划工作流步骤，生成结构化的 `workflow.json`
- **并行步骤执行** — 无依赖关系的步骤基于拓扑排序自动分层并发，缩短总耗时
- **步骤间上下文增强** — 前置步骤的输出摘要自动注入后续步骤的 prompt，实现信息无缝传递
- **Review 自动修复循环** — Review 步骤自动判定 PASS/FAIL，失败时触发修复并重审，最多循环 N 轮
- **交互式中断** — 执行过程中可暂停，接收用户修改意见并注入后续步骤

## 项目结构

```
cursor-agent-workflow/
├── SKILL.md                        # Cursor Agent Skill 定义（完整使用指南）
├── README.md
├── scripts/
│   ├── workflow_engine.sh          # 工作流执行引擎（核心）
│   └── example.py                  # 示例脚本（占位）
├── examples/
│   ├── standard_workflow.json      # 标准串行工作流示例（设计→实现→审查→修复）
│   ├── parallel_workflow.json      # 前后端并行工作流示例
│   └── tdd_workflow.json           # 测试驱动开发工作流示例
├── references/
│   ├── workflow_schema.md          # workflow.json 结构规范
│   └── api_reference.md            # API 参考（占位）
└── assets/
    └── example_asset.txt           # 资源文件目录说明
```

## 工作原理

```
用户输入任务描述
       ↓
AI 规划工作流 → 生成 workflow.json
       ↓
workflow_engine.sh 解析 JSON → 拓扑排序 → 生成执行层
       ↓
逐层执行（同层步骤并行，跨层串行）
  ├── 每步调用: cursor-agent --trust --model <model> -p <prompt>
  ├── 执行后自动生成摘要 → 注入下一步 prompt
  └── 交互式中断点（可选）
       ↓
Review 步骤判定 PASS/FAIL → FAIL 时自动进入修复循环
       ↓
输出总结报告 (summary.md)
```

## 前置条件

- **macOS / Linux**（脚本兼容 Bash 3.2+）
- **cursor-agent** CLI 已安装并通过 `cursor-agent login` 认证
- **python3** 可用（用于 JSON 解析和摘要生成）

## 快速开始

### 1. 编写 workflow.json

创建一个工作流定义文件，描述要执行的步骤及其依赖关系：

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
      "prompt": "请审查最近的代码改动...\n⚠️ 最后一行输出 REVIEW_RESULT:PASS 或 REVIEW_RESULT:FAIL",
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

也可以直接使用 `examples/` 下的示例文件快速体验：

| 示例文件 | 模式 | 说明 |
|----------|------|------|
| `standard_workflow.json` | 串行 | 设计 → 实现 → Review → Fix |
| `parallel_workflow.json` | 并行 | 设计 → [前端 ⚡ 后端] → 集成审查 → Fix |
| `tdd_workflow.json` | TDD | 设计 → 编写测试 → 实现 → Review → Fix |

使用前将 prompt 中的 `[TODO: 在此填写具体需求描述]` 替换为实际需求。

### 2. 执行工作流

```bash
# 模拟运行（预览执行计划）
bash scripts/workflow_engine.sh workflow.json --workspace /path/to/project --dry-run

# 正式执行
bash scripts/workflow_engine.sh workflow.json --workspace /path/to/project

# 启用交互式中断
bash scripts/workflow_engine.sh workflow.json --workspace /path/to/project --interactive
```

### 3. 查看结果

执行产物输出在工作目录下的 `.agent-workflow/runs/<RUN_ID>/`：

```
.agent-workflow/runs/20260323_143000/
├── workflow.json           # 本次运行的工作流定义副本
├── summary.md              # 运行总结报告
├── 01_design.log           # 各步骤的执行日志
├── 02_implement.log
├── 03_review.log
├── .context/               # 步骤间上下文摘要
│   ├── design.summary.txt
│   └── implement.summary.txt
├── .parsed/                # 解析后的步骤元数据
├── .results/               # 步骤执行结果
└── .interact/              # 交互式中断控制文件
```

## CLI 参数

```
workflow_engine.sh <workflow.json> [选项]
```

| 参数 | 简写 | 说明 | 默认值 |
|------|------|------|--------|
| `--workspace` | `-w` | cursor-agent 执行的工作目录 | 当前目录 |
| `--dry-run` | | 模拟运行，不实际调用 cursor-agent | 禁用 |
| `--verbose` | `-v` | 详细输出（实时显示 agent 输出） | 禁用 |
| `--interactive` | `-i` | 启用交互式中断 | 禁用 |
| `--no-context` | | 禁用步骤间上下文增强 | 启用增强 |
| `--max-retries` | `-r` | Review 失败后最大修复轮次 | 3 |

## 并行执行

通过 `depends_on` 字段声明步骤间的依赖关系，引擎使用拓扑排序自动将步骤组织为多个执行层：

```json
{
  "steps": [
    { "id": "design",   "depends_on": [],        "prompt": "..." },
    { "id": "frontend", "depends_on": "design",  "prompt": "..." },
    { "id": "backend",  "depends_on": "design",  "prompt": "..." },
    { "id": "review",   "depends_on": ["frontend", "backend"], "prompt": "..." }
  ]
}
```

解析结果：

```
Layer 1: [design]              ← 串行
Layer 2: [frontend, backend]   ← 并行 ⚡
Layer 3: [review]              ← 等两者完成后执行
```

依赖声明规则：

| 声明方式 | 行为 |
|----------|------|
| 不声明 `depends_on` | 隐式依赖前一个步骤（串行） |
| `"depends_on": "step_id"` | 显式依赖某个步骤 |
| `"depends_on": ["a", "b"]` | 依赖多个步骤（全部完成后执行） |
| `"depends_on": []` | 无依赖，可与同层其他无依赖步骤并行 |

## 常见工作流模式

| 模式 | 流程 | 适用场景 |
|------|------|----------|
| 标准开发 | 设计 → 实现 → Review → Fix | 一般功能开发 |
| 测试驱动 | 设计 → 编写测试 → 实现 → Review → Fix | TDD 开发 |
| 前后端并行 | 设计 → [前端 ⚡ 后端] → 集成审查 → Fix | 全栈开发 |
| 多模块并行 | 架构设计 → [模块A ⚡ 模块B ⚡ 模块C] → Review → Fix | 多模块系统 |
| 重构 | 分析现状 → 方案 → 执行重构 → Review → Fix | 代码重构 |
| Bug 修复 | 问题分析 → 修复 → Review → 验证 | 线上问题 |

## 作为 Cursor Skill 使用

本项目本身是一个 **Cursor Agent Skill**。安装后，当用户在 Cursor 中描述多步骤开发任务时，AI 会自动：

1. 分析需求，规划工作流步骤
2. 依据 `references/workflow_schema.md` 生成 `workflow.json`
3. 调用 `scripts/workflow_engine.sh` 执行
4. 读取 `summary.md` 并向用户汇报结果

触发关键词：`工作流`、`workflow`、`cursor-agent`、`编码流程`、`代码审查流程`、`开发流程`、`自动化开发`

## 推荐模型

| 模型 | 推荐用途 |
|------|----------|
| `gpt-5.3-codex-xhigh` | 编码实现、问题修复、测试编写 |
| `opus-4.6` | 方案设计、代码审查、架构评审 |
| `sonnet-4` | 轻量级任务、快速问答 |

可通过 `cursor-agent --list-models` 查看完整列表。

## 注意事项

- 并行步骤应操作不同文件，避免写入冲突
- Review 步骤的 prompt 中**必须**要求输出 `REVIEW_RESULT:PASS` 或 `REVIEW_RESULT:FAIL`
- 步骤间上下文传递依赖文件系统，摘要限制在约 8000 字符以内
- `--trust` 标志允许 cursor-agent 在无人值守模式下运行
- 修复循环超过最大轮次后建议人工介入
