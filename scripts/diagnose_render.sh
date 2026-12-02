#!/usr/bin/env bash
# 诊断 RoboTwin（SAPIEN）渲染失败的原因。只读检查，不修改系统。
# RoboTwin 自带的 test_render.py 会吞掉异常、只打印 "Render Error"；这里会打印真实的异常。
#
# 用法：
#   export ROBOTWIN_ROOT=/path/to/RoboTwin
#   bash scripts/diagnose_render.sh 2>&1 | tee render_diag.txt
set -uo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

section() { echo; echo "===== $* ====="; }

section "1. GPU 与驱动"
if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>&1
else
    echo "找不到 nvidia-smi"
fi
echo "NVIDIA_DRIVER_CAPABILITIES=${NVIDIA_DRIVER_CAPABILITIES:-<未设置>}"
echo "NVIDIA_VISIBLE_DEVICES=${NVIDIA_VISIBLE_DEVICES:-<未设置>}"
echo "CUDA_VISIBLE_DEVICES=${CUDA_VISIBLE_DEVICES:-<未设置>}"
[[ -f /.dockerenv ]] && echo "运行在 Docker 容器中"

section "2. NVIDIA 图形库（渲染需要；只装计算驱动的机器上通常缺失）"
for lib in libGLX_nvidia.so.0 libEGL_nvidia.so.0 libnvidia-glcore.so libnvidia-glsi.so libnvidia-rtcore.so libnvoptix.so.1 libvulkan.so.1; do
    found="$(ldconfig -p 2>/dev/null | grep -m1 -F "${lib}" | awk '{print $NF}')"
    if [[ -z "${found}" ]]; then
        found="$(find /usr/lib /usr/lib64 /usr/lib/x86_64-linux-gnu /usr/local/nvidia -maxdepth 3 -name "${lib}*" 2>/dev/null | head -1)"
    fi
    printf "  %-24s %s\n" "${lib}" "${found:-缺失}"
done

section "3. Vulkan / EGL 配置文件"
for d in /usr/share/vulkan/icd.d /etc/vulkan/icd.d /usr/share/glvnd/egl_vendor.d /etc/glvnd/egl_vendor.d; do
    if [[ -d "${d}" ]]; then echo "  ${d}: $(ls "${d}" | tr '\n' ' ')"; else echo "  ${d}: 不存在"; fi
done
echo "  VK_ICD_FILENAMES=${VK_ICD_FILENAMES:-<未设置>}"
command -v vulkaninfo >/dev/null 2>&1 && { echo "  vulkaninfo --summary:"; vulkaninfo --summary 2>&1 | sed -n '1,40p' | sed 's/^/    /'; }

section "4. SAPIEN 实际渲染测试（打印完整异常）"
conda_init
conda_on "${ROBOTWIN_ENV}"
ensure_sapien_egl
python - <<'PY'
import importlib.util, json, os, traceback, warnings
warnings.simplefilter("ignore", DeprecationWarning)
spec = importlib.util.find_spec("sapien")
lib_dir = os.path.join(spec.submodule_search_locations[0], "vulkan_library")
for name in ("nvidia_icd.json", "10_nvidia.json"):
    path = os.path.join(lib_dir, name)
    if os.path.isfile(path):
        print(f"SAPIEN 自带 {name}: {open(path).read().strip()}")

import sapien
print("sapien", getattr(sapien, "__version__", "?"))
print("VK_ICD_FILENAMES =", os.environ.get("VK_ICD_FILENAMES"))

def attempt(label, fn):
    try:
        fn()
        print(f"[OK]   {label}")
        return True
    except Exception:
        print(f"[FAIL] {label}")
        traceback.print_exc()
        return False

def device():
    sapien.render.RenderSystem()

def rasterize():
    scene = sapien.Scene()
    scene.add_ground(0)
    scene.set_ambient_light([0.5, 0.5, 0.5])
    cam = scene.add_camera("c", 320, 240, 1.0, 0.01, 10)
    scene.update_render()
    cam.take_picture()
    print("       rasterize image", cam.get_picture("Color").shape)

def raytrace():
    sapien.render.set_camera_shader_dir("rt")
    sapien.render.set_ray_tracing_samples_per_pixel(4)
    sapien.render.set_ray_tracing_denoiser("oidn")
    scene = sapien.Scene()
    scene.add_ground(0)
    cam = scene.add_camera("c", 320, 240, 1.0, 0.01, 10)
    scene.update_render()
    cam.take_picture()
    print("       ray-trace image", cam.get_picture("Color").shape)

ok = attempt("创建 Vulkan 渲染设备", device)
ok = ok and attempt("光栅化渲染一帧", rasterize)
ok = ok and attempt("光线追踪 + OIDN 渲染一帧（RoboTwin 评测使用这个）", raytrace)
print("\n结论:", "渲染正常" if ok else "渲染失败，见上面第一个 [FAIL] 的异常")
PY
