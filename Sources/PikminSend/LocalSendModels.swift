import Foundation

struct LocalSendInfo: Codable, Equatable {
    let alias: String
    let version: String
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String
    let port: Int
    let protocolScheme: String
    let download: Bool?

    enum CodingKeys: String, CodingKey {
        case alias
        case version
        case deviceModel
        case deviceType
        case fingerprint
        case port
        case protocolScheme = "protocol"
        case download
    }
}

struct MulticastAnnouncement: Codable {
    let alias: String
    let version: String
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String
    let port: Int
    let protocolScheme: String
    let download: Bool?
    let announce: Bool?

    enum CodingKeys: String, CodingKey {
        case alias
        case version
        case deviceModel
        case deviceType
        case fingerprint
        case port
        case protocolScheme = "protocol"
        case download
        case announce
    }
}

struct RegisterRequest: Codable {
    let alias: String
    let version: String
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String
    let port: Int
    let protocolScheme: String
    let download: Bool?

    enum CodingKeys: String, CodingKey {
        case alias
        case version
        case deviceModel
        case deviceType
        case fingerprint
        case port
        case protocolScheme = "protocol"
        case download
    }
}

struct RegisterResponse: Codable {
    let alias: String
    let version: String?
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String?
    let download: Bool?
}

struct LocalSendFileMetadata: Codable, Equatable {
    let id: String
    let fileName: String
    let size: Int64
    let fileType: String
    let sha256: String?
    let preview: String?
}

struct PrepareUploadRequest: Codable {
    let info: LocalSendInfo
    let files: [String: LocalSendFileMetadata]
}

struct PrepareUploadResponse: Codable {
    let sessionId: String
    let files: [String: String]
}

struct LocalSendPeer: Identifiable, Equatable {
    var id: String { "\(ip):\(port)" }
    let alias: String
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String
    let ip: String
    let port: Int
    let protocolScheme: String
    let isTailscale: Bool
    var lastSeen: Date
}

enum LocalIdentity {
    /// 優先使用客戶端 TLS 憑證的 SHA-256，新版 LocalSend 會在 prepare-upload 驗證兩者一致
    static let fingerprint: String = {
        if let tlsFingerprint = TLSIdentity.shared?.fingerprint {
            return tlsFingerprint
        }
        let key = "PikminSend.Fingerprint"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }()

    private static let customAliasKey = "PikminSend.CustomAlias"

    static var defaultAlias: String {
        let host = Host.current().localizedName ?? "Mac"
        return "\(host) (Pikmin)"
    }

    static var customAlias: String {
        get {
            UserDefaults.standard.string(forKey: customAliasKey) ?? ""
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: customAliasKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: customAliasKey)
            }
        }
    }

    static var alias: String {
        let custom = customAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? defaultAlias : custom
    }

    static func info(port: Int) -> LocalSendInfo {
        LocalSendInfo(
            alias: alias,
            version: "2.0",
            deviceModel: "macOS",
            deviceType: "desktop",
            fingerprint: fingerprint,
            port: port,
            protocolScheme: "http",
            download: false
        )
    }
}
