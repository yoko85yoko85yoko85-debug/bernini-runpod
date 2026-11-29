#!/usr/bin/env bash
set -euo pipefail

COMFY=/opt/bernini-comfy/ComfyUI
if [[ ! -f "$COMFY/main.py" ]]; then
    echo "Install the Bernini RunPod environment before installing this app." >&2
    exit 1
fi
APP="$COMFY/custom_nodes/bernini_video_app"
mkdir -p "$APP"

cat > "$APP/__init__.py" <<'BERNINI_APP_FILE'
import asyncio
from pathlib import Path
import re

from aiohttp import web
import cv2
import folder_paths
from server import PromptServer

NODE_CLASS_MAPPINGS = {}


@PromptServer.instance.routes.get("/bernini")
async def page(request):
    return web.FileResponse(Path(__file__).with_name("index.html"))


def inspect_video(path):
    capture = cv2.VideoCapture(str(path))
    try:
        return {
            "fps": capture.get(cv2.CAP_PROP_FPS),
            "frames": int(capture.get(cv2.CAP_PROP_FRAME_COUNT)),
            "width": int(capture.get(cv2.CAP_PROP_FRAME_WIDTH)),
            "height": int(capture.get(cv2.CAP_PROP_FRAME_HEIGHT)),
        }
    finally:
        capture.release()


@PromptServer.instance.routes.get("/bernini/probe")
async def probe(request):
    name = request.query.get("name", "")
    if not re.fullmatch(r"bernini-[0-9a-f-]{36}\.mp4", name):
        raise web.HTTPBadRequest(text="動画ファイル名が無効です。")
    root = Path(folder_paths.get_input_directory()).resolve()
    path = root / name
    if path.is_symlink() or not path.is_file():
        raise web.HTTPNotFound(text="動画が見つかりません。")
    result = await asyncio.to_thread(inspect_video, path)
    if not (0 < result["fps"] <= 240) or min(
        result["frames"], result["width"], result["height"]
    ) < 1:
        raise web.HTTPBadRequest(text="MP4の映像情報を読み取れません。")
    return web.json_response(result)
BERNINI_APP_FILE

