import io
import os
import queue
import re
import threading
import time
import wave

import httpx
import numpy as np
import sounddevice as sd
from openai import OpenAI
from openwakeword.model import Model as WakeWordModel

# --- Config ---
LLM_BASE_URL = os.environ["LLM_BASE_URL"]
LLM_API_KEY = os.environ.get("LLM_API_KEY", "not-needed")
LLM_MODEL = os.environ.get("LLM_MODEL", "default")

SPEACHES_URL = os.environ.get("SPEACHES_URL", "http://speaches:8000").rstrip("/")
STT_MODEL = os.environ.get("STT_MODEL", "Systran/faster-distil-whisper-small.en")
TTS_MODEL = os.environ.get("TTS_MODEL", "speaches-ai/Kokoro-82M-v1.0-ONNX")
TTS_VOICE = os.environ.get("TTS_VOICE", "af_heart")

WAKE_WORD = os.environ.get("WAKE_WORD", "hey_jarvis")
WAKE_THRESHOLD = float(os.environ.get("WAKE_THRESHOLD", "0.5"))

IN_RATE = 16000
BLOCK_SIZE = 1280  # 80ms frames required by openWakeWord
TTS_RATE = 24000   # Kokoro-82M raw PCM output rate
SILENCE_RMS = 400
SILENCE_SECONDS = 1.2
MAX_RECORD_SECONDS = 15.0

SYSTEM_PROMPT = (
    "You are a concise voice assistant. Answer clearly in plain spoken English. "
    "Avoid markdown formatting, bullet symbols, or code blocks unless explicitly asked."
)

llm_client = OpenAI(base_url=LLM_BASE_URL, api_key=LLM_API_KEY)
http_client = httpx.Client(base_url=SPEACHES_URL, timeout=60.0)


def ensure_speaches_models():
    """Wait for Speaches and pull STT/TTS models if not already cached."""
    for _ in range(30):
        try:
            r = http_client.get("/health")
            if r.status_code == 200:
                break
        except Exception:
            pass
        time.sleep(1)

    for model_id in (STT_MODEL, TTS_MODEL):
        print(f"Ensuring Speaches model: {model_id}")
        resp = http_client.post(f"/v1/models/{model_id}")
        if resp.status_code not in (200, 201):
            print(f"Warning: model pull returned {resp.status_code}: {resp.text}")


def play_chime(freq=880, duration=0.12):
    t = np.linspace(0, duration, int(TTS_RATE * duration), False)
    tone = (0.2 * np.sin(2 * np.pi * freq * t) * 32767).astype(np.int16)
    sd.play(tone, samplerate=TTS_RATE, blocking=True)


def pcm_to_wav_bytes(frames: list[np.ndarray]) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(IN_RATE)
        wf.writeframes(np.concatenate(frames).tobytes())
    return buf.getvalue()


def transcribe(frames: list[np.ndarray]) -> str:
    wav_bytes = pcm_to_wav_bytes(frames)
    resp = http_client.post(
        "/v1/audio/transcriptions",
        files={"file": ("audio.wav", wav_bytes, "audio/wav")},
        data={"model": STT_MODEL},
    )
    resp.raise_for_status()
    return resp.json().get("text", "").strip()


def tts_worker(sentence_queue: queue.Queue):
    """Stream raw PCM from Speaches for each sentence and play immediately."""
    with sd.RawOutputStream(samplerate=TTS_RATE, channels=1, dtype="int16") as out:
        while True:
            sentence = sentence_queue.get()
            if sentence is None:
                sentence_queue.task_done()
                break
            try:
                with http_client.stream(
                    "POST",
                    "/v1/audio/speech",
                    json={
                        "model": TTS_MODEL,
                        "voice": TTS_VOICE,
                        "input": sentence,
                        "response_format": "pcm",
                    },
                ) as resp:
                    resp.raise_for_status()
                    leftover = b""
                    for chunk in resp.iter_bytes(chunk_size=4096):
                        data = leftover + chunk
                        # int16 requires even byte alignment
                        if len(data) % 2:
                            leftover = data[-1:]
                            data = data[:-1]
                        else:
                            leftover = b""
                        if data:
                            out.write(data)
            except Exception as e:
                print(f"TTS error: {e}")
            finally:
                sentence_queue.task_done()


