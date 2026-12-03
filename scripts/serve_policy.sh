#!/usr/bin/env bash
# 【策略机（A800）上运行】为一个算法启动一组常驻策略服务，供远程仿真机连接。
# 每个服务 = 在 <algo> conda 环境中运行的一个 XPolicyLab WebSocket 服务进程。
# 本脚本在前台运行，Ctrl+C 或退出时会关闭所有服务（建议放在 tmux 里）。
#
# 用法：
#   export ROBOTWIN_ROOT=/path/to/RoboTwin
#   bash scripts/serve_policy.sh VLA_A
#   SERVE_GPU_IDS=0,1 INSTANCES_PER_GPU=2 bash scripts/serve_policy.sh VLA_A    # 4 个服务
#   BIND_HOST=0.0.0.0 bash scripts/serve_policy.sh VLA_A                       # 不用 SSH 隧道、直连时
#
# 可用环境变量：
#   SERVE_GPU_IDS       逗号分隔的 GPU 列表（默认 VLA_A=0，VLA_B=1）
#   INSTANCES_PER_GPU   每张卡上的服务数（默认 1）
#   BASE_PORT           起始端口（默认 VLA_A=18080，VLA_B=18180），依次递增
#   BIND_HOST           监听地址。默认 127.0.0.1（只允许本机访问，配合 SSH 隧道使用）；
#                       设为 0.0.0.0 时同网段的机器都能直接访问（服务没有鉴权，注意防火墙）
#   STARTUP_TIMEOUT     等待服务就绪的秒数（默认 600；真实大模型加载慢时调大）
#
# 直接调用适配器自带的 setup_eval_policy_server.sh，而不是 RoboTwin 的
# `eval_policy.sh serve`：后者只在较新的 RoboTwin 中存在，策略机上的版本不一定有。
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
load_algo "${1:-}"

: "${INSTANCES_PER_GPU:=1}"
: "${BIND_HOST:=127.0.0.1}"
: "${STARTUP_TIMEOUT:=600}"

server_sh="${ROBOTWIN_ROOT}/XPolicyLab/policy/${ALGO}/setup_eval_policy_server.sh"
[[ -f "${server_sh}" ]] || die "适配器未挂载，先执行: bash scripts/setup_policy_env.sh ${ALGO}"
[[ "${INSTANCES_PER_GPU}" =~ ^[1-9][0-9]*$ ]] || die "INSTANCES_PER_GPU 必须是正整数"
conda_init
conda_env_exists "${POLICY_ENV}" || die "策略环境 ${POLICY_ENV} 不存在，先执行: bash scripts/setup_policy_env.sh ${ALGO}"

# ---- 规划服务实例：(gpu, port) ----
IFS=',' read -r -a gpus <<< "${SERVE_GPU_IDS}"
instances=()
port="${BASE_PORT}"
for gpu in "${gpus[@]}"; do
    gpu="${gpu// /}"
    [[ "${gpu}" =~ ^[0-9]+$ ]] || die "SERVE_GPU_IDS 格式错误: ${SERVE_GPU_IDS}"
    for ((i = 0; i < INSTANCES_PER_GPU; i++)); do
        instances+=("${gpu}:${port}")
        port=$((port + 1))
    done
done
first_port="${BASE_PORT}"
last_port=$((port - 1))

probe_host="${BIND_HOST}"
[[ "${probe_host}" == "0.0.0.0" ]] && probe_host="127.0.0.1"
for inst in "${instances[@]}"; do
    p="${inst#*:}"
    if port_open "${probe_host}" "${p}" 1; then
        die "端口 ${p} 已被占用（可能有上一次没关掉的服务），换 BASE_PORT 或先关掉它"
    fi
done

