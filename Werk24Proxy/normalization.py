"""Normalize Werk24 V2 messages into the small DTO consumed by the iOS app."""

from __future__ import annotations

import json
import time
from collections.abc import Iterable, Mapping
from typing import Any


FEATURE_KEYS = {
    "dimensions": "dimension",
    "bores": "bore",
    "chamfers": "chamfer",
    "gdnts": "gdt",
    "radii": "radius",
    "roughnesses": "roughness",
    "threads": "thread",
}


def _plain(value: Any) -> Any:
    if hasattr(value, "model_dump"):
        return value.model_dump(mode="json")
    if isinstance(value, Mapping):
        return {str(key): _plain(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [_plain(item) for item in value]
    if hasattr(value, "value"):
        return value.value
    return value


def _display(value: Any) -> str:
    value = _plain(value)
    if value is None:
        return ""
    if isinstance(value, bool):
        return "是" if value else "否"
    if isinstance(value, (str, int, float)):
        return str(value)
    if isinstance(value, list):
        parts = [_display(item) for item in value]
        return "、".join(part for part in parts if part)
    if isinstance(value, Mapping):
        for key in ("label", "blurb", "raw_ocr", "value", "designation", "text", "name"):
            candidate = _display(value.get(key))
            if candidate:
                return candidate
        return json.dumps(value, ensure_ascii=False, separators=(",", ":"))
    return str(value)


def _feature(category: str, raw: Any) -> dict[str, Any]:
    value = _plain(raw)
    if not isinstance(value, Mapping):
        return {
            "category": category,
            "reference_id": None,
            "label": _display(value),
            "confidence": None,
        }
    confidence = value.get("confidence")
    if isinstance(confidence, Mapping):
        confidence = confidence.get("value")
    return {
        "category": category,
        "reference_id": None if value.get("reference_id") is None else str(value["reference_id"]),
        "label": _display(value) or category,
        "confidence": confidence if isinstance(confidence, (int, float)) else None,
    }


def _add_metadata(target: list[dict[str, str]], key: str, label: str, value: Any) -> None:
    text = _display(value)
    if text:
        target.append({"key": key, "label": label, "value": text})


def _metadata(payload: Mapping[str, Any]) -> list[dict[str, str]]:
    result: list[dict[str, str]] = []
    for entry in payload.get("identifiers") or []:
        item = _plain(entry)
        if isinstance(item, Mapping):
            kind = _display(item.get("identifier_type")) or "图号"
            _add_metadata(result, "identifier", kind, item.get("value"))
    for entry in payload.get("designation") or []:
        _add_metadata(result, "designation", "名称", entry)
    for option in payload.get("material_options") or []:
        item = _plain(option)
        combinations = item.get("material_combination") if isinstance(item, Mapping) else None
        for material in combinations or []:
            _add_metadata(result, "material", "材料", material)
    _add_metadata(result, "weight", "重量", payload.get("weight"))
    _add_metadata(result, "general_tolerances", "一般公差", payload.get("general_tolerances"))
    _add_metadata(result, "general_roughness", "一般粗糙度", payload.get("general_roughness"))
    _add_metadata(result, "projection_method", "投影法", payload.get("projection_method"))
    _add_metadata(result, "unit_systems", "单位制", payload.get("unit_systems"))
    _add_metadata(result, "languages", "语言", payload.get("languages"))
    for note in payload.get("notes") or []:
        _add_metadata(result, "note", "备注", note)
    return result


def normalize_messages(messages: Iterable[Any], started_at: float | None = None) -> dict[str, Any]:
    features: list[dict[str, Any]] = []
    metadata: list[dict[str, str]] = []
    warnings: list[str] = []
    request_id: str | None = None

    for message in messages:
        raw_message = _plain(message)
        if not isinstance(raw_message, Mapping):
            continue
        if request_id is None and raw_message.get("request_id") is not None:
            request_id = str(raw_message["request_id"])
        for exception in raw_message.get("exceptions") or []:
            exception_data = _plain(exception)
            if isinstance(exception_data, Mapping):
                warning = _display(exception_data.get("exception_type"))
                if warning:
                    warnings.append(warning)
        payload = _plain(raw_message.get("payload_dict"))
        if not isinstance(payload, Mapping):
            continue
        ask_type = _display(payload.get("ask_type"))
        if ask_type == "FEATURES":
            for source_key, category in FEATURE_KEYS.items():
                features.extend(_feature(category, item) for item in payload.get(source_key) or [])
        elif ask_type == "META_DATA":
            metadata.extend(_metadata(payload))

    # Multiple pages or callbacks can repeat identical messages. Preserve order
    # while deduplicating the compact DTO.
    features = list({json.dumps(item, sort_keys=True): item for item in features}.values())
    metadata = list({json.dumps(item, sort_keys=True): item for item in metadata}.values())
    warnings = list(dict.fromkeys(warnings))

    return {
        "provider": "werk24-v2",
        "request_id": request_id,
        "duration_seconds": round(time.monotonic() - started_at, 3) if started_at else 0.0,
        "features": features,
        "metadata": metadata,
        "warnings": warnings,
    }
