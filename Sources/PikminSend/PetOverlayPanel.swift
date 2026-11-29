import AppKit
import SwiftUI

enum BasketPayload: Equatable {
    case empty
    /// 一或多個檔案／資料夾（資料夾於傳送時自動壓縮為 zip）
    case files([URL])
    case text(String, isClipboard: Bool)

    var summary: String {
        switch self {
        case .empty:
            return "籃子是空的（右鍵或拖曳檔案裝入）"
        case .files(let urls):
            if urls.count == 1, let url = urls.first {
                if Self.isDirectory(url) {
                    return "資料夾：\(url.lastPathComponent)（傳送時自動壓縮 zip）"
                }
                return "檔案：\(url.lastPathComponent)"
            }
            let folderCount = urls.filter(Self.isDirectory).count
            let fileCount = urls.count - folderCount
            var parts: [String] = []
            if fileCount > 0 { parts.append("\(fileCount) 個檔案") }
            if folderCount > 0 { parts.append("\(folderCount) 個資料夾") }
            return "籃子裡有 " + parts.joined(separator: "、")
        case .text(let content, let isClipboard):
            let prefix = isClipboard ? "剪貼板" : "文字"
            let singleLine = content.replacingOccurrences(of: "\n", with: " ")
            let clipped = singleLine.count > 22 ? String(singleLine.prefix(22)) + "…" : singleLine
            return "\(prefix)：\(clipped)"
        }
    }

    /// 把新拖入的項目加入籃子（同一路徑不重複）
    func adding(_ newURLs: [URL]) -> BasketPayload {
        var merged: [URL] = []
        if case .files(let existing) = self { merged = existing }
        for url in newURLs where !merged.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) {
            merged.append(url)
        }
        return merged.isEmpty ? self : .files(merged)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

@MainActor
final class PetOverlayPanel: NSPanel {
    private let viewModel: PetOverlayViewModel
    private let discovery: DiscoveryManager

    init(discovery: DiscoveryManager, localPortProvider: @escaping () -> Int, onTriggerTestPeek: @escaping () -> Void) {
        self.discovery = discovery
        self.viewModel = PetOverlayViewModel(localPortProvider: localPortProvider)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        viewModel.onDismiss = { [weak self] in
            self?.orderOut(nil)
        }
        viewModel.onTriggerTestPeek = onTriggerTestPeek

        let hostingView = NSHostingView(rootView: PetOverlayView(viewModel: viewModel, discovery: discovery))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hostingView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func toggle() {
        if isVisible {
            orderOut(nil)
        } else {
            showCenteredNearBottom()
        }
    }

    func showCenteredNearBottom() {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let frame = screen.visibleFrame
            let x = frame.minX + 14
            let y = frame.minY + 12
            setFrameOrigin(NSPoint(x: x, y: y))
        }
        viewModel.resetForAppearance()
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            animator().alphaValue = 1
        }

        // 等視窗淡入完成後再背景掃描，不與皮克敏動畫搶資源
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await discovery.refreshAll()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

@MainActor
final class PetOverlayViewModel: ObservableObject {
    @Published var payload: BasketPayload = .empty
    @Published var showBusStopMenu = false
    @Published var showTextComposer = false
    @Published var draftText = ""
    @Published var isCarryingAway = false
    @Published var isSending = false
    @Published var isError = false
    @Published var statusNote = ""

    private let localPortProvider: () -> Int

    var onDismiss: (() -> Void)?
    var onTriggerTestPeek: (() -> Void)?

    init(localPortProvider: @escaping () -> Int) {
        self.localPortProvider = localPortProvider
    }

    func resetForAppearance() {
        isCarryingAway = false
        isSending = false
        isError = false
        showBusStopMenu = false
        showTextComposer = false
        statusNote = ""
    }

    func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "放進籃子"
        panel.message = "可多選檔案或資料夾，資料夾會在傳送時自動壓縮成 zip"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            addFiles(panel.urls)
        }
    }

    func addFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isError = false
        statusNote = ""
        payload = payload.adding(urls)
    }

    func loadClipboard() {
        if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
            isError = false
            statusNote = ""
            payload = .text(str, isClipboard: true)
        } else {
            isError = true
            statusNote = "剪貼板目前沒有文字內容"
            NSSound.beep()
        }
    }

    func confirmDraftText() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            isError = false
            statusNote = ""
            payload = .text(trimmed, isClipboard: false)
        }
        draftText = ""
        showTextComposer = false
    }

    func sendToPeer(_ peer: LocalSendPeer) {
        guard payload != .empty else {
            showBusStopMenu = false
            isError = true
            statusNote = "籃子是空的！請先按右鍵或拖曳放入檔案"
            NSSound.beep()
            return
        }
        guard !isSending else { return }

        showBusStopMenu = false
        isSending = true
        isError = false
        let currentPayload = payload
        let myPort = localPortProvider()
        statusNote = "正在等待 \(peer.alias) 確認接收…"

        Task {
            do {
                try await LocalSendClient.shared.send(
                    payload: currentPayload,
                    to: peer,
                    localPort: myPort,
                    progress: { note in
                        Task { @MainActor in
                            guard self.isSending else { return }
                            self.statusNote = note
                        }
                    }
                )
                isError = false
                statusNote = "已送達 \(peer.alias)！"
                withAnimation(.easeIn(duration: 0.7)) {
                    isCarryingAway = true
                }
                try? await Task.sleep(nanoseconds: 780_000_000)
                payload = .empty
                isSending = false
                statusNote = ""
                onDismiss?()
            } catch {
                isSending = false
                isError = true
                statusNote = "發送失敗：\(error.localizedDescription)"
                NSSound.beep()
            }
        }
    }
}

