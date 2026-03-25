#!/usr/bin/env bash
# ============================================================================
# workflow_engine.sh — 动态工作流执行引擎 v2
#
# 读取 AI 规划好的 workflow.json，逐步调度 cursor-agent 执行每个步骤。
# 支持 review → fix → re-review 自动循环。
#
# v2 新增：
#   1. 步骤间上下文增强 — 前一步输出摘要自动注入后一步 prompt
#   2. 并行步骤执行 — 无依赖关系的步骤自动并发
#   3. 交互式中断 — 步骤间可暂停接收用户修改意见
#
# 兼容 macOS 默认 bash 3.2（不使用关联数组等 bash 4+ 特性）
#
# 用法:
#   workflow_engine.sh <workflow.json> [选项]
# ============================================================================

set -euo pipefail

# ── 颜色 ─────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'
DIM='\033[2m'; MAGENTA='\033[0;35m'; RESET='\033[0m'

# ── 工具函数 ─────────────────────────────────────────────────────────────────
ts()          { date "+%Y-%m-%d %H:%M:%S"; }
log_info()    { echo -e "${BLUE}[$(ts)]${RESET} ${BOLD}ℹ${RESET}  $*"; }
log_ok()      { echo -e "${GREEN}[$(ts)]${RESET} ${BOLD}✅${RESET} $*"; }
log_warn()    { echo -e "${YELLOW}[$(ts)]${RESET} ${BOLD}⚠️${RESET}  $*"; }
log_err()     { echo -e "${RED}[$(ts)]${RESET} ${BOLD}❌${RESET} $*"; }
log_ctx()     { echo -e "${MAGENTA}[$(ts)]${RESET} ${BOLD}📋${RESET} $*"; }
log_parallel(){ echo -e "${CYAN}[$(ts)]${RESET} ${BOLD}⚡${RESET} $*"; }
log_pause()   { echo -e "${YELLOW}[$(ts)]${RESET} ${BOLD}⏸️${RESET}  $*"; }
log_step()    { echo -e "\n${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"; \
                echo -e "${CYAN}${BOLD}  ▸ $*${RESET}"; \
                echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}\n"; }
sep()         { echo -e "${DIM}───────────────────────────────────────────────────────────${RESET}"; }

# ── 依赖检查 ─────────────────────────────────────────────────────────────────
require_cmd() { command -v "$1" >/dev/null 2>&1 || { log_err "需要 $1 但未找到"; exit 1; }; }
require_cmd cursor-agent
require_cmd python3

# ── 默认值 ────────────────────────────────────────────────────────────────────
WORKFLOW_FILE=""
WORKSPACE="$(pwd)"
DRY_RUN=false
VERBOSE=false
MAX_RETRIES=3
INTERACTIVE=false
NO_CONTEXT=false

# ── 参数解析 ──────────────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
    case "$1" in
        --workspace|-w)    WORKSPACE="$2"; shift 2 ;;
        --dry-run)         DRY_RUN=true; shift ;;
        --verbose|-v)      VERBOSE=true; shift ;;
        --max-retries|-r)  MAX_RETRIES="$2"; shift 2 ;;
        --interactive|-i)  INTERACTIVE=true; shift ;;
        --no-context)      NO_CONTEXT=true; shift ;;
        --help|-h)
            echo "用法: workflow_engine.sh <workflow.json> [选项]"
            echo ""
            echo "选项:"
            echo "  --workspace, -w <dir>    工作目录 (默认: 当前目录)"
            echo "  --dry-run                模拟运行，不实际执行"
            echo "  --verbose, -v            详细输出"
            echo "  --max-retries, -r <N>    review 最大修复轮次 (默认: 3)"
            echo "  --interactive, -i        启用交互式中断（步骤间可暂停接收意见）"
            echo "  --no-context             禁用步骤间上下文增强"
            echo "  --help, -h               显示帮助信息"
            exit 0 ;;
        -*)             log_err "未知选项: $1"; exit 1 ;;
        *)
            if [ -z "$WORKFLOW_FILE" ]; then
                WORKFLOW_FILE="$1"; shift
            else
                log_err "多余参数: $1"; exit 1
            fi ;;
    esac
done

if [ -z "$WORKFLOW_FILE" ]; then
    log_err "缺少 workflow.json 参数"
    exit 1
fi

if [ ! -f "$WORKFLOW_FILE" ]; then
    log_err "文件不存在: $WORKFLOW_FILE"
    exit 1
fi

# ── 运行目录初始化 ────────────────────────────────────────────────────────────
RUN_ID="$(date +%Y%m%d_%H%M%S)"
LOG_DIR="${WORKSPACE}/.agent-workflow/runs/${RUN_ID}"
PARSED_DIR="${LOG_DIR}/.parsed"
RESULTS_DIR="${LOG_DIR}/.results"
CONTEXT_DIR="${LOG_DIR}/.context"
INTERACT_DIR="${LOG_DIR}/.interact"
mkdir -p "$LOG_DIR" "$PARSED_DIR" "$RESULTS_DIR" "$CONTEXT_DIR" "$INTERACT_DIR"
cp "$WORKFLOW_FILE" "${LOG_DIR}/workflow.json"

