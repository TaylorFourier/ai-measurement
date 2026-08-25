#!/usr/bin/env python3
"""Run the official pretrained DeepLSD model on the fixed A4 camera sample."""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import cv2
import numpy as np
import torch

from evaluate_hawp_coreml import (
    PAPER_HEIGHT_MM,
    PAPER_WIDTH_MM,
    TARGETS,
    coverage_for_target,
    detector_point,
)
from deeplsd.models.deeplsd_inference import DeepLSD


def flatten_and_unpad(
    lines: np.ndarray,
    scale: float,
    pad_x: int,
    pad_y: int,
    width: int,
    height: int,
) -> np.ndarray:
    if len(lines) == 0:
        return np.zeros((0, 4), dtype=np.float32)
    mapped = lines.astype(np.float32).copy()
    mapped[:, :, 0] = (mapped[:, :, 0] - pad_x) / scale
    mapped[:, :, 1] = (mapped[:, :, 1] - pad_y) / scale
    mapped[:, :, 0] = np.clip(mapped[:, :, 0], 0, width - 1)
    mapped[:, :, 1] = np.clip(mapped[:, :, 1], 0, height - 1)
    return mapped.reshape(-1, 4)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--checkpoint", type=Path, required=True)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    bgr = cv2.imread(str(args.image), cv2.IMREAD_COLOR)
    if bgr is None:
        raise RuntimeError(f"Cannot read {args.image}")
    gray = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
    height, width = gray.shape

    input_width, input_height = 512, 736
    scale = min(input_width / width, input_height / height)
    resized_width = int(round(width * scale))
    resized_height = int(round(height * scale))
    resized = cv2.resize(gray, (resized_width, resized_height), interpolation=cv2.INTER_AREA)
    pad_x = (input_width - resized_width) // 2
    pad_y = (input_height - resized_height) // 2
    padded = np.full((input_height, input_width), 255, dtype=np.uint8)
    padded[pad_y : pad_y + resized_height, pad_x : pad_x + resized_width] = resized

    configuration = {"detect_lines": False, "multiscale": False}
    checkpoint = torch.load(str(args.checkpoint), map_location="cpu")
    network = DeepLSD(configuration)
    network.load_state_dict(checkpoint["model"])
    network = network.cpu().eval()
    tensor = torch.tensor(padded, dtype=torch.float32)[None, None] / 255.0

    start = time.perf_counter()
    with torch.no_grad():
        prediction = network({"image": tensor})
    network_seconds = time.perf_counter() - start
    distance_field = prediction["df"][0].cpu().numpy()
    angle_field = prediction["line_level"][0].cpu().numpy()
    truth_frame = (0.018, 0.017, 0.958, 0.967)

    variants = (
        ("normal", {"filtering": True, "merge": False, "grad_thresh": 3, "grad_nfa": True}),
        ("reflection_tolerant", {"filtering": True, "merge": False, "grad_thresh": 3, "grad_nfa": False}),
        ("reflection_tolerant_merged", {"filtering": True, "merge": True, "grad_thresh": 3, "grad_nfa": False}),
        ("strict", {"filtering": "strict", "merge": False, "grad_thresh": 3, "grad_nfa": True}),
    )
    rows = []
    lines_by_name: dict[str, np.ndarray] = {}
    for name, parameters in variants:
        start = time.perf_counter()
        detected = network.detect_afm_lines(padded, distance_field, angle_field, **parameters)
        detection_seconds = time.perf_counter() - start
        lines = flatten_and_unpad(detected, scale, pad_x, pad_y, width, height)
        lengths = np.linalg.norm(lines[:, 2:] - lines[:, :2], axis=1) if len(lines) else np.zeros(0)
        # Match the app's downstream intent: tiny strokes cannot be engineering dimensions.
        lines = lines[lengths >= min(width, height) * 0.025]
        coverages = {
            target_name: coverage_for_target(lines, target, truth_frame, width, height)
            for target_name, target in TARGETS.items()
        }
        row = {
            "variant": name,
            "line_count": int(len(lines)),
            "coverage": coverages,
            "mean_coverage": float(sum(coverages.values()) / len(coverages)),
            "complete_count": int(sum(value >= 0.88 for value in coverages.values())),
            "detection_seconds": detection_seconds,
        }
        rows.append(row)
        lines_by_name[name] = lines

    best = max(rows, key=lambda row: (row["complete_count"], row["mean_coverage"], -row["line_count"]))
    overlay = bgr.copy()
    for target in TARGETS.values():
        points = []
        for point in target:
            mm = detector_point(point, truth_frame)
            points.append((int(round(mm[0] / PAPER_WIDTH_MM * width)), int(round(mm[1] / PAPER_HEIGHT_MM * height))))
        cv2.line(overlay, points[0], points[1], (0, 210, 0), 4, cv2.LINE_AA)
    for line in lines_by_name[best["variant"]]:
        p1 = (int(round(line[0])), int(round(line[1])))
        p2 = (int(round(line[2])), int(round(line[3])))
        cv2.line(overlay, p1, p2, (180, 0, 255), 3, cv2.LINE_AA)

    args.output.mkdir(parents=True, exist_ok=True)
    overlay_path = args.output / "IMG_2814_deeplsd_overlay.png"
    cv2.imwrite(str(overlay_path), overlay)
    report = {
        "image": str(args.image),
        "input_size": [input_width, input_height],
        "network_seconds": network_seconds,
        "variants": rows,
        "chosen_variant": best["variant"],
        "overlay": str(overlay_path),
    }
    report_path = args.output / "deeplsd_report.json"
    report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(report, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
