//
//  TiledFlipperTestServer.swift
//  TiledFlipperServerCore
//

import Foundation
import GRPCCore
import GRPCHealthService
import GRPCNIOTransportHTTP2
import UnixSignals

/// 手元で動かす TiledFlipper 用の gRPC サーバー。
///
/// 通信は平文の HTTP/2 (h2c)。TLS を張らないので、アプリからは
/// `TiledFlipperEndpoint.local.txt` に `http://127.0.0.1:31415` のような
/// 手元のアドレスを書いて繋ぐ。
///
/// アプリ本体のサービスと同じポートで、標準のヘルスチェック
/// (`grpc.health.v1.Health`) も提供する。状態は次のとおり変わる。
///
/// | タイミング | `""` と `tiledflipper.v1.TileFlipService` |
/// | --- | --- |
/// | 待ち受けを始める前後 (準備中) | `NOT_SERVING` |
/// | 待ち受けアドレスが決まったあと | `SERVING` |
/// | SIGTERM / SIGINT を受けたとき | すぐに `NOT_SERVING` にしてから終了処理へ |
public struct TiledFlipperTestServer: Sendable {

    /// ヘルスチェックで状態を問い合わせられるサービスの完全名。
    ///
    /// `""` (サーバー全体) に加えて、これらの名前で `Check` できる。
    /// これ以外の名前には `NOT_FOUND` が返る。
    public static let healthCheckedServiceNames: [String] = [
        Tiledflipper_V1_TileFlipService.descriptor.fullyQualifiedService
    ]

    /// 待ち受けるホスト。既定はループバックだけ。
    /// 実機から繋ぐときは `0.0.0.0` を渡して LAN へ開ける。
    public var host: String
    /// 待ち受けるポート。0 を渡すと空いているポートが選ばれる。
    public var port: Int
    /// `GetDescriptions` で配るコレクションの一覧。
    public var catalog: ArtworkPackageCatalog
    /// 終了の合図を受けてから、流れている RPC が自然に終わるのを待つ長さ。
    ///
    /// `Flips` のストリームには終端が無く、クライアントが切らない限り終わらない。
    /// この時間を過ぎたら残りを打ち切って終了する。Cloud Run は SIGTERM から
    /// 10 秒で SIGKILL を送るので、それより短くしておく。
    public var shutdownGracePeriod: Duration

    public init(
        host: String = "127.0.0.1",
        port: Int = 31415,
        catalog: ArtworkPackageCatalog = .empty,
        shutdownGracePeriod: Duration = .seconds(5)
    ) {
        self.host = host
        self.port = port
        self.catalog = catalog
        self.shutdownGracePeriod = shutdownGracePeriod
    }

    /// サーバーを起動して、止められる (SIGTERM / SIGINT) まで待ち受け続ける。
    public func run() async throws {
        // シグナルの横取りは、待ち受けを始める前に済ませておく。
        // 後からだと、その隙に届いた SIGTERM で即死してしまう。
        let signals = await UnixSignalsSequence(trapping: .sigterm, .sigint)

        let health = HealthService()
        // 要求に応えられるようになるまでは NOT_SERVING。
        Self.updateHealth(health, to: .notServing)

        let transport = HTTP2ServerTransport.Posix(
            address: .ipv4(host: host, port: port),
            transportSecurity: .plaintext
        )
        let server = GRPCServer(
            transport: transport,
            services: [TileFlipService(catalog: catalog), health]
        )

        // 終了の合図を受けたことを、猶予を数えるタスクへ知らせる。
        let (shutdownStarted, shutdownStartedContinuation) = AsyncStream<Void>.makeStream()
        let gracePeriod = shutdownGracePeriod

        try await withThrowingTaskGroup(of: Void.self) { group in
            // 1. サーバー本体。終了処理を始めたあと、流れていた RPC が全部終われば戻る。
            group.addTask { try await server.serve() }

            // 2. 準備ができたら SERVING にし、そのあとは終了の合図を待つ。
            group.addTask {
                // 実際に決まったアドレス (port 0 を渡したときはここで分かる) を知らせる。
                let address = try await transport.listeningAddress
                // 一覧の読み込みは起動前に済んでいるので、待ち受けが始まれば応えられる。
                Self.updateHealth(health, to: .serving)
                print("TiledFlipperServer listening on \(address)")
                print("Health check: grpc.health.v1.Health (\"\", \(Self.healthCheckedServiceNames.joined(separator: ", ")))")
                // ログをファイルへ流していても、起動したことがすぐ分かるようにする。
                // `stdout` を直接参照すると Linux (Glibc) では並行処理安全性チェックに
                // 引っかかるので、全ストリームを flush する `fflush(nil)` を使う。
                fflush(nil)

                var isShuttingDown = false
                for await signal in signals {
                    // 猶予中にもう一度 Ctrl-C などを受けたら、待たずに打ち切る。
                    if isShuttingDown { return }
                    isShuttingDown = true

                    // 先に NOT_SERVING にして、ヘルスチェックから外れるようにする。
                    Self.updateHealth(health, to: .notServing)
                    print("Received \(signal). Shutting down (grace period: \(gracePeriod)).")
                    fflush(nil)
                    // 新しい接続・RPC を受け付けるのをやめ、流れているものが終わるのを待つ。
                    server.beginGracefulShutdown()
                    shutdownStartedContinuation.yield()
                }
            }

            // 3. 終了処理を始めてから猶予を数え、使い切ったら戻る。
            group.addTask {
                for await _ in shutdownStarted {
                    try await Task.sleep(for: gracePeriod)
                    return
                }
            }

            // どれかが終わったら (流れていた RPC が全部終わった / 猶予を使い切った /
            // 二度目の合図を受けた)、残りを打ち切る。サーバーのタスクがキャンセル
            // されると、残っているストリームもキャンセルされて閉じる。
            try await group.next()
            group.cancelAll()
        }
    }

    /// サーバー全体 (`""`) と、各サービスの状態をまとめて変える。
    ///
    /// このサーバーのサービスは同じプロセスで同じ一覧を見ているので、
    /// サービスごとに状態を分ける理由がない。
    private static func updateHealth(_ health: HealthService, to status: ServingStatus) {
        health.provider.updateStatus(status, forService: "")
        for name in healthCheckedServiceNames {
            health.provider.updateStatus(status, forService: name)
        }
    }
}