# ── 用 Python 解析 workflow.json（增强版：支持 depends_on 数组 + parallel 组）
WF_FILE_ABS="$WORKFLOW_FILE" PARSED_DIR_ABS="$PARSED_DIR" python3 << 'PYEOF'
import json, os

wf_file = os.environ["WF_FILE_ABS"]
out_dir = os.environ["PARSED_DIR_ABS"]

with open(wf_file) as f:
    wf = json.load(f)

with open(os.path.join(out_dir, "meta.txt"), "w") as f:
    f.write(wf.get("name", "Unnamed Workflow") + "\n")
    f.write(wf.get("description", "") + "\n")

steps = wf.get("steps", [])
with open(os.path.join(out_dir, "step_count.txt"), "w") as f:
    f.write(str(len(steps)) + "\n")

# 收集所有步骤 id
step_ids = [s.get("id", f"step_{i+1}") for i, s in enumerate(steps)]

for i, step in enumerate(steps):
    prefix = os.path.join(out_dir, f"step_{i}")
    with open(prefix + "_id.txt", "w") as f:
        f.write(step.get("id", f"step_{i+1}") + "\n")
    with open(prefix + "_name.txt", "w") as f:
        f.write(step.get("name", f"Step {i+1}") + "\n")
    with open(prefix + "_type.txt", "w") as f:
        f.write(step.get("type", "execute") + "\n")
    with open(prefix + "_model.txt", "w") as f:
        f.write(step.get("model", "") + "\n")
    with open(prefix + "_prompt.txt", "w") as f:
        f.write(step.get("prompt", ""))
    with open(prefix + "_on_fail.txt", "w") as f:
        f.write(step.get("on_fail", "") + "\n")

    # depends_on 支持 string 或 array
    deps = step.get("depends_on", "")
    if isinstance(deps, list):
        deps_str = ",".join(deps)
    else:
        deps_str = deps if deps else ""
    with open(prefix + "_depends_on.txt", "w") as f:
        f.write(deps_str + "\n")

# ── 拓扑排序，生成并行执行层 ──────────────────────────────────────────────
# 构建依赖图
dep_graph = {}  # step_id -> set of dependency ids
for i, step in enumerate(steps):
    sid = step.get("id", f"step_{i+1}")
    deps = step.get("depends_on", "")
    if isinstance(deps, list):
        dep_set = set(d for d in deps if d)
    elif deps:
        dep_set = set(d.strip() for d in deps.split(",") if d.strip())
    else:
        dep_set = set()

    # 如果没有显式依赖，隐式依赖前一个步骤（保持向后兼容）
    # 但如果步骤有 depends_on 字段（即使为空数组），则使用显式声明
    if "depends_on" not in step and i > 0:
        dep_set.add(step_ids[i - 1])

    dep_graph[sid] = dep_set

# Kahn's algorithm 拓扑排序，输出层级
remaining = dict(dep_graph)
layers = []
while remaining:
    # 找出所有入度为 0 的节点（依赖全部满足）
    ready = []
    for sid, deps in remaining.items():
        if not deps:
            ready.append(sid)

    if not ready:
        # 检测循环依赖 — fallback 到顺序执行
        ready = [list(remaining.keys())[0]]

    layer = sorted(ready)  # 排序保证确定性
    layers.append(layer)

    # 从图中移除已就绪的节点
    for sid in layer:
        del remaining[sid]
    for sid in remaining:
        remaining[sid] -= set(layer)

# 输出层信息
with open(os.path.join(out_dir, "layer_count.txt"), "w") as f:
    f.write(str(len(layers)) + "\n")

for li, layer in enumerate(layers):
    with open(os.path.join(out_dir, f"layer_{li}.txt"), "w") as f:
        f.write(",".join(layer) + "\n")
    with open(os.path.join(out_dir, f"layer_{li}_count.txt"), "w") as f:
        f.write(str(len(layer)) + "\n")

print("Parsed " + str(len(steps)) + " steps into " + str(len(layers)) + " execution layers")
PYEOF

# ── 读取辅助函数 ─────────────────────────────────────────────────────────────
read_trimmed() { head -1 "$1" | tr -d '\n'; }

# 用文件代替关联数组：结果存入 $RESULTS_DIR/<step_id>.result
set_result() { echo "$2" > "${RESULTS_DIR}/$1.result"; }
get_result() {
    local f="${RESULTS_DIR}/$1.result"
    if [ -f "$f" ]; then cat "$f"; else echo "pending"; fi
}

WF_NAME=$(read_trimmed "${PARSED_DIR}/meta.txt")
WF_DESC=$(sed -n '2p' "${PARSED_DIR}/meta.txt" | tr -d '\n')
STEP_COUNT=$(read_trimmed "${PARSED_DIR}/step_count.txt")
LAYER_COUNT=$(read_trimmed "${PARSED_DIR}/layer_count.txt")

