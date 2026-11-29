import base64
import binascii
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time

import boto3
import cv2
import requests
import runpod

COMFY = Path("/comfyui")
API = "http://127.0.0.1:8188"
TEMPLATE = Path(__file__).with_name("workflow.json")
MAX_BYTES = 100 * 1024**2
PROCESS = None


def storage():
    return boto3.client("s3", endpoint_url=os.getenv("BERNINI_S3_ENDPOINT"))


def wait_for_comfy():
    global PROCESS
    if PROCESS is None or PROCESS.poll() is not None:
        PROCESS = subprocess.Popen(
            [sys.executable, "main.py", "--listen", "127.0.0.1", "--port", "8188"],
            cwd=COMFY,
        )
    for _ in range(120):
        if PROCESS.poll() is not None:
            raise RuntimeError("ComfyUIの起動に失敗しました。ワーカーログを確認してください。")
        try:
            requests.get(f"{API}/system_stats", timeout=2).raise_for_status()
            return
        except requests.RequestException:
            time.sleep(1)
    raise RuntimeError("ComfyUIの起動がタイムアウトしました。")


def inspect_video(path):
    video = cv2.VideoCapture(str(path))
    try:
        return tuple(video.get(field) for field in (
            cv2.CAP_PROP_FPS, cv2.CAP_PROP_FRAME_COUNT,
            cv2.CAP_PROP_FRAME_WIDTH, cv2.CAP_PROP_FRAME_HEIGHT,
        ))
    finally:
        video.release()


def build_workflow(source, metadata, options, prefix):
    source_fps, frames, width, height = metadata
    if not all(math.isfinite(value) and value > 0 for value in metadata):
        raise ValueError("MP4の映像情報を読み取れません。")
    fps = float(options.get("fps") or source_fps)
    start = float(options.get("start", 0))
    duration = float(options.get("duration") or 0)
    denoise = float(options.get("denoise", 1))
    if not (1 <= fps <= 60 and 0 <= start < frames / source_fps
            and math.isfinite(duration) and duration >= 0 and 0.05 <= denoise <= 1):
        raise ValueError("FPS・開始位置・長さ・編集の強さを確認してください。")
    skip = round(start * fps)
    available = round(frames * fps / source_fps) - skip
    count = min(available, round(duration * fps)) if duration else available
    limit = int(os.getenv("BERNINI_MAX_FRAMES", "101"))
    if not 5 <= count <= limit:
        raise ValueError(f"処理範囲を5〜{limit}フレームに調整してください。")
    outfit = str(options.get("outfit", "")).strip()
    if not outfit or len(outfit) > 500:
        raise ValueError("変更する服装を1〜500文字で入力してください。")
    graph = json.loads(TEMPLATE.read_text(encoding="utf-8"))
    graph["4"]["inputs"].update(video=source, force_rate=fps, skip_first_frames=skip, frame_load_cap=count)
    scale = min(1, 768 / max(width, height), 432 / min(width, height))
    graph["5"]["inputs"].update(width=max(16, round(width * scale / 16) * 16),
                                 height=max(16, round(height * scale / 16) * 16))
    graph["7"]["inputs"]["text"] = (
        f"Replace only the person's outfit with: {outfit}. "
        "Preserve the face, hair, motion, background, lighting, and framing."
    )
    graph["13"]["inputs"]["denoise"] = denoise
    graph["16"]["inputs"].update(frame_rate=fps, filename_prefix=prefix)
    return graph


