"""Reference HTTPS proxy for the AI Measurement iOS app and Werk24 API V2.

Werk24 credentials are read only by the official Python SDK from server-side
environment variables. This module never returns or logs those credentials.
"""

from __future__ import annotations

import hmac
import os
import threading
import time
import uuid
from pathlib import Path
from typing import Any

from dotenv import load_dotenv
from fastapi import BackgroundTasks, Depends, FastAPI, File, Header, HTTPException, UploadFile
from fastapi.responses import JSONResponse
from werk24 import AskFeatures, AskMetaData, read_drawing_sync

try:
    from .normalization import normalize_messages
except ImportError:  # Docker image copies the modules directly into /app.
    from normalization import normalize_messages


MAX_DRAWING_BYTES = 10_000_000
ALLOWED_MEDIA_TYPES = {"image/png", "image/jpeg", "application/pdf", "image/tiff"}
load_dotenv(Path(__file__).with_name(".env"))
PROXY_ACCESS_TOKEN = os.environ.get("AIM_WERK24_PROXY_TOKEN", "").strip()

app = FastAPI(title="AI Measurement Werk24 Proxy", version="1.0.0")
jobs: dict[str, dict[str, Any]] = {}
jobs_lock = threading.Lock()


def require_proxy_access(authorization: str | None = Header(default=None)) -> None:
    if not PROXY_ACCESS_TOKEN:
        return
    expected = f"Bearer {PROXY_ACCESS_TOKEN}"
    if authorization is None or not hmac.compare_digest(authorization, expected):
        raise HTTPException(status_code=401, detail="代理访问令牌无效。")


@app.get("/health")
def health() -> dict[str, Any]:
    return {
        "status": "ok",
        "werk24_credentials_configured": bool(os.environ.get("W24TECHREAD_AUTH_TOKEN")),
    }


@app.post("/v1/drawing-analyses", status_code=202, dependencies=[Depends(require_proxy_access)])
async def create_analysis(
    background_tasks: BackgroundTasks,
    drawing: UploadFile = File(...),
) -> JSONResponse:
    if drawing.content_type not in ALLOWED_MEDIA_TYPES:
        raise HTTPException(status_code=415, detail="仅支持 PDF、JPEG、PNG 或 TIFF 图纸。")
    content = await drawing.read(MAX_DRAWING_BYTES + 1)
    if not content:
        raise HTTPException(status_code=422, detail="图纸文件为空。")
    if len(content) > MAX_DRAWING_BYTES:
        raise HTTPException(status_code=413, detail="Werk24 图纸文件不能超过 10 MB。")

    job_id = str(uuid.uuid4())
    with jobs_lock:
        jobs[job_id] = {"status": "queued", "result": None, "error": None}
    background_tasks.add_task(process_analysis, job_id, content)
    return JSONResponse(status_code=202, content={"job_id": job_id, "status": "queued"})


@app.get("/v1/drawing-analyses/{job_id}", dependencies=[Depends(require_proxy_access)])
def get_analysis(job_id: str) -> dict[str, Any]:
    with jobs_lock:
        job = jobs.get(job_id)
        if job is None:
            raise HTTPException(status_code=404, detail="Werk24 分析任务不存在或已过期。")
        return {"job_id": job_id, **job}


def process_analysis(job_id: str, drawing: bytes) -> None:
    started_at = time.monotonic()
    with jobs_lock:
        jobs[job_id]["status"] = "processing"
    try:
        messages = read_drawing_sync(drawing, [AskMetaData(), AskFeatures()])
        result = normalize_messages(messages, started_at=started_at)
        with jobs_lock:
            jobs[job_id] = {"status": "succeeded", "result": result, "error": None}
    except Exception as error:  # Official SDK exposes several auth/quota/input exception classes.
        # Do not forward the SDK's raw error text: third-party exceptions can
        # contain request or account details that should remain server-side.
        error_type = error.__class__.__name__
        with jobs_lock:
            jobs[job_id] = {
                "status": "failed",
                "result": None,
                "error": f"Werk24 分析失败（{error_type}）。请检查服务端授权、余额和图纸格式。",
            }
