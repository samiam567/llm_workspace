FROM python:3.11-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    libportaudio2 \
    libasound2-plugins \
    pulseaudio-utils \
    && rm -rf /var/lib/apt/lists/*

# Route ALSA through PulseAudio so sounddevice picks up the mounted Pulse socket
RUN printf "pcm.!default pulse\nctl.!default pulse\n" > /etc/asound.conf

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Pre-download openWakeWord ONNX models into the image
RUN python -c "import openwakeword.utils; openwakeword.utils.download_models()"

COPY app.py .
CMD ["python", "-u", "app.py"]