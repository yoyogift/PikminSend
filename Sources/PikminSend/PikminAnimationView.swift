import AVFoundation
import AppKit
import ImageIO
import SwiftUI

/// 預先在背景解碼並快取 APNG 影格，避免每次召喚或切換動畫時重讀磁碟造成畫面空白。
final class APNGFrameCache: @unchecked Sendable {
    static let shared = APNGFrameCache()

    private let lock = NSLock()
    private var cache: [URL: [CGImage]] = [:]
    private let decodeQueue = DispatchQueue(label: "com.kokoa.PikminSend.apng", qos: .userInitiated, attributes: .concurrent)

    private init() {}

    func cachedFrames(for url: URL) -> [CGImage]? {
        lock.lock()
        defer { lock.unlock() }
        return cache[url]
    }

    func store(_ frames: [CGImage], for url: URL) {
        lock.lock()
        cache[url] = frames
        lock.unlock()
    }

    /// App 啟動時在背景預載所有皮克敏動畫，召喚時即可瞬間顯示
    func preloadAll() {
        let names = ["pikmin_idle", "pikmin_carry", "pikmin_peek_idle", "pikmin_peek_wave"]
        for name in names {
            guard let url = Bundle.main.url(forResource: name, withExtension: "png") else { continue }
            decodeQueue.async {
                if self.cachedFrames(for: url) != nil { return }
                let frames = Self.decodeAllFrames(from: url)
                if !frames.isEmpty {
                    self.store(frames, for: url)
                }
            }
        }
    }

    func firstFrameSync(for url: URL) -> CGImage? {
        if let cached = cachedFrames(for: url)?.first { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: CFDictionary = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, opts)
    }

    /// 載入指定 APNG：若已快取直接回傳；否則先立刻回傳第 0 格讓畫面馬上出現，再背景解完剩餘影格
    func load(
        url: URL,
        onFirstFrame: @escaping @Sendable (CGImage) -> Void,
        onAllFrames: @escaping @Sendable ([CGImage]) -> Void
    ) {
        if let cached = cachedFrames(for: url) {
            onAllFrames(cached)
            return
        }
        decodeQueue.async {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
            let count = CGImageSourceGetCount(source)
            guard count > 0 else { return }

            let opts: CFDictionary = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            var loaded: [CGImage] = []
            loaded.reserveCapacity(count)

            if let first = CGImageSourceCreateImageAtIndex(source, 0, opts) {
                loaded.append(first)
                onFirstFrame(first)
            }
            if count > 1 {
                for i in 1..<count {
                    if let img = CGImageSourceCreateImageAtIndex(source, i, opts) {
                        loaded.append(img)
                    }
                }
            }
            if !loaded.isEmpty {
                self.store(loaded, for: url)
                onAllFrames(loaded)
            }
        }
    }

    private static func decodeAllFrames(from url: URL) -> [CGImage] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [] }
        let count = CGImageSourceGetCount(source)
        let opts: CFDictionary = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        var loaded: [CGImage] = []
        loaded.reserveCapacity(count)
        for i in 0..<count {
            if let img = CGImageSourceCreateImageAtIndex(source, i, opts) {
                loaded.append(img)
            }
        }
        return loaded
    }
}

struct PikminAnimationView: View {
    let resourceName: String
    let hasItem: Bool
    var size: CGFloat = 250
    var loop: Bool = true
    var onFinished: (() -> Void)? = nil

    var body: some View {
        ZStack {
            if let movURL = Bundle.main.url(forResource: resourceName, withExtension: "mov") {
                AlphaMovPlayerView(url: movURL)
                    .frame(width: size, height: size)
            } else if let apngURL = Bundle.main.url(forResource: resourceName, withExtension: "png") {
                APNGPlayerView(url: apngURL, loop: loop, onFinished: onFinished)
                    .frame(width: size, height: size)
            } else {
                EmptyView()
            }

            if hasItem && resourceName != "pikmin_carry" {
                BotWCookingDocView()
                    .offset(y: -48)
            }
        }
    }
}

/// 仿薩爾達曠野之息鍋裡食物跳動效果的文件圖示（使用 TimelineView 免 @State 巨集）
private struct BotWCookingDocView: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let hop = abs(sin(t * 7.5))
            let tilt = sin(t * 5.2) * 15.0
            let squashX = 1.0 - hop * 0.08
            let squashY = 1.0 + hop * 0.10

            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.white)
                    .frame(width: 26, height: 32)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(red: 0.72, green: 0.54, blue: 0.32), lineWidth: 1.8)
                    )
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1).fill(Color.orange.opacity(0.75)).frame(width: 14, height: 2.5)
                    RoundedRectangle(cornerRadius: 1).fill(Color.gray.opacity(0.55)).frame(width: 14, height: 2)
                    RoundedRectangle(cornerRadius: 1).fill(Color.gray.opacity(0.55)).frame(width: 10, height: 2)
                }
            }
            .shadow(color: .black.opacity(0.22), radius: 3, y: 2)
            .rotationEffect(.degrees(tilt))
            .scaleEffect(x: squashX, y: squashY)
            .offset(y: -hop * 14.0)
        }
    }
}

