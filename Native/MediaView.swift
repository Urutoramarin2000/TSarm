import AppKit
import CryptoKit
import ImageIO
import SwiftUI

/// Pre-decoded thumbnail frames for smooth, near-zero-CPU GIF playback on CALayer.
final class DecodedAnimation {
    let frames: [CGImage]
    let durations: [TimeInterval]
    var isAnimated: Bool { frames.count > 1 }

    init(frames: [CGImage], durations: [TimeInterval]) {
        self.frames = frames
        self.durations = durations
    }
}

/// Decodes and caches remote and local images (including animated GIFs) entirely off the main thread.
@MainActor final class MediaCache: ObservableObject {
    static let shared = MediaCache()
    private let memory = NSCache<NSString, NSImage>()
    private let animMemory = NSCache<NSString, DecodedAnimation>()
    private var inFlight: Set<String> = []
    private var waiters: [String: [(NSImage?) -> Void]] = [:]
    private var animInFlight: Set<String> = []
    private var animWaiters: [String: [(DecodedAnimation?) -> Void]] = [:]
    private let directSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        return URLSession(configuration: cfg)
    }()

    var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("QuietSpeak/media", isDirectory: true)
    }

    init() {
        memory.countLimit = 64
        animMemory.countLimit = 8
    }

    func cachedAnimation(urlString: String) -> DecodedAnimation? {
        let trimmed = urlString
            .replacingOccurrences(of: "\\/", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return animMemory.object(forKey: trimmed as NSString)
    }

    /// Loads and pre-decodes downscaled CGImage frames entirely off the main thread (eliminates ImageIO CPU spikes).
    func loadAnimation(
        urlString: String,
        maxPixelSize: Int = 560,
        completion: @escaping (DecodedAnimation?) -> Void
    ) {
        let trimmed = urlString
            .replacingOccurrences(of: "\\/", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(nil)
            return
        }
        if let cached = animMemory.object(forKey: trimmed as NSString) {
            completion(cached)
            return
        }
        animWaiters[trimmed, default: []].append(completion)
        guard !animInFlight.contains(trimmed) else { return }
        animInFlight.insert(trimmed)

        let finishAnim: @MainActor (DecodedAnimation?) -> Void = { [weak self] anim in
            guard let self else { return }
            self.animInFlight.remove(trimmed)
            if let anim {
                self.animMemory.setObject(anim, forKey: trimmed as NSString)
            }
            let cbs = self.animWaiters.removeValue(forKey: trimmed) ?? []
            for cb in cbs { cb(anim) }
        }

        let decodeData: @Sendable (Data) -> DecodedAnimation? = { data in
            Self.decodeFrames(from: data, maxPixelSize: maxPixelSize)
        }

        if trimmed.hasPrefix("/") || trimmed.hasPrefix("file://") {
            let url =
                trimmed.hasPrefix("file://")
                ? (URL(string: trimmed) ?? URL(fileURLWithPath: trimmed))
                : URL(fileURLWithPath: trimmed)
            DispatchQueue.global(qos: .userInitiated).async {
                let anim = (try? Data(contentsOf: url)).flatMap(decodeData)
                DispatchQueue.main.async { finishAnim(anim) }
            }
            return
        }

        guard let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        else {
            finishAnim(nil)
            return
        }

        let diskURL = cacheDirectory.appendingPathComponent(Self.safeFilename(trimmed))
        if FileManager.default.fileExists(atPath: diskURL.path) {
            DispatchQueue.global(qos: .userInitiated).async {
                let anim = (try? Data(contentsOf: diskURL)).flatMap(decodeData)
                DispatchQueue.main.async { finishAnim(anim) }
            }
            return
        }

        if let ts3BannerURL = Self.ts3CachedRemoteURL(urlString: trimmed) {
            DispatchQueue.global(qos: .userInitiated).async {
                let anim = (try? Data(contentsOf: ts3BannerURL)).flatMap(decodeData)
                DispatchQueue.main.async {
                    if let anim {
                        finishAnim(anim)
                    } else {
                        MediaCache.shared.loadImage(urlString: trimmed) { _ in
                            DispatchQueue.global(qos: .userInitiated).async {
                                let fetched = (try? Data(contentsOf: diskURL)).flatMap(decodeData)
                                DispatchQueue.main.async { finishAnim(fetched) }
                            }
                        }
                    }
                }
            }
            return
        }

        loadImage(urlString: trimmed) { _ in
            DispatchQueue.global(qos: .userInitiated).async {
                let fetched = (try? Data(contentsOf: diskURL)).flatMap(decodeData)
                DispatchQueue.main.async { finishAnim(fetched) }
            }
        }
    }

    nonisolated private static func decodeFrames(from data: Data, maxPixelSize: Int) -> DecodedAnimation? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let total = CGImageSourceGetCount(source)
        guard total > 0 else { return nil }

        // Cap decoded frames to keep memory small even for very long GIFs.
        let maxFrames = 96
        let strideStep = total > maxFrames ? Double(total) / Double(maxFrames) : 1.0
        var indices: [Int] = []
        if total <= maxFrames {
            indices = Array(0..<total)
        } else {
            var cursor = 0.0
            while Int(cursor) < total && indices.count < maxFrames {
                indices.append(Int(cursor))
                cursor += strideStep
            }
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]

        var frames: [CGImage] = []
        var durations: [TimeInterval] = []
        frames.reserveCapacity(indices.count)
        durations.reserveCapacity(indices.count)

        for idx in indices {
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, idx, options as CFDictionary) else {
                continue
            }
            frames.append(cgImage)
            var delay: TimeInterval = 0.1
            if let props = CGImageSourceCopyPropertiesAtIndex(source, idx, nil) as? [CFString: Any],
                let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            {
                if let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0 {
                    delay = unclamped
                } else if let clamped = gif[kCGImagePropertyGIFDelayTime] as? Double, clamped > 0 {
                    delay = clamped
                }
            }
            if delay < 0.02 { delay = 0.1 }
            durations.append(delay * strideStep)
        }
        guard !frames.isEmpty else { return nil }
        return DecodedAnimation(frames: frames, durations: durations)
    }

    func cachedImage(urlString: String) -> NSImage? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return memory.object(forKey: trimmed as NSString)
    }

    func loadImage(urlString: String, completion: @escaping (NSImage?) -> Void) {
        let trimmed = urlString
            .replacingOccurrences(of: "\\/", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(nil)
            return
        }
        if let cached = memory.object(forKey: trimmed as NSString) {
            completion(cached)
            return
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("file://") {
            let url =
                trimmed.hasPrefix("file://")
                ? (URL(string: trimmed) ?? URL(fileURLWithPath: trimmed))
                : URL(fileURLWithPath: trimmed)
            waiters[trimmed, default: []].append(completion)
            guard !inFlight.contains(trimmed) else { return }
            inFlight.insert(trimmed)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let image = (try? Data(contentsOf: url)).flatMap { NSImage(data: $0) }
                DispatchQueue.main.async {
                    self?.finish(key: trimmed, image: image)
                }
            }
            return
        }
        guard let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        else {
            completion(nil)
            return
        }
        let diskURL = cacheDirectory.appendingPathComponent(Self.safeFilename(trimmed))
        waiters[trimmed, default: []].append(completion)
        guard !inFlight.contains(trimmed) else { return }
        inFlight.insert(trimmed)

        if FileManager.default.fileExists(atPath: diskURL.path) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let image = (try? Data(contentsOf: diskURL)).flatMap { NSImage(data: $0) }
                DispatchQueue.main.async {
                    self?.finish(key: trimmed, image: image)
                }
            }
            return
        }

        // Fast path: reuse existing TeamSpeak 3 remote banner cache (SHA-512 URL-safe base64 filename).
        if let ts3BannerURL = Self.ts3CachedRemoteURL(urlString: trimmed) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let image = (try? Data(contentsOf: ts3BannerURL)).flatMap { NSImage(data: $0) }
                DispatchQueue.main.async {
                    if let image {
                        self?.finish(key: trimmed, image: image)
                    } else {
                        self?.startFetch(url: url, diskURL: diskURL, key: trimmed)
                    }
                }
            }
            return
        }

        startFetch(url: url, diskURL: diskURL, key: trimmed)
    }

    private func startFetch(url: URL, diskURL: URL, key: String) {
        // Build fallback candidate URLs (e.g. legacy img.nga.178.com migrated to img.nga.cn).
        var candidates: [URL] = [url]
        if let host = url.host?.lowercased(), host == "img.nga.178.com",
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        {
            comps.host = "img.nga.cn"
            if let migrated = comps.url {
                candidates.append(migrated)
            }
        }
        fetchRemote(candidates: candidates, index: 0, diskURL: diskURL, key: key)
    }

    private func fetchRemote(candidates: [URL], index: Int, diskURL: URL, key: String) {
        let targetURL = candidates[index]
        var req = URLRequest(url: targetURL, timeoutInterval: 10)
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        // Connect directly without system HTTP proxy (matches user's TS3 direct routing).
        directSession.dataTask(with: req) { [weak self] data, response, err in
            let validData: Data? = {
                guard let data, !data.isEmpty, data.count <= 12 * 1024 * 1024 else { return nil }
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                return data
            }()
            if validData == nil && index + 1 < candidates.count {
                DispatchQueue.main.async {
                    self?.fetchRemote(
                        candidates: candidates, index: index + 1, diskURL: diskURL, key: key)
                }
                return
            }
            var decoded: NSImage?
            if let validData {
                try? FileManager.default.createDirectory(
                    at: diskURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? validData.write(to: diskURL, options: .atomic)
                decoded = NSImage(data: validData)
            } else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let reason = err?.localizedDescription ?? "HTTP \(status) / invalid image"
                let logURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
                    .first!.appendingPathComponent("QuietSpeak/last_banner_error.txt")
                try? FileManager.default.createDirectory(
                    at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? "\(targetURL.absoluteString)\n\(reason)\n".write(
                    to: logURL, atomically: true, encoding: .utf8)
            }
            DispatchQueue.main.async {
                self?.finish(key: key, image: decoded)
            }
        }.resume()
    }

    private func finish(key: String, image: NSImage?) {
        inFlight.remove(key)
        if let image {
            memory.setObject(image, forKey: key as NSString)
        }
        let callbacks = waiters.removeValue(forKey: key) ?? []
        for cb in callbacks { cb(image) }
    }

    static func isAnimated(_ image: NSImage) -> Bool {
        for rep in image.representations {
            if let bitmap = rep as? NSBitmapImageRep,
                let count = bitmap.value(forProperty: .frameCount) as? Int,
                count > 1
            {
                return true
            }
        }
        return false
    }

    static func ts3CachedRemoteURL(urlString: String) -> URL? {
        let digest = SHA512.hash(data: Data(urlString.utf8))
        let name = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TeamSpeak 3/cache/remote/\(name)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func ts3CachedAvatarURL(serverUID: String, avatarFile: String) -> URL? {
        guard !serverUID.isEmpty, !avatarFile.isEmpty else { return nil }
        let encodedServer = Data(serverUID.utf8).base64EncodedString()
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/TeamSpeak 3/cache/\(encodedServer)/clients/avatar_\(avatarFile)"
            )
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func safeFilename(_ input: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for b in input.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

/// Lightweight SwiftUI image for small static avatars (no AppKit NSViewRepresentable overhead in scroll lists).
struct StaticAvatarView: View {
    let source: String
    let size: CGFloat
    let speaking: Bool
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image = image ?? MediaCache.shared.cachedImage(urlString: source) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(
                        Circle().stroke(speaking ? Palette.speaking : Color.clear, lineWidth: 1.5))
            } else {
                Circle()
                    .fill(speaking ? Palette.speaking : Color.accentColor.opacity(0.55))
                    .frame(width: max(8, size * 0.48), height: max(8, size * 0.48))
                    .frame(width: size, height: size)
            }
        }
        .onAppear {
            if image == nil && MediaCache.shared.cachedImage(urlString: source) == nil {
                MediaCache.shared.loadImage(urlString: source) { loaded in
                    image = loaded
                }
            }
        }
        .onChange(of: source) { _, newValue in
            image = MediaCache.shared.cachedImage(urlString: newValue)
            if image == nil {
                MediaCache.shared.loadImage(urlString: newValue) { loaded in
                    image = loaded
                }
            }
        }
    }
}

