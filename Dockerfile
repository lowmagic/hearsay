FROM python:3.12-slim-trixie AS app

# Install from a throwaway copy: source files keep the host clone's modes
# (root-only under a 077 umask), which the non-root runtime user can't read.
COPY pyproject.toml /src/
COPY hearsay /src/hearsay
RUN pip install --no-cache-dir /src && rm -rf /src
# A fixed uid, so the volume mounts can be owned by it (infra runs the service
# as 3101:3101).
RUN groupadd --system --gid 3101 hearsay \
    && useradd --system --uid 3101 --gid hearsay --no-create-home hearsay

# Reprocessing: adds torch (CPU) and the speaker model, pinned to a commit and
# baked in so runs are offline and repeatable, ffmpeg to decode imports, and
# libopus to decode the recorder's audio (hearsay/capture.py).
FROM app AS worker
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg libopus0 && rm -rf /var/lib/apt/lists/*
COPY pyproject.toml /src/
COPY hearsay /src/hearsay
RUN pip install --no-cache-dir torch==2.14.0 torchaudio==2.11.0 --index-url https://download.pytorch.org/whl/cpu \
    && pip install --no-cache-dir "/src[speakers]" && rm -rf /src
# One load at build time: speechbrain adds files (symlinks) to the model dir on
# first load, which the non-root runtime user can't write.
RUN python -c "from huggingface_hub import snapshot_download; snapshot_download('speechbrain/spkrec-ecapa-voxceleb', revision='0f99f2d0ebe89ac095bcc5903c4dd8f72b367286', local_dir='/models/ecapa')" \
    && HF_HUB_OFFLINE=1 python -c "from pathlib import Path; from hearsay.speakers import load_model; load_model(Path('/models/ecapa'))" \
    && chmod -R a+rX /models
# The tone-of-voice model (hearsay/affect.py), weights only, pinned the same way.
RUN python -c "from huggingface_hub import snapshot_download; snapshot_download('audeering/wav2vec2-large-robust-12-ft-emotion-msp-dim', revision='6eba34a2485ea31cb03600241787c3a5edab8626', local_dir='/models/affect', allow_patterns=['*.json', '*.safetensors'])" \
    && HF_HUB_OFFLINE=1 python -c "from pathlib import Path; from hearsay.affect import load_model; load_model(Path('/models/affect'))" \
    && chmod -R a+rX /models
# The AudioSet tagger that scores songs (hearsay/music.py), the same way.
RUN python -c "from huggingface_hub import snapshot_download; snapshot_download('MIT/ast-finetuned-audioset-16-16-0.442', revision='bf4d03f36ce5904b0daf96023cef4c82b1fe3d26', local_dir='/models/music', allow_patterns=['*.json', '*.safetensors'])" \
    && HF_HUB_OFFLINE=1 python -c "from pathlib import Path; from hearsay.music import load_model; load_model(Path('/models/music'))" \
    && chmod -R a+rX /models
ENV HEARSAY_MODEL_DIR=/models/ecapa HEARSAY_AFFECT_MODEL_DIR=/models/affect HEARSAY_MUSIC_MODEL_DIR=/models/music \
    HF_HUB_OFFLINE=1
# Last in the stage, so a new commit doesn't rebuild the layers above.
ARG HEARSAY_COMMIT=unknown
ENV HEARSAY_COMMIT=$HEARSAY_COMMIT
USER hearsay

# The test suite, for running on the NAS where real captures are mounted.
FROM worker AS test
# The dev extra installs into system site-packages, which needs root.
USER root
COPY pyproject.toml /src/
COPY hearsay /src/hearsay
RUN pip install --no-cache-dir "/src[dev]" && rm -rf /src
COPY tests /tests
RUN chmod -R a+rX /tests
ENV PYTHONDONTWRITEBYTECODE=1
USER hearsay

# Last stage: what a plain `build` produces. The portal runs the same image
# with its own command (install/compose.yaml).
FROM app AS receiver
EXPOSE 8000
USER hearsay
CMD ["uvicorn", "--factory", "hearsay.receiver:capture_app_from_env", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
