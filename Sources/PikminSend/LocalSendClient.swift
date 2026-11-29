import CryptoKit
import Foundation
import UniformTypeIdentifiers

enum PikminLog {
    private static let logURL = URL(fileURLWithPath: "/tmp/pikminsend.log")
    private static let queue = DispatchQueue(label: "com.kokoa.PikminSend.log")

    static func write(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        queue.async {
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: logURL.path),
                   let handle = try? FileHandle(forWritingTo: logURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                } else {
                    try? data.write(to: logURL)
                }
            }
        }
    }

    /// 等待尚未寫出的日誌（命令列模式結束前呼叫）
    static func flush() {
        queue.sync {}
    }
}

enum LocalSendTransferError: LocalizedError {
    case emptyPayload
    case zipFailed(String)
    case unreachablePeer(String)
    case invalidResponse
    case rejectedByPeer(Int, String)
    case missingFileToken
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .emptyPayload:
            return "籃子裡沒有內容"
        case .zipFailed(let name):
            return "資料夾「\(name)」壓縮失敗"
        case .unreachablePeer(let alias):
            return "無法連線到 \(alias)，請確認對方已開啟 LocalSend 並在同一網路"
        case .invalidResponse:
            return "對方回應格式錯誤或網址無效"
        case .rejectedByPeer(let code, let detail):
            switch code {
            case 403 where detail.isEmpty:
                return "對方拒絕了這次傳送"
            case 409:
                return "對方正在進行另一筆傳輸，請稍後再試"
            case 429:
                return "傳送請求過於頻繁，請稍後再試"
            default:
                if detail.isEmpty {
                    return "對方拒絕或無法接收 (HTTP \(code))"
                }
                return "對方拒絕或無法接收 (HTTP \(code)): \(detail)"
            }
        case .missingFileToken:
            return "對方沒有接受任何檔案"
        case .networkError(let msg):
            return msg
        }
    }
}

final class LocalSendClient: @unchecked Sendable {
    static let shared = LocalSendClient()

    private init() {}

    /// 一個待上傳項目：資料夾已壓縮成 zip、文字已寫入暫存檔，統一以檔案串流上傳
    private struct UploadItem {
        let id: String
        let fileURL: URL
        let metadata: LocalSendFileMetadata
    }

    private func formattedHost(_ ip: String) -> String {
        ip.contains(":") && !ip.hasPrefix("[") ? "[\(ip)]" : ip
    }

    func register(
        ip: String,
        port: Int,
        scheme: String,
        localPort: Int,
        connectTimeout: Int = 2,
        maxTime: Int = 4,
        logFailures: Bool = true
    ) async -> RegisterResponse? {
        let info = LocalIdentity.info(port: localPort)
        let reqBody = RegisterRequest(
            alias: info.alias,
            version: info.version,
            deviceModel: info.deviceModel,
            deviceType: info.deviceType,
            fingerprint: info.fingerprint,
            port: info.port,
            protocolScheme: info.protocolScheme,
            download: false
        )
        guard let bodyData = try? JSONEncoder().encode(reqBody) else { return nil }

        let urlString = "\(scheme)://\(formattedHost(ip)):\(port)/api/localsend/v2/register"
        do {
            let (status, data) = try await performCurlRequest(
                urlString: urlString,
                method: "POST",
                contentType: "application/json",
                body: .data(bodyData),
                connectTimeout: connectTimeout,
                maxTime: maxTime
            )
            guard (200..<300).contains(status) else {
                if logFailures { PikminLog.write("register HTTP \(status) (\(urlString))") }
                return nil
            }
            return try JSONDecoder().decode(RegisterResponse.self, from: data)
        } catch {
            if logFailures { PikminLog.write("register failed (\(urlString)): \(error.localizedDescription)") }
            return nil
        }
    }