echo -e "\n${BOLD}${CYAN}"
echo "  ╔═══════════════════════════════════════════════════════╗"
echo "  ║       🤖 动态工作流引擎 v2 启动                       ║"
echo "  ╚═══════════════════════════════════════════════════════╝"
echo -e "${RESET}"
echo -e "  ${DIM}工作流:${RESET}      ${WF_NAME}"
echo -e "  ${DIM}描述:${RESET}        ${WF_DESC}"
echo -e "  ${DIM}步骤数:${RESET}      ${STEP_COUNT}"
echo -e "  ${DIM}执行层数:${RESET}    ${LAYER_COUNT} (同层步骤并行执行)"
echo -e "  ${DIM}工作目录:${RESET}    ${WORKSPACE}"
echo -e "  ${DIM}运行 ID:${RESET}     ${RUN_ID}"
echo -e "  ${DIM}最大重试:${RESET}    ${MAX_RETRIES}"
echo -e "  ${DIM}上下文增强:${RESET}  $($NO_CONTEXT && echo '禁用' || echo '启用')"
echo -e "  ${DIM}交互式中断:${RESET}  $($INTERACTIVE && echo '启用' || echo '禁用')"
echo -e "  ${DIM}日志:${RESET}        ${LOG_DIR}/"
sep

# 列出执行计划（按层）
li=0
while [ $li -lt "$LAYER_COUNT" ]; do
    layer_ids=$(read_trimmed "${PARSED_DIR}/layer_${li}.txt")
    layer_size=$(read_trimmed "${PARSED_DIR}/layer_${li}_count.txt")

    if [ "$layer_size" -gt 1 ]; then
        echo -e "  ${BOLD}Layer $((li+1))${RESET} ${CYAN}(${layer_size} 步并行)${RESET}"
    else
        echo -e "  ${BOLD}Layer $((li+1))${RESET}"
    fi

    IFS=',' read -r -a layer_arr <<< "$layer_ids" 2>/dev/null || layer_arr=($layer_ids)
    for sid_in_layer in "${layer_arr[@]}"; do
        # 找到该步骤的索引
        k=0
        while [ $k -lt "$STEP_COUNT" ]; do
            ck=$(read_trimmed "${PARSED_DIR}/step_${k}_id.txt")
            if [ "$ck" = "$sid_in_layer" ]; then
                sname=$(read_trimmed "${PARSED_DIR}/step_${k}_name.txt")
                stype=$(read_trimmed "${PARSED_DIR}/step_${k}_type.txt")
                smodel=$(read_trimmed "${PARSED_DIR}/step_${k}_model.txt")
                if [ "$layer_size" -gt 1 ]; then
                    echo -e "    ${DIM}├─${RESET} [${stype}] ${sname} ${DIM}(${smodel})${RESET}"
                else
                    echo -e "    ${DIM}└─${RESET} [${stype}] ${sname} ${DIM}(${smodel})${RESET}"
                fi
                break
            fi
            k=$((k + 1))
        done
    done
    li=$((li + 1))
done
echo ""
sep

# ══════════════════════════════════════════════════════════════════════════════
# 新增功能 1：步骤间上下文增强
# ══════════════════════════════════════════════════════════════════════════════

# 生成步骤输出摘要（执行完一个步骤后调用）
generate_context_summary() {
    local step_id="$1"
    local log_file="$2"
    local step_name="$3"

    if $NO_CONTEXT; then return 0; fi

    local summary_file="${CONTEXT_DIR}/${step_id}.summary.txt"

    # 提取日志的关键信息（去掉 ANSI 颜色码，取最后 200 行中有意义的内容）
    # 使用 Python 做更智能的摘要提取
    STEP_ID="$step_id" STEP_NAME="$step_name" LOG_FILE="$log_file" SUMMARY_FILE="$summary_file" python3 << 'PYEOF'
import os, re

step_id = os.environ["STEP_ID"]
step_name = os.environ["STEP_NAME"]
log_file = os.environ["LOG_FILE"]
summary_file = os.environ["SUMMARY_FILE"]

try:
    with open(log_file, "r", errors="replace") as f:
        content = f.read()
except:
    with open(summary_file, "w") as f:
        f.write(f"[{step_name}] 无法读取日志\n")
    exit(0)

# 去除 ANSI 转义序列
content = re.sub(r'\x1b\[[0-9;]*m', '', content)

# 提取关键信息
lines = content.strip().split('\n')

# 策略：
# 1. 如果有明确的文件创建/修改记录，提取文件列表
# 2. 提取关键决策和输出
# 3. 限制在 150 行以内

summary_lines = []
summary_lines.append(f"=== 步骤 [{step_name}] (id: {step_id}) 执行摘要 ===\n")

# 检测文件操作
file_ops = []
for line in lines:
    # 常见的文件操作模式
    if any(kw in line.lower() for kw in ['created file', 'wrote to', 'modified', 'created:', 'writing to', '创建了', '写入了', '修改了']):
        file_ops.append(line.strip())

if file_ops:
    summary_lines.append("文件操作:")
    for op in file_ops[:20]:
        summary_lines.append(f"  - {op}")
    summary_lines.append("")

# 提取有意义的内容（跳过进度条、空行、重复行）
meaningful = []
seen = set()
for line in lines:
    stripped = line.strip()
    if not stripped:
        continue
    if len(stripped) < 5:
        continue
    # 跳过常见的噪音行
    if any(kw in stripped.lower() for kw in ['loading', 'downloading', 'progress', '━', '───', '...', 'spinner']):
        continue
    if stripped in seen:
        continue
    seen.add(stripped)
    meaningful.append(stripped)

# 取最后 120 行有意义内容
tail = meaningful[-120:]
summary_lines.append("执行输出 (关键摘录):")
summary_lines.extend(tail)

summary = '\n'.join(summary_lines)

# 限制总长度（约 8000 字符，避免 prompt 过长）
if len(summary) > 8000:
    summary = summary[:8000] + "\n... [摘要截断]"

with open(summary_file, "w") as f:
    f.write(summary)
PYEOF

    if [ -f "$summary_file" ]; then
        log_ctx "已生成上下文摘要: ${step_id} ($(wc -c < "$summary_file" | tr -d ' ') bytes)"
    fi
}