/// Low-CPU CALayer GIF player backed by pre-decoded Retina CGImage thumbnails.
/// Eliminates continuous ImageIO main-thread decoding and automatically pauses when occluded or inactive.
struct AnimatedImageView: NSViewRepresentable {
    let source: String
    var contentMode: NSImageScaling = .scaleProportionallyUpOrDown
    var cornerRadius: CGFloat = 0
    var borderWidth: CGFloat = 0
    var onLoadResult: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> GIFContainerView {
        let container = GIFContainerView()
        container.applyStyle(cornerRadius: cornerRadius, borderWidth: borderWidth)
        return container
    }

    func updateNSView(_ nsView: GIFContainerView, context: Context) {
        nsView.applyStyle(cornerRadius: cornerRadius, borderWidth: borderWidth)
        guard nsView.currentSource != source else { return }
        nsView.currentSource = source
        nsView.setAnimation(nil)
        guard !source.isEmpty else { return }
        if let cached = MediaCache.shared.cachedAnimation(urlString: source) {
            nsView.setAnimation(cached)
            onLoadResult?(true)
            return
        }
        let requested = source
        let callback = onLoadResult
        MediaCache.shared.loadAnimation(urlString: requested, maxPixelSize: 560) { anim in
            guard nsView.currentSource == requested else { return }
            if let anim {
                nsView.setAnimation(anim)
                callback?(true)
            } else {
                callback?(false)
            }
        }
    }

