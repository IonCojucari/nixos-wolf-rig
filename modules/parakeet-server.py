"""Parakeet TDT 0.6B v3 speech-to-text HTTP server (OpenAI-compatible).

    curl -F file=@answer.wav http://<rig>:8094/v1/audio/transcriptions  -> {"text": ...}
    curl http://<rig>:8094/health                                       -> {"status": "ok"}

Uses Starlette + Uvicorn for HTTP/multipart parsing and libsndfile (soundfile)
for audio decoding (WAV/FLAC/OGG, PCM16/24/32/float, mono or multichannel).
Usage: parakeet-server <model dir> <port> [inference path]
"""

import asyncio
import io
import logging
import os
import sys
import threading
import time

import onnx_asr
import soundfile as sf
import uvicorn
from starlette.applications import Starlette
from starlette.concurrency import run_in_threadpool
from starlette.datastructures import UploadFile
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route

MAX_UPLOAD_BYTES = int(os.environ.get("PARAKEET_MAX_UPLOAD_BYTES", str(50_000_000)))
log = logging.getLogger("parakeet")


def decode_audio(raw: bytes) -> tuple[object, int]:
    """Decode audio bytes to mono float32 numpy array and sample rate."""
    x, rate = sf.read(io.BytesIO(raw), dtype="float32", always_2d=False)
    if getattr(x, "ndim", 1) > 1:
        x = x.mean(axis=1)
    return x, int(rate)


def create_app(model, inference_path: str = "/v1/audio/transcriptions", max_upload_bytes: int = MAX_UPLOAD_BYTES) -> Starlette:
    lock = threading.Lock()
    path = "/" + inference_path.lstrip("/")

    def _recognize_sync(x, rate: int) -> str:
        with lock:
            return model.recognize(x, sample_rate=rate) if len(x) else ""

    async def health(_request: Request) -> JSONResponse:
        return JSONResponse({"status": "ok"})

    async def transcribe(request: Request) -> JSONResponse:
        cl = request.headers.get("content-length")
        if cl is not None:
            try:
                if int(cl) > max_upload_bytes:
                    return JSONResponse({"error": "payload too large"}, status_code=413)
            except ValueError:
                return JSONResponse({"error": "invalid content-length"}, status_code=400)

        form = None
        try:
            form = await request.form(max_files=4, max_fields=16, max_part_size=max_upload_bytes)
            part = form.get("file")
            if not isinstance(part, UploadFile):
                return JSONResponse({"error": "missing 'file' upload"}, status_code=400)
            raw = await part.read(max_upload_bytes + 1)
            if len(raw) > max_upload_bytes:
                return JSONResponse({"error": "payload too large"}, status_code=413)
            if not raw:
                return JSONResponse({"error": "empty audio file"}, status_code=400)
        except Exception:
            return JSONResponse({"error": "invalid multipart request"}, status_code=400)
        finally:
            if form is not None:
                await form.close()

        try:
            x, rate = decode_audio(raw)
        except Exception:
            return JSONResponse({"error": "unsupported or corrupt audio"}, status_code=400)

        t0 = time.monotonic()
        try:
            text = await run_in_threadpool(_recognize_sync, x, rate)
        except Exception:
            return JSONResponse({"error": "transcription failed"}, status_code=500)

        dur = (len(x) / rate) if rate else 0.0
        log.info("%.1f s audio in %.2f s", dur, time.monotonic() - t0)
        return JSONResponse({"text": text})

    return Starlette(
        routes=[
            Route("/health", health, methods=["GET"]),
            Route(path, transcribe, methods=["POST"]),
        ]
    )


def main() -> None:
    if len(sys.argv) < 3 or len(sys.argv) > 4:
        sys.exit("usage: parakeet-server <model dir> <port> [inference path]")
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    model_dir = sys.argv[1]
    port = int(sys.argv[2])
    inference_path = sys.argv[3] if len(sys.argv) == 4 else "/v1/audio/transcriptions"
    model = onnx_asr.load_model("nemo-parakeet-tdt-0.6b-v3", model_dir)
    app = create_app(model, inference_path=inference_path)
    uvicorn.run(
        app,
        host="0.0.0.0",
        port=port,
        log_level="warning",
        server_header=False,
        timeout_keep_alive=15,
        limit_concurrency=16,
    )


if __name__ == "__main__":
    main()
