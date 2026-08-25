#!/usr/bin/env python3
"""Convert the official DocRes and MBD checkpoints to Core ML packages.

The script intentionally imports the architectures from a clean checkout of the
official DocRes repository.  No model implementation is copied into the app.
Checkpoints are loaded with ``weights_only=True`` and their SHA-256 digests are
verified before any pickle content is interpreted.
"""

from __future__ import annotations

import argparse
import hashlib
import shutil
import sys
from collections import OrderedDict
from pathlib import Path


DOCRES_SHA256 = "1d6a89d754fe1e58ffd1865eab0ef3f03344798d39197b2d9a77ce4fbc8c02fd"
MBD_SHA256 = "7c2dc15a6b0e613adf7c3a794891f44caef544b92c5898ac610ae689e9cd9085"


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--docres-source", type=Path, required=True)
    parser.add_argument("--docres-checkpoint", type=Path, required=True)
    parser.add_argument("--mbd-checkpoint", type=Path)
    parser.add_argument("--output-directory", type=Path, required=True)
    parser.add_argument(
        "--only",
        choices=("all", "docres", "mbd"),
        default="all",
        help="Convert both networks or just one while developing the pipeline.",
    )
    return parser.parse_args()


def verify_sha256(path: Path, expected: str) -> None:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    actual = digest.hexdigest()
    if actual != expected:
        raise RuntimeError(f"Unexpected SHA-256 for {path}: {actual}")


def without_data_parallel_prefix(state: dict[str, object]) -> OrderedDict[str, object]:
    return OrderedDict(
        (key.removeprefix("module."), value) for key, value in state.items()
    )


def replace_package(package: object, destination: Path) -> None:
    if destination.exists():
        shutil.rmtree(destination)
    package.save(str(destination))


def convert_docres(torch: object, ct: object, source: Path, checkpoint: Path, output: Path) -> None:
    from models.restormer_arch import Restormer

    verify_sha256(checkpoint, DOCRES_SHA256)
    payload = torch.load(checkpoint, map_location="cpu", weights_only=True)
    model = Restormer(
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
    model.load_state_dict(without_data_parallel_prefix(payload["model_state"]))
    model.eval()

    example = torch.zeros((1, 6, 256, 256), dtype=torch.float32)
    with torch.inference_mode():
        traced = torch.jit.trace(model, example, strict=False)
        reference = model(example)
        traced_result = traced(example)
    max_error = float((reference - traced_result).abs().max())
    if max_error > 1e-4:
        raise RuntimeError(f"DocRes trace validation failed: max error {max_error}")

    package = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=example.shape, dtype=float)],
        outputs=[ct.TensorType(name="output", dtype=float)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    package.author = "Jiaxin Zhang; Core ML packaging for AI Measurement"
    package.license = "MIT"
    package.short_description = "DocRes prompt-guided document restoration"
    package.input_description["input"] = "NCHW float tensor: BGR document + three-channel task prompt"
    package.output_description["output"] = "NCHW restored image or dewarping displacement"
    replace_package(package, output / "DocRes.mlpackage")


def convert_mbd(torch: object, ct: object, source: Path, checkpoint: Path, output: Path) -> None:
    # The MBD tree uses the top-level module name `model` internally.
    mbd_root = source / "data" / "MBD"
    if str(mbd_root) not in sys.path:
        sys.path.insert(0, str(mbd_root))
    from model.deep_lab_model.deeplab import DeepLab

    verify_sha256(checkpoint, MBD_SHA256)
    payload = torch.load(checkpoint, map_location="cpu", weights_only=True)
    model = DeepLab(
        num_classes=1,
        backbone="resnet",
        output_stride=16,
        sync_bn=None,
        freeze_bn=False,
    )
    model.load_state_dict(without_data_parallel_prefix(payload["model_state"]))
    model.eval()

    example = torch.zeros((1, 3, 448, 448), dtype=torch.float32)
    with torch.inference_mode():
        traced = torch.jit.trace(model, example, strict=False)
        reference = model(example)
        traced_result = traced(example)
    max_error = float((reference - traced_result).abs().max())
    if max_error > 1e-4:
        raise RuntimeError(f"MBD trace validation failed: max error {max_error}")

    package = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=example.shape, dtype=float)],
        outputs=[ct.TensorType(name="mask", dtype=float)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
    )
    package.author = "Jiaxin Zhang; Core ML packaging for AI Measurement"
    package.license = "MIT"
    package.short_description = "DocRes MBD document foreground mask"
    package.input_description["input"] = "NCHW float RGB image, 448 x 448"
    package.output_description["mask"] = "NCHW document probability mask"
    replace_package(package, output / "DocResMBD.mlpackage")


def main() -> None:
    args = parse_args()
    source = args.docres_source.resolve()
    output = args.output_directory.resolve()
    output.mkdir(parents=True, exist_ok=True)
    sys.path.insert(0, str(source))

    import coremltools as ct
    import torch

    if args.only in ("all", "docres"):
        convert_docres(torch, ct, source, args.docres_checkpoint.resolve(), output)
    if args.only in ("all", "mbd"):
        if args.mbd_checkpoint is None:
            raise RuntimeError("--mbd-checkpoint is required when converting MBD")
        convert_mbd(torch, ct, source, args.mbd_checkpoint.resolve(), output)


if __name__ == "__main__":
    main()
