# RoboTwin 双算法评测接口（方式 A：内置本地模式）

用 RoboTwin 自带的 XPolicyLab 调度器评测两个 VLA 算法：**RoboTwin 只装一次**，每个算法
在自己的 conda 环境里以策略服务的形式运行，仿真端通过 WebSocket 连接过去。

`VLA_A`、`VLA_B` 是两个只用来打通链路的模拟算法（纯 numpy，不需要 GPU）：

| 算法 | 行为 | 动作块长度 | conda 环境 |
|---|---|---|---|
| VLA_A | 以初始关节角为中心做正弦摆动，左右臂镜像，夹爪周期开合 | 10 | `vla_a`（Python 3.10） |
| VLA_B | 关键帧循环：伸手 → 抓取 → 抬起 → 复位；指令里有 left / right 就只动对应手臂 | 20 | `vla_b`（Python 3.11） |

模拟算法不会真正完成任务，成功率接近 0% 是正常的。它们的作用是验证整条评测链路。

## 架构

```
 conda: robotwin（已安装，只装一次）            conda: vla_a              conda: vla_b
 ┌─────────────────────────────────┐        ┌──────────────────┐     ┌──────────────────┐
 │ RoboTwin + SAPIEN + 资产         │        │ XPolicyLab(-e)   │     │ XPolicyLab(-e)   │
 │ eval_policy_multitask.py（调度） │        │ vla_a（算法包）   │     │ vla_b（算法包）   │
 │  每个任务起一个仿真客户端 ──────────ws────▶│ 策略服务          │     │ 策略服务          │
 │                                 ──────────ws──────────────────────▶│                  │
 └─────────────────────────────────┘        └──────────────────┘     └──────────────────┘
                 RoboTwin/XPolicyLab/policy/VLA_A  ->  软链接到 本仓库/VLA_A/adapter
                 RoboTwin/XPolicyLab/policy/VLA_B  ->  软链接到 本仓库/VLA_B/adapter
```

在本地模式下，调度器对配置里的**每个任务**执行以下流程：
1. 在算法环境里启动一个策略服务（端口自动分配）。
2. 在 robotwin 环境里启动仿真客户端，跑 `TEST_NUM` 个 episode。
3. 关闭两个进程，进入下一个任务。

每一步的交互是：`update_obs(观测)` → `get_action()` 返回一段动作块 → 仿真逐个执行。

## 目录

```
RoboTwin_Interface/
├── VLA_A/
│   ├── vla_a/policy.py              # 算法本体（与 RoboTwin 无关）
│   ├── checkpoints/vla_a_demo/      # 模拟 checkpoint（config.json）
│   ├── pyproject.toml               # pip install -e VLA_A
│   ├── environment.yml              # conda 环境 vla_a
│   └── adapter/                     # XPolicyLab 适配器，会被软链接到 RoboTwin/XPolicyLab/policy/VLA_A
│       ├── model.py                 # ★ 唯一需要自己写逻辑的文件：观测/动作转换
│       ├── deploy.yml               # 策略服务配置（null 字段由启动脚本填充）
│       ├── eval.sh                  # 本地模式入口：起服务 + 起客户端（来自 demo_policy，未改动）
│       ├── setup_eval_policy_server.sh   # 在 vla_a 环境中启动策略服务（未改动）
│       ├── setup_eval_env_client.sh      # 在 robotwin 环境中启动仿真客户端（未改动）
│       ├── deploy.py                # 仅供 debug 冒烟测试的客户端循环（未改动）
│       └── __init__.py
├── VLA_B/                           # 结构同上
├── eval_configs/
│   ├── vla_a.yml                    # 调度配置：GPU、并发、任务列表
│   └── vla_b.yml
└── scripts/
    ├── common.sh                    # 公共参数（两个算法共用，保证公平）
    ├── setup_policy_env.sh          # 建环境 + 装依赖 + 挂载适配器 + 自检
    ├── smoke_test.sh                # 不开仿真的链路测试（几秒）
    ├── run_eval.sh                  # 正式评测（调用 RoboTwin 调度器）
    └── compare_results.py           # 汇总对比两个算法的成功率
```

三个 `.sh` 启动脚本原样复制自 XPolicyLab `policy/demo_policy/`，版本为 RoboTwin 当前锁定的提交
`e17e8b0`。它们通过所在目录名推断 `policy_name`，所以两个算法可以共用同一份脚本。

**版本兼容**：这三个脚本从 2026-08 起没有变过。`model.py` 只依赖所有版本都有的
`get_robot_action_dim_info`，`deploy.py` 在旧版缺少 `action_chunks` 时会自动跳过校验，所以
新旧版本的 XPolicyLab 都能用。`setup_policy_env.sh` 发现脚本和本机 `demo_policy` 不一致时会给出提示。

