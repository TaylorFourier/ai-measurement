#!/usr/bin/env python3
"""Evaluate the converted HAWPv2 backbone and official decoder on a fixed A4 photo."""

from __future__ import annotations

import argparse
import json
import math
import sys
import time
from pathlib import Path

import coremltools as ct
import cv2
import numpy as np
import torch
from PIL import Image


PAPER_WIDTH_MM = 210.0
PAPER_HEIGHT_MM = 297.0
PRINTED_FRAME_INSET_MM = 8.0
TARGETS = {
    "AB": ((30.0, 62.0), (180.0, 62.0)),
    "CD": ((45.0, 112.0), (145.0, 112.0)),
    "EF": ((50.0, 166.0), (170.0, 256.0)),
}


def detector_point(point: tuple[float, float], truth_frame: tuple[float, float, float, float]) -> np.ndarray:
    fx, fy, fw, fh = truth_frame
    x, y = point
    frame_width = PAPER_WIDTH_MM - 2 * PRINTED_FRAME_INSET_MM
    frame_height = PAPER_HEIGHT_MM - 2 * PRINTED_FRAME_INSET_MM
    return np.array(
        [
            (fx + (x - PRINTED_FRAME_INSET_MM) / frame_width * fw) * PAPER_WIDTH_MM,
            (fy + (y - PRINTED_FRAME_INSET_MM) / frame_height * fh) * PAPER_HEIGHT_MM,
        ],
        dtype=np.float64,
    )


def coverage_for_target(
    lines: np.ndarray,
    target: tuple[tuple[float, float], tuple[float, float]],
    truth_frame: tuple[float, float, float, float],
    image_width: int,
    image_height: int,
) -> float:
    target_start = detector_point(target[0], truth_frame)
    target_end = detector_point(target[1], truth_frame)
    delta = target_end - target_start
    target_length = float(np.linalg.norm(delta))
    unit = delta / target_length
    normal = np.array([-unit[1], unit[0]])
    best = 0.0

    for raw in lines:
        start = np.array([raw[0] / image_width * PAPER_WIDTH_MM, raw[1] / image_height * PAPER_HEIGHT_MM])
        end = np.array([raw[2] / image_width * PAPER_WIDTH_MM, raw[3] / image_height * PAPER_HEIGHT_MM])
        line_delta = end - start
        line_length = float(np.linalg.norm(line_delta))
        if line_length <= 0:
            continue
        parallel = abs(float(np.dot(line_delta / line_length, unit)))
        if parallel < math.cos(math.radians(8)):
            continue
        distances = [abs(float(np.dot(start - target_start, normal))), abs(float(np.dot(end - target_start, normal)))]
        if min(distances) > 5.5 or max(distances) > 8.0:
            continue
        projections = sorted([float(np.dot(start - target_start, unit)), float(np.dot(end - target_start, unit))])
        lower = max(0.0, projections[0])
        upper = min(target_length, projections[1])
        if upper > lower:
            best = max(best, (upper - lower) / target_length)
    return best


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    sys.path.insert(0, str(args.repo))
    from postprocess import HAWPDecoder

    model_path = args.repo / "artefacts/hawp_v2_512.mlpackage"
    decoder_path = args.repo / "artefacts/hawp_v2_postprocess.pt"
    bgr = cv2.imread(str(args.image), cv2.IMREAD_COLOR)
    if bgr is None:
        raise RuntimeError(f"Cannot read {args.image}")
    height, width = bgr.shape[:2]
    rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
    resized = cv2.resize(rgb, (512, 512), interpolation=cv2.INTER_AREA)
    pil_image = Image.fromarray(resized, mode="RGB")

    model = ct.models.MLModel(str(model_path), compute_units=ct.ComputeUnit.ALL)
    decoder = HAWPDecoder(decoder_path)
    start = time.perf_counter()
    tensors = model.predict({"image": pil_image})
    backbone_seconds = time.perf_counter() - start
    start = time.perf_counter()
    decoded = decoder(
        heads=torch.from_numpy(tensors["heads"]),
        loi_features=torch.from_numpy(tensors["loi_features"]),
        loi_features_thin=torch.from_numpy(tensors["loi_features_thin"]),
        loi_features_aux=torch.from_numpy(tensors["loi_features_aux"]),
        orig_height=height,
        orig_width=width,
    )
    decode_seconds = time.perf_counter() - start
    lines = decoded["lines_pred"].cpu().numpy()
    scores = decoded["lines_score"].cpu().numpy()
    truth_frame = (0.018, 0.017, 0.958, 0.967)

    rows = []
    best_row = None
    for threshold in (0.05, 0.10, 0.20, 0.35, 0.50):
        selected = lines[scores >= threshold]
        coverages = {
            name: coverage_for_target(selected, target, truth_frame, width, height)
            for name, target in TARGETS.items()
        }
        row = {
            "threshold": threshold,
            "line_count": int(len(selected)),
            "coverage": coverages,
            "mean_coverage": float(sum(coverages.values()) / len(coverages)),
            "complete_count": int(sum(value >= 0.88 for value in coverages.values())),
        }
        rows.append(row)
        if best_row is None or (row["complete_count"], row["mean_coverage"], -row["line_count"]) > (
            best_row["complete_count"],
            best_row["mean_coverage"],
            -best_row["line_count"],
        ):
            best_row = row

    assert best_row is not None
    chosen_threshold = best_row["threshold"]
    selected = lines[scores >= chosen_threshold]
    selected_scores = scores[scores >= chosen_threshold]
    overlay = bgr.copy()
    for target in TARGETS.values():
        points = []
        for point in target:
            mm = detector_point(point, truth_frame)
            points.append((int(round(mm[0] / PAPER_WIDTH_MM * width)), int(round(mm[1] / PAPER_HEIGHT_MM * height))))
        cv2.line(overlay, points[0], points[1], (0, 210, 0), 4, cv2.LINE_AA)
    for line, score in zip(selected, selected_scores):
        p1 = (int(round(line[0])), int(round(line[1])))
        p2 = (int(round(line[2])), int(round(line[3])))
        cv2.line(overlay, p1, p2, (255, 180, 0), 3, cv2.LINE_AA)
        if float(np.linalg.norm(line[2:] - line[:2])) >= 80:
            midpoint = ((p1[0] + p2[0]) // 2, (p1[1] + p2[1]) // 2)
            cv2.putText(overlay, f"{score:.2f}", midpoint, cv2.FONT_HERSHEY_SIMPLEX, 0.55, (255, 80, 0), 2)

    args.output.mkdir(parents=True, exist_ok=True)
    overlay_path = args.output / "IMG_2814_hawpv2_overlay.png"
    cv2.imwrite(str(overlay_path), overlay)
    report = {
        "image": str(args.image),
        "backbone_seconds": backbone_seconds,
        "decode_seconds": decode_seconds,
        "raw_line_count": int(len(lines)),
        "threshold_results": rows,
        "chosen_threshold": chosen_threshold,
        "overlay": str(overlay_path),
    }
    report_path = args.output / "hawpv2_report.json"
    report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(report, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
