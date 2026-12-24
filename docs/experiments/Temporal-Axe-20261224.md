# Temporal motion-aware axe-head detector upgrade — December 24, 2026

This exploratory study evaluates [axe_temporal.py](../../tools/carne_asada/axe_temporal.py), which addresses three specific modeling weaknesses identified in the earlier [55-video](New-Footage.md) and [Seagate](Seagate-Footage.md) single-frame Faster R-CNN baselines:

1. **5-channel spatio-temporal input:** decodes `(t - dt, t, t + dt)` video triplets (`dt = 0.067 s`) to form `[R, G, B, |Y_t - Y_{t-dt}|, |Y_{t+dt} - Y_t|]` via 5-channel `conv1` surgery on the COCO ResNet-50 FPN v2 backbone (preserving pretrained RGB filters and initializing motion channels to scaled luminance means).
2. **Small-object, swing-aware augmentations:** multi-scale zoom-out/in (`0.45×–1.35×` with mean-colored padding to bridge the `60×49 px` train vs. `28×28 px` test scale gap), ±18° rotation with tight rotated-corner boxes, synthetic directional motion blur (`3–11 px` linear PSF), photometric jitter, and axe-free hard-negative ROI cropping (`p = 0.25`) to counter the three-empty-frame training imbalance.
3. **Training recipe:** unfreezes upper backbone layers (`trainable_backbone_layers = 2` plus `conv1`) with differential AdamW learning rates (`backbone = 0.25×`), linear warmup + cosine annealing, thin-blade anchor ratios (`[0.4, 1.0, 2.5]` preserving pretrained RPN head weights), and Exponential Moving Average (EMA) weights.

**Status: research-only.** These are controlled validation comparisons on previously opened splits, not a fresh held-out test or a production-ready detector. The app continues using its disclosed grip proxy.

## Controlled validation comparisons (RTX 4070 Laptop GPU)

### 1. Seagate 73-positive split (unchanged 52-frame / 26-visible-head validation set)

Because the raw `New Training Footage` ZIPs were offline during this run, Benchmark 1 uses the exact prepared single-frame PNGs (`use_temporal = False`) to isolate the effect of the upgraded augmentations, hard-negative cropping, unfrozen upper backbone, AdamW cosine schedule, and EMA against the prior baselines on the **exact same 26 visible validation heads**:

| Experiment | Training supervision | Correct (TP) | Incorrect boxes (FP) | Misses (FN) | Precision | Recall | F1 |
|---|---|---:|---:|---:|---:|---:|---:|
| Baseline `axe_faster.py` (35-pos) | 35 pos, 3 empty; flip + brightness | 8 | 2 | 18 | 80.0% | 30.8% | 44.4% |
| Baseline `axe_faster.py` (73-pos) | 73 pos, 3 empty; flip + brightness | 11 | 11 | 15 | 50.0% | 42.3% | 45.8% |
| **Upgraded `axe_temporal.py` (73-pos, 3-ch)** | **73 pos, 3 empty + hard-neg crops; scale/rot/blur/EMA** | **14** | **9** | **12** | **60.9%** | **53.8%** | **57.1%** |

Selected checkpoint: step 300 (raw), threshold `0.1757`, mean matched IoU `0.646`, elapsed `246.9 s`. (Best EMA checkpoint at step 500 reached `11 TP / 7 FP / 15 FN`, `50.0%` F1.) Compared with the 73-positive baseline, validation F1 improved by **+11.3 percentage points** while raising both precision (+10.9 pp) and recall (+11.5 pp). Checkpoint-to-checkpoint variance remained high (`34%–57%` F1 across steps 100–600), reflecting the small validation denominator (26 visible heads).

### 2. Local Gurr Academy MP4s (`round2/axe-reference.json`, true 5-channel video triplets)

Benchmark 2 decodes genuine `(t - 0.067 s, t, t + 0.067 s)` triplets directly from the 47 local playback MP4s in `review-all47/media` (`start_s + frame.time_s`) on the 10-positive-train / 9-visible-head-validation `round2` split:

| Experiment | Input | Validation (9 visible heads) | Precision | Recall | F1 |
|---|---|---:|---:|---:|---:|
| Baseline HOG + linear SVM | Single frame | 0/9 (abstained) | n/a | 0.0% | 0.0% |
| Baseline SSDLite MobileNet V3 | Single frame | 0/9 (abstained) | n/a | 0.0% | 0.0% |
| **Upgraded `axe_temporal.py` (5-ch video)** | **RGB + backward/forward luma diff** | **1/9 (1 TP, 1 FP, 8 FN)** | **50.0%** | **11.1%** | **18.2%** |

Selected checkpoint: step 200 (EMA), elapsed `164.6 s`. While the 5-channel temporal pipeline broke the `0/9` validation floor of both prior `round2` baselines, 1/9 recall confirms that **10 training frames remain fundamentally data-starved** regardless of architecture or motion channels.

## Checkpoints, limitations, and next steps

- **No `.pt` weights are committed to Git.** Private checkpoints and full JSON logs live locally under `$HOME/Projects/CARNE ASADA/analysis/temporal-axe-20261224/`.
- **Not a fresh holdout:** both benchmarks reuse previously inspected validation splits to compare formulations without opening or reusing old test sets as fresh holdouts.
- **Data bottleneck remains decisive:** reaching production-grade axe localization requires ~500+ diverse human-annotated frames across independent sessions (with full-video temporal extraction on both train and validation), followed by a frozen session-disjoint test evaluation.

## Reproduce

```sh
python tools/carne_asada/axe_temporal.py png-fit \
  --parent /path/to/new-footage-20261105 \
  --reference docs/experiments/evaluation/seagate/axe/fit-reference.json \
  --model-cache /path/to/model-cache \
  --model /path/to/private-out/seagate-aug/model.pt \
  --metadata /path/to/private-out/seagate-aug/metadata.json \
  --output /path/to/private-out/seagate-aug/validation.json \
  --steps 600

python tools/carne_asada/axe_temporal.py video-fit \
  --parent /path/to/review-all47 \
  --reference docs/experiments/evaluation/round2/axe-reference.json \
  --model-cache /path/to/model-cache \
  --model /path/to/private-out/gurr-temporal-5ch/model.pt \
  --metadata /path/to/private-out/gurr-temporal-5ch/metadata.json \
  --output /path/to/private-out/gurr-temporal-5ch/validation.json \
  --steps 400 --max-edge 960
```