## 云端部署步骤

### 0. 前提

- RoboTwin 已经安装到 conda 环境（下文假设环境名为 `robotwin`），资产也已下载。
- XPolicyLab 子模块已初始化，并已安装到 robotwin 环境。RoboTwin 的 `scripts/_install.sh`
  会执行这一步。可以这样确认：

  ```bash
  conda activate robotwin
  python -c "import XPolicyLab, client_server.ws; print('ok')"
  ls $ROBOTWIN_ROOT/XPolicyLab/setup_policy_server.py
  ```
  如果失败，在 RoboTwin 根目录执行
  `git submodule update --init --recursive XPolicyLab && pip install -e XPolicyLab`。

### 1. 上传代码并设置变量

```bash
# 本地执行：把本仓库传到云端（路径可以自定义）
rsync -av --exclude __pycache__ ./ user@cloud:~/RoboTwin_Interface/

# 云端执行：后续所有命令都需要这两个变量
cd ~/RoboTwin_Interface
export ROBOTWIN_ROOT=/path/to/RoboTwin     # RoboTwin 根目录
export ROBOTWIN_ENV=robotwin               # RoboTwin 所在的 conda 环境名（默认就是 robotwin）
```

> 软链接和 `pip install -e` 记录的是绝对路径。安装后如果移动了本目录或 RoboTwin，
> 需要重新执行第 2 步。

### 2. 为两个算法分别建环境并挂载适配器

```bash
bash scripts/setup_policy_env.sh VLA_A
bash scripts/setup_policy_env.sh VLA_B
```

每条命令会依次：
1. 按 `environment.yml` 创建 conda 环境，已存在则跳过。
2. 在该环境中执行 `pip install -e $ROBOTWIN_ROOT/XPolicyLab` 和 `pip install -e VLA_X`。
   这里**不装** RoboTwin 和 SAPIEN。
3. 创建软链接 `$ROBOTWIN_ROOT/XPolicyLab/policy/VLA_X -> VLA_X/adapter`，并把它加入子模块的
   `info/exclude`，让 git status 保持干净。
4. 在策略环境里实例化一次 `Model` 做自检。

最后看到 `[OK] VLA_A Model loaded, action keys = [...]` 就说明成功。

### 3. 链路冒烟测试（不开仿真器，几秒）

```bash
bash scripts/smoke_test.sh VLA_A
bash scripts/smoke_test.sh VLA_B
```

这一步使用 XPolicyLab 自带的 `EVAL_ENV_TYPE=debug` 模式。它会真实启动策略服务和 WebSocket
通信，然后用假观测跑 10 个 episode × 20 步，校验 `reset / update_obs / get_action` 以及动作的
字段和维度。这一步通过，就说明“独立环境 ↔ RoboTwin”的连接没有问题。

### 4. 正式评测

先用 `--dry-run` 检查调度计划，这一步不会启动任何进程：

```bash
bash scripts/run_eval.sh VLA_A --dry-run
bash scripts/run_eval.sh VLA_B --dry-run
```

然后正式运行。两种跑法任选一种：

```bash
# 依次运行（同一张 GPU 即可）
bash scripts/run_eval.sh VLA_A
bash scripts/run_eval.sh VLA_B

# 同时运行：先把 eval_configs/vla_a.yml 和 vla_b.yml 的 gpu_ids 改成不同的卡（如 "0" 和 "1"），再分别放进 tmux
tmux new -d -s vla_a "bash scripts/run_eval.sh VLA_A 2>&1 | tee vla_a.log"
tmux new -d -s vla_b "bash scripts/run_eval.sh VLA_B 2>&1 | tee vla_b.log"
```

公共参数集中在 `scripts/common.sh`，两个算法共用同一组值。需要调整时用环境变量覆盖，
**两次运行要设成一样**：

| 变量 | 默认 | 说明 |
|---|---|---|
| `TEST_NUM` | 10 | 每个任务的 episode 数；正式评测建议 100（官方默认） |
| `TASK_CONFIG` | demo_clean | 或 `demo_randomized`（域随机化） |
| `SEED` | 0 | |
| `ENV_CFG_TYPE` | arx_x5 | 对应 RoboTwin 默认的 aloha-agilex 双臂（6 关节 + 1 夹爪 ×2） |
| `ACTION_TYPE` | joint | 模拟算法只支持 joint |

例如：`TEST_NUM=100 TASK_CONFIG=demo_randomized bash scripts/run_eval.sh VLA_A`。
`run_eval.sh` 后面的其他参数会原样传给 RoboTwin 调度器，例如 `--instruction-type unseen`、`--no-expert-check`。

评测全部 50 个任务时，把 `env_cfg/eval/all_tasks.yml` 里的 `tasks` 列表复制到两份配置中，
**两份配置的任务列表必须一致**。