struct PetOverlayView: View {
    @ObservedObject var viewModel: PetOverlayViewModel
    @ObservedObject var discovery: DiscoveryManager

    private var bubbleText: String? {
        if viewModel.isSending || !viewModel.statusNote.isEmpty {
            return viewModel.statusNote
        }
        if viewModel.payload != .empty {
            return viewModel.payload.summary
        }
        return nil
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 6) {
                if viewModel.showTextComposer {
                    HStack(spacing: 6) {
                        AutoFocusTextField(
                            placeholder: "輸入要傳送的文字…",
                            text: $viewModel.draftText,
                            onSubmit: { viewModel.confirmDraftText() }
                        )
                        .frame(width: 220, height: 24)
                        Button("放入") { viewModel.confirmDraftText() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }

                // 狀態氣泡（待機且無錯誤訊息時不顯示）
                if let bubbleText {
                    HStack(spacing: 5) {
                        if viewModel.isError {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.red)
                        }
                        Text(bubbleText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(viewModel.isError ? .red : .primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(viewModel.isError ? Color.red.opacity(0.6) : Color.clear, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                }

                HStack(alignment: .bottom, spacing: 6) {
                    // 真實 3D 算圖皮克敏動畫（支援直接拖曳檔案進籃子）
                    PikminAnimationView(
                        resourceName: (viewModel.payload != .empty && Bundle.main.url(forResource: "pikmin_carry", withExtension: "png") != nil) ? "pikmin_carry" : "pikmin_idle",
                        hasItem: viewModel.payload != .empty
                    )
                        .contentShape(Rectangle())
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                            let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier("public.file-url") }
                            guard !fileProviders.isEmpty else { return false }
                            let group = DispatchGroup()
                            let collector = DroppedURLCollector()
                            for provider in fileProviders {
                                group.enter()
                                provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                                    if let data = item as? Data,
                                       let url = URL(dataRepresentation: data, relativeTo: nil) {
                                        collector.append(url)
                                    } else if let url = item as? URL {
                                        collector.append(url)
                                    }
                                    group.leave()
                                }
                            }
                            group.notify(queue: .main) {
                                let urls = collector.urls
                                Task { @MainActor in
                                    viewModel.addFiles(urls)
                                }
                            }
                            return true
                        }
                        .contextMenu {
                            Button("選擇檔案或資料夾放入籃子…") { viewModel.pickFile() }
                            Button("貼上剪貼板文字") { viewModel.loadClipboard() }
                            Button("輸入文字訊息…") { viewModel.showTextComposer.toggle() }
                            Divider()
                            Button("清空籃子") { viewModel.payload = .empty }
                            Button("測試左下角探頭接收") { viewModel.onTriggerTestPeek?() }
                            Button("先回上方休息 (Esc)") { viewModel.onDismiss?() }
                        }

                    // 巴士路牌
                    Button {
                        viewModel.showBusStopMenu.toggle()
                    } label: {
                        BusStopSignView()
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 68)
                    .popover(isPresented: $viewModel.showBusStopMenu, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("選擇傳送對象")
                                    .font(.headline)
                                Spacer()
                                Button {
                                    Task { await discovery.refreshAll() }
                                } label: {
                                    Image(systemName: discovery.isScanning ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.clockwise")
                                }
                                .buttonStyle(.plain)
                                .help("重新掃描區網與 Tailscale 節點")
                            }

                            if discovery.peers.isEmpty {
                                Text(discovery.isScanning ? "正在掃描區網與 Tailscale…" : "目前找不到其他 LocalSend 設備")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 220, alignment: .leading)
                                    .padding(.vertical, 6)
                            } else {
                                ForEach(discovery.peers) { peer in
                                    Button {
                                        viewModel.sendToPeer(peer)
                                    } label: {
                                        HStack {
                                            Image(systemName: peer.isTailscale ? "globe" : "wifi")
                                                .foregroundStyle(peer.isTailscale ? .blue : .green)
                                            VStack(alignment: .leading) {
                                                Text(peer.alias)
                                                    .font(.system(size: 13, weight: .semibold))
                                                Text("\(peer.isTailscale ? "Tailscale" : "區網 LAN") · \(peer.ip):\(peer.port)")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .frame(width: 230)
                                        .padding(.vertical, 6)
                                        .padding(.horizontal, 6)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(12)
                    }
                }
                .offset(x: viewModel.isCarryingAway ? -280 : 0)
                .opacity(viewModel.isCarryingAway ? 0 : 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 8)
    }
}

private final class DroppedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        storage.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct AutoFocusTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.delegate = context.coordinator
        field.stringValue = text

        DispatchQueue.main.async {
            if let window = field.window {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(field)
            }
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if !context.coordinator.didFocus, let window = nsView.window {
            context.coordinator.didFocus = true
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(nsView)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoFocusTextField
        var didFocus = false

        init(_ parent: AutoFocusTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

private struct BusStopSignView: View {
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(Color(red: 0.96, green: 0.78, blue: 0.24))
                    .frame(width: 44, height: 44)
                    .overlay(Circle().stroke(.white, lineWidth: 2.5))
                Image(systemName: "bus.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.black.opacity(0.8))
            }
            Rectangle()
                .fill(Color.gray.opacity(0.85))
                .frame(width: 5, height: 42)
            Capsule()
                .fill(Color.gray.opacity(0.9))
                .frame(width: 26, height: 6)
        }
        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
    }
}
