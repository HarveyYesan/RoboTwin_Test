"""XPolicyLab 适配器：把 VLA_A 算法接到 RoboTwin 评测。

部署后本目录位于 RoboTwin/XPolicyLab/policy/VLA_A/（由 scripts/setup_policy_env.sh 软链接），
策略服务在 vla_a conda 环境里以 `XPolicyLab.policy.VLA_A.model.Model` 加载本类。

适配器只做两件事：
  1. 观测转换：XPolicyLab obs dict  ->  算法需要的输入
  2. 动作转换：算法输出 (chunk, 14)  ->  XPolicyLab 动作 dict 列表
"""

import numpy as np
from XPolicyLab.model_template import ModelTemplate
# 只用 get_robot_action_dim_info：它在所有 XPolicyLab 版本中都存在
# （get_robot_state_schema 2026-11-19 才加入，旧版没有）
from XPolicyLab.utils.process_data import get_robot_action_dim_info

from vla_a import SineWavePolicy

# RoboTwin aloha-agilex 双臂（env_cfg_type=arx_x5）的动作布局，顺序即打包顺序；
# 这些 key 名在新旧 XPolicyLab 中一致
EXPECTED_SCHEMA = {
    "left_arm_joint_state": 6,
    "left_ee_joint_state": 1,
    "right_arm_joint_state": 6,
    "right_ee_joint_state": 1,
}


class Model(ModelTemplate):
    def __init__(self, model_cfg):
        super().__init__()
        self.model_cfg = model_cfg
        self.action_type = model_cfg["action_type"]
        self.env_cfg_type = model_cfg["env_cfg_type"]
        if self.action_type != "joint":
            raise ValueError(f"VLA_A only supports action_type=joint, got {self.action_type!r}")

        dim_info = get_robot_action_dim_info(self.env_cfg_type)
        if list(dim_info["arm_dim"]) != [6, 6] or list(dim_info["ee_dim"]) != [1, 1]:
            raise ValueError(f"VLA_A expects a 6+1 dual-arm layout, got {dim_info} for {self.env_cfg_type}")
        self.schema = EXPECTED_SCHEMA

        # deploy.yml 里的 chunk_size 非空时覆盖 checkpoint 里的值
        self.model = SineWavePolicy.from_checkpoint(
            model_cfg["ckpt_name"], chunk_size=model_cfg.get("chunk_size")
        )
        print(f"[VLA_A] ready: env_cfg_type={self.env_cfg_type} action_type={self.action_type}")

    # ---------- 观测 ----------
    def update_obs(self, obs):
        state = obs["state"]
        head = obs.get("vision", {}).get("cam_head", {})
        self.model.observe(
            left_arm=np.asarray(state["left_arm_joint_state"], dtype=np.float32),
            right_arm=np.asarray(state["right_arm_joint_state"], dtype=np.float32),
            image=head.get("color"),  # 已解码的 RGB，不要再 decode
            instruction=obs.get("instruction", ""),
        )

    # ---------- 动作 ----------
    def get_action(self):
        chunk = self.model.act()  # (chunk_size, 14)
        actions = []
        for row in chunk:
            action, start = {}, 0
            for key, width in self.schema.items():
                action[key] = row[start:start + width].astype(np.float32)
                start += width
            actions.append(action)
        return actions

    def reset(self):
        self.model.reset()

    # 本示例未开启 batch 评测（deploy.yml 中 eval_batch: false）
    def update_obs_batch(self, obs_list):
        raise NotImplementedError("VLA_A adapter does not implement batch eval; keep eval_batch: false")

    def get_action_batch(self, env_idx_list=None):
        raise NotImplementedError("VLA_A adapter does not implement batch eval; keep eval_batch: false")
