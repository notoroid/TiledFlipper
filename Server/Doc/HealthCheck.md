# gRPC ヘルスチェック (grpc.health.v1.Health)

TiledFlipperServer は、アプリ本体のサービス (`tiledflipper.v1.TileFlipService`) と
**同じサーバー・同じポート**で、gRPC 標準のヘルスチェック・サービス
`grpc.health.v1.Health` を提供する。実装は grpc-swift-extras の
`GRPCHealthService` をそのまま使っている
([TiledFlipperTestServer.swift](../Sources/TiledFlipperServerCore/TiledFlipperTestServer.swift))。

ローカル実行 (`swift run`)、Apple Container (Container Machine)、Cloud Run の
どれで動かしても同じように使える。違うのは待ち受けるポートだけ。

| 動かし方 | ポート |
| --- | --- |
| `swift run TiledFlipperServer` | 31415 (既定) |
| Apple Container (`Tools/run-in-container.sh`) | 31415 |
| Cloud Run (`Containerfile` の `CMD`) | 8080 |

## 問い合わせられる名前

| `Check` の `service` | 応答 |
| --- | --- |
| `""` (空文字) | サーバー全体の状態 |
| `tiledflipper.v1.TileFlipService` | アプリ本体のサービスの状態 |
| 上記以外 | gRPC ステータス `NOT_FOUND` |

状態は `SERVING` か `NOT_SERVING` のどちらかで、`""` とアプリのサービスは
常に同じ状態になる。`Watch` も (ライブラリの実装どおり) 使える。

## 状態の変わり方

| タイミング | 状態 |
| --- | --- |
| 待ち受けを始める前 | 接続できない |
| 待ち受けアドレスが決まる直前まで | `NOT_SERVING` |
| 待ち受けが始まったあと (一覧の読み込みは起動前に済んでいる) | `SERVING` |
| SIGTERM / SIGINT を受けたとき | すぐ `NOT_SERVING` にしてから終了処理を始める |

終了処理では、新しい接続を受け付けるのをやめて、流れている RPC が終わるのを
最大 5 秒待つ。`Flips` のストリームには終端が無いので、5 秒たっても残っていれば
打ち切って終了する (Cloud Run が SIGTERM から 10 秒で SIGKILL するのに合わせた)。
猶予中にもう一度 Ctrl-C を押すと、待たずに終了する。

終了処理を始めると待ち受けが閉じるので、そのあとの `Check` はたいてい
「接続できない」になる。どちらも unhealthy として扱えばよい。

## 確かめ方

追加のインストールが要らない `Tools/tileflip_probe.py` (curl を使う) で確かめられる。
`SERVING` なら終了コード 0、それ以外は 1 で終わる。

```sh
Tools/tileflip_probe.py health
Tools/tileflip_probe.py health --service tiledflipper.v1.TileFlipService
Tools/tileflip_probe.py --host <コンテナの IP> --port 31415 health
```

grpcurl や grpc-health-probe があれば、そちらでもよい。

```sh
grpcurl -plaintext <IP>:31415 grpc.health.v1.Health/Check
grpcurl -plaintext -d '{"service": "tiledflipper.v1.TileFlipService"}' <IP>:31415 grpc.health.v1.Health/Check
grpc-health-probe -addr=<IP>:31415
```

サーバーは reflection を提供していないので、grpcurl で使うときは
`-proto` で health.proto を渡す必要があるかもしれない。

## Cloud Run で使う

Cloud Run の起動プローブ・生存プローブは gRPC ヘルスチェックに対応している。
サービスの YAML (`gcloud run services describe tiledflipper-server --format export`
で取り出せる) のコンテナ定義に、次のように足して `gcloud run services replace` する。

```yaml
startupProbe:
  grpc:
    port: 8080
    service: ""
livenessProbe:
  grpc:
    port: 8080
    service: ""
```

(この設定はまだ Cloud Run で試していない。)
