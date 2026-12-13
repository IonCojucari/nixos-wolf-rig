"""Unit tests for modules/parakeet-server.py (runs offline without ONNX weights)."""

import asyncio
import importlib.util
import io
import json
import sys
import types
from pathlib import Path

import numpy as np
import soundfile as sf


class FakeModel:
    def __init__(self) -> None:
        self.calls: list[tuple[int, int]] = []

    def recognize(self, samples, sample_rate: int) -> str:
        self.calls.append((len(samples), sample_rate))
        return "bonjour docteur"


def load_module():
    # Stub onnx_asr so tests run without ONNX runtime / model weights loaded.
    sys.modules.setdefault("onnx_asr", types.SimpleNamespace(load_model=lambda *_a, **_k: FakeModel()))
    mod_path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("/etc/nixos/modules/parakeet-server.py")
    spec = importlib.util.spec_from_file_location("parakeet_server", mod_path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


async def call_asgi(app, method: str, path: str, headers: list[tuple[bytes, bytes]] | None = None, body: bytes = b""):
    sent = False
    status = 0
    resp_headers: dict[bytes, bytes] = {}
    chunks: list[bytes] = []

    async def receive():
        nonlocal sent
        if sent:
            return {"type": "http.disconnect"}
        sent = True
        return {"type": "http.request", "body": body, "more_body": False}

    async def send(msg):
        nonlocal status
        if msg["type"] == "http.response.start":
            status = msg["status"]
            resp_headers.update(dict(msg.get("headers", [])))
        elif msg["type"] == "http.response.body":
            chunks.append(msg.get("body", b""))

    scope = {
        "type": "http",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "method": method,
        "path": path,
        "raw_path": path.encode(),
        "query_string": b"",
        "headers": headers or [],
        "client": ("127.0.0.1", 12345),
        "server": ("127.0.0.1", 8094),
    }
    await app(scope, receive, send)
    return status, resp_headers, b"".join(chunks)


def make_wav(channels: int = 1, rate: int = 16000, frames: int = 1600) -> bytes:
    buf = io.BytesIO()
    data = np.zeros((frames, channels) if channels > 1 else frames, dtype=np.float32)
    sf.write(buf, data, rate, format="WAV", subtype="PCM_16")
    return buf.getvalue()


def make_multipart(field: str, filename: str, payload: bytes, content_type: str = "audio/wav") -> tuple[bytes, bytes]:
    boundary = b"----parakeettest7e3a"
    body = (
        b"--" + boundary + b"\r\n"
        + f'Content-Disposition: form-data; name="{field}"; filename="{filename}"\r\n'.encode()
        + f"Content-Type: {content_type}\r\n\r\n".encode()
        + payload
        + b"\r\n--" + boundary + b"--\r\n"
    )
    return b"multipart/form-data; boundary=" + boundary, body


async def run_tests() -> None:
    mod = load_module()
    fake = FakeModel()
    app = mod.create_app(fake, inference_path="/v1/audio/transcriptions", max_upload_bytes=100_000)

    # 1. Health endpoint
    st, _, raw = await call_asgi(app, "GET", "/health")
    assert st == 200 and json.loads(raw) == {"status": "ok"}, (st, raw)

    # 2. Unknown route -> 404
    st, _, _ = await call_asgi(app, "POST", "/other")
    assert st == 404, st

    # 3. Valid mono WAV -> 200
    ctype, body = make_multipart("file", "mono.wav", make_wav(channels=1, rate=16000, frames=1600))
    st, _, raw = await call_asgi(app, "POST", "/v1/audio/transcriptions", [(b"content-type", ctype), (b"content-length", str(len(body)).encode())], body)
    assert st == 200 and json.loads(raw) == {"text": "bonjour docteur"}, (st, raw)
    assert fake.calls[-1] == (1600, 16000)

    # 4. Valid stereo WAV downmixed cleanly -> 200
    ctype, body = make_multipart("file", "stereo.wav", make_wav(channels=2, rate=24000, frames=2400))
    st, _, raw = await call_asgi(app, "POST", "/v1/audio/transcriptions", [(b"content-type", ctype), (b"content-length", str(len(body)).encode())], body)
    assert st == 200 and fake.calls[-1] == (2400, 24000), (st, fake.calls)

    # 5. Missing 'file' field -> 400
    ctype, body = make_multipart("other", "mono.wav", make_wav())
    st, _, raw = await call_asgi(app, "POST", "/v1/audio/transcriptions", [(b"content-type", ctype)], body)
    assert st == 400 and "missing" in json.loads(raw)["error"], (st, raw)

    # 6. Corrupt audio -> 400 without traceback leak
    ctype, body = make_multipart("file", "bad.wav", b"not-a-wav-at-all")
    st, _, raw = await call_asgi(app, "POST", "/v1/audio/transcriptions", [(b"content-type", ctype)], body)
    assert st == 400 and "Traceback" not in raw.decode(), (st, raw)

    # 7. Oversized upload -> 413
    oversized = b"0" * 120_000
    ctype, body = make_multipart("file", "big.wav", oversized)
    st, _, _ = await call_asgi(app, "POST", "/v1/audio/transcriptions", [(b"content-type", ctype)], body)
    assert st == 413, st


if __name__ == "__main__":
    asyncio.run(run_tests())
    print("parakeet-server tests OK")