# 获取某步骤的所有前置步骤的上下文摘要（用于注入 prompt）
get_context_for_step() {
    local step_idx="$1"

    if $NO_CONTEXT; then return; fi

    local deps_str
    deps_str=$(read_trimmed "${PARSED_DIR}/step_${step_idx}_depends_on.txt")

    # 如果有显式依赖，收集这些依赖的摘要
    if [ -n "$deps_str" ]; then
        local context_parts=""
        IFS=',' read -r -a dep_arr <<< "$deps_str" 2>/dev/null || dep_arr=($deps_str)
        for dep_id in "${dep_arr[@]}"; do
            dep_id=$(echo "$dep_id" | tr -d ' ')
            if [ -n "$dep_id" ] && [ -f "${CONTEXT_DIR}/${dep_id}.summary.txt" ]; then
                if [ -n "$context_parts" ]; then
                    context_parts="${context_parts}

"
                fi
                context_parts="${context_parts}$(cat "${CONTEXT_DIR}/${dep_id}.summary.txt")"
            fi
        done
        echo "$context_parts"
        return
    fi

    # 如果没有显式依赖，收集所有已完成步骤中 "上一个" 的摘要（即索引 < step_idx 的最近一个）
    local prev_idx=$((step_idx - 1))
    if [ $prev_idx -ge 0 ]; then
        local prev_id
        prev_id=$(read_trimmed "${PARSED_DIR}/step_${prev_idx}_id.txt")
        if [ -f "${CONTEXT_DIR}/${prev_id}.summary.txt" ]; then
            cat "${CONTEXT_DIR}/${prev_id}.summary.txt"
        fi
    fi
}

# 增强 prompt：注入上下文摘要
enhance_prompt_with_context() {
    local original_prompt="$1"
    local context_text="$2"

    if [ -z "$context_text" ]; then
        echo "$original_prompt"
        return
    fi

    # 在原始 prompt 后追加上下文
    cat <<CTXEOF
${original_prompt}

━━━ 前置步骤上下文 ━━━
以下是前置步骤的执行摘要，供你参考（注意：这些是自动注入的上下文信息，不需要你对此做额外操作，只需在完成你自己的任务时参考即可）：

${context_text}
━━━ 上下文结束 ━━━
CTXEOF
}

# ══════════════════════════════════════════════════════════════════════════════
# 新增功能 3：交互式中断
# ══════════════════════════════════════════════════════════════════════════════

PAUSE_FILE="${INTERACT_DIR}/pause"
FEEDBACK_FILE="${INTERACT_DIR}/feedback.txt"

