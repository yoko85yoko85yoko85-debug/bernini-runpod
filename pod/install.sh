#!/usr/bin/env bash
set -euo pipefail

ROOT=/opt/bernini-comfy
COMFY="$ROOT/ComfyUI"
PYTHON="${BERNINI_PYTHON:-python3}"

mkdir -p "$ROOT"
if [[ "$(findmnt -n -o TARGET -T "$ROOT")" != / ]]; then
    echo "Expected container root filesystem at $ROOT" >&2
    exit 1
fi
df -h "$ROOT"
"$PYTHON" -c 'import torch; assert torch.version.cuda, "CUDA-enabled PyTorch is required"'

clone_once() {
    if [[ ! -d "$2/.git" ]]; then
        git clone --depth 1 "$1" "$2"
    fi
}

clone_once https://github.com/Comfy-Org/ComfyUI.git "$COMFY"
NODES="$COMFY/custom_nodes"
mkdir -p "$NODES" "$COMFY/input"
clone_once https://github.com/neuregex/ComfyUI-BerniniR.git "$NODES/ComfyUI-BerniniR"
clone_once https://github.com/city96/ComfyUI-GGUF.git "$NODES/ComfyUI-GGUF"

"$PYTHON" -m pip install --no-cache-dir "huggingface_hub>=0.34" \
    -r "$COMFY/requirements.txt" \
    -r "$NODES/ComfyUI-BerniniR/requirements.txt" \
    -r "$NODES/ComfyUI-GGUF/requirements.txt"

export HF_HOME="$ROOT/huggingface"
"$PYTHON" - "$COMFY" <<'PYTHON_CODE'
import json
import sys
from pathlib import Path

from huggingface_hub import hf_hub_download

comfy = Path(sys.argv[1])
repo = "neuregex/Bernini-1.3B-ComfyUI"
renderer = "bernini_r_1.3B-bf16.safetensors"
workflow_name = "bernini_v2v_1.3B.json"

for filename, local_dir in [
    (renderer, comfy / "models/diffusion_models"),
    ("vae/wan_2.1_vae.safetensors", comfy / "models"),
    ("text_encoders/umt5-xxl-encoder-Q5_K_M.gguf", comfy / "models"),
]:
    print(hf_hub_download(repo, filename, local_dir=local_dir), flush=True)

source = hf_hub_download(repo, f"workflows/{workflow_name}", local_dir=comfy)
workflow = json.loads(Path(source).read_text(encoding="utf-8"))
for node in workflow["nodes"]:
    if node["type"] == "BerniniRLoadModelNative":
        node["widgets_values"][0] = renderer

target = comfy / "user/default/workflows" / workflow_name
target.parent.mkdir(parents=True, exist_ok=True)
if not target.exists():
    target.write_text(json.dumps(workflow, ensure_ascii=False, indent=2) + "\n",
                      encoding="utf-8")
print(f"Workflow: {target}")
PYTHON_CODE

printf '\nStart ComfyUI: cd %q && %q main.py --listen 0.0.0.0 --port 8188\n' "$COMFY" "$PYTHON"
