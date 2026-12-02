"""Parakeet TDT 0.6B v3 (NVIDIA, 25 European languages) over HTTP, for the
telephone system: the same request as whisper-server's OpenAI endpoint.

    curl -F file=@answer.wav http://<rig>:8094/v1/audio/transcriptions   → {"text": ...}

The file is a WAV (mono or stereo, any rate); other form fields are ignored.
Usage: parakeet-server <model dir> <port>
"""

import io
import json
import sys
import threading
import time
import wave
from email.parser import BytesParser
from email.policy import HTTP
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
import onnx_asr

model = onnx_asr.load_model("nemo-parakeet-tdt-0.6b-v3", sys.argv[1])
lock = threading.Lock()


def read_wav(data):
    with wave.open(io.BytesIO(data)) as w:
        if w.getsampwidth() != 2:
            raise ValueError("16-bit PCM WAV expected")
        x = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
        if w.getnchannels() > 1:
            x = x.reshape(-1, w.getnchannels()).mean(axis=1)
        return x, w.getframerate()


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        try:
            n = int(self.headers.get("Content-Length", 0))
            if n > 50_000_000:
                raise ValueError("file too large")
            body = self.rfile.read(n)
            msg = BytesParser(policy=HTTP).parsebytes(
                b"Content-Type: " + self.headers.get("Content-Type", "").encode() + b"\r\n\r\n" + body
            )
            part = next(
                (p for p in msg.iter_parts() if p.get_param("name", header="content-disposition") == "file"),
                None,
            )
            if part is None:
                raise ValueError("no 'file' field")
            x, rate = read_wav(part.get_payload(decode=True))
            t0 = time.monotonic()
            with lock:
                text = model.recognize(x, sample_rate=rate) if len(x) else ""
            self.log_message("%.1f s of audio in %.2f s", len(x) / rate, time.monotonic() - t0)
            self.reply(200, {"text": text})
        except Exception as e:  # a bad request must not stop the server
            self.reply(400, {"error": str(e)})

    def reply(self, code, obj):
        out = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


ThreadingHTTPServer(("0.0.0.0", int(sys.argv[2])), Handler).serve_forever()
