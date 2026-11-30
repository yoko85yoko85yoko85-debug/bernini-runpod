# syntax=docker/dockerfile:1
FROM runpod/worker-comfyui:5.10.0-base-cuda12.8.1

WORKDIR /comfyui
RUN set -e; \
    fetch_node() { git init "custom_nodes/$2"; git -C "custom_nodes/$2" fetch --depth=1 "$1" "$3"; git -C "custom_nodes/$2" checkout --detach FETCH_HEAD; }; \
    fetch_node https://github.com/neuregex/ComfyUI-BerniniR.git BerniniR 1bd2745ad0a5bc0f1e3e17fe12f6dfcdb1a8366a; \
    fetch_node https://github.com/city96/ComfyUI-GGUF.git GGUF 6ea2651e7df66d7585f6ffee804b20e92fb38b8a; \
    fetch_node https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git VideoHelperSuite 775ae691ecbab6a6d09a2c186f95d130cf8a10d3; \
    uv pip install --python /opt/venv/bin/python --no-cache -r custom_nodes/BerniniR/requirements.txt -r custom_nodes/GGUF/requirements.txt -r custom_nodes/VideoHelperSuite/requirements.txt 'transformers>=4.57,<5' 'huggingface-hub>=0.34,<1' runpod boto3 requests opencv-python

RUN python - <<'PY'
from huggingface_hub import hf_hub_download

repo = "neuregex/Bernini-1.3B-ComfyUI"
revision = "a34c3f96f60566e47b8729712ac92a29f87955b1"
for filename, directory in (
    ("bernini_r_1.3B-bf16.safetensors", "models/diffusion_models"),
    ("vae/wan_2.1_vae.safetensors", "models"),
    ("text_encoders/umt5-xxl-encoder-Q5_K_M.gguf", "models"),
):
    hf_hub_download(repo, filename, revision=revision, local_dir=directory)
PY

COPY serverless/worker.py serverless/workflow.json /opt/bernini-serverless/
# Verify the exact serverless interpreter and imports before releasing the image.
RUN /opt/venv/bin/python -c "import sys; sys.path.insert(0, '/opt/bernini-serverless'); import worker; assert callable(worker.handler)"

COPY --chmod=755 <<'SH' /opt/bernini-serverless/start-worker.sh
#!/bin/sh
set -eu
echo "[Bernini] Starting RunPod Python worker."
exec /opt/venv/bin/python -u /opt/bernini-serverless/worker.py
SH

ENTRYPOINT ["/opt/bernini-serverless/start-worker.sh"]

