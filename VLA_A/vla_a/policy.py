"""VLA_A 模拟算法：双臂正弦摆动 + 夹爪周期开合。

这是一个“假”的 VLA，只用来打通评测链路。它与 RoboTwin / XPolicyLab 完全无关：
输入是本体状态（关节角）和可选的图像 / 指令，输出是一段动作块
(chunk_size, 14)，布局为 RoboTwin aloha 双臂约定：

    [left_arm(6), left_gripper(1), right_arm(6), right_gripper(1)]

夹爪取值 0 = 闭合，1 = 张开。
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

ARM_DOF = 6
ACTION_DIM = 2 * (ARM_DOF + 1)  # 14

# 默认 checkpoint 目录：<VLA_A>/checkpoints；可用环境变量 VLA_A_CKPT_ROOT 覆盖
DEFAULT_CKPT_ROOT = Path(__file__).resolve().parents[1] / "checkpoints"


@dataclass
class SineWaveConfig:
    chunk_size: int = 10
    period_steps: int = 80  # 一个摆动周期的步数
    # 每个关节的摆动幅度（弧度），左右臂镜像
    amplitude: list[float] = field(
        default_factory=lambda: [0.25, 0.15, 0.15, 0.0, 0.2, 0.0]
    )
    gripper_period_steps: int = 120  # 夹爪开合周期
    gripper_open: float = 1.0
    gripper_close: float = 0.0


def resolve_checkpoint(ckpt_name: str) -> Path:
    """ckpt_name 可以是目录路径，也可以是 checkpoints/ 下的名字。"""
    candidate = Path(os.path.expanduser(str(ckpt_name)))
    if candidate.exists():
        return candidate.resolve()
    root = Path(os.environ.get("VLA_A_CKPT_ROOT", DEFAULT_CKPT_ROOT))
    candidate = root / str(ckpt_name)
    if candidate.exists():
        return candidate.resolve()
    raise FileNotFoundError(
        f"VLA_A checkpoint not found: {ckpt_name!r} (also looked in {root})"
    )


class SineWavePolicy:
    def __init__(self, config: SineWaveConfig):
        self.config = config
        self.amplitude = np.asarray(config.amplitude, dtype=np.float32)
        if self.amplitude.shape != (ARM_DOF,):
            raise ValueError(f"amplitude must have {ARM_DOF} values")
        self.reset()

    @classmethod
    def from_checkpoint(cls, ckpt_name: str, **overrides) -> "SineWavePolicy":
        ckpt_dir = resolve_checkpoint(ckpt_name)
        params = json.loads((ckpt_dir / "config.json").read_text(encoding="utf-8"))
        params.update({k: v for k, v in overrides.items() if v is not None})
        print(f"[VLA_A] loaded checkpoint {ckpt_dir} params={params}")
        return cls(SineWaveConfig(**params))

    def reset(self) -> None:
        self.t = 0
        self.home_left: np.ndarray | None = None
        self.home_right: np.ndarray | None = None
        self.instruction = ""

    def observe(
        self,
        left_arm: np.ndarray,
        right_arm: np.ndarray,
        image: np.ndarray | None = None,
        instruction: str = "",
    ) -> None:
        # 记录本 episode 第一帧的关节角作为摆动中心
        if self.home_left is None:
            self.home_left = np.asarray(left_arm, dtype=np.float32).copy()
            self.home_right = np.asarray(right_arm, dtype=np.float32).copy()
        self.instruction = instruction

    def act(self) -> np.ndarray:
        if self.home_left is None:
            raise RuntimeError("observe() must be called before act()")
        cfg = self.config
        chunk = np.zeros((cfg.chunk_size, ACTION_DIM), dtype=np.float32)
        for i in range(cfg.chunk_size):
            step = self.t + i + 1
            phase = np.sin(2.0 * np.pi * step / cfg.period_steps)
            offset = self.amplitude * phase
            gripper_open = (step // (cfg.gripper_period_steps // 2)) % 2 == 0
            g = cfg.gripper_open if gripper_open else cfg.gripper_close
            # 右臂取反实现镜像
            chunk[i, 0:6] = self.home_left + offset
            chunk[i, 6] = g
            chunk[i, 7:13] = self.home_right - offset
            chunk[i, 13] = g
        self.t += cfg.chunk_size
        return chunk
