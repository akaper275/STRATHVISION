"""Unit tests for the temporal motion-aware axe-head detector pipeline."""

import importlib.util
import sys
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import axe_temporal  # noqa: E402


def _make_frame(
    h: int = 128, w: int = 160, dot: tuple[int, int] | None = None
) -> np.ndarray:
    img = np.full((h, w, 3), 40, dtype=np.uint8)
    if dot is not None:
        x, y = dot
        img[y - 6 : y + 6, x - 6 : x + 6] = [220, 230, 240]
    return img


def test_temporal_array_highlights_motion_and_falls_back_cleanly():
    prev_f = _make_frame(dot=(40, 60))
    curr_f = _make_frame(dot=(60, 60))
    next_f = _make_frame(dot=(80, 60))

    arr = axe_temporal.build_temporal_array(curr_f, prev_f, next_f)
    assert arr.shape == (128, 160, 5)
    assert arr.dtype == np.float32
    # Static corner has zero motion diff; moving object lights up both diff channels.
    assert float(arr[0:10, 0:10, 3:5].max()) == 0.0
    assert float(arr[54:66, 54:66, 3].mean()) > 0.5
    assert float(arr[54:66, 54:66, 4].mean()) > 0.5

    # Missing neighbors produce zero motion channels without error.
    single = axe_temporal.build_temporal_array(curr_f, None, None)
    assert single.shape == (128, 160, 5)
    assert float(single[..., 3:5].max()) == 0.0


def test_augment_temporal_sample_preserves_valid_boxes():
    curr = _make_frame(240, 320, dot=(160, 120))
    prev = _make_frame(240, 320, dot=(140, 120))
    nxt = _make_frame(240, 320, dot=(180, 120))
    arr = axe_temporal.build_temporal_array(curr, prev, nxt)
    box = [148.0, 108.0, 172.0, 132.0]
    rng = np.random.default_rng(42)

    kept = 0
    for _ in range(30):
        out_img, out_boxes = axe_temporal.augment_temporal_sample(
            arr,
            box,
            rng,
            use_temporal=True,
            scale_range=(0.5, 1.3),
            rotation_deg=18.0,
            motion_blur_prob=0.5,
            temporal_dropout=0.25,
        )
        assert out_img.shape == arr.shape
        assert np.isfinite(out_img).all()
        if len(out_boxes):
            kept += 1
            x0, y0, x1, y1 = out_boxes[0]
            assert 0.0 <= x0 < x1 <= 320.0
            assert 0.0 <= y0 < y1 <= 240.0
    assert kept >= 25


def test_hard_negative_crop_excludes_ground_truth_box():
    arr = axe_temporal.build_temporal_array(_make_frame(240, 320, dot=(160, 120)))
    box = [148.0, 108.0, 172.0, 132.0]
    rng = np.random.default_rng(7)
    crop = axe_temporal.sample_hard_negative_crop(arr, box, rng)
    assert crop is not None
    assert crop.shape[2] == 5
    # The bright dot pixel (value > 0.8) must not appear in an axe-free crop.
    assert float(crop[..., :3].max()) < 0.5


def test_directional_motion_blur_preserves_shape_and_range():
    arr = axe_temporal.build_temporal_array(_make_frame(100, 120, dot=(60, 50)))
    blurred = axe_temporal.apply_directional_motion_blur(arr, length=7, angle_deg=35.0)
    assert blurred.shape == arr.shape
    assert np.isfinite(blurred).all()
    assert float(blurred[..., :3].min()) >= 0.0
    assert float(blurred[..., :3].max()) <= 1.0


def test_load_video_rows_applies_window_start_offset(tmp_path, monkeypatch):
    import json

    media = tmp_path / "clip.mp4"
    media.write_bytes(b"placeholder")
    (tmp_path / "packet.json").write_text(
        json.dumps({"tasks": [{"clip_sha256": "abc", "media": "clip.mp4"}]})
    )
    doc = {
        "format": "axe-reference/1",
        "windows": [
            {
                "window_id": "w1",
                "clip_sha256": "abc",
                "split": "train",
                "start_s": 120.0,
                "duration_s": 8.0,
                "rotation_cw": 0,
                "search_roi": [0.0, 0.0, 1.0, 1.0],
                "frames": [
                    {
                        "time_s": 0.25,
                        "head_box": [0.2, 0.2, 0.4, 0.4],
                        "visibility": "visible",
                    }
                ],
            }
        ],
    }
    seen_times = []

    def fake_extract(video_path, time_s, dt_s=0.067, max_edge=960):
        seen_times.append(time_s)
        f = _make_frame(100, 120, dot=(36, 30))
        return f, f, f

    monkeypatch.setattr(axe_temporal, "extract_temporal_triplet", fake_extract)
    rows = axe_temporal.load_video_rows(tmp_path, doc, "train")
    assert seen_times == [120.25]
    assert len(rows) == 1
    assert rows[0]["has_temporal"] is True


