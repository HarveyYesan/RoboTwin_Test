#!/usr/bin/env bash
# 不启动仿真器的链路冒烟测试（XPolicyLab 自带的 EVAL_ENV_TYPE=debug 模式）。
# 在 <ALGO> 环境里起策略服务，用假观测跑 10 个 episode × 20 步，
# 校验 reset / update_obs / get_action 能通、动作字段和维度正确。几秒钟即可完成。
#
# 用法：
#   export ROBOTWIN_ROOT=/path/to/RoboTwin
#   bash scripts/smoke_test.sh VLA_A
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
load_algo "${1:-}"

eval_sh="${ROBOTWIN_ROOT}/XPolicyLab/policy/${ALGO}/eval.sh"
[[ -f "${eval_sh}" ]] || die "找不到 ${eval_sh}，先执行: bash scripts/setup_policy_env.sh ${ALGO}"

conda_init
conda_on "${ROBOTWIN_ENV}"

info "debug 冒烟测试: policy=${ALGO} env=${POLICY_ENV} ckpt=${CKPT_NAME}"
#            bench_name    task_name     ckpt_name      env_cfg_type     action_type     seed    policy_gpu env_gpu policy_env      eval_env
EVAL_ENV_TYPE=debug bash "${eval_sh}" \
    "${BENCH_NAME}" debug_smoke "${CKPT_NAME}" "${ENV_CFG_TYPE}" "${ACTION_TYPE}" "${SEED}" 0 0 \
    "${POLICY_ENV}" "${ROBOTWIN_ENV}"
info "${ALGO} 冒烟测试通过"
