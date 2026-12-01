"""VLA_B 模拟算法：按指令选择手臂，做“伸手-抓取-抬起-复位”的关键帧运动。

同样是一个只用来打通评测链路的假 VLA，与 RoboTwin / XPolicyLab 无关。
- 指令里出现 "left" 只动左臂，出现 "right" 只动右臂，都没有则双臂一起动。
- 运动由若干关键帧组成，关键帧之间做余弦平滑插值，循环执行。

输出动作块 (chunk_size, 14)：
    [left_arm(6), left_gripper(1), right_arm(6), right_gripper(1)]
夹爪 0 = 闭合，1 = 张开。
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

ARM_DOF = 6
ACTION_DIM = 2 * (ARM_DOF + 1)  # 14

DEFAULT_CKPT_ROOT = Path(__file__).resolve().parents[1] / "checkpoints"


def _default_keyframes() -> list[dict]:
    # offset: 相对初始关节角的偏移（弧度）；gripper: 目标夹爪开度；steps: 到达该帧的步数
    return [
        {"name": "reach", "offset": [0.0, 0.35, -0.25, 0.0, 0.3, 0.0], "gripper": 1.0, "steps": 40},
        {"name": "grasp", "offset": [0.0, 0.35, -0.25, 0.0, 0.3, 0.0], "gripper": 0.0, "steps": 15},
        {"name": "lift", "offset": [0.0, 0.15, -0.10, 0.0, 0.1, 0.0], "gripper": 0.0, "steps": 30},
        {"name": "home", "offset": [0.0, 0.0, 0.0, 0.0, 0.0, 0.0], "gripper": 1.0, "steps": 40},
    ]


@dataclass
class KeyframeConfig:
    chunk_size: int = 20
    keyframes: list[dict] = field(default_factory=_default_keyframes)


def resolve_checkpoint(ckpt_name: str) -> Path:
    candidate = Path(os.path.expanduser(str(ckpt_name)))
    if candidate.exists():
        return candidate.resolve()
    root = Path(os.environ.get("VLA_B_CKPT_ROOT", DEFAULT_CKPT_ROOT))
    candidate = root / str(ckpt_name)
    if candidate.exists():
        return candidate.resolve()
    raise FileNotFoundError(
        f"VLA_B checkpoint not found: {ckpt_name!r} (also looked in {root})"
    )


def choose_arms(instruction: str) -> tuple[bool, bool]:
    text = (instruction or "").lower()
    use_left, use_right = "left" in text, "right" in text
    if not (use_left or use_right):
        return True, True
    return use_left, use_right


class KeyframePolicy:
    def __init__(self, config: KeyframeConfig):
        self.config = config
        self.offsets = [np.asarray(k["offset"], dtype=np.float32) for k in config.keyframes]
        self.grippers = [float(k["gripper"]) for k in config.keyframes]
        self.steps = [int(k["steps"]) for k in config.keyframes]
        if any(o.shape != (ARM_DOF,) for o in self.offsets) or min(self.steps) <= 0:
            raise ValueError("each keyframe needs a 6-value offset and steps > 0")
        self.cycle = sum(self.steps)
        self.reset()

    @classmethod
    def from_checkpoint(cls, ckpt_name: str, **overrides) -> "KeyframePolicy":
        ckpt_dir = resolve_checkpoint(ckpt_name)
        params = json.loads((ckpt_dir / "config.json").read_text(encoding="utf-8"))
        params.update({k: v for k, v in overrides.items() if v is not None})
        print(f"[VLA_B] loaded checkpoint {ckpt_dir} chunk_size={params.get('chunk_size')}")
        return cls(KeyframeConfig(**params))

    def reset(self) -> None:
        self.t = 0
        self.home_left: np.ndarray | None = None
        self.home_right: np.ndarray | None = None
        self.home_left_gripper = 1.0
        self.home_right_gripper = 1.0
        self.use_left, self.use_right = True, True

    def observe(
        self,
        left_arm: np.ndarray,
        left_gripper: float,
        right_arm: np.ndarray,
        right_gripper: float,
        image: np.ndarray | None = None,
        instruction: str = "",
    ) -> None:
        if self.home_left is None:
            self.home_left = np.asarray(left_arm, dtype=np.float32).copy()
            self.home_right = np.asarray(right_arm, dtype=np.float32).copy()
            self.home_left_gripper = float(left_gripper)
            self.home_right_gripper = float(right_gripper)
            self.use_left, self.use_right = choose_arms(instruction)
            print(f"[VLA_B] instruction={instruction!r} -> left={self.use_left} right={self.use_right}")

    def _target(self, step: int) -> tuple[np.ndarray, float]:
        """返回循环轨迹第 step 步的（关节偏移, 夹爪）。"""
        s = step % self.cycle
        prev_off, prev_g = self.offsets[-1], self.grippers[-1]
        for off, g, n in zip(self.offsets, self.grippers, self.steps):
            if s < n:
                alpha = 0.5 - 0.5 * np.cos(np.pi * (s + 1) / n)  # 余弦平滑
                return prev_off + alpha * (off - prev_off), prev_g + alpha * (g - prev_g)
            s -= n
            prev_off, prev_g = off, g
        return self.offsets[-1], self.grippers[-1]

    def act(self) -> np.ndarray:
        if self.home_left is None:
            raise RuntimeError("observe() must be called before act()")
        cfg = self.config
        chunk = np.zeros((cfg.chunk_size, ACTION_DIM), dtype=np.float32)
        for i in range(cfg.chunk_size):
            off, g = self._target(self.t + i)
            if self.use_left:
                chunk[i, 0:6], chunk[i, 6] = self.home_left + off, g
            else:
                chunk[i, 0:6], chunk[i, 6] = self.home_left, self.home_left_gripper
            if self.use_right:
                # 右臂第 0 个关节（腰部旋转）镜像
                mirrored = off * np.array([-1, 1, 1, -1, 1, -1], dtype=np.float32)
                chunk[i, 7:13], chunk[i, 13] = self.home_right + mirrored, g
            else:
                chunk[i, 7:13], chunk[i, 13] = self.home_right, self.home_right_gripper
        self.t += cfg.chunk_size
        return chunk