    func send(
        payload: BasketPayload,
        to peer: LocalSendPeer,
        localPort: Int,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pikmin_send_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let items = try await buildUploadItems(payload: payload, workDir: workDir, progress: progress)
        guard !items.isEmpty else { throw LocalSendTransferError.emptyPayload }

        let reachable = await register(ip: peer.ip, port: peer.port, scheme: peer.protocolScheme, localPort: localPort) != nil
        if !reachable {
            PikminLog.write("peer unreachable before prepare-upload: \(peer.protocolScheme)://\(peer.ip):\(peer.port)")
            throw LocalSendTransferError.unreachablePeer(peer.alias)
        }

        let baseURL = "\(peer.protocolScheme)://\(formattedHost(peer.ip)):\(peer.port)"
        let prepareURL = "\(baseURL)/api/localsend/v2/prepare-upload"
        let names = items.map(\.metadata.fileName).joined(separator: ", ")
        PikminLog.write("prepare-upload -> \(prepareURL) (alias=\(peer.alias), files=[\(names)], fingerprint=\(LocalIdentity.fingerprint))")
        progress("正在等待 \(peer.alias) 確認接收…")

        var filesMap: [String: LocalSendFileMetadata] = [:]
        for item in items { filesMap[item.id] = item.metadata }
        let prepareReq = PrepareUploadRequest(info: LocalIdentity.info(port: localPort), files: filesMap)
        let prepareBody = try JSONEncoder().encode(prepareReq)

        // 對方需手動按下接受，官方 LocalSend 會等待使用者回應，所以給較長的逾時
        let (prepareStatus, prepareData) = try await performCurlRequest(
            urlString: prepareURL,
            method: "POST",
            contentType: "application/json",
            body: .data(prepareBody),
            connectTimeout: 4,
            maxTime: 120
        )

        PikminLog.write("prepare-upload response: HTTP \(prepareStatus)")

        if prepareStatus == 204 {
            // 純文字訊息：對方已直接透過 preview 顯示，不需上傳
            return
        }

        guard prepareStatus == 200 else {
            let bodySnippet = Self.extractMessage(from: prepareData)
            PikminLog.write("prepare-upload rejected (\(prepareStatus)): \(bodySnippet)")
            throw LocalSendTransferError.rejectedByPeer(prepareStatus, bodySnippet)
        }

        let prepared = try JSONDecoder().decode(PrepareUploadResponse.self, from: prepareData)
        // 對方可能只勾選部分檔案，只上傳有拿到 token 的項目
        let accepted = items.filter { prepared.files[$0.id] != nil }
        guard !accepted.isEmpty else { throw LocalSendTransferError.missingFileToken }

        do {
            for (index, item) in accepted.enumerated() {
                guard let token = prepared.files[item.id] else { continue }
                if accepted.count > 1 {
                    progress("上傳中 (\(index + 1)/\(accepted.count))：\(item.metadata.fileName)")
                } else {
                    progress("上傳中：\(item.metadata.fileName)")
                }

                var components = URLComponents(string: "\(baseURL)/api/localsend/v2/upload")
                components?.queryItems = [
                    URLQueryItem(name: "sessionId", value: prepared.sessionId),
                    URLQueryItem(name: "fileId", value: item.id),
                    URLQueryItem(name: "token", value: token)
                ]
                guard let uploadURL = components?.url?.absoluteString else {
                    throw LocalSendTransferError.invalidResponse
                }

                // 依檔案大小放寬逾時（最低 5 分鐘，約以 1 MB/s 估算上限）
                let maxTime = max(300, Int(item.metadata.size / 1_000_000) + 120)
                let (uploadStatus, uploadData) = try await performCurlRequest(
                    urlString: uploadURL,
                    method: "POST",
                    contentType: "application/octet-stream",
                    body: .file(item.fileURL),
                    connectTimeout: 5,
                    maxTime: maxTime
                )

                guard (200..<300).contains(uploadStatus) else {
                    let bodySnippet = Self.extractMessage(from: uploadData)
                    PikminLog.write("upload rejected (\(uploadStatus)) file=\(item.metadata.fileName): \(bodySnippet)")
                    throw LocalSendTransferError.rejectedByPeer(uploadStatus, bodySnippet)
                }
                PikminLog.write("upload ok -> \(peer.alias): \(item.metadata.fileName) (\(item.metadata.size) bytes)")
            }
        } catch {
            await cancelSession(baseURL: baseURL, sessionId: prepared.sessionId)
            throw error
        }
        PikminLog.write("upload completed -> \(peer.alias) (\(accepted.count) file(s))")
    }

    private func cancelSession(baseURL: String, sessionId: String) async {
        var components = URLComponents(string: "\(baseURL)/api/localsend/v2/cancel")
        components?.queryItems = [URLQueryItem(name: "sessionId", value: sessionId)]
        guard let url = components?.url?.absoluteString else { return }
        _ = try? await performCurlRequest(
            urlString: url, method: "POST", contentType: "application/json",
            body: .data(Data()), connectTimeout: 2, maxTime: 4
        )
    }

