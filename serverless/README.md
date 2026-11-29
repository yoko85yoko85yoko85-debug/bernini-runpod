# Bernini-R 1.3B for RunPod Serverless

動画編集画面はローカルのStreamlitで開き、生成のみRunPodのキュー型Serverless Endpointで実行します。GPUワーカーの最小数を0にできます。元動画と出力MP4は専用の非公開S3バケットを経由します。動画の音声は保存時にAACでエンコードします。

## DockerイメージとEndpoint

このディレクトリをビルドコンテキストにします。

```bash
docker build -t YOUR_REGISTRY/bernini-serverless:1 ./serverless
docker push YOUR_REGISTRY/bernini-serverless:1
```

RunPod Serverlessでキュー型Endpointを作成し、このイメージを指定します。Active workersを0、Max workersを1から開始し、実行タイムアウトを900秒以上に設定します。元のPodと8188は不要です。最初にRTX A5000相当の24 GBで短い動画を試してください。

Endpointの環境変数に `BERNINI_S3_BUCKET`、`AWS_ACCESS_KEY_ID`、`AWS_SECRET_ACCESS_KEY`、`AWS_DEFAULT_REGION` を設定します。S3互換ストレージでは `BERNINI_S3_ENDPOINT` も設定します。バケットはこのアプリ専用の非公開バケットを使い、入力と出力の接頭辞に必要な読み書き権限のみ付与します。動画を自動削除したい場合はバケットのライフサイクルを設定します。

`BERNINI_MAX_FRAMES` は1ジョブで受け付けるフレーム数で、既定値は101です。実機でのVRAM使用量に合わせて変更できます。

## 編集画面

PC側に同じストレージ環境変数に加え、`RUNPOD_API_KEY` と `RUNPOD_ENDPOINT_ID` を設定します。値はシェルや秘密管理機能で渡します。

```bash
python -m pip install 'streamlit>=1.53,<2' boto3 requests
python -m streamlit run serverless/app.py --server.address 127.0.0.1
```

ブラウザで Streamlit を開き、MP4を選んで服装を入力します。入出力のFPSは自動でそろいます。実行中はタブを開いておくと結果を受け取れます。長いクリップは開始位置と処理時間で区間を指定してください。