    static func dismantleNSView(_ nsView: GIFContainerView, coordinator: ()) {
        nsView.stopPlayback()
    }

    final class GIFContainerView: NSView {
        private let frameLayer = CALayer()
        private var animation: DecodedAnimation?
        private var frameIndex = 0
        private var timer: Timer?
        private var observers: [NSObjectProtocol] = []
        var currentSource = ""

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
            frameLayer.contentsGravity = .resizeAspect
            frameLayer.masksToBounds = true
            layer?.addSublayer(frameLayer)
            installVisibilityObservers()
        }

        deinit {
            timer?.invalidate()
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        private func installVisibilityObservers() {
            let nc = NotificationCenter.default
            observers.append(
                nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.stopPlayback()
                }
            )
            observers.append(
                nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    self?.updatePlaybackState()
                }
            )
            observers.append(
                nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
                    guard let self, let win = note.object as? NSWindow, win == self.window else { return }
                    self.updatePlaybackState()
                }
            )
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                stopPlayback()
            } else {
                updatePlaybackState()
            }
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frameLayer.frame = bounds
            CATransaction.commit()
        }

        func applyStyle(cornerRadius: CGFloat, borderWidth: CGFloat) {
            guard let layer else { return }
            if layer.cornerRadius != cornerRadius {
                layer.cornerRadius = cornerRadius
                layer.masksToBounds = cornerRadius > 0
            }
            if layer.borderWidth != borderWidth {
                layer.borderWidth = borderWidth
                layer.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            }
        }

        func setAnimation(_ anim: DecodedAnimation?) {
            stopPlayback()
            animation = anim
            frameIndex = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frameLayer.contents = anim?.frames.first
            CATransaction.commit()
            updatePlaybackState()
        }

        func stopPlayback() {
            timer?.invalidate()
            timer = nil
        }

        private func updatePlaybackState() {
            guard let anim = animation, anim.isAnimated,
                let win = window, win.isVisible,
                win.occlusionState.contains(.visible),
                NSApp.isActive
            else {
                stopPlayback()
                return
            }
            guard timer == nil else { return }
            scheduleNextFrame()
        }

        private func scheduleNextFrame() {
            guard let anim = animation, anim.isAnimated else { return }
            let delay = max(0.03, anim.durations[frameIndex % anim.durations.count])
            let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.advanceFrame()
                }
            }
            t.tolerance = min(0.015, delay * 0.2)
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        private func advanceFrame() {
            timer = nil
            guard let anim = animation, anim.isAnimated,
                let win = window, win.isVisible,
                win.occlusionState.contains(.visible),
                NSApp.isActive
            else { return }
            frameIndex = (frameIndex + 1) % anim.frames.count
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frameLayer.contents = anim.frames[frameIndex]
            CATransaction.commit()
            scheduleNextFrame()
        }

        required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
    }
}

