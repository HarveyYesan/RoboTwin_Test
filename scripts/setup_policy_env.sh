#!/usr/bin/env bash
# 为一个算法创建独立的策略 conda 环境，并把适配器挂到 RoboTwin 的 XPolicyLab 下。
#
# 用法：
#   export ROBOTWIN_ROOT=/path/to/RoboTwin
#   bash scripts/setup_policy_env.sh VLA_A
#   bash scripts/setup_policy_env.sh VLA_B
#   bash scripts/setup_policy_env.sh VLA_A --link-only   # 远程模式的仿真机：只挂载适配器，不建策略环境
#
# 做的事情：
#   1. 按 <ALGO>/environment.yml 创建 conda 环境（已存在则跳过）
#   2. 在该环境中 pip install -e RoboTwin/XPolicyLab（只是轻量协议层，不装 RoboTwin/SAPIEN）
#      以及 pip install -e <ALGO>（算法本身）
#   3. 软链接 <ALGO>/adapter -> RoboTwin/XPolicyLab/policy/<ALGO>
#   4. 在策略环境里实例化一次 Model，确认导入和 checkpoint 都正常
# --link-only 只做第 3 步：仿真机连接远程策略服务时，调度器仍要从
# XPolicyLab/policy/<ALGO>/ 读取 setup_eval_env_client.sh 和 deploy.yml，但不需要算法环境。
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
load_algo "${1:-}"
LINK_ONLY=false
case "${2:-}" in
    "") ;;
    --link-only) LINK_ONLY=true ;;
    *) die "未知参数: $2（只支持 --link-only）" ;;
esac

XPL_ROOT="${ROBOTWIN_ROOT}/XPolicyLab"
[[ -f "${XPL_ROOT}/setup_policy_server.py" ]] || \
    die "${XPL_ROOT} 不完整，先在 RoboTwin 下执行: git submodule update --init --recursive XPolicyLab"

link_adapter() {
    local target="${XPL_ROOT}/policy/${ALGO}"
    if [[ -e "${target}" && ! -L "${target}" ]]; then
        die "${target} 已存在且不是软链接，请先手动处理"
    fi
    ln -sfn "${ALGO_DIR}/adapter" "${target}"
    info "适配器已链接: ${target} -> ${ALGO_DIR}/adapter"

    # 不让软链接把 XPolicyLab 子模块弄“脏”（不影响功能，只是保持 git status 干净）
    local exclude_file
    if exclude_file="$(git -C "${XPL_ROOT}" rev-parse --git-path info/exclude 2>/dev/null)"; then
        [[ "${exclude_file}" = /* ]] || exclude_file="${XPL_ROOT}/${exclude_file}"
        mkdir -p "$(dirname "${exclude_file}")"
        grep -qxF "policy/${ALGO}" "${exclude_file}" 2>/dev/null || echo "policy/${ALGO}" >> "${exclude_file}"
    fi

    # 启动脚本是从 XPolicyLab demo_policy 复制的；与本机 XPolicyLab 版本不一致时提醒
    local demo_dir="${XPL_ROOT}/policy/demo_policy" f
    for f in eval.sh setup_eval_policy_server.sh setup_eval_env_client.sh; do
        if [[ -f "${demo_dir}/${f}" ]] && ! diff -q <(sed '2,3d' "${ALGO_DIR}/adapter/${f}") "${demo_dir}/${f}" >/dev/null; then
            echo -e "\033[33m[WARN] ${ALGO}/adapter/${f} 与本机 ${demo_dir}/${f} 不同（XPolicyLab 版本差异）。" \
                    "若后续启动报参数错误，用本机版本覆盖: cp ${demo_dir}/${f} ${ALGO_DIR}/adapter/${f}\033[0m"
        fi
    done
}

if [[ "${LINK_ONLY}" == "true" ]]; then
    link_adapter
    info "完成（--link-only）。仿真机下一步: POLICY_SERVER_IP=<策略机IP> bash scripts/run_eval_remote.sh ${ALGO}"
    exit 0
fi

conda_init

# 1. conda 环境
if conda_env_exists "${POLICY_ENV}"; then
    info "conda 环境 ${POLICY_ENV} 已存在，跳过创建"
else
    info "创建 conda 环境 ${POLICY_ENV}（${ALGO_DIR}/environment.yml）"
    conda env create -n "${POLICY_ENV}" -f "${ALGO_DIR}/environment.yml"
fi

# 2. 安装 XPolicyLab + 算法
conda_on "${POLICY_ENV}"
info "在 ${POLICY_ENV} 中安装 XPolicyLab 和 ${ALGO}"
python -m pip install -e "${XPL_ROOT}" -e "${ALGO_DIR}"

# 3. 挂载适配器
link_adapter

# 4. 自检：在策略环境中加载模型（不需要 GPU，不需要 RoboTwin）
info "自检：在 ${POLICY_ENV} 中加载 XPolicyLab.policy.${ALGO}.model.Model"
python - "${ALGO}" "${CKPT_NAME}" "${ENV_CFG_TYPE}" "${ACTION_TYPE}" <<'PY'
import importlib, sys
algo, ckpt, env_cfg_type, action_type = sys.argv[1:5]
Model = importlib.import_module(f"XPolicyLab.policy.{algo}.model").Model
model = Model({"ckpt_name": ckpt, "env_cfg_type": env_cfg_type, "action_type": action_type})
print(f"[OK] {algo} Model loaded, action keys = {list(model.schema)}")
PY

if conda_env_exists "${ROBOTWIN_ENV}"; then
    info "完成。下一步: bash scripts/smoke_test.sh ${ALGO}"
else
    echo -e "\033[33m[WARN] 没找到 RoboTwin 环境 ${ROBOTWIN_ENV}，评测前请设置 ROBOTWIN_ENV\033[0m"
fi
