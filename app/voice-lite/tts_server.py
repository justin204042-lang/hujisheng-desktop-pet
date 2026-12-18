# -*- coding: utf-8 -*-
"""蝶祈 / 槲寄生桌宠的本地语音服务：便携 Piper (ONNX) HTTP 服务。

与原 voice-lite\tts_server.py 的 /health、/tts 契约保持一致，适配安装包内的便携运行时：
  * 不依赖 C:\hs、OpenMontage 或系统 Python；espeak-ng 数据由 piper_tts 包自带。
  * 模型目录：--model-dir > 环境变量 TTS_LITE_MODEL_DIR > 本脚本所在目录 > ./models。
  * 运行环境为 app\runtime（Python 3.10 + piper-tts 1.9.2）。
  * Keeps the same HTTP contract as voice-lite/tts_server.py:
      GET  /health and /  -> {"ok": true, "engine": "piper", "sample_rate": 22050}
      POST /tts           -> JSON body {"text": "...", ...GPT-SoVITS fields ignored}
                             returns audio/wav bytes (22050 Hz, 16-bit mono)
    env TTS_LITE_PORT / TTS_LITE_HOST override the default 127.0.0.1:9880.

Run with the bundled interpreter:
    <app>/runtime/python.exe <app>/voice-lite/tts_server.py
"""
import argparse
import io
import json
import os
import re
import sys
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))


def resolve_model_dir(cli_dir):
    candidates = []
    if cli_dir:
        candidates.append(cli_dir)
    env_dir = os.environ.get("TTS_LITE_MODEL_DIR")
    if env_dir:
        candidates.append(env_dir)
    candidates += [
        HERE,
        os.path.join(HERE, "models"),
        os.path.join(HERE, os.pardir, "runtime", "models"),
    ]
    for c in candidates:
        c = os.path.abspath(c)
        if os.path.isfile(os.path.join(c, "model.onnx")) and os.path.isfile(os.path.join(c, "model.onnx.json")):
            return c
    return os.path.abspath(candidates[0]) if candidates else os.path.join(HERE, "models")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default=os.environ.get("TTS_LITE_HOST", "127.0.0.1"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("TTS_LITE_PORT", "9880")))
    ap.add_argument("--model-dir", default=None)
    ap.add_argument("--espeak-dir", default=os.environ.get("TTS_LITE_ESPEAK_DIR"))
    args = ap.parse_args()

    model_dir = resolve_model_dir(args.model_dir)
    model_path = os.path.join(model_dir, "model.onnx")
    config_path = os.path.join(model_dir, "model.onnx.json")
    if not (os.path.isfile(model_path) and os.path.isfile(config_path)):
        print("[tts-lite] ERROR model not found: %s" % model_dir, file=sys.stderr, flush=True)
        sys.exit(2)

    try:
        from piper_tts import PiperVoice  # piper-tts >= 1.9
        from piper_tts.phonemize_espeak import ESPEAK_DATA_DIR
    except Exception:  # pragma: no cover - older piper-tts fallback
        from piper import PiperVoice
        import piper_tts.phonemize_espeak as _pe
        ESPEAK_DATA_DIR = _pe.ESPEAK_DATA_DIR

    espeak_dir = args.espeak_dir or str(ESPEAK_DATA_DIR)
    if os.path.isdir(espeak_dir):
        # Legacy env var (honoured by older piper builds); piper-tts 1.9 also gets the
        # explicit espeak_data_dir= argument below.
        os.environ["ESPEAK_DATA_PATH"] = espeak_dir
    else:
        print("[tts-lite] WARN espeak data not found: %s" % espeak_dir, file=sys.stderr, flush=True)

    print("[tts-lite] loading %s (espeak=%s)" % (model_path, espeak_dir), file=sys.stderr, flush=True)
    _t0 = time.time()
    VOICE = PiperVoice.load(model_path, config_path=config_path, espeak_data_dir=espeak_dir)
    print("[tts-lite] loaded in %.2fs, sample_rate=%d" % (time.time() - _t0, VOICE.config.sample_rate),
          file=sys.stderr, flush=True)

    _lock = threading.Lock()
    _cache = {}

    def clean_text(text):
        """Same cleaning rule as the original voice-lite server (CJK -> space)."""
        text = text or ""
        text = re.sub(r"[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]", " ", text)
        text = re.sub(r"\s+", " ", text).strip()
        return text

    def synth(text):
        key = text
        hit = _cache.get(key)
        if hit is not None:
            return hit
        buf = io.BytesIO()
        with _lock:
            with wave.open(buf, "wb") as w:
                VOICE.synthesize_wav(text, w)
        data = buf.getvalue()
        if len(_cache) > 64:
            _cache.clear()
        _cache[key] = data
        return data

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *a):
            sys.stderr.write("[tts-lite] " + (fmt % a) + "\n")

        def _send(self, code, body, ctype="application/json; charset=utf-8"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_GET(self):
            path = self.path.split("?")[0]
            if path in ("/health", "/"):
                self._send(200, json.dumps({"ok": True, "engine": "piper", "sample_rate": VOICE.config.sample_rate}).encode())
            else:
                self._send(404, b'{"error":"not found"}')

        def do_POST(self):
            path = self.path.split("?")[0]
            if path != "/tts":
                self._send(404, b'{"error":"not found"}')
                return
            try:
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length > 0 else b"{}"
                data = json.loads(raw.decode("utf-8", "ignore") or "{}")
                text = clean_text(str(data.get("text") or ""))
                if not text:
                    self._send(400, b'{"error":"text is empty after cleaning"}')
                    return
                t0 = time.time()
                sys.stderr.write("[tts-lite] text=%r\n" % (text[:160],))
                audio = synth(text)
                cost = time.time() - t0
                try:
                    with wave.open(io.BytesIO(audio), "rb") as r:
                        dur = r.getnframes() / float(r.getframerate())
                except Exception:
                    dur = 0.0
                sys.stderr.write("[tts-lite] %.2fs audio in %.2fs -> %d bytes\n" % (dur, cost, len(audio)))
                self._send(200, audio, "audio/wav")
            except Exception as e:
                sys.stderr.write("[tts-lite] ERROR %r\n" % (e,))
                self._send(500, json.dumps({"error": str(e)[:300]}).encode())

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print("[tts-lite] listening on %s:%d" % (args.host, args.port), file=sys.stderr, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
