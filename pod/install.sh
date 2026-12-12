#!/usr/bin/env bash
set -euo pipefail

ROOT=/opt/bernini-comfy
COMFY="$ROOT/ComfyUI"
PYTHON="${BERNINI_PYTHON:-python3}"

# ntm LoRA (Civitai 1341017 "wan2.1 1.3b female anatomy" v1.0).
# Set BERNINI_SKIP_NTM=1 to install without the LoRA and its workflow.
NTM_LORA_PATH="$COMFY/models/loras/ntm.safetensors"
NTM_LORA_SIZE=350068192
NTM_LORA_SHA256=fda304a6eaf36f0433d84dd3b3614b1a63a5af81bb6f77c9de0c3775b1f301f7

mkdir -p "$ROOT"
if [[ "$(findmnt -n -o TARGET -T "$ROOT")" != / ]]; then
    echo "Expected container root filesystem at $ROOT" >&2
    exit 1
fi
df -h "$ROOT"
"$PYTHON" -c 'import torch; assert torch.version.cuda, "CUDA-enabled PyTorch is required"'

ntm_lora_ok() {
    [[ -f "$NTM_LORA_PATH" ]] &&
        [[ "$(stat -c%s "$NTM_LORA_PATH")" == "$NTM_LORA_SIZE" ]] &&
        [[ "$(sha256sum "$NTM_LORA_PATH" | awk '{print $1}')" == "$NTM_LORA_SHA256" ]]
}

# The ntm LoRA download needs a Civitai API token. Ask for it up front so a
# missing token fails before the long clone/pip steps. The token is only sent
# to civitai.com and is never printed or written to disk.
if [[ "${BERNINI_SKIP_NTM:-0}" != 1 ]] && ! ntm_lora_ok; then
    if [[ -z "${CIVITAI_TOKEN:-}" && -t 0 ]]; then
        read -rsp "Civitai API token (for the ntm LoRA download): " CIVITAI_TOKEN
        echo
    fi
    CIVITAI_TOKEN="${CIVITAI_TOKEN:-}"
    CIVITAI_TOKEN="${CIVITAI_TOKEN//[[:space:]]/}"
    if [[ -z "$CIVITAI_TOKEN" ]]; then
        echo "CIVITAI_TOKEN is required to download the ntm LoRA." >&2
        echo "Run: CIVITAI_TOKEN=<token> bash $0" >&2
        echo "Or skip the LoRA with: BERNINI_SKIP_NTM=1 bash $0" >&2
        exit 1
    fi
    export CIVITAI_TOKEN
fi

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

if [[ "${BERNINI_SKIP_NTM:-0}" != 1 ]]; then
    if ntm_lora_ok; then
        echo "ntm LoRA already present and verified: $NTM_LORA_PATH"
    else
        mkdir -p "$(dirname "$NTM_LORA_PATH")"
        "$PYTHON" - "$NTM_LORA_PATH" "$NTM_LORA_SIZE" "$NTM_LORA_SHA256" <<'NTM_DOWNLOAD'
import hashlib
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

out = Path(sys.argv[1])
expected_size = int(sys.argv[2])
expected_sha256 = sys.argv[3].lower()
token = os.environ["CIVITAI_TOKEN"].strip()
api_url = "https://civitai.com/api/download/models/1514371?fileId=1414651"
ua = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def signed_url():
    # The token goes only to civitai.com; the redirect target is fetched
    # without it, and the signed URL is never printed.
    req = urllib.request.Request(
        api_url,
        headers={"User-Agent": ua, "Authorization": f"Bearer {token}"},
    )
    try:
        urllib.request.build_opener(NoRedirect()).open(req, timeout=60)
    except urllib.error.HTTPError as error:
        if error.code in (301, 302, 303, 307, 308):
            location = urllib.parse.urljoin(api_url,
                                            error.headers["Location"])
            if urllib.parse.urlparse(location).path.startswith("/login"):
                sys.exit(
                    "Civitai rejected the API token (redirected to login). "
                    "Check the token in Civitai account settings > API Keys, "
                    "create a new one if needed, and re-run."
                )
            return location
        if error.code in (401, 403):
            sys.exit(
                f"Civitai rejected the API token (HTTP {error.code}). "
                "Check the token in Civitai account settings > API Keys, "
                "create a new one if needed, and re-run."
            )
        raise
    raise RuntimeError("Civitai download did not redirect")


