"""Hàm nhỏ dùng chung khi huấn luyện."""
import json
import random
from pathlib import Path

import numpy as np
import torch


def seed_everything(seed: int) -> None:
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    torch.cuda.manual_seed_all(seed)


def pick_device(name: str = "auto") -> torch.device:
    if name == "auto":
        name = "cuda" if torch.cuda.is_available() else "cpu"
    return torch.device(name)


def clone_state(model: torch.nn.Module) -> dict:
    """Bản chép trọng số trên CPU."""
    state = {}
    for key, value in model.state_dict().items():
        state[key] = value.detach().cpu().clone()
    return state


def average_states(states: list) -> dict:
    """Trung bình trọng số nhiều epoch (SWA); bộ đếm số nguyên của BatchNorm lấy của bản cuối."""
    average = {}
    for key, last in states[-1].items():
        if last.is_floating_point():
            average[key] = sum(state[key] for state in states) / len(states)
        else:
            average[key] = last
    return average


def save_json(data: dict, path: Path) -> None:
    path.write_text(json.dumps(data, indent=2), encoding="utf-8")
