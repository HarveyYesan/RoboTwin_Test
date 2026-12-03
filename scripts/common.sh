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
            : "${BASE_PORT:=18080}"     # 远程模式：VLA_A 的策略服务端口从 18080 起
            : "${SERVE_GPU_IDS:=0}"     # 远程模式：策略机上 VLA_A 使用的 GPU
            ;;
        VLA_B)
            : "${POLICY_ENV:=vla_b}"
            : "${CKPT_NAME:=vla_b_demo}"
            : "${BASE_PORT:=18180}"     # 与 VLA_A 错开，两个算法可以同时提供服务
            : "${SERVE_GPU_IDS:=1}"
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

# port_open HOST PORT [TIMEOUT_S]：纯 TCP 探测（不经过 HTTP 代理），不依赖 python/nc
port_open() {
    local host="$1" port="$2" t="${3:-3}"
    if command -v timeout >/dev/null 2>&1; then
        timeout "${t}" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null
    else
        bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null
    fi
}

# 统计调度配置里的任务数（tasks 下以 "  - " 开头的行）
count_tasks() {
    awk '/^tasks:/{f=1;next} f&&/^[^ #-]/{f=0} f&&/^[[:space:]]*-[[:space:]]*[A-Za-z0-9_]/{n++} END{print n+0}' "$1"
}

# 策略机上的 XPolicyLab 是否会把一个服务进程锁定到第一个 evaluation（2026-11-19 起的版本会）
server_pins_evaluation() {
    grep -q "belongs to another evaluation" "${ROBOTWIN_ROOT}/XPolicyLab/client_server/ws/model_server.py" 2>/dev/null
}

# ---- SAPIEN 3.0.0b1 的 EGL 检查 bug ----
# RoboTwin 固定使用 sapien==3.0.0b1。它在 import 时会对 /usr/share/glvnd/egl_vendor.d 执行 os.listdir，
# 但不先检查目录是否存在。很多云镜像（容器、只装了 compute 驱动）没有这个目录，
# 于是 `import sapien` 直接抛出 FileNotFoundError。新版 SAPIEN 已经修复：找不到时改用自带的 10_nvidia.json。
# 这里预先设置 SAPIEN 会优先读取的环境变量，跳过这段扫描，效果与新版的处理一致。
# 必须在已激活 RoboTwin 环境后调用；变量会被调度器和仿真子进程继承。
ensure_sapien_egl() {
    if [[ -n "${__EGL_VENDOR_LIBRARY_FILENAMES:-}" || -n "${__EGL_VENDOR_LIBRARY_DIRS:-}" ]]; then
        return 0
    fi
    if [[ -d /usr/share/glvnd/egl_vendor.d ]]; then
        return 0  # 目录存在，SAPIEN 自己的检查不会出错
    fi
    # 优先使用系统里 NVIDIA 驱动自带的配置
    local d
    for d in /etc/glvnd/egl_vendor.d /usr/local/share/glvnd/egl_vendor.d; do
        if compgen -G "${d}/*nvidia*.json" >/dev/null; then
            export __EGL_VENDOR_LIBRARY_DIRS="${d}"
            info "未找到 /usr/share/glvnd/egl_vendor.d，使用 ${d}（规避 SAPIEN 3.0.0b1 的 bug）"
            return 0
        fi
    done
    # 否则使用 SAPIEN 自带的 10_nvidia.json（不 import sapien，避免触发这个 bug）
    local icd
    icd="$(python - <<'PY'
import importlib.util, os
spec = importlib.util.find_spec("sapien")
for loc in (spec.submodule_search_locations or []) if spec else []:
    path = os.path.join(loc, "vulkan_library", "10_nvidia.json")
    if os.path.isfile(path):
        print(path)
        break
PY
)" || icd=""
    if [[ -n "${icd}" ]]; then
        export __EGL_VENDOR_LIBRARY_FILENAMES="${icd}"
        info "未找到 glvnd EGL 配置目录，使用 SAPIEN 自带的 ${icd}（规避 SAPIEN 3.0.0b1 的 bug）"
    else
        echo -e "\033[33m[WARN] 未找到 glvnd EGL 配置，也没找到 SAPIEN 自带的 10_nvidia.json，import sapien 可能失败\033[0m"
    fi
}