struct InlineMediaBanner: View {
    let source: String
    let linkURL: String
    let onChooseCustom: () -> Void
    let onResetDefault: () -> Void
    let hasCustom: Bool
    @State private var failed = false

    var body: some View {
        Group {
            if failed {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Palette.surface)
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 24))
                            .foregroundStyle(.secondary)
                        Text("服务器横幅暂时无法加载")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Button("选择本地 GIF / 图片…", action: onChooseCustom)
                                .controlSize(.small)
                            Button("重试") {
                                failed = false
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 150, idealHeight: 190, maxHeight: 240)
            } else {
                AnimatedImageView(
                    source: source, contentMode: .scaleProportionallyUpOrDown, cornerRadius: 10,
                    borderWidth: 0,
                    onLoadResult: { ok in failed = !ok }
                )
                .frame(maxWidth: .infinity)
                .frame(minHeight: 150, idealHeight: 200, maxHeight: 260)
                .background(Color.clear)
            }
        }
        .contentShape(Rectangle())
        .onChange(of: source) { _, _ in failed = false }
        .onTapGesture {
            if !failed, !linkURL.isEmpty, let url = URL(string: linkURL),
                let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
            {
                NSWorkspace.shared.open(url)
            }
        }
        .contextMenu {
            Button("选择自定义 GIF / 图片…", action: onChooseCustom)
            if hasCustom {
                Button("恢复服务器默认横幅", action: onResetDefault)
            }
            if failed {
                Button("重试加载") { failed = false }
            }
            if !linkURL.isEmpty {
                Button("打开链接") {
                    if let url = URL(string: linkURL) { NSWorkspace.shared.open(url) }
                }
            }
        }
    }
}