### 5. 查看与对比结果

```bash
conda activate robotwin
python scripts/compare_results.py --robotwin-root $ROBOTWIN_ROOT              # 默认 demo_clean
python scripts/compare_results.py --robotwin-root $ROBOTWIN_ROOT --csv cmp.csv
```

它会输出每个任务和每个算法的成功率，以及共同任务上的平均成功率。如果某个任务只有一方有结果，
也会给出提示。

结果文件的位置：

| 内容 | 路径（相对 `$ROBOTWIN_ROOT`） |
|---|---|
| 每个任务的成功率 | `eval_result/<task>/<VLA_X>/<task_config>/<ckpt>/<时间>/_result.txt` |
| 评测视频（如果开启） | 同上目录 |
| 调度汇总（任务是否跑完） | `eval_result/multitask/<VLA_X>/<run_id>/summary.json` |
| 每个任务的完整日志（服务端 + 客户端） | `eval_result/multitask/<VLA_X>/<run_id>/logs/<job>.log` |

## 常见问题

| 现象 | 处理 |
|---|---|
| `FileNotFoundError: '/usr/share/glvnd/egl_vendor.d'`（出现在 `import sapien` 时） | 这是 RoboTwin 使用的 sapien 3.0.0b1 的 bug，只要机器上没有这个目录就会出现。`run_eval.sh` 会自动设置 `__EGL_VENDOR_LIBRARY_FILENAMES` 绕过。直接调用 RoboTwin 自带的脚本时，需要手动设置：`export __EGL_VENDOR_LIBRARY_FILENAMES=$(python -c "import importlib.util,os;print(os.path.join(importlib.util.find_spec('sapien').submodule_search_locations[0],'vulkan_library','10_nvidia.json'))")` |
| 仿真报 `vulkan` / `ErrorInitializationFailed` / 找不到 GPU | 驱动或 Vulkan 环境不完整，与两个算法无关。先单独运行 `python $ROBOTWIN_ROOT/scripts/test_render.py` 确认 RoboTwin 能正常渲染 |
| `InvalidProxyStatus: proxy rejected connection: HTTP 403`，客户端一直 `[WAITING]` | 机器上设置了 `http_proxy` 或 `https_proxy`，websockets 把发往 localhost 的连接也交给了代理。本仓库的脚本会自动把本机地址加进 `no_proxy`；如果直接调用 RoboTwin 自带的脚本，需要先执行 `export no_proxy=localhost,127.0.0.1,::1 NO_PROXY=localhost,127.0.0.1,::1` |
| `ModuleNotFoundError: vla_a` | 算法包没有装进策略环境，重新执行 `setup_policy_env.sh VLA_A` |
| `XPolicyLab ... 不完整` | RoboTwin 下执行 `git submodule update --init --recursive XPolicyLab` |
| `checkpoint not found` | `CKPT_NAME` 可以是绝对路径，也可以是 `VLA_X/checkpoints/` 下的目录名 |
| `Robot action layout mismatch` / `does not define env_cfg_type` | `ENV_CFG_TYPE` 和 RoboTwin 的机器人不匹配；默认双臂请使用 `arx_x5` |
| 任务失败但没有 `_result.txt` | 查看 `eval_result/multitask/<VLA_X>/<run_id>/logs/` 下对应任务的日志 |
| `scripts/update_xpolicylab.sh` 更新子模块后适配器消失 | 重新执行第 2 步，挂载软链接 |

## 换成真实算法

1. `VLA_X/environment.yml`：换成真实依赖，例如 torch 或 jax。
2. `VLA_X/vla_x/`：放真实模型代码，或者直接在 `model.py` 里 import 已有的算法仓库。
3. `VLA_X/adapter/model.py`：
   - `__init__`：根据 `model_cfg["ckpt_name"]` 加载权重。
   - `update_obs`：从 `obs["vision"]["cam_head" | "cam_left_wrist" | "cam_right_wrist"]["color"]`
     取图像（已经是 RGB，**不要再解码**），从 `obs["state"]` 取关节状态，从 `obs["instruction"]` 取指令。
   - `get_action`：返回 `list[dict]`，每个 dict 的 key 为
     `left_arm_joint_state(6) / left_ee_joint_state(1) / right_arm_joint_state(6) / right_ee_joint_state(1)`。
     夹爪 0 表示闭合，1 表示张开。
   - `reset`：清空历史和 RNN 等内部状态。
4. 评测时 `CKPT_NAME=/abs/path/to/ckpt bash scripts/run_eval.sh VLA_X`。结果目录取路径的最后一段，
   如果路径中有 `checkpoints/`，则取其后的部分。
5. 需要提速时，实现 `update_obs_batch / get_action_batch`，把 `deploy.yml` 的 `eval_batch`
   设为 true，并把配置中的 `num_workers` 调大。