private struct APNGPlayerView: NSViewRepresentable {
    let url: URL
    let loop: Bool
    let onFinished: (() -> Void)?

    func makeNSView(context: Context) -> APNGContainerNSView {
        let view = APNGContainerNSView()
        view.onFinished = onFinished
        view.loadAPNGIfNeeded(from: url, loop: loop)
        return view
    }

    func updateNSView(_ nsView: APNGContainerNSView, context: Context) {
        nsView.onFinished = onFinished
        nsView.loadAPNGIfNeeded(from: url, loop: loop)
    }
}

@MainActor
private final class APNGContainerNSView: NSView {
    private var frames: [CGImage] = []
    private var frameIndex = 0
    private var timer: Timer?
    private var currentURL: URL?
    private var shouldLoop = true
    private let imageLayer = CALayer()
    var onFinished: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.backgroundColor = NSColor.clear.cgColor
        imageLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        imageLayer.frame = bounds
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        syncLayerFrame()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncLayerFrame()
    }

    private func syncLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    func loadAPNGIfNeeded(from url: URL, loop: Bool) {
        shouldLoop = loop
        guard currentURL != url else { return }
        loadAPNG(from: url, loop: loop)
    }

    func loadAPNG(from url: URL, loop: Bool) {
        currentURL = url
        shouldLoop = loop
        timer?.invalidate()
        timer = nil
        frames.removeAll()
        frameIndex = 0

        if let cached = APNGFrameCache.shared.cachedFrames(for: url), !cached.isEmpty {
            applyFrames(cached)
            return
        }

        // 即使預載尚未完成，也在顯示當下同步畫出第 0 格（約 20ms），保證不會出現「只有路牌沒有皮克敏」
        if let first = APNGFrameCache.shared.firstFrameSync(for: url) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = first
            CATransaction.commit()
        }

        APNGFrameCache.shared.load(
            url: url,
            onFirstFrame: { [weak self] first in
                DispatchQueue.main.async {
                    guard let self, self.currentURL == url, self.frames.isEmpty else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.imageLayer.contents = first
                    CATransaction.commit()
                }
            },
            onAllFrames: { [weak self] loaded in
                DispatchQueue.main.async {
                    guard let self, self.currentURL == url, !loaded.isEmpty else { return }
                    self.applyFrames(loaded)
                }
            }
        )
    }

    private func applyFrames(_ loaded: [CGImage]) {
        frames = loaded
        frameIndex = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        imageLayer.contents = loaded[0]
        CATransaction.commit()
        startTimer()
    }

    private func startTimer() {
        timer?.invalidate()
        let newTimer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.frames.isEmpty else { return }
                let nextIndex = self.frameIndex + 1
                if nextIndex >= self.frames.count {
                    if self.shouldLoop {
                        self.frameIndex = 0
                    } else {
                        self.timer?.invalidate()
                        self.timer = nil
                        self.onFinished?()
                        return
                    }
                } else {
                    self.frameIndex = nextIndex
                }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.imageLayer.contents = self.frames[self.frameIndex]
                CATransaction.commit()
            }
        }
        // 使用 .common 模式，打開右鍵選單或 Popover 時動畫依然不會暫停！
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    deinit {
        timer?.invalidate()
    }
}

private struct AlphaMovPlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AlphaMovContainerNSView {
        let view = AlphaMovContainerNSView()
        view.play(url: url)
        return view
    }

    func updateNSView(_ nsView: AlphaMovContainerNSView, context: Context) {}
}

@MainActor
private final class AlphaMovContainerNSView: NSView {
    private let queuePlayer = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private let playerLayer: AVPlayerLayer

    override init(frame frameRect: NSRect) {
        self.playerLayer = AVPlayerLayer(player: queuePlayer)
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.clear.cgColor
        playerLayer.isOpaque = false
        layer?.addSublayer(playerLayer)
        queuePlayer.isMuted = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    func play(url: URL) {
        let item = AVPlayerItem(url: url)
        looper = AVPlayerLooper(player: queuePlayer, templateItem: item)
        queuePlayer.play()
    }
}