def sha256_of(path):
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


for attempt in range(1, 9):
    size = out.stat().st_size if out.exists() else 0
    if size > expected_size:
        out.unlink()
        size = 0
    if size == expected_size:
        if sha256_of(out) == expected_sha256:
            print(f"ntm LoRA verified: {out} ({size} bytes)", flush=True)
            break
        print("ntm LoRA SHA256 mismatch; downloading again", flush=True)
        out.unlink()
        size = 0
    headers = {"User-Agent": ua}
    if size:
        headers["Range"] = f"bytes={size}-"
    req = urllib.request.Request(signed_url(), headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            mode = "ab" if size and resp.status == 206 else "wb"
            with out.open(mode) as handle:
                while True:
                    chunk = resp.read(1024 * 1024)
                    if not chunk:
                        break
                    handle.write(chunk)
    except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
        print(f"ntm LoRA download attempt {attempt} interrupted: {error}",
              flush=True)
    print(f"ntm LoRA: {out.stat().st_size if out.exists() else 0}"
          f"/{expected_size} bytes", flush=True)
else:
    sys.exit("ntm LoRA download did not complete; re-run to resume")

if sha256_of(out) != expected_sha256:
    sys.exit("ntm LoRA SHA256 mismatch after download; re-run to retry")
NTM_DOWNLOAD
    fi
fi

"$PYTHON" -m pip install --no-cache-dir "huggingface_hub>=0.34" \
    -r "$COMFY/requirements.txt" \
    -r "$NODES/ComfyUI-BerniniR/requirements.txt" \
    -r "$NODES/ComfyUI-GGUF/requirements.txt" \
    -r "$VHS/requirements.txt"

export HF_HOME="$ROOT/huggingface"
"$PYTHON" - "$COMFY" <<'PYTHON_CODE'
import copy
import json
import os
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

video = next(node for node in workflow["nodes"] if node["type"] == "BerniniRLoadVideo")
video.update(
    type="VHS_LoadVideo",
    size=[315, 330],
    title="Load MP4 (VideoHelperSuite)",
    properties={"Node name for S&R": "VHS_LoadVideo"},
    widgets_values={
        "video": "source.mp4",
        "force_rate": 16,
        "custom_width": 0,
        "custom_height": 0,
        "frame_load_cap": 13,
        "skip_first_frames": 0,
        "select_every_nth": 1,
        "format": "Wan",
    },
)
video["outputs"][0]["name"] = "IMAGE"

video["widgets_values"]["force_rate"] = 20
audio_link = max(link[0] for link in workflow["links"]) + 1
save = next(node for node in workflow["nodes"] if node["type"] == "SaveAnimatedWEBP")
video["outputs"] = [
    video["outputs"][0],
    {"name": "frame_count", "type": "INT", "links": [], "slot_index": 1},
    {"name": "audio", "type": "AUDIO", "links": [audio_link], "slot_index": 2},
    {"name": "video_info", "type": "VHS_VIDEOINFO", "links": [], "slot_index": 3},
]
save.update(
    type="VHS_VideoCombine",
    title="Save MP4 with Source Audio",
    properties={"Node name for S&R": "VHS_VideoCombine"},
    outputs=[{"name": "Filenames", "type": "VHS_FILENAMES", "links": []}],
    widgets_values={
        "frame_rate": 20,
        "loop_count": 0,
        "filename_prefix": "BerniniR_v2v_1.3B",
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

target = comfy / "user/default/workflows" / "bernini_v2v_1.3B_mp4_audio.json"
target.parent.mkdir(parents=True, exist_ok=True)
if not target.exists():
    target.write_text(json.dumps(workflow, ensure_ascii=False, indent=2) + "\n",
                      encoding="utf-8")
print(f"Workflow: {target}")

if os.environ.get("BERNINI_SKIP_NTM") != "1":
    # Second workflow with the ntm LoRA inserted between the model loader
    # and the source stream, for testing on a fictional adult character.
    ntm = copy.deepcopy(workflow)
    by_id = {node["id"]: node for node in ntm["nodes"]}
    model = next(node for node in ntm["nodes"]
                 if node["type"] == "BerniniRLoadModelNative")
    model_links = [link for link in ntm["links"] if link[1] == model["id"]]
    if len(model_links) != 1:
        sys.exit(f"Expected one model output link, found {len(model_links)}")
    link = model_links[0]
    dest = by_id[link[3]]
    dest_slot = link[4]
    lora_id = max(by_id) + 1
    new_link_id = max(item[0] for item in ntm["links"]) + 1
    # Rewire: model -> LoRA (existing link), LoRA -> destination (new link).
    link[3], link[4] = lora_id, 0
    ntm["links"].append([new_link_id, lora_id, 0, dest["id"],
                         dest_slot, "MODEL"])
    dest["inputs"][dest_slot]["link"] = new_link_id
    ntm["nodes"].append({
        "id": lora_id,
        "type": "LoraLoaderModelOnly",
        "pos": [700, 180],
        "size": [320, 110],
        "flags": {},
        "order": max(node.get("order", 0) for node in ntm["nodes"]) + 1,
        "mode": 0,
        "properties": {"Node name for S&R": "LoraLoaderModelOnly"},
        "title": "LoRA（女性の解剖学 ntm・強さ0.8）",
        "inputs": [{"name": "model", "type": "MODEL", "link": link[0]}],
        "outputs": [{"name": "MODEL", "type": "MODEL", "slot_index": 0,
                     "links": [new_link_id]}],
        "widgets_values": ["ntm.safetensors", 0.8],
        "widgets_values_named": {"lora_name": "ntm.safetensors",
                                 "strength_model": 0.8},
    })
    ntm["last_node_id"] = lora_id
    ntm["last_link_id"] = new_link_id

    positive = (
        "You are a helpful assistant specialized in video editing on "
        "content propagation.\n"
        "NTM, remove all her clothes. The fictional adult woman is "
        "completely nude, bare breasts with visible nipples, bare skin, "
        "no bra, no underwear, no clothing. Keep the same face, same "
        "body, same pose, same motion, same background, same camera."
    )
    negative = (
        "blurry, low quality, distorted, deformed, flicker, clothing, "
        "bra, underwear, flat chest, featureless chest, "
        "smooth chest without nipples"
    )
    for node in ntm["nodes"]:
        if node["type"] != "CLIPTextEncode":
            continue
        text = ""
        values = node.get("widgets_values") or []
        if values and isinstance(values[0], str):
            text = values[0].lower()
        is_negative = any(word in text for word in
                          ("blurry", "low quality", "distorted"))
        new_text = negative if is_negative else positive
        node["widgets_values"] = [new_text]
        node["widgets_values_named"] = {"text": new_text}
        node["title"] = ("ネガティブプロンプト" if is_negative
                         else "プロンプト（NTMトリガー入り）")
    for node in ntm["nodes"]:
        if node["type"] == "VHS_VideoCombine":
            if isinstance(node.get("widgets_values"), dict):
                node["widgets_values"]["filename_prefix"] = \
                    "BerniniR_v2v_1.3B_ntm"

    # Validate every link resolves on both ends before writing.
    by_id = {node["id"]: node for node in ntm["nodes"]}
    for lid, src, sslot, dst, dslot, typ in ntm["links"]:
        assert lid in (by_id[src]["outputs"][sslot].get("links") or []), lid
        assert by_id[dst]["inputs"][dslot].get("link") == lid, lid
        assert by_id[src]["outputs"][sslot]["type"] == typ, lid
        assert by_id[dst]["inputs"][dslot]["type"] == typ, lid

    ntm_target = (comfy / "user/default/workflows"
                  / "bernini_v2v_1.3B_ntm_lora.json")
    if not ntm_target.exists():
        ntm_target.write_text(
            json.dumps(ntm, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8")
    print(f"Workflow (ntm LoRA): {ntm_target}")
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
