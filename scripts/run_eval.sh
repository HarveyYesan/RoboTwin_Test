#!/usr/bin/env bash
# 用 RoboTwin 内置的本地模式（方式 A）评测一个算法。
# 调度器对 eval_configs/<algo>.yml 里的每个任务：
#   在 <algo> 环境起策略服务 -> 在 robotwin 环境起仿真客户端 -> 跑 TEST_NUM 个 episode -> 关闭两者
#
# 用法：
#   export ROBOTWIN_ROOT=/path/to/RoboTwin
#   bash scripts/run_eval.sh VLA_A --dry-run      # 只打印调度计划
#   bash scripts/run_eval.sh VLA_A                # 正式运行
#   TEST_NUM=100 bash scripts/run_eval.sh VLA_B   # 覆盖公共参数
# 额外参数原样传给 RoboTwin/scripts/eval_policy_multitask.py（同名参数以后出现的为准）。
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
load_algo "${1:-}"
shift

[[ -f "${EVAL_CONFIG}" ]] || die "找不到调度配置 ${EVAL_CONFIG}"
[[ -e "${ROBOTWIN_ROOT}/XPolicyLab/policy/${ALGO}/eval.sh" ]] || \
    die "适配器未挂载，先执行: bash scripts/setup_policy_env.sh ${ALGO}"

conda_init
conda_env_exists "${POLICY_ENV}" || die "策略环境 ${POLICY_ENV} 不存在"
# 调度器本身在 RoboTwin 环境中运行（需要 yaml / rich）
conda_on "${ROBOTWIN_ENV}"
ensure_sapien_egl

info "评测 ${ALGO}: config=${EVAL_CONFIG} ckpt=${CKPT_NAME} task_config=${TASK_CONFIG} seed=${SEED} test_num=${TEST_NUM}"
exec bash "${ROBOTWIN_ROOT}/scripts/eval_policy.sh" multitask \
    --config "${EVAL_CONFIG}" \
    --policy-name "${ALGO}" \
    --ckpt-name "${CKPT_NAME}" \
    --bench-name "${BENCH_NAME}" \
    --env-cfg-type "${ENV_CFG_TYPE}" \
    --action-type "${ACTION_TYPE}" \
    --policy-conda-env "${POLICY_ENV}" \
    --eval-env-conda-env "${ROBOTWIN_ENV}" \
    --task-config "${TASK_CONFIG}" \
    --seed "${SEED}" \
    --test-num "${TEST_NUM}" \
    --output-dir "eval_result/multitask/${ALGO}" \
    "$@"
