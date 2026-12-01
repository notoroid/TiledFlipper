#!/bin/bash
#
# TiledFlipperServer を Apple Container (`container` CLI, macOS 26+) の
# 中でビルド・起動し、TiledFlipperEndpoint.local.txt をコンテナの IP に
# 合わせて書き換える。
#
#   Server/Tools/run-in-container.sh
#
# 前提: `container system start` 済みであること (未起動なら自動で起動する)。
# Package.swift / Sources を変えた後は毎回このスクリプトを実行し直せば良い。
#
# swift:6.3 は Apple Container (arm64 ネイティブ仮想化) 上で protoc-tool の
# リンク直後にセグフォルトする不具合を確認しているため (Doc/AppleContainer.md
# 参照)、ローカルビルドは swift:6.2 を使う。Google Cloud Build (cloudbuild.yaml)
# 側は実績のある既定値 (6.3) のまま。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

IMAGE_NAME="tiledflipper-server"
CONTAINER_NAME="tiledflipper-server"
ENDPOINT_FILE="TiledFlipperEndpoint.local.txt"

echo "== container system の起動を確認 =="
container system start >/dev/null

echo "== イメージをビルド =="
container build --build-arg SWIFT_VERSION=6.2 -t "$IMAGE_NAME" -f Server/Containerfile Server

echo "== 既存のコンテナを片付ける =="
container rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

echo "== コンテナを起動 =="
# ボリュームマウントはディレクトリ単位なので Server/ ごとマウントし、
# ArtworkPackages.local.json があれば --catalog で指す。
# ポートはローカル実行 (swift run) と同じ 31415 に揃える。ContainerLauncher の
# gRPC ヘルスチェック (grpc.health.v1.Health/Check) もこのポートを叩く。
# Cloud Run 向けの既定 (Containerfile の CMD) は 8080 のまま。
PORT=31415
RUN_ARGS=(--host 0.0.0.0 --port "$PORT")
if [ -f Server/ArtworkPackages.local.json ]; then
    RUN_ARGS+=(--catalog /data/ArtworkPackages.local.json)
fi

container run -d --name "$CONTAINER_NAME" \
    -v "$REPO_ROOT/Server:/data:ro" \
    "$IMAGE_NAME" "${RUN_ARGS[@]}"

echo "== コンテナの IP を確認 =="
ADDRESS="$(container inspect "$CONTAINER_NAME" | python3 -c '
import json, sys
info = json.load(sys.stdin)[0]
address = info["networks"][0]["address"].split("/")[0]
print(address)
')"

ENDPOINT_URL="http://${ADDRESS}:${PORT}"
echo "TiledFlipperServer: ${ENDPOINT_URL}"
container logs "$CONTAINER_NAME"
echo "ヘルスチェック: Server/Tools/tileflip_probe.py --host ${ADDRESS} --port ${PORT} health"

if [ -f "$ENDPOINT_FILE" ]; then
    printf '# run-in-container.sh が自動更新 (%s)\n%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$ENDPOINT_URL" >"$ENDPOINT_FILE"
    echo "== ${ENDPOINT_FILE} を更新しました。Xcode でアプリを再ビルドしてください =="
else
    echo "== ${ENDPOINT_FILE} が無いので手で作って上の URL を書いてください (${ENDPOINT_FILE}.example を参照) =="
fi