def test_load_video_rows_subtracts_trimmed_packet_source_start_s(tmp_path, monkeypatch):
    import json

    clip_a = tmp_path / "task_a.mp4"
    clip_b = tmp_path / "task_b.mp4"
    clip_a.write_bytes(b"placeholder")
    clip_b.write_bytes(b"placeholder")
    (tmp_path / "packet.json").write_text(
        json.dumps(
            {
                "tasks": [
                    {
                        "clip_sha256": "abc",
                        "media": "task_a.mp4",
                        "source_start_s": 120.0,
                        "duration_s": 8.0,
                    },
                    {
                        "clip_sha256": "abc",
                        "media": "task_b.mp4",
                        "source_start_s": 240.0,
                        "duration_s": 8.0,
                    },
                ]
            }
        )
    )
    doc = {
        "format": "axe-reference/1",
        "windows": [
            {
                "window_id": "w1",
                "clip_sha256": "abc",
                "split": "train",
                "start_s": 120.0,
                "duration_s": 8.0,
                "rotation_cw": 0,
                "search_roi": [0.0, 0.0, 1.0, 1.0],
                "frames": [
                    {
                        "time_s": 0.25,
                        "head_box": [0.2, 0.2, 0.4, 0.4],
                        "visibility": "visible",
                    }
                ],
            },
            {
                "window_id": "w2",
                "clip_sha256": "abc",
                "split": "train",
                "start_s": 242.0,
                "duration_s": 4.0,
                "rotation_cw": 0,
                "search_roi": [0.0, 0.0, 1.0, 1.0],
                "frames": [
                    {
                        "time_s": 1.5,
                        "head_box": [0.2, 0.2, 0.4, 0.4],
                        "visibility": "visible",
                    }
                ],
            },
        ],
    }
    seen_calls = []

    def fake_extract(video_path, time_s, dt_s=0.067, max_edge=960):
        seen_calls.append((Path(video_path).name, time_s))
        f = _make_frame(100, 120, dot=(36, 30))
        return f, f, f

    monkeypatch.setattr(axe_temporal, "extract_temporal_triplet", fake_extract)
    rows = axe_temporal.load_video_rows(tmp_path, doc, "train")
    assert seen_calls == [("task_a.mp4", 0.25), ("task_b.mp4", 3.5)]
    assert len(rows) == 2
    assert rows[0]["has_temporal"] is True
    assert rows[1]["has_temporal"] is True


@pytest.mark.skipif(
    importlib.util.find_spec("torch") is None
    or importlib.util.find_spec("torchvision") is None,
    reason="torch/torchvision optional training dependency",
)
def test_temporal_detector_5ch_conv1_and_backward_pass():
    import torch

    model = axe_temporal.build_temporal_detector(
        use_temporal=True,
        pretrained=False,
        settings={"min_size": 128, "max_size": 160},
    )
    assert model.backbone.body.conv1.in_channels == 5
    assert model.backbone.body.conv1.weight.requires_grad

    model.train()
    x = torch.rand(5, 128, 128)
    target = {
        "boxes": torch.tensor([[30.0, 40.0, 62.0, 72.0]], dtype=torch.float32),
        "labels": torch.tensor([1], dtype=torch.int64),
    }
    losses = model([x], [target])
    total = sum(losses.values())
    assert torch.isfinite(total)
    total.backward()
    assert model.backbone.body.conv1.weight.grad is not None

    ema = axe_temporal.ModelEMA(model, decay=0.9)
    ema.update(model)
    ema.shadow.eval()
    with torch.inference_mode():
        preds = ema.shadow([x])
    assert len(preds) == 1
    assert "boxes" in preds[0] and "scores" in preds[0]
