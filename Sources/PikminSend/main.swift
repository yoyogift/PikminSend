import AppKit

// 命令列自我測試模式（不啟動桌寵 UI）：
//   PikminSend --send-test https://192.168.1.20:53317 檔案1 資料夾2 ...
//   PikminSend --send-test https://192.168.1.20:53317 --text "哈囉"
// 結果同時輸出到終端機與 /tmp/pikminsend.log，方便排查 TLS / HTTP 錯誤。
let cliArgs = CommandLine.arguments
if cliArgs.count >= 3, cliArgs[1] == "--send-test", let target = URLComponents(string: cliArgs[2]),
   let host = target.host {
    let scheme = target.scheme ?? "https"
    let port = target.port ?? 53317
    let rest = Array(cliArgs.dropFirst(3))
    let payload: BasketPayload
    if rest.first == "--text" {
        payload = .text(rest.dropFirst().joined(separator: " "), isClipboard: false)
    } else {
        payload = .files(rest.map { URL(fileURLWithPath: $0) })
    }
    let peer = LocalSendPeer(
        alias: host, deviceModel: nil, deviceType: nil, fingerprint: host,
        ip: host, port: port, protocolScheme: scheme, isTailscale: host.hasPrefix("100."), lastSeen: Date()
    )
    print("fingerprint: \(LocalIdentity.fingerprint)")
    print("sending \(payload.summary) -> \(scheme)://\(host):\(port)")
    Task.detached {
        do {
            try await LocalSendClient.shared.send(payload: payload, to: peer, localPort: 53318) { note in
                print("  · \(note)")
            }
            print("✅ 傳送成功")
            PikminLog.flush()
            fflush(stdout)
            exit(0)
        } catch {
            print("❌ 傳送失敗：\(error.localizedDescription)")
            PikminLog.flush()
            fflush(stdout)
            exit(1)
        }
    }
    dispatchMain()
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
