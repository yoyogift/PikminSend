import CryptoKit
import Foundation

/// 管理 PikminSend 對外以 HTTPS 連線時使用的自簽客戶端憑證。
///
/// 新版 LocalSend（v2.2，rustls 核心）會：
/// 1. 要求 mTLS 客戶端憑證（CA:FALSE、clientAuth、含 SAN），沒帶憑證會在 TLS 層被斷線；
/// 2. 比對 prepare-upload 內 `info.fingerprint` 是否等於「客戶端憑證 DER 的 SHA-256」，
///    不一致會回 403 `Fingerprint does not match the client certificate`。
/// 因此本機的 fingerprint 必須直接由這張憑證推導。
enum TLSIdentity {
    struct Material {
        let certPath: String
        let keyPath: String
        /// 憑證 DER 的 SHA-256（大寫十六進位，與官方 LocalSend 格式一致）
        let fingerprint: String
    }

    static let shared: Material? = loadOrCreate()

    private static func loadOrCreate() -> Material? {
        let fm = FileManager.default
        let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PikminSend") ?? fm.temporaryDirectory
        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let certPath = baseDir.appendingPathComponent("client_cert_v2.pem").path
        let keyPath = baseDir.appendingPathComponent("client_key_v2.pem").path

        if fm.fileExists(atPath: certPath), fm.fileExists(atPath: keyPath),
           !isExpiringSoon(certPath: certPath),
           let fp = fingerprint(ofPEMAt: certPath) {
            return Material(certPath: certPath, keyPath: keyPath, fingerprint: fp)
        }

        guard generate(certPath: certPath, keyPath: keyPath),
              let fp = fingerprint(ofPEMAt: certPath) else {
            return nil
        }
        PikminLog.write("Generated client TLS cert at \(certPath) (fingerprint=\(fp))")
        return Material(certPath: certPath, keyPath: keyPath, fingerprint: fp)
    }

    static func fingerprint(ofPEMAt path: String) -> String? {
        guard let pem = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let base64 = pem
            .components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let der = Data(base64Encoded: base64), !der.isEmpty else { return nil }
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
    }

    private static func isExpiringSoon(certPath: String) -> Bool {
        // 新憑證有效期 10 年；若檔案修改時間在 300 天內直接跳過 openssl 子行程檢查，加快啟動速度
        if let attrs = try? FileManager.default.attributesOfItem(atPath: certPath),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) < 300 * 86400 {
            return false
        }
        // openssl x509 -checkend：30 天內過期回傳非 0
        return runOpenSSL(["x509", "-checkend", "\(30 * 86400)", "-noout", "-in", certPath]) != 0
    }

    private static func generate(certPath: String, keyPath: String) -> Bool {
        let fm = FileManager.default
        let confFile = fm.temporaryDirectory.appendingPathComponent("pikmin_tls_\(UUID().uuidString).cnf")
        let confContent = """
        [req]
        distinguished_name = req_dn
        x509_extensions = v3_req
        prompt = no

        [req_dn]
        CN = PikminSend

        [v3_req]
        basicConstraints = critical, CA:FALSE
        keyUsage = critical, digitalSignature, keyEncipherment
        extendedKeyUsage = serverAuth, clientAuth
        subjectAltName = DNS:localhost, IP:127.0.0.1
        """
        do {
            try confContent.write(to: confFile, atomically: true, encoding: .utf8)
        } catch {
            PikminLog.write("TLS conf write failed: \(error.localizedDescription)")
            return false
        }
        defer { try? fm.removeItem(at: confFile) }

        let status = runOpenSSL([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
            "-keyout", keyPath,
            "-out", certPath,
            "-days", "3650",
            "-config", confFile.path
        ])
        if status != 0 {
            PikminLog.write("Failed to generate client TLS cert (openssl exit \(status))")
        }
        return status == 0
    }

    @discardableResult
    private static func runOpenSSL(_ args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            PikminLog.write("openssl launch failed: \(error.localizedDescription)")
            return -1
        }
    }
}
