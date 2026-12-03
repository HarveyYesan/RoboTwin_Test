#!/usr/bin/env bash
# 【仿真机（4090）上运行】远程模式评测：本机只跑 RoboTwin 仿真，策略由策略机上的
# serve_policy.sh 提供。使用 RoboTwin 调度器内置的 --enable-remote 模式。
#
# 用法：
#   export ROBOTWIN_ROOT=/path/to/RoboTwin
#   bash scripts/setup_policy_env.sh VLA_A --link-only          # 仿真机上只需执行一次
#   POLICY_SERVER_IP=127.0.0.1 bash scripts/run_eval_remote.sh VLA_A --dry-run
#   POLICY_SERVER_IP=127.0.0.1 POLICY_SERVER_PORTS=18080,18081 bash scripts/run_eval_remote.sh VLA_A
#
# 环境变量：
#   POLICY_SERVER_IP     必填。使用 SSH 隧道时填 127.0.0.1，直连时填策略机 IP
#   POLICY_SERVER_PORTS  逗号分隔的端口列表（默认只用 BASE_PORT：VLA_A=18080，VLA_B=18180），
#                        和 serve_policy.sh 最后打印的一致即可
# 并发任务数 = min(端口数, 仿真机 GPU 数 × jobs_per_gpu)。
# 其余评测参数（TEST_NUM / TASK_CONFIG / SEED ...）与本地模式相同，见 common.sh。
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
load_algo "${1:-}"
shift

: "${POLICY_SERVER_IP:?请设置 POLICY_SERVER_IP（SSH 隧道填 127.0.0.1，直连填策略机 IP）}"
: "${POLICY_SERVER_PORTS:=${BASE_PORT}}"

[[ -f "${EVAL_CONFIG}" ]] || die "找不到调度配置 ${EVAL_CONFIG}"
[[ -e "${ROBOTWIN_ROOT}/XPolicyLab/policy/${ALGO}/setup_eval_env_client.sh" ]] || \
    die "适配器未挂载，先执行: bash scripts/setup_policy_env.sh ${ALGO} --link-only"

# 连接策略机不走 HTTP 代理
export no_proxy="$(_add_no_proxy "${no_proxy:-}" "${POLICY_SERVER_IP}")"
export NO_PROXY="$(_add_no_proxy "${NO_PROXY:-}" "${POLICY_SERVER_IP}")"

# ---- 检查每个策略服务都能连上 ----
IFS=',' read -r -a ports <<< "${POLICY_SERVER_PORTS}"
port_args=()
unreachable=()
for p in "${ports[@]}"; do
    p="${p// /}"
    [[ "${p}" =~ ^[0-9]+$ ]] || die "POLICY_SERVER_PORTS 格式错误: ${POLICY_SERVER_PORTS}"
    port_args+=(--policy-server-port "${p}")
    port_open "${POLICY_SERVER_IP}" "${p}" 5 || unreachable+=("${p}")
done
if ((${#unreachable[@]})); then
    die "连不上 ${POLICY_SERVER_IP} 的端口: ${unreachable[*]}。检查：策略机上 serve_policy.sh 是否在运行；" \
        "SSH 隧道是否建立（POLICY_SERVER_IP=127.0.0.1 时）；直连时策略机是否用 BIND_HOST=0.0.0.0 启动、防火墙是否放行"
fi
info "已连通 ${POLICY_SERVER_IP}:${POLICY_SERVER_PORTS}"

n_tasks="$(count_tasks "${EVAL_CONFIG}")"
if ((${#ports[@]} < n_tasks)); then
    echo -e "\033[33m[INFO] ${#ports[@]} 个策略服务将轮流服务 ${n_tasks} 个任务。如果策略机的 XPolicyLab 是 2026-11-19 之后的版本，" \
            "一个服务只能服务一个任务，此时需要 端口数 ≥ 任务数（serve_policy.sh 会提示）。\033[0m"
fi

conda_init
conda_on "${ROBOTWIN_ENV}"
ensure_sapien_egl

info "远程评测 ${ALGO}: servers=${POLICY_SERVER_IP}:${POLICY_SERVER_PORTS} label=${CKPT_NAME} task_config=${TASK_CONFIG} seed=${SEED} test_num=${TEST_NUM}"
# --ckpt-name 在远程模式下只是结果目录的标签（实际 checkpoint 由策略机加载），
# 与本地模式保持一致，compare_results.py 就能直接对比。
exec bash "${ROBOTWIN_ROOT}/scripts/eval_policy.sh" multitask \
    --config "${EVAL_CONFIG}" \
    --policy-name "${ALGO}" \
    --ckpt-name "${CKPT_NAME}" \
    --bench-name "${BENCH_NAME}" \
    --env-cfg-type "${ENV_CFG_TYPE}" \
    --action-type "${ACTION_TYPE}" \
    --eval-env-conda-env "${ROBOTWIN_ENV}" \
    --task-config "${TASK_CONFIG}" \
    --seed "${SEED}" \
    --test-num "${TEST_NUM}" \
    --output-dir "eval_result/multitask/${ALGO}" \
    --enable-remote \
    --policy-server-ip "${POLICY_SERVER_IP}" \
    "${port_args[@]}" \
    "$@"