# ---- 版本相关提醒：新版服务进程只能服务一个任务 ----
n_tasks="$(count_tasks "${EVAL_CONFIG}")"
if server_pins_evaluation && (( ${#instances[@]} < n_tasks )); then
    echo -e "\033[33m[WARN] 本机 XPolicyLab 较新（2026-11-19 起），每个服务进程只能服务一个评测任务，" \
            "之后再连接会被拒绝（This server belongs to another evaluation）。" \
            "当前 ${#instances[@]} 个服务 < ${n_tasks} 个任务（${EVAL_CONFIG}），后面的任务会失败。" \
            "请增加 INSTANCES_PER_GPU / SERVE_GPU_IDS，或者分批评测。\033[0m"
fi

# ---- 启动 ----
log_dir="${INTERFACE_ROOT}/server_logs/${ALGO}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${log_dir}"
pids=()
cleanup() {
    trap - EXIT INT TERM
    if ((${#pids[@]})); then
        info "关闭 ${ALGO} 的 ${#pids[@]} 个策略服务"
        kill "${pids[@]}" 2>/dev/null || true
        sleep 1
        kill -9 "${pids[@]}" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

info "启动 ${ALGO}: env=${POLICY_ENV} ckpt=${CKPT_NAME} 服务数=${#instances[@]} 监听=${BIND_HOST}:${first_port}-${last_port}"
for inst in "${instances[@]}"; do
    gpu="${inst%%:*}"; p="${inst#*:}"
    #                 bench_name      task_name        ckpt_name      env_cfg_type      action_type      seed    gpu    policy_env      port   host
    bash "${server_sh}" "${BENCH_NAME}" remote_multitask "${CKPT_NAME}" "${ENV_CFG_TYPE}" "${ACTION_TYPE}" "${SEED}" "${gpu}" "${POLICY_ENV}" "${p}" "${BIND_HOST}" \
        > "${log_dir}/gpu${gpu}_port${p}.log" 2>&1 &
    pids+=($!)
    disown "$!"   # 仍按 PID 管理；不 disown 的话，进程被关闭时 bash 会打印 "Terminated"
    echo "  gpu=${gpu} port=${p} pid=$! log=${log_dir}/gpu${gpu}_port${p}.log"
done

# ---- 等待全部就绪 ----
deadline=$((SECONDS + STARTUP_TIMEOUT))
for idx in "${!instances[@]}"; do
    p="${instances[$idx]#*:}"
    until port_open "${probe_host}" "${p}" 1; do
        if ! kill -0 "${pids[$idx]}" 2>/dev/null; then
            echo -e "\033[31m[ERROR] 端口 ${p} 的服务启动失败，日志末尾：\033[0m" >&2
            tail -n 40 "${log_dir}/gpu${instances[$idx]%%:*}_port${p}.log" >&2
            exit 1
        fi
        ((SECONDS < deadline)) || die "等待端口 ${p} 超时（${STARTUP_TIMEOUT}s），见 ${log_dir}"
        sleep 2
    done
done

host_ip="$( (hostname -I 2>/dev/null || true) | awk '{print $1}')"
ports_csv=""
for ((q = first_port; q <= last_port; q++)); do ports_csv+="${ports_csv:+,}${q}"; done
info "${ALGO} 的 ${#instances[@]} 个策略服务已就绪（端口 ${ports_csv}），日志: ${log_dir}"
echo
echo "在仿真机（4090）上运行："
if [[ "${BIND_HOST}" == "127.0.0.1" || "${BIND_HOST}" == "localhost" ]]; then
    echo "  # 服务只监听本机，先在仿真机上建立 SSH 隧道（单独开一个终端或加 -f 放到后台）："
    forwards=""
    for ((q = first_port; q <= last_port; q++)); do forwards+=" -L ${q}:127.0.0.1:${q}"; done
    echo "  ssh -N${forwards} $(whoami)@${host_ip:-<策略机IP>}"
    echo "  POLICY_SERVER_IP=127.0.0.1 POLICY_SERVER_PORTS=${ports_csv} bash scripts/run_eval_remote.sh ${ALGO}"
else
    echo "  POLICY_SERVER_IP=${host_ip:-<策略机IP>} POLICY_SERVER_PORTS=${ports_csv} bash scripts/run_eval_remote.sh ${ALGO}"
fi
echo
echo "按 Ctrl+C 关闭服务。"

# 任一服务退出就整体退出（cleanup 会关闭其余服务）
while true; do
    for idx in "${!pids[@]}"; do
        if ! kill -0 "${pids[$idx]}" 2>/dev/null; then
            die "端口 ${instances[$idx]#*:} 的服务已退出，见 ${log_dir}"
        fi
    done
    sleep 5
done
