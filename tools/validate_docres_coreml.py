#!/usr/bin/env python3
"""Numerically compare converted Core ML packages with official PyTorch models."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np

from convert_docres_coreml import without_data_parallel_prefix


def arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--docres-source", required=True, type=Path)
    parser.add_argument("--docres-checkpoint", required=True, type=Path)
    parser.add_argument("--mbd-checkpoint", required=True, type=Path)
    parser.add_argument("--model-directory", required=True, type=Path)
    parser.add_argument("--sample-image", type=Path)
    return parser.parse_args()


def metrics(reference: np.ndarray, candidate: np.ndarray) -> dict[str, float]:
    difference = np.abs(reference.astype(np.float32) - candidate.astype(np.float32))
    return {
        "maximum_absolute_error": float(difference.max()),
        "mean_absolute_error": float(difference.mean()),
        "reference_minimum": float(reference.min()),
        "reference_maximum": float(reference.max()),
    }


def main() -> None:
    args = arguments()
    source = args.docres_source.resolve()
    sys.path.insert(0, str(source))
    sys.path.insert(0, str(source / "data" / "MBD"))

    import coremltools as ct
    import torch
    from model.deep_lab_model.deeplab import DeepLab
    from models.restormer_arch import Restormer

    torch.manual_seed(20260825)
    docres_input = torch.rand((1, 6, 256, 256), dtype=torch.float32)
    docres = Restormer(
        inp_channels=6,
        out_channels=3,
        dim=48,
        num_blocks=[2, 3, 3, 4],
        num_refinement_blocks=4,
        heads=[1, 2, 4, 8],
        ffn_expansion_factor=2.66,
        bias=False,
        LayerNorm_type="WithBias",
        dual_pixel_task=True,
    )
    payload = torch.load(args.docres_checkpoint, map_location="cpu", weights_only=True)
    docres.load_state_dict(without_data_parallel_prefix(payload["model_state"]))
    docres.eval()
    with torch.inference_mode():
        docres_reference = docres(docres_input).numpy()
    docres_coreml = ct.models.MLModel(str(args.model_directory / "DocRes.mlpackage"))
    docres_candidate = docres_coreml.predict({"input": docres_input.numpy()})["output"]

    if args.sample_image:
        import cv2

        image = cv2.imread(str(args.sample_image))
        if image is None:
            raise RuntimeError(f"Cannot read {args.sample_image}")
        image = cv2.resize(image, (448, 448))
        image = cv2.GaussianBlur(image, (15, 15), 0, 0)
        image = cv2.cvtColor(image, cv2.COLOR_BGR2RGB).astype(np.float32) / 255
        mbd_input = torch.from_numpy(image.transpose(2, 0, 1)).unsqueeze(0)
    else:
        mbd_input = torch.rand((1, 3, 448, 448), dtype=torch.float32)
    mbd = DeepLab(
        num_classes=1,
        backbone="resnet",
        output_stride=16,
        sync_bn=None,
        freeze_bn=False,
    )
    payload = torch.load(args.mbd_checkpoint, map_location="cpu", weights_only=True)
    mbd.load_state_dict(without_data_parallel_prefix(payload["model_state"]))
    mbd.eval()
    with torch.inference_mode():
        mbd_reference = mbd(mbd_input).numpy()
    mbd_coreml = ct.models.MLModel(str(args.model_directory / "DocResMBD.mlpackage"))
    mbd_candidate = mbd_coreml.predict({"input": mbd_input.numpy()})["mask"]

    threshold = 100 / 255
    reference_binary = mbd_reference > threshold
    candidate_binary = mbd_candidate > threshold
    intersection = np.logical_and(reference_binary, candidate_binary).sum()
    union = np.logical_or(reference_binary, candidate_binary).sum()
    report = {
        "docres_256": metrics(docres_reference, docres_candidate),
        "mbd_448": {
            **metrics(mbd_reference, mbd_candidate),
            "threshold_agreement": float((reference_binary == candidate_binary).mean()),
            "threshold_iou": float(intersection / max(union, 1)),
        },
    }
    print(json.dumps(report, indent=2, sort_keys=True))
    if report["docres_256"]["mean_absolute_error"] > 0.01:
        raise SystemExit("DocRes Core ML numerical error is too high")
    if args.sample_image and report["mbd_448"]["threshold_iou"] < 0.99:
        raise SystemExit("MBD Core ML threshold mask diverges from PyTorch")
    if not args.sample_image and report["mbd_448"]["mean_absolute_error"] > 0.02:
        raise SystemExit("MBD Core ML numerical error is too high")


if __name__ == "__main__":
    main()
