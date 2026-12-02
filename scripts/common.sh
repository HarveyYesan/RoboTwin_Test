#!/usr/bin/env bash
# 公共设置：被 setup_policy_env.sh / smoke_test.sh / run_eval.sh source。
# 所有变量都可以用同名环境变量覆盖，例如 TEST_NUM=100 bash scripts/run_eval.sh VLA_A

INTERFACE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ---- 部署位置 ----
: "${ROBOTWIN_ROOT:?请先 export ROBOTWIN_ROOT=/path/to/RoboTwin}"
ROBOTWIN_ROOT="$(cd "${ROBOTWIN_ROOT}" && pwd)"
: "${ROBOTWIN_ENV:=robotwin}"          # 已安装 RoboTwin 的 conda 环境名

# ---- 两个算法共用的评测参数（保证对比公平，不要分别修改） ----
: "${BENCH_NAME:=RoboTwin}"
: "${ENV_CFG_TYPE:=arx_x5}"            # XPolicyLab 动作布局，对应 RoboTwin 默认 aloha-agilex 双臂
: "${ACTION_TYPE:=joint}"
: "${TASK_CONFIG:=demo_clean}"         # 或 demo_randomized
: "${SEED:=0}"
: "${TEST_NUM:=10}"                    # 冒烟测试用 10；正式评测官方默认 100

die() { echo -e "\033[31m[ERROR] $*\033[0m" >&2; exit 1; }
info() { echo -e "\033[32m[INFO] $*\033[0m"; }

# ---- 本机连接不走代理 ----
# websockets>=14 会自动读取 http_proxy/https_proxy 等环境变量。云主机上配置了代理时，
# 仿真客户端连 ws://localhost:<port> 的请求会被发给代理，代理会拒绝（HTTP 403）。
# 这里把本机地址加进 no_proxy，子进程（策略服务、仿真客户端）都会继承这个设置；外网代理不受影响。
# 如果策略服务在别的机器上，用 EXTRA_NO_PROXY=<ip> 把它的地址也加进来。
_add_no_proxy() {  # 追加到逗号分隔列表，已存在的项不重复添加
    local list="$1" item
    IFS=',' read -r -a _items <<< "$2"
    for item in "${_items[@]}"; do
        [[ -z "${item}" || ",${list}," == *",${item},"* ]] || list="${list:+${list},}${item}"
    done
    echo "${list}"
}
_local_hosts="localhost,127.0.0.1,::1${EXTRA_NO_PROXY:+,${EXTRA_NO_PROXY}}"
export no_proxy="$(_add_no_proxy "${no_proxy:-}" "${_local_hosts}")"
export NO_PROXY="$(_add_no_proxy "${NO_PROXY:-}" "${_local_hosts}")"

# load_algo VLA_A|VLA_B -> 设置 ALGO / ALGO_DIR / POLICY_ENV / CKPT_NAME / EVAL_CONFIG
load_algo() {
    ALGO="${1:-}"
    case "${ALGO}" in
        VLA_A)
            : "${POLICY_ENV:=vla_a}"
            : "${CKPT_NAME:=vla_a_demo}"
            ;;
        VLA_B)
            : "${POLICY_ENV:=vla_b}"
            : "${CKPT_NAME:=vla_b_demo}"
            ;;
        *)
            die "第一个参数必须是 VLA_A 或 VLA_B，收到: '${ALGO}'"
            ;;
    esac
    ALGO_DIR="${INTERFACE_ROOT}/${ALGO}"
    local lower
    lower="$(echo "${ALGO}" | tr '[:upper:]' '[:lower:]')"
    : "${EVAL_CONFIG:=${INTERFACE_ROOT}/eval_configs/${lower}.yml}"
    [[ -d "${ALGO_DIR}/adapter" ]] || die "缺少适配器目录 ${ALGO_DIR}/adapter"
}

conda_init() {
    command -v conda >/dev/null 2>&1 || die "找不到 conda"
    # shellcheck disable=SC1091
    source "$(conda info --base)/etc/profile.d/conda.sh"
}

# 部分环境的 activate.d 脚本会引用未定义变量，在 set -u 下激活会失败
conda_on() {
    set +u
    conda activate "$1"
    set -u
}

conda_env_exists() {
    conda env list | awk '{print $1}' | grep -x -- "$1" >/dev/null
}
