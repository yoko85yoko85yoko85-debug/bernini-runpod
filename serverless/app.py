import os
import uuid

import boto3
import requests
import streamlit as st

st.set_page_config(page_title="Bernini 動画編集", page_icon="🎬")
st.title("Bernini 動画編集")

required = ("RUNPOD_API_KEY", "RUNPOD_ENDPOINT_ID", "BERNINI_S3_BUCKET")
missing = [name for name in required if not os.getenv(name)]
if missing:
    st.error("環境変数を設定してください: " + ", ".join(missing))
    st.stop()

base = f"https://api.runpod.ai/v2/{os.environ['RUNPOD_ENDPOINT_ID']}"
headers = {"Authorization": f"Bearer {os.environ['RUNPOD_API_KEY']}"}
bucket = os.environ["BERNINI_S3_BUCKET"]
s3 = boto3.client("s3", endpoint_url=os.getenv("BERNINI_S3_ENDPOINT"))

with st.form("edit"):
    source = st.file_uploader("元動画", type=["mp4"], max_upload_size=100)
    outfit = st.text_area("変更する服装", placeholder="例：黒のワンピース水着", max_chars=500)
    col1, col2 = st.columns(2)
    fps = col1.selectbox("出力FPS", ["元動画と同じ", "16", "20"])
    denoise = col2.slider("編集の強さ", 0.05, 1.0, 1.0, 0.05)
    start = col1.number_input("開始位置（秒）", min_value=0.0, step=0.05)
    duration = col2.number_input("処理する長さ（秒、0は末尾まで）", min_value=0.0, step=0.05)
    submitted = st.form_submit_button("生成する")

if submitted:
    if source is None or not outfit.strip():
        st.error("MP4と服装の指示を入力してください。")
    elif st.session_state.get("job_id") and not st.session_state.get("finished"):
        st.warning("実行中の生成が終わるまでお待ちください。")
    else:
        key = f"bernini/input/{uuid.uuid4().hex}.mp4"
        try:
            with st.spinner("MP4をアップロード中…"):
                s3.upload_fileobj(source, bucket, key, ExtraArgs={"ContentType": "video/mp4"})
                response = requests.post(f"{base}/run", headers=headers, timeout=30, json={"input": {
                    "input_key": key, "outfit": outfit, "fps": None if fps == "元動画と同じ" else int(fps),
                    "start": start, "duration": duration, "denoise": denoise,
                }})
                response.raise_for_status()
                st.session_state.job_id = response.json()["id"]
                st.session_state.finished = False
                st.session_state.pop("result", None)
        except Exception as error:
            st.error(f"送信に失敗しました（{type(error).__name__}）。接続と権限を確認してください。")

@st.fragment(run_every="3s")
def show_job():
    job_id = st.session_state.get("job_id")
    if not job_id:
        return
    if not st.session_state.get("finished"):
        try:
            response = requests.get(f"{base}/status/{job_id}", headers=headers, timeout=15)
            response.raise_for_status()
            result = response.json()
        except (requests.RequestException, ValueError):
            st.warning("生成状況を取得できませんでした。再試行しています。")
            return
        status = result["status"]
        if status in {"IN_QUEUE", "IN_PROGRESS"}:
            st.info("GPUの起動待ちです。" if status == "IN_QUEUE" else "動画を生成しています。")
            return
        st.session_state.result = result
        st.session_state.finished = True
    result = st.session_state.result
    output = result.get("output") or {}
    if result["status"] != "COMPLETED" or not output.get("output_key"):
        st.error(result.get("error") or output.get("error") or f"生成が終了しました（{result['status']}）。")
        return
    url = s3.generate_presigned_url(
        "get_object", Params={"Bucket": bucket, "Key": output["output_key"]}, ExpiresIn=3600,
    )
    st.video(url)
    download = s3.generate_presigned_url("get_object", Params={
        "Bucket": bucket, "Key": output["output_key"],
        "ResponseContentDisposition": 'attachment; filename="bernini-edited.mp4"',
    }, ExpiresIn=3600)
    st.link_button("編集したMP4をダウンロード", download)
    if not output.get("has_audio"):
        st.warning("元動画の音声を取得できなかったため、出力は無音です。")

show_job()