def generate(graph):
    response = requests.post(f"{API}/prompt", json={"prompt": graph}, timeout=30)
    result = response.json()
    if not response.ok:
        raise RuntimeError(f"ComfyUI rejected the workflow: {result}")
    prompt_id = result["prompt_id"]
    deadline = time.monotonic() + 780
    while time.monotonic() < deadline:
        response = requests.get(f"{API}/history/{prompt_id}", timeout=10)
        response.raise_for_status()
        job = response.json().get(prompt_id)
        if job:
            status = job["status"]
            if status["status_str"] == "error":
                message = next((data.get("exception_message") for kind, data in status.get("messages", [])
                                if kind == "execution_error"), None)
                raise RuntimeError(message or "ComfyUIの生成に失敗しました。")
            videos = job["outputs"].get("16", {}).get("gifs", [])
            if videos:
                return next((item for item in videos if item["filename"].endswith("-audio.mp4")), videos[0])
            if status.get("completed"):
                raise RuntimeError("生成結果にMP4がありません。")
        time.sleep(2)
    raise RuntimeError("生成がタイムアウトしました。")


def handler(job):
    options = job["input"]
    if "video_base64" in options:
        return inline_video(options)
    key = options.get("input_key", "")
    if not isinstance(key, str) or not re.fullmatch(r"bernini/input/[0-9a-f]{32}\.mp4", key):
        raise ValueError("入力には専用S3バケット内のMP4キーを指定してください。")
    token = Path(key).stem
    prefix = f"bernini-{token}"
    path = COMFY / "input" / f"{prefix}.mp4"
    output_dir = COMFY / "output"
    bucket = os.environ["BERNINI_S3_BUCKET"]
    s3 = storage()
    if s3.head_object(Bucket=bucket, Key=key)["ContentLength"] > MAX_BYTES:
        raise ValueError("入力MP4は100 MiBまでです。")
    path.parent.mkdir(exist_ok=True)
    try:
        s3.download_file(bucket, key, str(path))
        graph = build_workflow(path.name, inspect_video(path), options, prefix)
        wait_for_comfy()
        result = generate(graph)
        output = (output_dir / result.get("subfolder", "") / result["filename"]).resolve()
        if output.parent != output_dir.resolve() or not output.name.startswith(prefix + "_"):
            raise RuntimeError("出力ファイル名を確認できませんでした。")
        output_key = f"bernini/output/{token}.mp4"
        s3.upload_file(str(output), bucket, output_key, ExtraArgs={"ContentType": "video/mp4"})
        return {"output_key": output_key, "has_audio": output.name.endswith("-audio.mp4")}
    finally:
        path.unlink(missing_ok=True)
        for item in output_dir.glob(f"{prefix}_*"):
            if item.is_file():
                item.unlink()


INLINE_LIMIT = 7 * 1024**2


def inline_video(options):
    import uuid

    encoded = options["video_base64"]
    if not isinstance(encoded, str) or len(encoded) > 4 * ((INLINE_LIMIT + 2) // 3):
        raise ValueError("MP4は7 MiBまでです。")
    try:
        data = base64.b64decode(encoded, validate=True)
    except binascii.Error as error:
        raise ValueError("MP4のデータが無効です。") from error
    if not data or len(data) > INLINE_LIMIT:
        raise ValueError("MP4は7 MiBまでです。")
    prefix = f"bernini-{uuid.uuid4().hex}"
    path = COMFY / "input" / f"{prefix}.mp4"
    output_dir = COMFY / "output"
    path.parent.mkdir(exist_ok=True)
    try:
        path.write_bytes(data)
        graph = build_workflow(path.name, inspect_video(path), options, prefix)
        wait_for_comfy()
        result = generate(graph)
        output = (output_dir / result.get("subfolder", "") / result["filename"]).resolve()
        if output.parent != output_dir.resolve() or not output.name.startswith(prefix + "_"):
            raise RuntimeError("出力ファイル名を確認できませんでした。")
        if output.stat().st_size > INLINE_LIMIT:
            raise ValueError("生成結果が7 MiBを超えました。処理区間を短くしてください。")
        return {
            "video_base64": base64.b64encode(output.read_bytes()).decode("ascii"),
            "has_audio": output.name.endswith("-audio.mp4"),
        }
    finally:
        path.unlink(missing_ok=True)
        for item in output_dir.glob(f"{prefix}_*"):
            if item.is_file():
                item.unlink()


if __name__ == "__main__":
    runpod.serverless.start({"handler": handler})
