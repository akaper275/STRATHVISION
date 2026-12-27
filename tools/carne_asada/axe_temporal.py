"""Temporal motion-aware Faster R-CNN axe-head detector with small-object augmentations.

Upgrades over the baseline single-frame `axe_faster.py` experiment:
1. Optional 5-channel spatio-temporal input [R, G, B, |Y_t - Y_{t-dt}|, |Y_{t+dt} - Y_t|]
   extracted from video triplets (t - dt, t, t + dt) or burst neighbors so fast-moving,
   motion-blurred axe heads stand out against static wood/background.
2. Small-object, swing-aware augmentations: multi-scale zoom-out/in (0.45x-1.35x) to bridge
   train/test box-size gaps, +/-18 deg rotation, synthetic directional motion blur,
   photometric jitter, and axe-free hard-negative ROI cropping.
3. Unfrozen upper ResNet-50 layers (layer4 + adapted conv1) with differential AdamW
   learning rates, cosine schedule with warmup, EMA weights, and thin-blade anchor ratios.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import time
from pathlib import Path

import cv2
import numpy as np

try:
    import torch
    import torch.nn as nn
    import torchvision
    from torchvision.models.detection import (
        FasterRCNN_ResNet50_FPN_V2_Weights,
        fasterrcnn_resnet50_fpn_v2,
    )
    from torchvision.models.detection.anchor_utils import AnchorGenerator
    from torchvision.models.detection.faster_rcnn import FastRCNNPredictor
except (
    ModuleNotFoundError
):  # Optional training dependencies (requirements-training.txt)
    torch = None  # type: ignore[assignment]
    nn = None  # type: ignore[assignment]
    torchvision = None  # type: ignore[assignment]

from axe_data import validate
from axe_detector import pixels, score
from footage import sha256, write_json

DEFAULT_SETTINGS = {
    "seed": 365,
    "steps": 600,
    "batch_size": 2,
    "lr": 3e-4,
    "backbone_lr_scale": 0.25,
    "weight_decay": 1e-4,
    "warmup_steps": 40,
    "checkpoint_every": 100,
    "ema_decay": 0.985,
    "trainable_backbone_layers": 2,
    "min_size": 640,
    "max_size": 1024,
    "anchor_sizes": [8, 16, 32, 64, 128],
    # Keep 3 aspect ratios per level to preserve pretrained COCO RPN head weights while
    # covering thin vertical/horizontal edge-on axe blades.
    "anchor_aspect_ratios": [0.4, 1.0, 2.5],
    "temporal_dt_s": 0.067,
    "temporal_dropout": 0.2,
    "hard_negative_prob": 0.25,
    "scale_range": [0.45, 1.35],
    "rotation_deg": 18.0,
    "motion_blur_prob": 0.4,
    "max_candidates_per_frame": 1,
    "iou_threshold": 0.5,
}

RGB_MEAN = [0.485, 0.456, 0.406]
RGB_STD = [0.229, 0.224, 0.225]
TEMPORAL_MEAN = [0.485, 0.456, 0.406, 0.0, 0.0]
TEMPORAL_STD = [0.229, 0.224, 0.225, 0.25, 0.25]


def fit_reference(document: dict) -> str:
    subset = {
        "format": document["format"],
        "source_plan_sha256": document.get("source_plan_sha256"),
        "training_augmentation_sha256": document.get("training_augmentation_sha256"),
        "windows": [r for r in document["windows"] if r["split"] != "test"],
    }
    return hashlib.sha256(json.dumps(subset, sort_keys=True).encode()).hexdigest()


def code_hashes() -> dict[str, str]:
    return {
        name: sha256(Path(__file__).with_name(name))
        for name in [
            "axe_temporal.py",
            "axe_faster.py",
            "axe_data.py",
            "axe_detector.py",
            "footage.py",
        ]
    }


def _to_luma(bgr: np.ndarray) -> np.ndarray:
    return cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY).astype(np.float32) / 255.0


def build_temporal_array(
    curr_bgr: np.ndarray,
    prev_bgr: np.ndarray | None = None,
    next_bgr: np.ndarray | None = None,
) -> np.ndarray:
    """Builds a float32 HxWx5 array: [R, G, B, |Y_t - Y_{t-dt}|, |Y_{t+dt} - Y_t|].

    RGB values are in [0, 1]; motion channels are absolute luminance differences in [0, 1].
    Missing neighbors cleanly produce zero motion channels.
    """
    rgb = cv2.cvtColor(curr_bgr, cv2.COLOR_BGR2RGB).astype(np.float32) / 255.0
    y_curr = _to_luma(curr_bgr)
    h, w = y_curr.shape
    if prev_bgr is not None:
        if prev_bgr.shape[:2] != (h, w):
            prev_bgr = cv2.resize(prev_bgr, (w, h), interpolation=cv2.INTER_LINEAR)
        diff_prev = np.abs(y_curr - _to_luma(prev_bgr))
    else:
        diff_prev = np.zeros((h, w), dtype=np.float32)
    if next_bgr is not None:
        if next_bgr.shape[:2] != (h, w):
            next_bgr = cv2.resize(next_bgr, (w, h), interpolation=cv2.INTER_LINEAR)
        diff_next = np.abs(_to_luma(next_bgr) - y_curr)
    else:
        diff_next = np.zeros((h, w), dtype=np.float32)
    return np.concatenate(
        [rgb, diff_prev[..., None], diff_next[..., None]], axis=-1
    ).astype(np.float32)


def array_to_tensor(arr: np.ndarray, use_temporal: bool = True) -> torch.Tensor:
    """Converts HxWx5 (or HxWx3) float32 array to CxHxW tensor."""
    if not use_temporal:
        arr = arr[..., :3]
    return torch.from_numpy(np.ascontiguousarray(arr)).permute(2, 0, 1).float()


def _resize_max_edge(image: np.ndarray, max_edge: int) -> np.ndarray:
    h, w = image.shape[:2]
    longest = max(h, w)
    if longest <= max_edge:
        return image
    scale = max_edge / longest
    return cv2.resize(
        image,
        (max(1, int(round(w * scale))), max(1, int(round(h * scale)))),
        interpolation=cv2.INTER_AREA,
    )


def extract_temporal_triplet(
    video_path: Path,
    time_s: float,
    dt_s: float = 0.067,
    max_edge: int = 1600,
) -> tuple[np.ndarray, np.ndarray | None, np.ndarray | None]:
    """Reads (curr, prev, next) BGR frames around `time_s` from a local video."""
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise ValueError(f"Could not open video: {video_path}")
    try:
        fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
        total_frames = int(cap.get(cv2.CAP_PROP_FRAME_COUNT) or 0)
        duration_s = total_frames / fps if total_frames > 0 and fps > 0 else None

        def grab(ts: float) -> np.ndarray | None:
            t_clamped = max(0.0, ts)
            if duration_s is not None:
                t_clamped = min(t_clamped, max(0.0, duration_s - 1.0 / max(fps, 1.0)))
            cap.set(cv2.CAP_PROP_POS_MSEC, t_clamped * 1000.0)
            ok, frame = cap.read()
            if not ok or frame is None:
                return None
            return _resize_max_edge(frame, max_edge)

        curr = grab(time_s)
        if curr is None:
            raise ValueError(f"Could not decode frame at {time_s}s from {video_path}")
        prev_f = grab(time_s - dt_s) if time_s - dt_s >= 0.0 else None
        next_f = (
            grab(time_s + dt_s)
            if (duration_s is None or time_s + dt_s <= duration_s)
            else None
        )
        return curr, prev_f, next_f
    finally:
        cap.release()


def apply_directional_motion_blur(
    arr: np.ndarray,
    length: int,
    angle_deg: float,
) -> np.ndarray:
    """Applies a linear directional motion-blur PSF to RGB (and lightly to motion)."""
    k = max(3, int(length) | 1)
    kernel = np.zeros((k, k), dtype=np.float32)
    center = k // 2
    rad = math.radians(angle_deg)
    dx, dy = math.cos(rad), math.sin(rad)
    for step in np.linspace(-center, center, k * 2 + 1):
        x = int(round(center + step * dx))
        y = int(round(center + step * dy))
        if 0 <= x < k and 0 <= y < k:
            kernel[y, x] = 1.0
    total = float(kernel.sum())
    if total <= 0:
        return arr
    kernel /= total
    out = arr.copy()
    out[..., :3] = cv2.filter2D(out[..., :3], -1, kernel)
    return out


def _resize_multichannel(
    arr: np.ndarray, size: tuple[int, int], interp: int
) -> np.ndarray:
    """Resizes an HxWxC array even when C > 4 (OpenCV INTER_AREA limits cn <= 4)."""
    if arr.shape[2] <= 4:
        return cv2.resize(arr, size, interpolation=interp)
    a = cv2.resize(arr[..., :3], size, interpolation=interp)
    b = cv2.resize(arr[..., 3:], size, interpolation=interp)
    if b.ndim == 2:
        b = b[..., None]
    return np.concatenate([a, b], axis=-1)


def _warp_multichannel(
    arr: np.ndarray, mat: np.ndarray, size: tuple[int, int]
) -> np.ndarray:
    """Applies affine warp to an HxWxC array safely for C > 4."""
    if arr.shape[2] <= 4:
        return cv2.warpAffine(
            arr, mat, size, flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REFLECT_101
        )
    a = cv2.warpAffine(
        arr[..., :3],
        mat,
        size,
        flags=cv2.INTER_LINEAR,
        borderMode=cv2.BORDER_REFLECT_101,
    )
    b = cv2.warpAffine(
        arr[..., 3:],
        mat,
        size,
        flags=cv2.INTER_LINEAR,
        borderMode=cv2.BORDER_REFLECT_101,
    )
    if b.ndim == 2:
        b = b[..., None]
    return np.concatenate([a, b], axis=-1)


def sample_hard_negative_crop(
    arr: np.ndarray,
    box: list[float] | None,
    rng: np.random.Generator,
    min_frac: float = 0.32,
    max_frac: float = 0.72,
) -> np.ndarray | None:
    """Samples an axe-free background crop inside the ROI to supply hard negatives."""
    h, w = arr.shape[:2]
    if h < 64 or w < 64:
        return None
    for _ in range(40):
        cw = int(round(w * rng.uniform(min_frac, max_frac)))
        ch = int(round(h * rng.uniform(min_frac, max_frac)))
        if cw < 32 or ch < 32 or cw >= w or ch >= h:
            continue
        x0 = int(rng.integers(0, w - cw))
        y0 = int(rng.integers(0, h - ch))
        x1, y1 = x0 + cw, y0 + ch
        if box is not None:
            bx0, by0, bx1, by1 = box
            # Require zero intersection (with 4px safety margin) with the ground-truth axe.
            if not (x1 <= bx0 - 4 or x0 >= bx1 + 4 or y1 <= by0 - 4 or y0 >= by1 + 4):
                continue
        return arr[y0:y1, x0:x1].copy()
    return None


def augment_temporal_sample(
    arr: np.ndarray,
    box: list[float] | None,
    rng: np.random.Generator,
    *,
    use_temporal: bool = True,
    scale_range: tuple[float, float] = (0.45, 1.35),
    rotation_deg: float = 18.0,
    motion_blur_prob: float = 0.4,
    temporal_dropout: float = 0.2,
) -> tuple[np.ndarray, np.ndarray]:
    """Applies synchronized geometric + photometric + blur augmentations to a 5-ch array and box.

    Returns `(augmented_array, boxes_xyxy_float32)` where `boxes` has shape `(N, 4)`.
    """
    img = arr.copy()
    h, w = img.shape[:2]
    boxes = (
        np.asarray([box], dtype=np.float32).reshape(-1, 4)
        if box is not None
        else np.zeros((0, 4), dtype=np.float32)
    )

    # 1. Horizontal flip
    if rng.random() < 0.5:
        img = img[:, ::-1].copy()
        if len(boxes):
            boxes[:, [0, 2]] = w - boxes[:, [2, 0]]

    # 2. Multi-scale zoom-out (pad canvas) or zoom-in (crop around target)
    scale = float(rng.uniform(scale_range[0], scale_range[1]))
    if abs(scale - 1.0) > 0.03:
        new_w = max(32, int(round(w * scale)))
        new_h = max(32, int(round(h * scale)))
        interp = cv2.INTER_AREA if scale < 1.0 else cv2.INTER_LINEAR
        resized = _resize_multichannel(img, (new_w, new_h), interp)
        if scale < 1.0:
            # Place scaled ROI onto a neutral mean-colored canvas to teach small-box scale!
            canvas = np.zeros((h, w, img.shape[2]), dtype=np.float32)
            canvas[..., :3] = img[..., :3].mean(axis=(0, 1), keepdims=True)
            ox = int(rng.integers(0, max(1, w - new_w + 1)))
            oy = int(rng.integers(0, max(1, h - new_h + 1)))
            canvas[oy : oy + new_h, ox : ox + new_w] = resized
            img = canvas
            if len(boxes):
                boxes[:, [0, 2]] = boxes[:, [0, 2]] * (new_w / w) + ox
                boxes[:, [1, 3]] = boxes[:, [1, 3]] * (new_h / h) + oy
        else:
            # Crop back to (h, w), biased to keep the box inside when present.
            if len(boxes):
                sb = boxes[0].copy()
                sb[[0, 2]] *= new_w / w
                sb[[1, 3]] *= new_h / h
                lo_x = max(0, int(math.ceil(sb[2] - w)))
                hi_x = min(new_w - w, int(math.floor(sb[0])))
                lo_y = max(0, int(math.ceil(sb[3] - h)))
                hi_y = min(new_h - h, int(math.floor(sb[1])))
                ox = (
                    int(rng.integers(lo_x, hi_x + 1))
                    if lo_x <= hi_x
                    else max(0, min(new_w - w, int(sb[0] - w * 0.25)))
                )
                oy = (
                    int(rng.integers(lo_y, hi_y + 1))
                    if lo_y <= hi_y
                    else max(0, min(new_h - h, int(sb[1] - h * 0.25)))
                )
            else:
                ox = int(rng.integers(0, max(1, new_w - w + 1)))
                oy = int(rng.integers(0, max(1, new_h - h + 1)))
            img = resized[oy : oy + h, ox : ox + w].copy()
            if len(boxes):
                boxes[:, [0, 2]] = boxes[:, [0, 2]] * (new_w / w) - ox
                boxes[:, [1, 3]] = boxes[:, [1, 3]] * (new_h / h) - oy

    # 3. Mild rotation (+/- rotation_deg) with rotated-corner tight box update
    if rotation_deg > 0 and rng.random() < 0.5:
        angle = float(rng.uniform(-rotation_deg, rotation_deg))
        center = (w * 0.5, h * 0.5)
        mat = cv2.getRotationMatrix2D(center, angle, 1.0)
        img = _warp_multichannel(img, mat, (w, h))
        if len(boxes):
            updated = []
            for x0, y0, x1, y1 in boxes:
                corners = np.array(
                    [[x0, y0, 1], [x1, y0, 1], [x1, y1, 1], [x0, y1, 1]],
                    dtype=np.float32,
                )
                rot = corners @ mat.T
                rx0, ry0 = float(rot[:, 0].min()), float(rot[:, 1].min())
                rx1, ry1 = float(rot[:, 0].max()), float(rot[:, 1].max())
                updated.append([rx0, ry0, rx1, ry1])
            boxes = np.asarray(updated, dtype=np.float32)

    # 4. Synthetic directional motion blur
    if rng.random() < motion_blur_prob:
        blur_len = int(rng.choice([3, 5, 7, 9, 11]))
        blur_angle = float(rng.uniform(0.0, 180.0))
        img = apply_directional_motion_blur(img, blur_len, blur_angle)

    # 5. Photometric jitter on RGB only (brightness, contrast, gamma, slight noise)
    rgb = img[..., :3]
    gain = float(rng.uniform(0.8, 1.2))
    bias = float(rng.uniform(-0.06, 0.06))
    gamma = float(rng.uniform(0.85, 1.18))
    rgb = np.clip(rgb * gain + bias, 0.0, 1.0)
    rgb = np.power(rgb, gamma)
    if rng.random() < 0.25:
        noise = rng.normal(0.0, 0.015, size=rgb.shape).astype(np.float32)
        rgb = np.clip(rgb + noise, 0.0, 1.0)
    img[..., :3] = rgb

    # 6. Temporal channel dropout (forces RGB competence even when motion is absent)
    if use_temporal and img.shape[2] >= 5 and rng.random() < temporal_dropout:
        img[..., 3:5] = 0.0

    # Clamp & filter degenerate boxes
    if len(boxes):
        boxes[:, [0, 2]] = np.clip(boxes[:, [0, 2]], 0.0, float(w))
        boxes[:, [1, 3]] = np.clip(boxes[:, [1, 3]], 0.0, float(h))
        valid = (boxes[:, 2] - boxes[:, 0] >= 4.0) & (boxes[:, 3] - boxes[:, 1] >= 4.0)
        boxes = boxes[valid]

    return img.astype(np.float32), boxes


def _expand_conv1_to_5ch(conv: nn.Conv2d) -> nn.Conv2d:
    """Expands a 3-channel ResNet conv1 to 5 channels preserving exact RGB weights."""
    new_conv = nn.Conv2d(
        in_channels=5,
        out_channels=conv.out_channels,
        kernel_size=conv.kernel_size,
        stride=conv.stride,
        padding=conv.padding,
        dilation=conv.dilation,
        groups=conv.groups,
        bias=conv.bias is not None,
    )
    with torch.no_grad():
        new_conv.weight[:, :3] = conv.weight
        # Initialize motion channels to small scaled luminance mean so initial predictions match RGB.
        mean_rgb = conv.weight.mean(dim=1, keepdim=True) * 0.1
        new_conv.weight[:, 3:5] = mean_rgb.repeat(1, 2, 1, 1)
        if conv.bias is not None and new_conv.bias is not None:
            new_conv.bias.copy_(conv.bias)
    return new_conv


def build_temporal_detector(
    model_cache: Path | None = None,
    *,
    use_temporal: bool = True,
    pretrained: bool = True,
    settings: dict | None = None,
) -> nn.Module:
    """Builds a Faster R-CNN ResNet-50 FPN v2 detector adapted for small/temporal axe heads."""
    cfg = {**DEFAULT_SETTINGS, **(settings or {})}
    if model_cache is not None:
        torch.hub.set_dir(str(model_cache))
    weights = FasterRCNN_ResNet50_FPN_V2_Weights.COCO_V1 if pretrained else None
    model = fasterrcnn_resnet50_fpn_v2(
        weights=weights,
        weights_backbone=None if weights is not None else None,
        trainable_backbone_layers=cfg["trainable_backbone_layers"],
        min_size=cfg["min_size"],
        max_size=cfg["max_size"],
        image_mean=TEMPORAL_MEAN if use_temporal else RGB_MEAN,
        image_std=TEMPORAL_STD if use_temporal else RGB_STD,
    )
    in_features = model.roi_heads.box_predictor.cls_score.in_features
    model.roi_heads.box_predictor = FastRCNNPredictor(in_features, 2)
    anchor_sizes = tuple((s,) for s in cfg["anchor_sizes"])
    aspect_ratios = (tuple(cfg["anchor_aspect_ratios"]),) * len(anchor_sizes)
    model.rpn.anchor_generator = AnchorGenerator(anchor_sizes, aspect_ratios)
    if use_temporal:
        model.backbone.body.conv1 = _expand_conv1_to_5ch(model.backbone.body.conv1)
        for p in model.backbone.body.conv1.parameters():
            p.requires_grad = True
    return model


class ModelEMA:
    """Exponential moving average of trainable model parameters."""

    def __init__(self, model: nn.Module, decay: float = 0.985):
        self.decay = decay
        self.shadow = copy.deepcopy(model).eval()
        for p in self.shadow.parameters():
            p.requires_grad = False

    def update(self, model: nn.Module) -> None:
        with torch.no_grad():
            d = self.decay
            msd = model.state_dict()
            for k, v in self.shadow.state_dict().items():
                if v.dtype.is_floating_point:
                    v.mul_(d).add_(msd[k].detach(), alpha=1.0 - d)
                else:
                    v.copy_(msd[k])


def load_png_rows(
    parent: Path,
    document: dict,
    partition: str,
    *,
    use_temporal: bool = False,
    max_neighbor_dt: float = 0.5,
) -> list[dict]:
    """Loads pre-extracted PNG samples from `new-footage` manifests (optionally pairing burst neighbors)."""
    frames = json.loads((parent / f"frames-{partition}.json").read_text())["frames"]
    if partition == "train" and document.get("training_augmentation_sha256"):
        frames += json.loads((parent / "frames-training-extra.json").read_text())[
            "frames"
        ]
    lookup = {(r["clip_sha256"], r["time_s"]): r for r in frames}
    by_clip: dict[str, list[tuple[float, dict]]] = {}
    for r in frames:
        by_clip.setdefault(r["clip_sha256"], []).append((r["time_s"], r))
    for v in by_clip.values():
        v.sort(key=lambda item: item[0])

    rows = []
    for row in document["windows"]:
        if row["split"] != partition:
            continue
        clip_frames = by_clip.get(row["clip_sha256"], [])
        for frame in row["frames"]:
            source = lookup[(row["clip_sha256"], frame["time_s"])]
            path = parent / source["path"]
            if sha256(path) != source["sha256"]:
                raise ValueError("Prepared image changed")
            image = cv2.imread(str(path))
            if image is None:
                raise ValueError("Missing prepared image")
            h, w = image.shape[:2]
            a, b, c, d = pixels(row["search_roi"], w, h)
            curr_crop = image[b:d, a:c].copy()

            prev_crop, next_crop = None, None
            if use_temporal:
                t = frame["time_s"]
                prev_cand = [
                    r for ts, r in clip_frames if 0.01 < (t - ts) <= max_neighbor_dt
                ]
                next_cand = [
                    r for ts, r in clip_frames if 0.01 < (ts - t) <= max_neighbor_dt
                ]
                if prev_cand:
                    p_img = cv2.imread(str(parent / prev_cand[-1]["path"]))
                    if p_img is not None:
                        prev_crop = p_img[b:d, a:c].copy()
                if next_cand:
                    n_img = cv2.imread(str(parent / next_cand[0]["path"]))
                    if n_img is not None:
                        next_crop = n_img[b:d, a:c].copy()

            box = None
            if frame["head_box"]:
                x, y, r_x, bottom = pixels(frame["head_box"], w, h)
                if not (a <= x < r_x <= c and b <= y < bottom <= d):
                    raise ValueError("Head outside supplied athlete ROI")
                box = [float(x - a), float(y - b), float(r_x - a), float(bottom - b)]
            rows.append(
                {
                    "window_id": row["window_id"],
                    "clip_sha256": row["clip_sha256"],
                    "time_s": frame["time_s"],
                    "array": build_temporal_array(curr_crop, prev_crop, next_crop),
                    "has_temporal": prev_crop is not None or next_crop is not None,
                    "head_box": box,
                    "visibility": frame["visibility"],
                    "offset": [a, b],
                    "full_size": [w, h],
                    "pixels_sha256": source["sha256"],
                }
            )
    return rows


def load_video_rows(
    packet_dir: Path,
    document: dict,
    partition: str,
    *,
    dt_s: float = 0.067,
    max_edge: int = 960,
) -> list[dict]:
    """Extracts true temporal (t - dt, t, t + dt) crops directly from local MP4 videos in a review packet."""
    packet = json.loads((packet_dir / "packet.json").read_text())
    tasks_by_sha: dict[str, list[dict]] = {}
    for t in packet.get("tasks", []):
        if t.get("clip_sha256") and t.get("media"):
            tasks_by_sha.setdefault(t["clip_sha256"], []).append(t)
    rows = []
    for row in document["windows"]:
        if row["split"] != partition:
            continue
        candidates = tasks_by_sha.get(row["clip_sha256"], [])
        if not candidates:
            raise ValueError(f"Missing local video for source {row['clip_sha256']}")
        start_s = float(row.get("start_s", 0.0))
        task = next(
            (
                t
                for t in candidates
                if abs(float(t.get("source_start_s", 0.0)) - start_s) <= 1e-3
            ),
            None,
        )
        if task is None:
            task = next(
                (
                    t
                    for t in candidates
                    if float(t.get("source_start_s", 0.0))
                    <= start_s
                    <= float(t.get("source_start_s", 0.0))
                    + float(t.get("duration_s", float("inf")))
                ),
                candidates[0],
            )
        vid = packet_dir / task["media"]
        if not vid.exists():
            raise ValueError(f"Missing local video for source {row['clip_sha256']}")
        packet_offset_s = float(task.get("source_start_s", 0.0))
        for frame in row["frames"]:
            source_time_s = start_s + float(frame["time_s"])
            media_time_s = max(0.0, source_time_s - packet_offset_s)
            curr, prev_f, next_f = extract_temporal_triplet(
                vid, media_time_s, dt_s=dt_s, max_edge=max_edge
            )
            h, w = curr.shape[:2]
            a, b, c, d = pixels(row["search_roi"], w, h)
            curr_crop = curr[b:d, a:c].copy()
            prev_crop = prev_f[b:d, a:c].copy() if prev_f is not None else None
            next_crop = next_f[b:d, a:c].copy() if next_f is not None else None
            box = None
            if frame["head_box"]:
                x, y, r_x, bottom = pixels(frame["head_box"], w, h)
                if not (a <= x < r_x <= c and b <= y < bottom <= d):
                    raise ValueError("Head outside supplied athlete ROI")
                box = [float(x - a), float(y - b), float(r_x - a), float(bottom - b)]
            rows.append(
                {
                    "window_id": row["window_id"],
                    "clip_sha256": row["clip_sha256"],
                    "time_s": frame["time_s"],
                    "array": build_temporal_array(curr_crop, prev_crop, next_crop),
                    "has_temporal": prev_crop is not None or next_crop is not None,
                    "head_box": box,
                    "visibility": frame["visibility"],
                    "offset": [a, b],
                    "full_size": [w, h],
                }
            )
    return rows


def predict_rows(
    rows: list[dict],
    model: nn.Module,
    device: str,
    *,
    use_temporal: bool = True,
) -> list[dict]:
    model.eval()
    results = []
    with torch.inference_mode():
        for row in rows:
            t = array_to_tensor(row["array"], use_temporal=use_temporal).to(device)
            output = model([t])[0]
            candidate = None
            if len(output["scores"]):
                k = int(output["scores"].argmax())
                x, y, r_x, bottom = output["boxes"][k].cpu().tolist()
                a, top = row["offset"]
                w, h = row["full_size"]
                candidate = {
                    "box": [
                        (a + x) / w,
                        (top + y) / h,
                        (a + r_x) / w,
                        (top + bottom) / h,
                    ],
                    "margin": float(output["scores"][k]),
                }
            results.append(
                {k: row[k] for k in ("window_id", "clip_sha256", "time_s")}
                | {"candidate": candidate}
            )
    return results


def select_threshold(document: dict, predicted: list[dict]) -> tuple[float, dict]:
    thresholds = sorted(
        {r["candidate"]["margin"] for r in predicted if r["candidate"]}
    ) + [1.001]
    value = max(
        thresholds, key=lambda t: ((score(document, predicted, t)["f1"] or 0), t)
    )
    return value, score(document, predicted, value)


def train_and_evaluate(
    train_rows: list[dict],
    val_rows: list[dict],
    document: dict,
    *,
    model_cache: Path | None,
    model_path: Path,
    metadata_path: Path,
    output_path: Path,
    use_temporal: bool = True,
    settings: dict | None = None,
) -> dict:
    """Fits the temporal/augmented detector and selects best EMA checkpoint on validation."""
    cfg = {**DEFAULT_SETTINGS, **(settings or {})}
    examples = [
        r for r in train_rows if r["head_box"] is not None or r["visibility"] == "empty"
    ]
    positives = [r for r in examples if r["head_box"] is not None]
    if not positives:
        raise ValueError("No visible training heads")

    torch.manual_seed(cfg["seed"])
    np.random.seed(cfg["seed"])
    rng = np.random.default_rng(cfg["seed"])
    device = "cuda" if torch.cuda.is_available() else "cpu"

    model = build_temporal_detector(
        model_cache=model_cache,
        use_temporal=use_temporal,
        pretrained=True,
        settings=cfg,
    ).to(device)
    ema = ModelEMA(model, decay=cfg["ema_decay"])

    backbone_params = []
    head_params = []
    for name, p in model.named_parameters():
        if not p.requires_grad:
            continue
        if name.startswith("backbone.body."):
            backbone_params.append(p)
        else:
            head_params.append(p)

    optimizer = torch.optim.AdamW(
        [
            {"params": backbone_params, "lr": cfg["lr"] * cfg["backbone_lr_scale"]},
            {"params": head_params, "lr": cfg["lr"]},
        ],
        weight_decay=cfg["weight_decay"],
    )

    def lr_multiplier(step: int) -> float:
        warmup = cfg["warmup_steps"]
        total = cfg["steps"]
        if step <= warmup:
            return max(0.1, step / max(1, warmup))
        progress = (step - warmup) / max(1, total - warmup)
        return 0.05 + 0.95 * 0.5 * (1.0 + math.cos(math.pi * progress))

    start = time.monotonic()
    best = None
    history = []
    temporal_train_count = sum(1 for r in examples if r.get("has_temporal"))
    temporal_val_count = sum(1 for r in val_rows if r.get("has_temporal"))
    print(
        f"Device={device} temporal={use_temporal} "
        f"train={len(examples)} (pos={len(positives)}, temporal={temporal_train_count}) "
        f"val={len(val_rows)} (temporal={temporal_val_count})",
        flush=True,
    )

    for step in range(1, cfg["steps"] + 1):
        model.train()
        mult = lr_multiplier(step)
        optimizer.param_groups[0]["lr"] = cfg["lr"] * cfg["backbone_lr_scale"] * mult
        optimizer.param_groups[1]["lr"] = cfg["lr"] * mult

        xs, ys = [], []
        for _ in range(cfg["batch_size"]):
            if rng.random() < cfg["hard_negative_prob"]:
                src = examples[int(rng.integers(len(examples)))]
                neg = sample_hard_negative_crop(src["array"], src["head_box"], rng)
                if neg is not None:
                    aug_img, aug_boxes = augment_temporal_sample(
                        neg,
                        None,
                        rng,
                        use_temporal=use_temporal,
                        scale_range=tuple(cfg["scale_range"]),
                        rotation_deg=cfg["rotation_deg"],
                        motion_blur_prob=cfg["motion_blur_prob"],
                        temporal_dropout=cfg["temporal_dropout"],
                    )
                    xs.append(
                        array_to_tensor(aug_img, use_temporal=use_temporal).to(device)
                    )
                    ys.append(
                        {
                            "boxes": torch.zeros(
                                (0, 4), dtype=torch.float32, device=device
                            ),
                            "labels": torch.zeros(
                                (0,), dtype=torch.int64, device=device
                            ),
                        }
                    )
                    continue

            src = examples[int(rng.integers(len(examples)))]
            aug_img, aug_boxes = augment_temporal_sample(
                src["array"],
                src["head_box"],
                rng,
                use_temporal=use_temporal,
                scale_range=tuple(cfg["scale_range"]),
                rotation_deg=cfg["rotation_deg"],
                motion_blur_prob=cfg["motion_blur_prob"],
                temporal_dropout=cfg["temporal_dropout"],
            )
            xs.append(array_to_tensor(aug_img, use_temporal=use_temporal).to(device))
            ys.append(
                {
                    "boxes": torch.from_numpy(aug_boxes).to(device),
                    "labels": torch.ones(
                        (len(aug_boxes),), dtype=torch.int64, device=device
                    ),
                }
            )

        loss_dict = model(xs, ys)
        loss = sum(loss_dict.values())
        if not torch.isfinite(loss):
            raise ValueError(f"Nonfinite training loss at step {step}")
        optimizer.zero_grad()
        loss.backward()
        torch.nn.utils.clip_grad_norm_(model.parameters(), 10.0)
        optimizer.step()
        ema.update(model)

        if step % 50 == 0:
            print(
                f"step={step} loss={float(loss.detach()):.4f} "
                f"elapsed={time.monotonic() - start:.1f}s",
                flush=True,
            )
        if step % cfg["checkpoint_every"] != 0:
            continue

        for label, candidate_model in [("raw", model), ("ema", ema.shadow)]:
            predicted = predict_rows(
                val_rows, candidate_model, device, use_temporal=use_temporal
            )
            threshold, metrics = select_threshold(document, predicted)
            item = {
                "step": step,
                "variant": label,
                "threshold": threshold,
                "metrics": metrics,
            }
            history.append(item)
            print(
                f"Validation step={step} ({label}) "
                f"tp={metrics['tp']} fp={metrics['fp']} fn={metrics['fn']} "
                f"f1={metrics['f1']}",
                flush=True,
            )
            quality = (
                metrics["f1"] or 0.0,
                metrics["precision"] or 0.0,
                metrics["recall"] or 0.0,
                -step,
            )
            if best is None or quality > best[0]:
                model_path.parent.mkdir(parents=True, exist_ok=True)
                torch.save(
                    {
                        k: v.detach().cpu()
                        for k, v in candidate_model.state_dict().items()
                    },
                    model_path,
                )
                best = (quality, item, predicted)

    assert best is not None
    metadata = {
        "format": "axe-temporal-model/1",
        "architecture": (
            "TorchVision Faster R-CNN ResNet50 FPN v2 (5ch temporal)"
            if use_temporal
            else "TorchVision Faster R-CNN ResNet50 FPN v2 (3ch upgraded aug/schedule)"
        ),
        "use_temporal": use_temporal,
        "settings": cfg,
        "chosen_step": best[1]["step"],
        "chosen_variant": best[1]["variant"],
        "threshold": best[1]["threshold"],
        "checkpoint_sha256": sha256(model_path),
        "fit_reference_sha256": fit_reference(document),
        "fit_sources": sorted(
            {r["clip_sha256"] for r in document["windows"] if r["split"] != "test"}
        ),
        "training_positive_frames": len(positives),
        "training_empty_frames": sum(r["visibility"] == "empty" for r in examples),
        "training_temporal_frames": temporal_train_count,
        "validation_temporal_frames": temporal_val_count,
        "validation_history": history,
        "code_sha256": code_hashes(),
        "torch": torch.__version__,
        "torchvision": torchvision.__version__,
        "device": device,
        "elapsed_s": round(time.monotonic() - start, 2),
        "promoted_for_coaching": False,
    }
    write_json(metadata_path, metadata)
    result = {
        "format": "axe-detection/1",
        "partition": "validation",
        "model_sha256": metadata["checkpoint_sha256"],
        "threshold": metadata["threshold"],
        "metrics": best[1]["metrics"],
        "predictions": best[2],
    }
    write_json(output_path, result)
    return {"metadata": metadata, "validation": result}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["png-fit", "video-fit"])
    parser.add_argument("--parent", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--model-cache", type=Path, default=None)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--metadata", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--steps", type=int, default=DEFAULT_SETTINGS["steps"])
    parser.add_argument("--temporal", action="store_true")
    parser.add_argument("--max-edge", type=int, default=960)
    args = parser.parse_args()

    torch.set_num_threads(4)
    document = validate(json.loads(args.reference.read_text()))
    settings = {**DEFAULT_SETTINGS, "steps": args.steps}

    if args.mode == "png-fit":
        train_rows = load_png_rows(
            args.parent, document, "train", use_temporal=args.temporal
        )
        val_rows = load_png_rows(
            args.parent, document, "validation", use_temporal=args.temporal
        )
        use_temporal = args.temporal
    else:
        train_rows = load_video_rows(
            args.parent,
            document,
            "train",
            dt_s=settings["temporal_dt_s"],
            max_edge=args.max_edge,
        )
        val_rows = load_video_rows(
            args.parent,
            document,
            "validation",
            dt_s=settings["temporal_dt_s"],
            max_edge=args.max_edge,
        )
        use_temporal = True

    train_and_evaluate(
        train_rows,
        val_rows,
        document,
        model_cache=args.model_cache,
        model_path=args.model,
        metadata_path=args.metadata,
        output_path=args.output,
        use_temporal=use_temporal,
        settings=settings,
    )


if __name__ == "__main__":
    main()