# 检查是否需要暂停，等待用户输入
check_interactive_pause() {
    local next_step_name="$1"

    if ! $INTERACTIVE; then return; fi

    # 在交互模式下，每步之间给用户一个插入意见的窗口
    echo ""
    log_pause "交互式中断点 — 下一步: ${next_step_name}"
    echo -e "  ${DIM}你可以：${RESET}"
    echo -e "  ${DIM}  [Enter]        继续执行下一步${RESET}"
    echo -e "  ${DIM}  输入修改意见    意见会注入下一步的 prompt${RESET}"
    echo -e "  ${DIM}  输入 'skip'    跳过下一步${RESET}"
    echo -e "  ${DIM}  输入 'abort'   终止工作流${RESET}"
    echo ""

    # 也支持文件方式：touch $INTERACT_DIR/pause 暂停，写入 feedback.txt 提供意见
    if [ -f "$PAUSE_FILE" ]; then
        log_pause "检测到暂停文件，等待删除 ${PAUSE_FILE} 以继续..."
        while [ -f "$PAUSE_FILE" ]; do
            sleep 2
        done
        log_info "暂停文件已删除，继续执行"
    fi

    # 如果是终端交互，读取用户输入
    if [ -t 0 ]; then
        echo -n -e "  ${BOLD}>>>${RESET} "
        local user_input=""

        # 5 秒超时，超时自动继续
        if read -t 30 user_input; then
            case "$user_input" in
                ""|" ")
                    log_info "继续执行"
                    ;;
                abort|ABORT|退出|终止)
                    log_warn "用户请求终止工作流"
                    WORKFLOW_OK=false
                    return 1
                    ;;
                skip|SKIP|跳过)
                    log_info "用户请求跳过下一步"
                    return 2
                    ;;
                *)
                    # 用户提供了修改意见，写入反馈文件
                    echo "$user_input" > "$FEEDBACK_FILE"
                    log_info "已记录修改意见，将注入下一步 prompt"
                    ;;
            esac
        else
            log_info "等待超时 (30s)，自动继续"
        fi
    fi

    # 检查文件方式的反馈
    if [ -f "$FEEDBACK_FILE" ]; then
        log_info "检测到反馈文件，将注入下一步 prompt"
    fi

    return 0
}

# 获取并消费用户反馈
consume_user_feedback() {
    if [ -f "$FEEDBACK_FILE" ]; then
        cat "$FEEDBACK_FILE"
        rm -f "$FEEDBACK_FILE"
    fi
}

# 将用户反馈注入 prompt
enhance_prompt_with_feedback() {
    local original_prompt="$1"
    local feedback="$2"

    if [ -z "$feedback" ]; then
        echo "$original_prompt"
        return
    fi

    cat <<FBEOF
${original_prompt}

━━━ 用户实时反馈 ━━━
用户在执行过程中提供了以下修改意见，请务必优先考虑：

${feedback}
━━━ 反馈结束 ━━━
FBEOF
}

# ── 执行 cursor-agent ────────────────────────────────────────────────────────
run_agent() {
    local model="$1"
    local prompt="$2"
    local log_file="$3"
    local label="$4"

    if $DRY_RUN; then
        log_info "[DRY RUN] ${label}"
        echo -e "  ${DIM}模型: ${model}${RESET}"
        echo -e "  ${DIM}Prompt (前 200 字): ${prompt:0:200}...${RESET}"
        # 在 dry-run 模式下也显示是否有上下文注入
        if echo "$prompt" | grep -q "前置步骤上下文"; then
            log_ctx "[DRY RUN] prompt 中包含上下文增强"
        fi
        if echo "$prompt" | grep -q "用户实时反馈"; then
            log_pause "[DRY RUN] prompt 中包含用户反馈"
        fi
        echo "[DRY RUN] model: ${model}" > "$log_file"
        echo "[DRY RUN] prompt: ${prompt}" >> "$log_file"
        return 0
    fi

    log_info "正在执行: ${label} (模型: ${model})"

    if $VERBOSE; then
        cursor-agent --trust --model "${model}" --workspace "${WORKSPACE}" -p "$prompt" 2>&1 | tee "$log_file"
    else
        cursor-agent --trust --model "${model}" --workspace "${WORKSPACE}" -p "$prompt" > "$log_file" 2>&1
    fi

    local ec=$?
    if [ $ec -ne 0 ]; then
        log_err "${label} 失败 (exit: ${ec}), 日志: ${log_file}"
        return $ec
    fi
    log_ok "${label} 完成"
    return 0
}

# ── Review 结果判定 ───────────────────────────────────────────────────────────
check_review_result() {
    local log_file="$1"
    if grep -qi "REVIEW_RESULT:PASS" "$log_file"; then
        return 0
    elif grep -qi "REVIEW_RESULT:FAIL" "$log_file"; then
        return 1
    else
        local issues
        issues=$(grep -ci -E "(issue|bug|fix needed|problem|错误|问题|需要修复|建议修改|must fix|should fix|critical)" "$log_file" || true)
        [ "$issues" -gt 2 ] && return 1
        return 0
    fi
}

extract_issues() {
    grep -v "REVIEW_RESULT:" "$1" | tail -150
}

# ── 查找步骤索引 by id ───────────────────────────────────────────────────────
find_step_idx() {
    local target="$1"
    local j=0
    while [ $j -lt "$STEP_COUNT" ]; do
        local jid
        jid=$(read_trimmed "${PARSED_DIR}/step_${j}_id.txt")
        if [ "$jid" = "$target" ]; then
            echo "$j"
            return
        fi
        j=$((j + 1))
    done
    echo "-1"
}

# ══════════════════════════════════════════════════════════════════════════════
# 新增功能 2：并行步骤执行
# ══════════════════════════════════════════════════════════════════════════════