    private static func extractMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = obj["message"] as? String {
            return message
        }
        return String(data: data.prefix(300), encoding: .utf8) ?? ""
    }

    // MARK: - 打包待傳項目（多檔案、資料夾自動壓縮 zip、文字）

    private func buildUploadItems(
        payload: BasketPayload,
        workDir: URL,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> [UploadItem] {
        switch payload {
        case .empty:
            throw LocalSendTransferError.emptyPayload

        case .text(let text, let isClipboard):
            let data = Data(text.utf8)
            let url = workDir.appendingPathComponent("text.txt")
            try data.write(to: url)
            let id = UUID().uuidString
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return [UploadItem(
                id: id,
                fileURL: url,
                metadata: LocalSendFileMetadata(
                    id: id,
                    fileName: isClipboard ? "clipboard.txt" : "message.txt",
                    size: Int64(data.count),
                    fileType: "text/plain",
                    sha256: hash,
                    preview: text
                )
            )]

        case .files(let urls):
            var items: [UploadItem] = []
            var usedNames: Set<String> = []
            for source in urls {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir) else { continue }

                let fileURL: URL
                var fileName: String
                if isDir.boolValue {
                    progress("正在壓縮資料夾「\(source.lastPathComponent)」…")
                    fileURL = try await Self.zipFolder(source, into: workDir)
                    fileName = source.lastPathComponent + ".zip"
                } else {
                    fileURL = source
                    fileName = source.lastPathComponent
                }
                fileName = Self.uniqueName(fileName, used: &usedNames)

                let (size, hash) = try await Self.sizeAndHash(of: fileURL)
                let id = UUID().uuidString
                items.append(UploadItem(
                    id: id,
                    fileURL: fileURL,
                    metadata: LocalSendFileMetadata(
                        id: id,
                        fileName: fileName,
                        size: size,
                        fileType: isDir.boolValue ? "application/zip" : Self.mimeType(for: fileURL),
                        sha256: hash,
                        preview: nil
                    )
                ))
            }
            return items
        }
    }

    private static func uniqueName(_ name: String, used: inout Set<String>) -> String {
        guard used.contains(name) else {
            used.insert(name)
            return name
        }
        let url = URL(fileURLWithPath: name)
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            if !used.contains(candidate) {
                used.insert(candidate)
                return candidate
            }
            index += 1
        }
    }

    private static func zipFolder(_ folder: URL, into workDir: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let destDir = workDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let zipURL = destDir.appendingPathComponent(folder.lastPathComponent + ".zip")

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            // -k 產生一般 zip（Windows / 手機皆可解），--keepParent 保留最外層資料夾名稱，
            // --norsrc / --noextattr 避免產生 __MACOSX 垃圾資料夾
            process.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, zipURL.path]
            let errPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                let msg = String(data: errData, encoding: .utf8) ?? ""
                PikminLog.write("ditto zip failed (\(process.terminationStatus)) for \(folder.path): \(msg)")
                throw LocalSendTransferError.zipFailed(folder.lastPathComponent)
            }
            PikminLog.write("zipped folder \(folder.lastPathComponent) -> \(zipURL.lastPathComponent)")
            Self.markZipEntriesUTF8(zipURL)
            return zipURL
        }.value
    }

    /// ditto 寫入的檔名本身就是 UTF-8，但沒有設定 ZIP 的 UTF-8 旗標（general purpose bit 11），
    /// Windows 檔案總管等解壓工具會把中文檔名顯示成亂碼。這裡直接補上旗標（不更動檔案內容）。
    private static func markZipEntriesUTF8(_ url: URL) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }

        func readBytes(at offset: UInt64, count: Int) -> [UInt8]? {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return [UInt8](data)
        }
        func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ b: [UInt8], _ i: Int) -> UInt64 {
            UInt64(b[i]) | UInt64(b[i + 1]) << 8 | UInt64(b[i + 2]) << 16 | UInt64(b[i + 3]) << 24
        }
        func setFlag(at flagOffset: UInt64) {
            guard let flags = readBytes(at: flagOffset, count: 2) else { return }
            let patched = [flags[0], flags[1] | 0x08] // bit 11 = 第二個位元組的 0x08
            if patched != flags {
                try? handle.seek(toOffset: flagOffset)
                try? handle.write(contentsOf: Data(patched))
            }
        }

        guard let fileSize = try? handle.seekToEnd(), fileSize >= 22 else { return }
        // 從尾端找 End of Central Directory（最多含 64KB 註解）
        let tailLen = Int(min(fileSize, 22 + 65_535))
        guard let tail = readBytes(at: fileSize - UInt64(tailLen), count: tailLen) else { return }
        var eocd = -1
        var i = tailLen - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { return }
        let entryCount = u16(tail, eocd + 10)
        let cdOffset = u32(tail, eocd + 16)
        guard entryCount != 0xFFFF, cdOffset != 0xFFFF_FFFF else { return } // ZIP64：略過

        var cursor = cdOffset
        for _ in 0..<entryCount {
            guard let header = readBytes(at: cursor, count: 46),
                  header[0] == 0x50, header[1] == 0x4B, header[2] == 0x01, header[3] == 0x02 else { return }
            let nameLen = u16(header, 28), extraLen = u16(header, 30), commentLen = u16(header, 32)
            let localOffset = u32(header, 42)
            setFlag(at: cursor + 8)
            if localOffset != 0xFFFF_FFFF,
               let local = readBytes(at: localOffset, count: 4),
               local == [0x50, 0x4B, 0x03, 0x04] {
                setFlag(at: localOffset + 6)
            }
            cursor += UInt64(46 + nameLen + extraLen + commentLen)
        }
    }

    /// 以串流方式計算大小與 SHA-256，避免大檔一次讀入記憶體
    private static func sizeAndHash(of url: URL) async throws -> (Int64, String) {
        try await Task.detached(priority: .userInitiated) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            var total: Int64 = 0
            while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
                total += Int64(chunk.count)
            }
            let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return (total, hash)
        }.value
    }

    // MARK: - 透過系統 curl -k 發送（附上自簽客戶端憑證，滿足新版 LocalSend 的 TLS 1.3 mTLS 要求）

    private enum RequestBody {
        case data(Data)
        case file(URL)
    }

    /// 專用背景佇列執行外部 curl 子行程，避免佔用 Swift Concurrency 協作執行緒池造成 UI / 快捷鍵延遲
    private static let curlQueue = DispatchQueue(
        label: "com.kokoa.PikminSend.curl",
        qos: .utility,
        attributes: .concurrent
    )

    private func performCurlRequest(
        urlString: String,
        method: String,
        contentType: String,
        body: RequestBody,
        connectTimeout: Int,
        maxTime: Int
    ) async throws -> (Int, Data) {
        let tls = TLSIdentity.shared
        return try await withCheckedThrowingContinuation { continuation in
            Self.curlQueue.async {
                do {
                    let result = try Self.runCurlSync(
                        urlString: urlString, method: method, contentType: contentType, body: body,
                        connectTimeout: connectTimeout, maxTime: maxTime, tls: tls
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 同步執行 curl（在背景 Task 中呼叫）
    private static func runCurlSync(
        urlString: String,
        method: String,
        contentType: String,
        body: RequestBody,
        connectTimeout: Int,
        maxTime: Int,
        tls: TLSIdentity.Material?
    ) throws -> (Int, Data) {
        do {
            var args = [
                "-k",
                "--http1.1",
                "-sS",
                "--connect-timeout", "\(connectTimeout)",
                "--max-time", "\(maxTime)",
                "-H", "Expect:"
            ]
            if urlString.hasPrefix("https://"), let tls {
                args += ["--cert", tls.certPath, "--key", tls.keyPath]
            }

            var tempFile: URL?
            defer { if let tempFile { try? FileManager.default.removeItem(at: tempFile) } }

            args += ["-X", method, "-H", "Content-Type: \(contentType)"]
            switch body {
            case .data(let data):
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("pikmin_req_\(UUID().uuidString).bin")
                try data.write(to: url)
                tempFile = url
                args += ["--data-binary", "@\(url.path)"]
            case .file(let url):
                // -T 以串流上傳，不會像 --data-binary 一樣把整個檔案讀進記憶體
                args += ["-T", url.path]
            }
            args += ["-w", "\n%{http_code}", urlString]

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = args

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            try process.run()
            // stderr 訊息很短，先在背景讀，避免任一 pipe 塞滿造成互鎖
            final class Box: @unchecked Sendable { var data = Data() }
            let errBox = Box()
            let errDone = DispatchGroup()
            errDone.enter()
            DispatchQueue.global(qos: .utility).async {
                errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                errDone.leave()
            }
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            _ = errDone.wait(timeout: .now() + 2)
            let errData = errBox.data

            guard process.terminationStatus == 0 else {
                let errMsg = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw LocalSendTransferError.networkError(
                    Self.friendlyCurlError(code: process.terminationStatus, stderr: errMsg)
                )
            }

            // 最後一行為 curl 附上的 HTTP status code
            let newline = UInt8(ascii: "\n")
            if let lastNewline = outData.lastIndex(of: newline) {
                let codeData = outData.subdata(in: outData.index(after: lastNewline)..<outData.endIndex)
                let bodyPart = outData.subdata(in: outData.startIndex..<lastNewline)
                let codeStr = String(data: codeData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if let code = Int(codeStr) {
                    return (code, bodyPart)
                }
            }

            throw LocalSendTransferError.invalidResponse
        }
    }

    private static func friendlyCurlError(code: Int32, stderr: String) -> String {
        switch code {
        case 6, 7:
            return "無法連線（對方未開啟或不在同一網路）"
        case 28:
            return "連線逾時（對方可能沒有回應確認視窗）"
        case 35, 56, 58:
            return "TLS 加密連線失敗：\(stderr)"
        case 52:
            return "對方未回應任何資料"
        default:
            return stderr.isEmpty ? "連線失敗 (curl \(code))" : stderr
        }
    }

    private static func mimeType(for url: URL) -> String {
        if let type = UTType(filenameExtension: url.pathExtension.lowercased()),
           let mime = type.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }
}