def stream_llm_and_speak(history: list[dict], user_text: str):
    history.append({"role": "user", "content": user_text})
    sentence_queue: queue.Queue = queue.Queue()
    speaker = threading.Thread(target=tts_worker, args=(sentence_queue,), daemon=True)
    speaker.start()

    full_reply = []
    buffer = ""
    in_think = False
    sentence_split = re.compile(r"(?<=[.!?])\s+|\n+")

    stream = llm_client.chat.completions.create(
        model=LLM_MODEL,
        messages=history,
        stream=True,
    )

    for chunk in stream:
        delta = chunk.choices[0].delta.content if chunk.choices else None
        if not delta:
            continue

        # Strip <think>...</think> blocks so reasoning models don't read thoughts aloud
        if "<think>" in delta:
            in_think = True
            delta = delta.split("<think>", 1)[0]
        if "</think>" in delta:
            in_think = False
            delta = delta.split("</think>", 1)[1]
        if in_think or not delta:
            continue

        full_reply.append(delta)
        buffer += delta

        parts = sentence_split.split(buffer)
        if len(parts) > 1:
            for sent in parts[:-1]:
                clean = sent.strip()
                if clean:
                    sentence_queue.put(clean)
            buffer = parts[-1]

    if buffer.strip():
        sentence_queue.put(buffer.strip())

    sentence_queue.put(None)
    sentence_queue.join()
    speaker.join()

    reply_text = "".join(full_reply).strip()
    print(f"Assistant: {reply_text}")
    history.append({"role": "assistant", "content": reply_text})
    # Keep recent context compact
    if len(history) > 13:
        history[:] = [history[0]] + history[-12:]


def record_utterance(audio_q: queue.Queue) -> list[np.ndarray]:
    frames = []
    speech_started = False
    silent_chunks = 0
    max_silent = int(SILENCE_SECONDS / (BLOCK_SIZE / IN_RATE))
    max_chunks = int(MAX_RECORD_SECONDS / (BLOCK_SIZE / IN_RATE))

    for _ in range(max_chunks):
        chunk = audio_q.get()
        frames.append(chunk)
        rms = float(np.sqrt(np.mean(chunk.astype(np.float32) ** 2)))
        if rms > SILENCE_RMS:
            speech_started = True
            silent_chunks = 0
        elif speech_started:
            silent_chunks += 1
            if silent_chunks >= max_silent:
                break
    return frames


def main():
    ensure_speaches_models()
    oww = WakeWordModel(wakeword_models=[WAKE_WORD], inference_framework="onnx")
    history = [{"role": "system", "content": SYSTEM_PROMPT}]
    audio_q: queue.Queue = queue.Queue()
    listening = threading.Event()
    listening.set()

    def mic_callback(indata, frames, time_info, status):
        if listening.is_set():
            audio_q.put(indata[:, 0].copy())

    print(f"Ready. Listening for wake word '{WAKE_WORD}' -> {LLM_BASE_URL} ({LLM_MODEL})")

    with sd.InputStream(
        samplerate=IN_RATE,
        channels=1,
        dtype="int16",
        blocksize=BLOCK_SIZE,
        callback=mic_callback,
    ):
        while True:
            chunk = audio_q.get()
            scores = oww.predict(chunk)
            if scores.get(WAKE_WORD, 0.0) >= WAKE_THRESHOLD:
                print("Wake word detected.")
                play_chime()
                # Flush chime tail before recording
                while not audio_q.empty():
                    audio_q.get_nowait()

                frames = record_utterance(audio_q)
                listening.clear()  # Pause mic while speaking to prevent echo

                try:
                    text = transcribe(frames)
                    print(f"You: {text}")
                    if text:
                        stream_llm_and_speak(history, text)
                except Exception as e:
                    print(f"Pipeline error: {e}")
                finally:
                    oww.reset()
                    while not audio_q.empty():
                        audio_q.get_nowait()
                    listening.set()


if __name__ == "__main__":
    main()