# 执行单个步骤（可被并行调用）
# 参数: step_id
# 返回: 0=成功, 非0=失败
execute_single_step() {
    local step_id="$1"
    local step_idx
    step_idx=$(find_step_idx "$step_id")

    if [ "$step_idx" = "-1" ]; then
        log_err "找不到步骤: ${step_id}"
        set_result "$step_id" "fail"
        return 1
    fi

    local sid sname stype smodel sprompt son_fail
    sid="$step_id"
    sname=$(read_trimmed "${PARSED_DIR}/step_${step_idx}_name.txt")
    stype=$(read_trimmed "${PARSED_DIR}/step_${step_idx}_type.txt")
    smodel=$(read_trimmed "${PARSED_DIR}/step_${step_idx}_model.txt")
    sprompt=$(cat "${PARSED_DIR}/step_${step_idx}_prompt.txt")
    son_fail=$(read_trimmed "${PARSED_DIR}/step_${step_idx}_on_fail.txt")

    # 跳过已在修复循环中执行的步骤
    if [ "$(get_result "$sid")" = "done_as_fix" ]; then
        log_info "跳过 '${sname}'（已在修复循环中执行）"
        return 0
    fi

    # ── 上下文增强：注入前置步骤摘要 ──
    if ! $NO_CONTEXT; then
        local ctx
        ctx=$(get_context_for_step "$step_idx")
        if [ -n "$ctx" ]; then
            sprompt=$(enhance_prompt_with_context "$sprompt" "$ctx")
            log_ctx "已注入前置步骤上下文到 '${sname}' 的 prompt"
        fi
    fi

    # ── 交互式反馈注入 ──
    local feedback
    feedback=$(consume_user_feedback)
    if [ -n "$feedback" ]; then
        sprompt=$(enhance_prompt_with_feedback "$sprompt" "$feedback")
        log_pause "已注入用户反馈到 '${sname}' 的 prompt"
    fi

    local log_file="${LOG_DIR}/$(printf '%02d' $((step_idx + 1)))_${sid}.log"
    log_step "Step [${sname}] (${stype}) — 模型: ${smodel}"

    if ! run_agent "$smodel" "$sprompt" "$log_file" "$sname"; then
        set_result "$sid" "fail"
        return 1
    fi

    # 生成上下文摘要供后续步骤使用
    generate_context_summary "$sid" "$log_file" "$sname"

    # Review 步骤逻辑
    if [ "$stype" = "review" ]; then
        if check_review_result "$log_file"; then
            log_ok "🎉 Review 通过!"
            set_result "$sid" "pass"
        else
            log_warn "Review 发现问题"

            if [ -n "$son_fail" ]; then
                local fix_idx
                fix_idx=$(find_step_idx "$son_fail")

                if [ "$fix_idx" != "-1" ]; then
                    local fix_model fix_name fix_prompt_base
                    fix_model=$(read_trimmed "${PARSED_DIR}/step_${fix_idx}_model.txt")
                    fix_name=$(read_trimmed "${PARSED_DIR}/step_${fix_idx}_name.txt")
                    fix_prompt_base=$(cat "${PARSED_DIR}/step_${fix_idx}_prompt.txt")

                    local retry=0
                    local review_passed=false

                    while [ $retry -lt "$MAX_RETRIES" ]; do
                        retry=$((retry + 1))
                        log_info "修复循环 第 ${retry}/${MAX_RETRIES} 轮"

                        # ── Fix ──
                        local review_feedback
                        review_feedback=$(extract_issues "$log_file")

                        # 修复 prompt = 基础 prompt + review 反馈 + 前置上下文
                        local fix_prompt="${fix_prompt_base}

以下是代码审查的反馈（第 ${retry} 轮），请逐一修复：
---
${review_feedback}
---"

                        # 也给修复步骤注入上下文
                        if ! $NO_CONTEXT; then
                            local fix_ctx
                            fix_ctx=$(get_context_for_step "$fix_idx")
                            if [ -n "$fix_ctx" ]; then
                                fix_prompt=$(enhance_prompt_with_context "$fix_prompt" "$fix_ctx")
                            fi
                        fi

                        local fix_log="${LOG_DIR}/$(printf '%02d' $((fix_idx + 1)))_${son_fail}_fix_r${retry}.log"

                        log_step "Fix: ${fix_name} (第 ${retry} 轮, ${fix_model})"
                        if ! run_agent "$fix_model" "$fix_prompt" "$fix_log" "${fix_name} (修复第${retry}轮)"; then
                            set_result "$sid" "fail"
                            return 1
                        fi

                        # 为修复步骤也生成上下文摘要
                        generate_context_summary "${son_fail}_fix_r${retry}" "$fix_log" "${fix_name} (修复第${retry}轮)"

                        # ── Re-review ──
                        # 重新审查时也注入修复步骤的上下文
                        local re_review_prompt="$sprompt"
                        if ! $NO_CONTEXT; then
                            local fix_summary=""
                            if [ -f "${CONTEXT_DIR}/${son_fail}_fix_r${retry}.summary.txt" ]; then
                                fix_summary=$(cat "${CONTEXT_DIR}/${son_fail}_fix_r${retry}.summary.txt")
                            fi
                            if [ -n "$fix_summary" ]; then
                                re_review_prompt=$(enhance_prompt_with_context "$re_review_prompt" "$fix_summary")
                            fi
                        fi

                        log_file="${LOG_DIR}/$(printf '%02d' $((step_idx + 1)))_${sid}_r${retry}.log"
                        log_step "Re-Review: ${sname} (第 ${retry} 轮, ${smodel})"
                        if ! run_agent "$smodel" "$re_review_prompt" "$log_file" "${sname} (重审第${retry}轮)"; then
                            set_result "$sid" "fail"
                            return 1
                        fi

                        # 为重审也生成上下文
                        generate_context_summary "${sid}_r${retry}" "$log_file" "${sname} (重审第${retry}轮)"

                        if check_review_result "$log_file"; then
                            log_ok "🎉 Review 通过! (第 ${retry} 轮修复后)"
                            review_passed=true
                            break
                        else
                            log_warn "Review 仍有问题 (第 ${retry} 轮)"
                        fi
                    done

                    if $review_passed; then
                        set_result "$sid" "pass"
                    else
                        set_result "$sid" "fail_after_retries"
                        log_warn "达到最大修复轮次 (${MAX_RETRIES})，建议人工检查"
                    fi

                    # 标记修复步骤已处理
                    set_result "$son_fail" "done_as_fix"
                else
                    set_result "$sid" "fail"
                    log_warn "on_fail 指向的步骤 '${son_fail}' 不存在"
                fi
            else
                set_result "$sid" "fail_no_fix"
                log_warn "Review 未通过且未配置修复步骤"
            fi
        fi
    else
        set_result "$sid" "pass"
    fi

    return 0
}