cat > "$APP/index.html" <<'BERNINI_APP_FILE'
<!doctype html>
<html lang="ja">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Bernini 動画編集</title>
<style>
:root{color-scheme:dark;font:16px/1.55 system-ui,sans-serif;background:#10121a;color:#f1f2f6}
*{box-sizing:border-box}body{margin:0}main{width:min(1040px,94%);margin:48px auto}
header{display:flex;align-items:baseline;justify-content:space-between;gap:12px;margin-bottom:20px}
h1{font-size:clamp(1.55rem,4vw,2.35rem);margin:0}h2{font-size:1.13rem;margin:0 0 12px}
a{color:#b6a5ff}.layout{display:grid;grid-template-columns:1fr 1fr;gap:16px}
section,form{border:1px solid #34374a;background:#191c28;border-radius:14px;padding:20px;min-width:0}
label{display:grid;gap:5px;margin-bottom:12px;font-weight:600}
input,textarea,select,button{font:inherit;color:inherit;border-radius:8px;padding:8px;border:1px solid #53586f;background:#11141d;min-width:0}
textarea{resize:vertical}button{background:#b6a5ff;color:#18122d;font-weight:750;cursor:pointer}
button:disabled{opacity:.55;cursor:wait}video{width:100%;max-height:420px;background:#090a10;border-radius:8px}
small,p{color:#c4c8d9}p{overflow-wrap:anywhere}.pair{display:grid;grid-template-columns:1fr 1fr;gap:10px}
#status[data-error]{color:#ffaaa5}#download{display:block;margin-top:12px}#download[hidden]{display:none}
@media(max-width:730px){.layout{grid-template-columns:1fr}main{margin:24px auto}}
</style>
</head>
<body>
<main>
<header><h1>Bernini 動画編集</h1><a href="./">ComfyUIを開く</a></header>
<div class="layout">
<form id="form">
<h2>元動画と編集内容</h2>
<label>MP4動画<input id="file" type="file" accept="video/mp4,.mp4" required></label>
<p id="metadata" aria-live="polite">MP4を選択してください。</p>
<label>変更する服装<textarea id="outfit" rows="3" required placeholder="例：黒のワンピース水着"></textarea></label>
<div class="pair">
<label>出力FPS<select id="fps"><option value="source">元動画と同じ</option><option value="16">16 fps</option><option value="20">20 fps</option></select></label>
<label>編集の強さ<input id="strength" type="number" min="0.05" max="1" step="0.05" value="1.0" required></label>
<label>開始位置（秒）<input id="start" type="number" min="0" step="0.01" value="0" required></label>
<label>処理する長さ（秒）<input id="length" type="number" min="0.05" step="0.01" placeholder="末尾まで"></label>
</div>
<button id="generate" disabled>生成する</button>
</form>
<section>
<h2>生成結果</h2>
<p id="status" role="status" aria-live="polite">動画と服装を指定すると生成できます。</p>
<video id="result" controls playsinline hidden></video>
<a id="download" hidden>MP4をダウンロード</a>
</section>
</div>
</main>
<script>
const ui = Object.fromEntries(
  ['form','file','metadata','outfit','fps','strength','start','length','generate','status','result','download']
    .map(id => [id, document.getElementById(id)])
);
const endpoint = path => new URL(path, location.href);
let uploaded;
let processing = false;

async function json(path, options) {
  const response = await fetch(endpoint(path), options);
  const body = await response.text();
  let data;
  try { data = JSON.parse(body); } catch { data = null; }
  if (!response.ok) {
    const validation = Object.values(data?.node_errors ?? {}).flatMap(node => node.errors ?? []);
    const message = validation.map(error => error.details || error.message).join(' / ');
    throw new Error(message || data?.error?.message || (data ? '' : body.slice(0, 200)) || `HTTP ${response.status}`);
  }
  if (!data) throw new Error('ComfyUIからJSON応答を受け取れませんでした。');
  return data;
}

function setStatus(message, error = false) {
  ui.status.textContent = message;
  ui.status.toggleAttribute('data-error', error);
}

ui.file.addEventListener('change', async () => {
  uploaded = null;
  ui.generate.disabled = true;
  const file = ui.file.files[0];
  if (!file) { ui.metadata.textContent = 'MP4を選択してください。'; return; }
  if (!/\.mp4$/i.test(file.name)) { ui.metadata.textContent = 'MP4ファイルを選んでください。'; return; }
  ui.metadata.textContent = '動画をアップロードしています…';
  try {
    const form = new FormData();
    form.append('image', file, `bernini-${crypto.randomUUID()}.mp4`);
    form.append('type', 'input');
    const {name} = await json('./upload/image', {method:'POST', body:form});
    const metadata = await json(`./bernini/probe?${new URLSearchParams({name})}`);
    if (ui.file.files[0] !== file) return;
    uploaded = {name, ...metadata};
    ui.start.value = '0';
    ui.length.value = '';
    ui.metadata.textContent = `${(metadata.frames / metadata.fps).toFixed(2)} 秒 · ${Number(metadata.fps.toFixed(3))} fps · ${metadata.width} × ${metadata.height}`;
    ui.generate.disabled = processing;
  } catch (error) {
    if (ui.file.files[0] === file) ui.metadata.textContent = error.message;
  }
});

function graph(video, fps, skip, count, outfit, denoise) {
  const node = (class_type, inputs) => ({class_type, inputs});
  const ref = (id, output = 0) => [String(id), output];
  const scale = Math.min(1, 768 / Math.max(video.width, video.height),
    432 / Math.min(video.width, video.height));
  const dimension = value => Math.max(16, Math.round(value * scale / 16) * 16);
  const instruction = /[ぁ-んァ-ヶ一-龯]/.test(outfit)
    ? `人物の服装だけを「${outfit}」に変更してください。顔、髪、動き、背景、照明、構図を維持してください。`
    : `Replace only the person's outfit with ${outfit}. Preserve the face, hair, motion, background, lighting, and framing.`;
  return {
    1: node('BerniniRLoadModelNative', {unet_name:'bernini_r_1.3B-bf16.safetensors'}),
    2: node('CLIPLoaderGGUF', {clip_name:'umt5-xxl-encoder-Q5_K_M.gguf', type:'wan'}),
    3: node('VAELoader', {vae_name:'wan_2.1_vae.safetensors'}),
    4: node('VHS_LoadVideo', {video:video.name, force_rate:fps, custom_width:0, custom_height:0,
      frame_load_cap:count, skip_first_frames:skip, select_every_nth:1, format:'Wan'}),
    5: node('ImageScale', {image:ref(4), upscale_method:'lanczos', width:dimension(video.width),
      height:dimension(video.height), crop:'disabled'}),
    6: node('VAEEncode', {pixels:ref(5), vae:ref(3)}),
    7: node('CLIPTextEncode', {clip:ref(2), text:instruction}),
    8: node('CLIPTextEncode', {clip:ref(2), text:'blurry, distorted, deformed, flicker'}),
    9: node('BerniniRSourceStream', {model:ref(1), source_latent:ref(6), source_id:1}),
    10: node('BerniniRGuider', {model:ref(9), positive:ref(7), negative:ref(8), mode:'v2v_apg',
      omega_V:1.25, omega_I:4.5, omega_TI:4, eta:.5, momentum:0, norm_threshold:50}),
    11: node('RandomNoise', {noise_seed:0}),
    12: node('KSamplerSelect', {sampler_name:'euler'}),
    13: node('BasicScheduler', {model:ref(9), scheduler:'simple', steps:20, denoise}),
    14: node('SamplerCustomAdvanced', {noise:ref(11), guider:ref(10), sampler:ref(12),
      sigmas:ref(13), latent_image:ref(6)}),
    15: node('VAEDecode', {samples:ref(14), vae:ref(3)}),
    16: node('VHS_VideoCombine', {images:ref(15), audio:ref(4,2), frame_rate:fps, loop_count:0,
      filename_prefix:'Bernini-app', format:'video/h264-mp4', pix_fmt:'yuv420p', crf:19,
      pingpong:false, save_output:true, trim_to_audio:false, save_metadata:true}),
  };
}

async function waitForResult(id) {
  for (;;) {
    const history = await json(`./history/${encodeURIComponent(id)}`);
    const entry = history[id];
    if (entry) {
      if (entry.status?.status_str === 'error') {
        const event = entry.status.messages?.find(([type]) => type === 'execution_error');
        throw new Error(event?.[1]?.exception_message || 'ComfyUIで生成に失敗しました。');
      }
      const mp4 = entry.outputs?.['16']?.gifs?.find(item => item.filename.endsWith('.mp4'));
      if (mp4) return mp4;
      if (entry.status?.completed) throw new Error('生成結果にMP4が見つかりません。');
    }
    await new Promise(resolve => setTimeout(resolve, 2500));
  }
}

ui.form.addEventListener('submit', async event => {
  event.preventDefault();
  if (!uploaded || processing) return;
  const outfit = ui.outfit.value.trim();
  if (!outfit) { setStatus('変更したい服装を入力してください。', true); return; }
  const fps = ui.fps.value === 'source' ? uploaded.fps : Number(ui.fps.value);
  if (fps < 1 || fps > 60) { setStatus('この素材は16 fpsか20 fpsを選んでください。', true); return; }
  const skip = Math.round(Number(ui.start.value) * fps);
  const available = Math.round(uploaded.frames * fps / uploaded.fps) - skip;
  const requested = ui.length.value ? Math.round(Number(ui.length.value) * fps) : available;
  const count = Math.min(available, requested);
  if (count < 5) { setStatus('処理する区間を5フレーム以上にしてください。', true); return; }
  processing = true;
  ui.generate.disabled = true;
  ui.file.disabled = true;
  ui.result.hidden = ui.download.hidden = true;
  try {
    setStatus(`生成中 · 約 ${(count / fps).toFixed(2)} 秒 · ${Number(fps.toFixed(3))} fps`);
    const queued = await json('./prompt', {method:'POST', headers:{'Content-Type':'application/json'},
      body:JSON.stringify({prompt:graph(uploaded, fps, skip, count, outfit, Number(ui.strength.value))})});
    const result = await waitForResult(queued.prompt_id);
    const query = new URLSearchParams({filename:result.filename, subfolder:result.subfolder || '', type:result.type || 'output'});
    const url = endpoint(`./view?${query}`);
    ui.result.src = url;
    ui.download.href = url;
    ui.download.download = result.filename;
    ui.result.hidden = ui.download.hidden = false;
    setStatus(result.filename.endsWith('-audio.mp4') ? '音声付きMP4を生成しました。'
      : 'MP4を生成しました。元動画の音声を読み込めなかったため、出力は無音です。');
  } catch (error) {
    setStatus(error.message, true);
  } finally {
    processing = false;
    ui.file.disabled = false;
    ui.generate.disabled = false;
  }
});
</script>
</body>
</html>
BERNINI_APP_FILE

installer="$(mktemp)"
trap 'rm -f "$installer"' EXIT
curl -fsSL --retry 3 'https://raw.githubusercontent.com/yoko85yoko85yoko85-debug/bernini-runpod/f32e6b0d5cda9aa079d0b747405110ce6af1fe4b/pod/install.sh' -o "$installer"
bash "$installer"
printf '\nOpen your RunPod ComfyUI URL and append /bernini\n'
