# TiledFlipper
タイルアニメーションを題材としたサンプルコード

## テストサーバー (Server/)

gRPC のテストサーバー。h2c (TLS なしの HTTP/2) で待ち受ける。

- アプリ本体のサービス: `tiledflipper.v1.TileFlipService`
- ヘルスチェック: `grpc.health.v1.Health` (同じポートで提供)
  - `Check` で問い合わせられるサービス名: `""` (サーバー全体)、`tiledflipper.v1.TileFlipService`
  - 詳しくは [Server/Doc/HealthCheck.md](Server/Doc/HealthCheck.md)