# ══════════════════════════════════════════════════════════════════════════════
# 主执行循环 — 按层执行，同层并行
# ══════════════════════════════════════════════════════════════════════════════
WORKFLOW_OK=true
li=0

while [ $li -lt "$LAYER_COUNT" ]; do
    layer_ids=$(read_trimmed "${PARSED_DIR}/layer_${li}.txt")
    layer_count=$(read_trimmed "${PARSED_DIR}/layer_${li}_count.txt")

    # ── 交互式中断检查 ──
    if [ $li -gt 0 ] && $INTERACTIVE; then
        # 获取下一层第一个步骤的名称做提示
        IFS=',' read -r -a preview_arr <<< "$layer_ids" 2>/dev/null || preview_arr=($layer_ids)
        local_first_idx=$(find_step_idx "${preview_arr[0]}")
        local_first_name="Layer $((li+1))"
        if [ "$local_first_idx" != "-1" ]; then
            local_first_name=$(read_trimmed "${PARSED_DIR}/step_${local_first_idx}_name.txt")
            if [ "$layer_count" -gt 1 ]; then
                local_first_name="${local_first_name} 等 ${layer_count} 个步骤"
            fi
        fi

        check_interactive_pause "$local_first_name"
        pause_rc=$?
        if [ $pause_rc -eq 1 ]; then
            # abort
            WORKFLOW_OK=false
            break
        elif [ $pause_rc -eq 2 ]; then
            # skip this layer
            IFS=',' read -r -a skip_arr <<< "$layer_ids" 2>/dev/null || skip_arr=($layer_ids)
            for skip_id in "${skip_arr[@]}"; do
                set_result "$skip_id" "skipped"
            done
            log_info "已跳过 Layer $((li+1))"
            li=$((li + 1))
            continue
        fi
    fi

    IFS=',' read -r -a layer_arr <<< "$layer_ids" 2>/dev/null || layer_arr=($layer_ids)

    if [ "$layer_count" -eq 1 ]; then
        # ── 单步骤层：串行执行 ──
        if ! execute_single_step "${layer_arr[0]}"; then
            WORKFLOW_OK=false
            # 检查是否是 fail（非 done_as_fix 类的跳过）
            single_result=$(get_result "${layer_arr[0]}")
            if [ "$single_result" = "fail" ]; then
                log_err "步骤 '${layer_arr[0]}' 失败，工作流终止"
                break
            fi
        fi
    else
        # ── 多步骤层：并行执行 ──
        log_parallel "并行执行 ${layer_count} 个步骤: ${layer_ids}"

        # 用后台进程 + PID 文件跟踪
        pids=""
        pid_map_dir="${LOG_DIR}/.pid_map_layer_${li}"
        mkdir -p "$pid_map_dir"

        for par_sid in "${layer_arr[@]}"; do
            (
                execute_single_step "$par_sid"
                echo $? > "${pid_map_dir}/${par_sid}.exit"
            ) &
            bg_pid=$!
            echo "$bg_pid" > "${pid_map_dir}/${par_sid}.pid"
            pids="$pids $bg_pid"
            log_parallel "  已启动: ${par_sid} (PID: ${bg_pid})"
        done

        # 等待所有并行步骤完成
        log_parallel "等待 ${layer_count} 个并行步骤完成..."
        any_fail=false
        for wait_pid in $pids; do
            wait "$wait_pid" 2>/dev/null || true
        done

        # 检查结果
        for par_sid in "${layer_arr[@]}"; do
            exit_file="${pid_map_dir}/${par_sid}.exit"
            if [ -f "$exit_file" ]; then
                exit_code=$(cat "$exit_file")
                if [ "$exit_code" != "0" ]; then
                    any_fail=true
                    log_err "并行步骤 '${par_sid}' 失败"
                fi
            else
                any_fail=true
                log_err "并行步骤 '${par_sid}' 未返回结果"
                set_result "$par_sid" "fail"
            fi
        done

        if $any_fail; then
            WORKFLOW_OK=false
            log_err "Layer $((li+1)) 中有步骤失败，工作流终止"
            break
        fi

        log_parallel "Layer $((li+1)) 全部 ${layer_count} 个并行步骤完成 ✅"
    fi

    li=$((li + 1))
