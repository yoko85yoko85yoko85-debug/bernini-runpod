#!/usr/bin/env bash
set -euo pipefail

COMFY="${BERNINI_COMFY_DIR:-/opt/bernini-comfy/ComfyUI}"
PYTHON="${BERNINI_PYTHON:-python3}"

if [[ ! -f "$COMFY/main.py" ]]; then
    echo "Bernini ComfyUI was not found at $COMFY. Install the 1.3B Pod environment first." >&2
    exit 1
fi

for node in ComfyUI-BerniniR ComfyUI-GGUF ComfyUI-VideoHelperSuite; do
    if [[ ! -f "$COMFY/custom_nodes/$node/__init__.py" ]]; then
        echo "Required custom node is missing: $node" >&2
        exit 1
    fi
done

df -h "$COMFY"
"$PYTHON" - "$COMFY" <<'PY'
import json
from pathlib import Path
import sys
import urllib.request

from huggingface_hub import hf_hub_download

comfy = Path(sys.argv[1])
source = (
    "https://raw.githubusercontent.com/neuregex/ComfyUI-BerniniR/"
    "1bd2745ad0a5bc0f1e3e17fe12f6dfcdb1a8366a/"
    "workflows/ui/bernini_v2v_gguf_dual.json"
)
with urllib.request.urlopen(source, timeout=30) as response:
    workflow = json.load(response)

nodes = {node["type"]: node for node in workflow["nodes"]}
video = nodes["BerniniRLoadVideo"]
save = nodes["BerniniRSaveVideo"]
audio_link = max(link[0] for link in workflow["links"]) + 1

video.update(
    type="VHS_LoadVideo",
    title="Load MP4 (VideoHelperSuite)",
    size=[330, 330],
    properties={"Node name for S&R": "VHS_LoadVideo"},
    widgets_values={
        "video": "source.mp4",
        "force_rate": 20,
        "custom_width": 0,
        "custom_height": 0,
        "frame_load_cap": 13,
        "skip_first_frames": 0,
        "select_every_nth": 1,
        "format": "Wan",
    },
)
video["outputs"][0]["name"] = "IMAGE"
video["outputs"].extend([
    {"name": "frame_count", "type": "INT", "links": [], "slot_index": 1},
    {"name": "audio", "type": "AUDIO", "links": [audio_link], "slot_index": 2},
    {"name": "video_info", "type": "VHS_VIDEOINFO", "links": [], "slot_index": 3},
])

save.update(
    type="VHS_VideoCombine",
    title="Save MP4 with Source Audio",
    properties={"Node name for S&R": "VHS_VideoCombine"},
    outputs=[{"name": "Filenames", "type": "VHS_FILENAMES", "links": []}],
    widgets_values={
        "frame_rate": 20,
        "loop_count": 0,
        "filename_prefix": "BerniniR_14B_Q4",
        "format": "video/h264-mp4",
        "pix_fmt": "yuv420p",
        "crf": 19,
        "save_metadata": True,
        "trim_to_audio": False,
        "pingpong": False,
        "save_output": True,
    },
)
save["inputs"].append({"name": "audio", "type": "AUDIO", "link": audio_link})
workflow["links"].append([audio_link, video["id"], 2, save["id"], 1, "AUDIO"])
workflow["last_link_id"] = audio_link
nodes["ImageScale"]["widgets_values"][1:3] = [768, 432]

model_dir = comfy / "models/unet"
for noise in ("high", "low"):
    filename = f"bernini_r_{noise}_noise_14B-Q4_K_M.gguf"
    print(hf_hub_download(
        "neuregex/Bernini-R-GGUF",
        filename,
        revision="8344f64a3a95447f00f297c0c0b7e2ec5922a07c",
        local_dir=model_dir,
    ), flush=True)

destination = comfy / "user/default/workflows/bernini_v2v_14B_Q4_K_M_mp4_audio.json"
destination.parent.mkdir(parents=True, exist_ok=True)
if not destination.exists():
    temporary = destination.with_suffix(".tmp")
    temporary.write_text(json.dumps(workflow, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temporary.replace(destination)
print(f"Workflow: {destination}")
PY

echo "Reload ComfyUI and open bernini_v2v_14B_Q4_K_M_mp4_audio.json."
