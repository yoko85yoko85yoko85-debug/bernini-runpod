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
VHS="$COMFY/custom_nodes/ComfyUI-VideoHelperSuite"
clone_once https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git "$VHS"

"$PYTHON" -m pip install --no-cache-dir "huggingface_hub>=0.34" \
    -r "$COMFY/requirements.txt" \
    -r "$NODES/ComfyUI-BerniniR/requirements.txt" \
    -r "$NODES/ComfyUI-GGUF/requirements.txt" \
    -r "$VHS/requirements.txt"

export HF_HOME="$ROOT/huggingface"
"$PYTHON" - "$COMFY" <<'PYTHON_CODE'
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

# The VAE and text encoder are shared by the 1.3B and 14B workflows.
for filename in (
    "vae/wan_2.1_vae.safetensors",
    "text_encoders/umt5-xxl-encoder-Q5_K_M.gguf",
):
    print(hf_hub_download(
        "neuregex/Bernini-1.3B-ComfyUI",
        filename,
        revision="a34c3f96f60566e47b8729712ac92a29f87955b1",
        local_dir=comfy / "models",
    ), flush=True)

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
PYTHON_CODE

PORT="${BERNINI_PORT:-8188}"
PID_FILE="$ROOT/comfyui.pid"
LOG_FILE="$ROOT/comfyui.log"
MAIN="$COMFY/main.py"

exec 9>"$ROOT/comfyui-start.lock"
flock 9

if [[ -f "$PID_FILE" ]]; then
    old_pid="$(cat "$PID_FILE")"
    if [[ "$old_pid" =~ ^[1-9][0-9]*$ ]] &&
        grep -Fzxq -- "$MAIN" "/proc/$old_pid/cmdline" 2>/dev/null &&
        [[ "$(readlink "/proc/$old_pid/cwd" || true)" == "$COMFY" ]]; then
        echo "Stopping previous Bernini ComfyUI (PID $old_pid)"
        kill -TERM "$old_pid"
        for attempt in {1..30}; do
            if ! grep -Fzxq -- "$MAIN" "/proc/$old_pid/cmdline" 2>/dev/null; then
                break
            fi
            sleep 1
        done
        if grep -Fzxq -- "$MAIN" "/proc/$old_pid/cmdline" 2>/dev/null; then
            echo "Previous ComfyUI did not stop. See $LOG_FILE" >&2
            exit 1
        fi
    fi
    rm -f "$PID_FILE"
fi

endpoint="$("$PYTHON" - "$PORT" <<'PORT_CHECK'
import errno
import os
from pathlib import Path
import signal
import socket
import sys
import time

port = int(sys.argv[1])
if not 1 <= port <= 65535:
    sys.exit("BERNINI_PORT must be between 1 and 65535.")

listen_host = "0.0.0.0"

def port_is_free():
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind((listen_host, port))
        except OSError as error:
            if error.errno == errno.EADDRINUSE:
                return False
            raise
    return True

def listener_inodes():
    inodes = set()
    for table in (Path("/proc/net/tcp"), Path("/proc/net/tcp6")):
        if not table.exists():
            continue
        for line in table.read_text().splitlines()[1:]:
            fields = line.split()
            if fields[3] == "0A" and int(fields[1].split(":")[1], 16) == port:
                inodes.add(f"socket:[{fields[9]}]")
    return inodes

def listening_processes(inodes):
    owners = {}
    for proc in Path("/proc").iterdir():
        if not proc.name.isdecimal():
            continue
        try:
            descriptors = list((proc / "fd").iterdir())
        except OSError:
            continue
        for fd in descriptors:
            try:
                target = os.readlink(fd)
            except OSError:
                continue
            if target in inodes:
                owners.setdefault(proc, set()).add(target)
    return owners

def is_comfyui(proc):
    try:
        args = (proc / "cmdline").read_bytes().split(b"\0")
        cwd = (proc / "cwd").resolve(strict=True)
    except OSError:
        return False
    for arg in args[1:]:
        path = Path(os.fsdecode(arg))
        if path.name == "main.py":
            folder = (cwd / path).resolve().parent
            if (folder / "folder_paths.py").is_file() and (
                folder / "comfy/model_management.py"
            ).is_file():
                return True
    return False

if port == 8188:
    frontend_owners = listening_processes(listener_inodes())
    proxy_path = b"/opt/comfyui-auth-proxy/auth_proxy.py"
    for proc in frontend_owners:
        try:
            args = (proc / "cmdline").read_bytes().split(b"\0")
            if proxy_path not in args:
                continue
            variables = (proc / "environ").read_bytes().split(b"\0")
        except OSError:
            continue
        upstream = next(
            (item.split(b"=", 1)[1] for item in variables
             if item.startswith(b"COMFYUI_UPSTREAM=")),
            b"127.0.0.1:18188",
        )
        host, separator, raw_port = upstream.rpartition(b":")
        if (not separator or host != b"127.0.0.1" or not raw_port.isdigit()
                or not 1 <= int(raw_port) <= 65535 or int(raw_port) == 8188):
            sys.exit("Unsupported ComfyUI auth proxy upstream. Expected a separate IPv4 loopback port.")
        listen_host, port = "127.0.0.1", int(raw_port)
        print(f"Keeping auth proxy on 8188; using {listen_host}:{port} for ComfyUI.",
              file=sys.stderr, flush=True)
        break

if not port_is_free():
    inodes = listener_inodes()
    owners = listening_processes(inodes)
    if (not owners or set.union(*owners.values()) != inodes
            or not all(map(is_comfyui, owners))):
        sys.exit(f"Port {port} is occupied by an unverified process. No port takeover performed.")
    for proc in owners:
        if not is_comfyui(proc):
            sys.exit(f"Process {proc.name} changed before shutdown.")
        print(f"Stopping ComfyUI on port {port} (PID {proc.name})", file=sys.stderr, flush=True)
        try:
            os.kill(int(proc.name), signal.SIGTERM)
        except ProcessLookupError:
            pass

    deadline = time.monotonic() + 30
    while not port_is_free():
        if time.monotonic() >= deadline:
            sys.exit(f"Port {port} is still in use. Check whether the old ComfyUI is being restarted automatically.")
        time.sleep(0.5)
print(listen_host, port)
PORT_CHECK
)"
read -r LISTEN_HOST PORT <<< "$endpoint"

cd "$COMFY"
nohup "$PYTHON" -u "$MAIN" --listen "$LISTEN_HOST" --port "$PORT" \
    </dev/null >>"$LOG_FILE" 2>&1 9>&- &
comfy_pid=$!
printf '%s\n' "$comfy_pid" >"$PID_FILE"

echo "Waiting for ComfyUI on port $PORT. Log: $LOG_FILE"
for attempt in {1..90}; do
    if ! kill -0 "$comfy_pid" 2>/dev/null; then
        rm -f "$PID_FILE"
        tail -n 35 "$LOG_FILE" >&2
        exit 1
    fi
    if curl -fsS --noproxy '*' --max-time 1 \
        "http://127.0.0.1:$PORT/system_stats" >/dev/null 2>&1; then
        echo "ComfyUI is ready on port $PORT (PID $comfy_pid)"
        exit 0
    fi
    sleep 1
done

echo "ComfyUI did not become ready. Check $LOG_FILE" >&2
exit 1
