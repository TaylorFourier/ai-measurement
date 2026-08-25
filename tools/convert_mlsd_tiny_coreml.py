#!/usr/bin/env python3
"""Convert the official M-LSD Tiny PyTorch checkpoint to Core ML.

The maintained app only needs the neural candidate generator. Endpoint decoding,
OCR masking, page-space conversion and geometric consolidation stay in Swift.

Usage:
    PYTHONPATH=/tmp/mlsd-pydeps python3 tools/convert_mlsd_tiny_coreml.py \
        --source /tmp/mlsd_pytorch-main \
        --output AIMeasureDemo/Models/MLSDTiny512.mlpackage
"""

from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path

import coremltools as ct
import torch


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--source",
        type=Path,
        required=True,
        help="Checkout of https://github.com/lhwcv/mlsd_pytorch",
    )
    parser.add_argument("--output", type=Path, required=True)
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    source = args.source.resolve()
    checkpoint = source / "models" / "mlsd_tiny_512_fp32.pth"
    if not checkpoint.exists():
        raise FileNotFoundError(checkpoint)

    sys.path.insert(0, str(source))
    from models.mbv2_mlsd_tiny import MobileV2_MLSD_Tiny

    model = MobileV2_MLSD_Tiny().eval()
    state = torch.load(checkpoint, map_location="cpu")
    model.load_state_dict(state, strict=True)

    # The published mobile model receives RGBA, but its alpha-channel kernels are
    # intentionally all zero. Removing that dead input lets Core ML accept a normal
    # RGB image and avoids constructing a 4-channel MLMultiArray on every capture.
    stem = model.backbone.features[0][0]
    alpha_max = stem.weight[:, 3:4].abs().max().item()
    if alpha_max > 1e-7:
        raise RuntimeError(f"Unexpected non-zero M-LSD alpha weights: {alpha_max}")
    rgb_stem = torch.nn.Conv2d(
        3,
        stem.out_channels,
        kernel_size=stem.kernel_size,
        stride=stem.stride,
        padding=stem.padding,
        dilation=stem.dilation,
        groups=stem.groups,
        bias=stem.bias is not None,
    )
    with torch.no_grad():
        rgb_stem.weight.copy_(stem.weight[:, :3])
        if stem.bias is not None:
            rgb_stem.bias.copy_(stem.bias)
    model.backbone.features[0][0] = rgb_stem

    example = torch.zeros(1, 3, 512, 512)
    traced = torch.jit.trace(model, example)
    with torch.no_grad():
        output = traced(example)
    if tuple(output.shape) != (1, 9, 256, 256):
        raise RuntimeError(f"Unexpected M-LSD output shape: {tuple(output.shape)}")

    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.ImageType(
                name="image",
                shape=example.shape,
                color_layout=ct.colorlayout.RGB,
                scale=1.0 / 127.5,
                bias=[-1.0, -1.0, -1.0],
            )
        ],
        outputs=[ct.TensorType(name="tp_map")],
    )
    mlmodel.short_description = (
        "M-LSD Tiny 512 straight-line candidate generator (NAVER/LINE Vision)."
    )
    mlmodel.author = "Geonmo Gu et al.; Core ML conversion for AIMeasureDemo"
    mlmodel.license = "Apache License 2.0"
    mlmodel.input_description["image"] = "RGB drawing image resized to 512 x 512."
    mlmodel.output_description["tp_map"] = (
        "9 x 256 x 256 center heatmap and endpoint displacement tensor."
    )

    output_path = args.output.resolve()
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if output_path.exists():
        shutil.rmtree(output_path)
    mlmodel.save(output_path)
    print(output_path)


if __name__ == "__main__":
    main()