done

# ── 生成总结 ──────────────────────────────────────────────────────────────────
log_step "生成工作流总结"

REPORT="${LOG_DIR}/summary.md"
{
    echo "# 🤖 工作流运行报告 (v2)"
    echo ""
    echo "| 项目 | 值 |"
    echo "|------|-----|"
    echo "| **工作流** | ${WF_NAME} |"
    echo "| **描述** | ${WF_DESC} |"
    echo "| **运行 ID** | \`${RUN_ID}\` |"
    echo "| **工作目录** | \`${WORKSPACE}\` |"
    echo "| **执行层数** | ${LAYER_COUNT} |"
    echo "| **上下文增强** | $($NO_CONTEXT && echo '禁用' || echo '启用') |"
    echo "| **交互式中断** | $($INTERACTIVE && echo '启用' || echo '禁用') |"
    if $WORKFLOW_OK; then
        echo "| **最终结果** | ✅ 成功 |"
    else
        echo "| **最终结果** | ⚠️ 需人工检查 |"
    fi
    echo "| **完成时间** | $(ts) |"
    echo ""
    echo "## 执行层详情"
    echo ""
    li=0
    while [ $li -lt "$LAYER_COUNT" ]; do
        layer_ids=$(read_trimmed "${PARSED_DIR}/layer_${li}.txt")
        layer_count_val=$(read_trimmed "${PARSED_DIR}/layer_${li}_count.txt")
        if [ "$layer_count_val" -gt 1 ]; then
            echo "### Layer $((li+1)) (⚡ ${layer_count_val} 步并行)"
        else
            echo "### Layer $((li+1))"
        fi
        echo ""
        IFS=',' read -r -a report_arr <<< "$layer_ids" 2>/dev/null || report_arr=($layer_ids)
        for rsid in "${report_arr[@]}"; do
            ridx=$(find_step_idx "$rsid")
            rname="$rsid"
            if [ "$ridx" != "-1" ]; then
                rname=$(read_trimmed "${PARSED_DIR}/step_${ridx}_name.txt")
            fi
            result=$(get_result "$rsid")
            icon="⏭️"
            case "$result" in
                pass)              icon="✅" ;;
                done_as_fix)       icon="🔧" ;;
                skipped)           icon="⏭️" ;;
                fail*)             icon="❌" ;;
            esac
            echo "- ${icon} **${rname}** (\`${rsid}\`) — ${result}"
            # 如果有上下文摘要文件，标注
            if [ -f "${CONTEXT_DIR}/${rsid}.summary.txt" ]; then
                echo "  - 📋 上下文摘要已生成"
            fi
        done
        echo ""
        li=$((li + 1))
    done
    echo "## 日志文件"
    echo ""
    ls -1 "$LOG_DIR"/*.log 2>/dev/null | while read f; do
        echo "- \`$(basename "$f")\`"
    done
    echo ""
    # 上下文摘要文件列表
    if ls -1 "$CONTEXT_DIR"/*.summary.txt 2>/dev/null | head -1 > /dev/null 2>&1; then
        echo "## 上下文摘要文件"
        echo ""
        ls -1 "$CONTEXT_DIR"/*.summary.txt 2>/dev/null | while read f; do
            echo "- \`$(basename "$f")\`"
        done
    fi
} > "$REPORT"

sep
echo ""
if $WORKFLOW_OK; then
    echo -e "  ${GREEN}${BOLD}✅ 工作流全部完成${RESET}"
else
    echo -e "  ${YELLOW}${BOLD}⚠️  工作流完成，部分步骤需要关注${RESET}"
fi
echo ""
echo -e "  ${DIM}报告:${RESET}  ${REPORT}"
echo -e "  ${DIM}日志:${RESET}  ${LOG_DIR}/"
echo -e "  ${DIM}摘要:${RESET}  ${CONTEXT_DIR}/"
echo ""
sep

$WORKFLOW_OK && exit 0 || exit 2
