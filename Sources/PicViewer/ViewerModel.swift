import AppKit
import AVFoundation
import Observation
import PicViewerCore
import SwiftUI

/// The open folder, the picture on screen, and everything that can be done to it.
@MainActor
@Observable
final class ViewerModel {
    private(set) var files: [URL] = []
    private(set) var index = 0
    private(set) var image: CGImage?
    /// Set while a film is on screen instead of a picture.
    private(set) var player: AVPlayer?
    private(set) var info: ImageInfo?
    private(set) var loadFailed = false
    private(set) var orderLabel: String?
    private(set) var message: String?
    private(set) var folder: URL?
    /// Open the first time; after that, the way it was last left.
    var showsInfo = UserDefaults.standard.object(forKey: "showsInfo") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsInfo, forKey: "showsInfo") }
    }

    /// Set by the window, so the title bar follows the picture.
    @ObservationIgnored var onTitleChange: ((_ title: String, _ position: String) -> Void)?

    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var cache: [URL: CGImage] = [:]
    @ObservationIgnored private var shownURL: URL?
    @ObservationIgnored private var imageTask: Task<Void, Never>?
    @ObservationIgnored private var infoTask: Task<Void, Never>?
    @ObservationIgnored private var orderTask: Task<Void, Never>?
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var queuedKeep: String?
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var editChain: Task<Void, Never>?
    @ObservationIgnored private var messageTask: Task<Void, Never>?
    @ObservationIgnored private var lastTrashed: (original: URL, trashed: URL)?
    @ObservationIgnored private var lastStep = 1
    /// Set by the picture view, so the menu's zoom commands reach it.
    @ObservationIgnored var zoomHandler: ((ZoomCommand) -> Void)?
    @ObservationIgnored private var detailURL: URL?
    @ObservationIgnored private var detailTask: Task<Void, Never>?

    func zoom(_ command: ZoomCommand) { zoomHandler?(command) }

    // MARK: Swiping

    /// How far a two-finger swipe has pulled the picture sideways, in points; positive is to the right. The
    /// pictures either side follow it, `swipeGap` apart.
    private(set) var swipeOffset: CGFloat = 0
    static let swipeGap: CGFloat = 40
    /// Set while a swipe slides home, so a new one waits for it.
    @ObservationIgnored private var swipeSettling = false
    @ObservationIgnored private var pendingSwipeStep: Int?

    func neighbour(_ delta: Int) -> URL? {
        files.indices.contains(index + delta) ? files[index + delta] : nil
    }

    func cachedImage(_ url: URL) -> CGImage? { cache[url] }

    /// The fingers have moved this far sideways. At the first or last file the picture only gives a little, like
    /// a scroll view's edge.
    func swipeChanged(_ distance: CGFloat) {
        guard !swipeSettling else { return }
        if neighbour(distance > 0 ? -1 : 1) != nil {
            swipeOffset = distance
        } else {
            swipeOffset = copysign(80 * (1 - exp(-abs(distance) / 240)), distance)
        }
    }

    /// The fingers lifted. Far enough across, or flicked, the neighbour slides in and becomes the picture;
    /// otherwise the picture springs back. A nil velocity calls the swipe off.
    func swipeEnded(velocity: CGFloat?, width: CGFloat) {
        guard !swipeSettling, swipeOffset != 0 else { return }
        let distance = swipeOffset
        let delta = distance > 0 ? -1 : 1
        let speed = velocity ?? 0
        let flicked = abs(speed) > 350 && (speed > 0) == (distance > 0)
        guard let velocity, neighbour(delta) != nil, abs(distance) > width * 0.3 || flicked else {
            withAnimation(.spring(duration: 0.3, bounce: 0.15)) { swipeOffset = 0 }
            return
        }
        swipeSettling = true
        pendingSwipeStep = delta
        let target = copysign(width + Self.swipeGap, distance)
        // Quicker the faster the fingers were going, but never abrupt.
        let remaining = abs(target - distance)
        let duration = min(0.3, max(0.12, Double(remaining / max(abs(velocity), 1))))
        withAnimation(.easeOut(duration: duration)) {
            swipeOffset = target
        } completion: { [self] in
            finishSwipe()
        }
    }

    /// Lands a swipe that is sliding home: the neighbour becomes the picture. Also called when a pinch starts
    /// mid-slide, so the pinch zooms the new picture rather than the one leaving.
    func finishSwipe() {
        guard let delta = pendingSwipeStep else { return }
        pendingSwipeStep = nil
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            step(delta, fromSwipe: true)
            swipeOffset = 0
        }
        swipeSettling = false
    }

    /// Zoomed in past the screen-sized picture: decode every pixel of it, once, and swap it in.
    func loadFullResolution() {
        guard let url = current, detailURL != url, !FolderScanner.isVideo(url) else { return }
        detailURL = url
        detailTask?.cancel()
        detailTask = Task {
            let full = await Task.detached(priority: .userInitiated) { ImageDecoder.full(url, maxPixelSize: 1_000_000) }.value
            guard !Task.isCancelled, url == current, let full else { return }
            if let image, full.width <= image.width { return }
            cache[url] = full
            image = full
        }
    }

    var current: URL? { files.indices.contains(index) ? files[index] : nil }
    /// The full size of the picture on screen, or zero while its info is still being read (the info on hand may
    /// still be the previous picture's).
    var currentPixelSize: CGSize {
        guard let info, info.fileName == current?.lastPathComponent else { return .zero }
        return info.pixelSize
    }
    var currentIsVideo: Bool { current.map(FolderScanner.isVideo) ?? false }
    var isPlaying: Bool { player.map { $0.timeControlStatus != .paused } ?? false }
    var hasPrevious: Bool { index > 0 }
    var hasNext: Bool { index < files.count - 1 }
    var canUndoTrash: Bool { lastTrashed != nil }

    /// Large enough to fill the biggest screen at full sharpness, but no bigger: decoding a 26 MP RAW to full size
    /// for a 3K screen would only cost time and memory.
    private var maxPixelSize: Int {
        let longest = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 3000
        return Int(longest)
    }

    // MARK: Opening

    func open(_ url: URL) {
        let url = url.standardizedFileURL
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let folder = isFolder ? url : url.deletingLastPathComponent()
        let name = isFolder ? nil : url.lastPathComponent

        self.folder = folder
        cache.removeAll()
        shownURL = nil
        lastTrashed = nil
        files = name.map { [folder.appendingPathComponent($0)] } ?? []
        index = 0
        orderLabel = nil
        showCurrent()
        watcher = FolderWatcher(folder: folder) { [weak self] in self?.refreshFolder() }
        orderTask?.cancel()
        orderTask = nil
        refreshQueued = false
        startListing(keeping: name, savedOrderFirst: true)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    /// Lists the folder again and sorts it the way Finder shows it right now. Runs when a folder opens, when its
    /// files change, and whenever the app comes to the front, in case the Finder sort changed meanwhile. A request
    /// while a listing is still running waits for it and then lists once more, so opening a picture and the app
    /// coming to the front don't cancel each other.
    func refreshFolder(keeping name: String? = nil) {
        guard folder != nil else { return }
        if orderTask != nil {
            refreshQueued = true
            if let name { queuedKeep = name }
            return
        }
        startListing(keeping: name, savedOrderFirst: false)
    }

    /// Listing the folder and reading its saved view settings takes milliseconds, but asking Finder about its window
    /// can take a few seconds. With `savedOrderFirst`, used when a folder opens, the pictures can be browsed in the
    /// saved order straight away, and move to Finder's live order once it answers, staying on the picture on screen.
    private func startListing(keeping name: String?, savedOrderFirst: Bool) {
        guard let folder else { return }
        orderTask = Task {
            if savedOrderFirst {
                let (urls, order) = await Self.listing(folder, askFinder: false)
                guard !Task.isCancelled, folder == self.folder else { return }
                apply(urls, order: order, keeping: name)
            }
            let started = Date()
            let (urls, order) = await Self.listing(folder, askFinder: true)
            guard !Task.isCancelled, folder == self.folder else { return }
            NSLog("PicViewer: %@ sorted by %@ (%@) in %.0f ms", folder.path, order.order.label, order.source,
                  Date().timeIntervalSince(started) * 1000)
            // A picture asked for by name (one put back from the Trash), or else the one on screen now, which may
            // have changed with the arrows while Finder was answering.
            apply(urls, order: order, keeping: (savedOrderFirst ? nil : name) ?? current?.lastPathComponent)
            orderTask = nil
            if refreshQueued {
                refreshQueued = false
                let keep = queuedKeep
                queuedKeep = nil
                refreshFolder(keeping: keep)
            }
        }
    }

    private nonisolated static func listing(_ folder: URL, askFinder: Bool) async -> ([URL], FinderOrderResolver.Result) {
        await Task.detached(priority: .userInitiated) {
            let order = FinderOrderResolver.resolve(folder: folder, askFinder: askFinder)
            let entries = FolderScanner.sort(FolderScanner.entries(in: folder), by: order.order)
            return (entries.map(\.url), order)
        }.value
    }

    private func apply(_ urls: [URL], order: FinderOrderResolver.Result, keeping name: String?) {
        orderLabel = "\(order.order.label)  ·  \(order.source)"
        let previousIndex = index
        // A picture on screen that the listing does not show (opened with an odd extension, say) stays viewable.
        var urls = urls
        if let name, let folder, !urls.contains(where: { $0.lastPathComponent == name }),
           current?.lastPathComponent == name, FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            urls.insert(folder.appendingPathComponent(name), at: 0)
        }
        files = urls
        if let name, let found = urls.firstIndex(where: { $0.lastPathComponent == name }) {
            index = found
        } else {
            index = max(0, min(previousIndex, urls.count - 1))
        }
        let keepURLs = Set(neighbourhood)
        cache = cache.filter { keepURLs.contains($0.key) }
        if current != shownURL { showCurrent() } else { updateTitle(); prefetch() }
    }

    // MARK: Navigation

    /// `fromSwipe`: the neighbour has just slid into place, so if it isn't decoded yet, show nothing rather than
    /// the picture that was swiped away.
    func step(_ delta: Int, fromSwipe: Bool = false) {
        let target = index + delta
        guard files.indices.contains(target) else { return }
        lastStep = delta
        index = target
        showCurrent(clearing: fromSwipe)
    }

    private func showCurrent(clearing: Bool = false) {
        updateTitle()
        imageTask?.cancel()
        infoTask?.cancel()
        prefetchTask?.cancel()
        if detailURL != current {
            detailTask?.cancel()
            detailURL = nil
        }
        loadFailed = false
        shownURL = current
        guard let url = current else {
            stopVideo()
            image = nil
            info = nil
            return
        }

        if FolderScanner.isVideo(url) {
            showVideo(url)
            return
        }
        stopVideo()

        infoTask = Task {
            let info = await Task.detached(priority: .userInitiated) { try? ImageInfo(url: url) }.value
            guard !Task.isCancelled else { return }
            self.info = info
        }

        if let cached = cache[url] {
            image = cached
            prefetch()
            return
        }
        if clearing { image = nil }
        let size = maxPixelSize
        imageTask = Task {
            if ImageDecoder.isRaw(url) {
                let preview = await Task.detached(priority: .userInitiated) { ImageDecoder.preview(url, maxPixelSize: size) }.value
                guard !Task.isCancelled else { return }
                if let preview { image = preview }
            }
            let full = await Task.detached(priority: .userInitiated) { ImageDecoder.full(url, maxPixelSize: size) }.value
            guard !Task.isCancelled else { return }
            if let full {
                cache[url] = full
                image = full
            } else if image == nil || shownURL == url {
                image = nil
                loadFailed = true
            }
            prefetch()
        }
    }

    private var neighbourhood: [URL] {
        // The next picture in the direction of travel first.
        [index, index + lastStep, index - lastStep].filter { files.indices.contains($0) }.map { files[$0] }
    }

    /// Decodes the pictures either side, so the next arrow press is instant. Films are opened when they come up.
    private func prefetch() {
        let wanted = neighbourhood
        cache = cache.filter { wanted.contains($0.key) }
        let missing = wanted.filter { cache[$0] == nil && $0 != current && !FolderScanner.isVideo($0) }
        guard !missing.isEmpty else { return }
        let size = maxPixelSize
        prefetchTask = Task {
            for url in missing {
                let image = await Task.detached(priority: .utility) { ImageDecoder.full(url, maxPixelSize: size) }.value
                guard !Task.isCancelled else { return }
                if let image, neighbourhood.contains(url) { cache[url] = image }
            }
        }
    }

    // MARK: Films

    /// Plays a film straight away, the way Quick Look does. Nothing is decoded ahead: AVPlayer starts in moments.
    private func showVideo(_ url: URL, from time: CMTime? = nil, playing: Bool = true) {
        image = nil
        if (player?.currentItem?.asset as? AVURLAsset)?.url == url { return }
        stopVideo()
        infoTask?.cancel()
        imageTask?.cancel()
        let player = AVPlayer(url: url)
        player.actionAtItemEnd = .pause
        self.player = player
        if let time { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
        if playing { player.play() }

        infoTask = Task {
            let info = try? await ImageInfo.video(at: url)
            guard !Task.isCancelled else { return }
            self.info = info
        }
        imageTask = Task {
            let playable = (try? await player.currentItem?.asset.load(.isPlayable)) ?? false
            guard !Task.isCancelled, url == current else { return }
            if !playable {
                stopVideo()
                loadFailed = true
            }
        }
        prefetch()
    }

    private func stopVideo() {
        player?.pause()
        player = nil
    }

    /// Space: pause, or play on, from the start again once the film has finished.
    func togglePlayback() {
        guard let player else { return }
        if player.timeControlStatus == .paused {
            if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration {
                player.seek(to: .zero)
            }
            player.play()
        } else {
            player.pause()
        }
    }

    private func updateTitle() {
        let title = current?.lastPathComponent ?? "PicViewer"
        let position = files.count > 1 ? "\(index + 1) of \(files.count)" : ""
        onTitleChange?(title, position)
    }

    // MARK: Editing

    /// Turns the picture a quarter turn on disk, the way Settings says (the orientation tag, or the JPEG's pixels,
    /// losslessly), then turns the picture on screen to match without decoding it again. Turns queue up, so pressing
    /// ⌘R three times quickly does three turns in order.
    func rotate(clockwise: Bool) {
        guard let url = current else { return }
        if FolderScanner.isVideo(url) {
            rotateVideo(url, clockwise: clockwise)
            return
        }
        let previous = editChain
        let mode = RotationMode.current
        editChain = Task {
            await previous?.value
            do {
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try LosslessRotation.rotate(url, clockwise: clockwise, mode: mode)
                }.value
                if let note = outcome.note { show(message: note) }
            } catch {
                show(message: error.localizedDescription)
                return
            }
            if let cached = cache[url], let turned = Self.turn(cached, clockwise: clockwise) {
                cache[url] = turned
            } else {
                cache[url] = nil
            }
            if url == current {
                if let cached = cache[url] {
                    image = cached
                    shownURL = url
                    infoTask?.cancel()
                    infoTask = Task {
                        let info = await Task.detached { try? ImageInfo(url: url) }.value
                        if !Task.isCancelled, url == current { self.info = info }
                    }
                } else {
                    showCurrent()
                }
            }
        }
    }

    /// Turns a film by its track matrix (see `VideoRotation`), whatever Settings says: films are never re-encoded.
    /// The film on screen opens again turned, at the same moment, playing or paused as it was.
    private func rotateVideo(_ url: URL, clockwise: Bool) {
        let previous = editChain
        editChain = Task {
            await previous?.value
            do {
                try await VideoRotation.rotate(url, clockwise: clockwise)
            } catch {
                show(message: error.localizedDescription)
                return
            }
            guard url == current else { return }
            let time = player?.currentTime()
            let playing = isPlaying
            stopVideo()
            showVideo(url, from: time, playing: playing)
        }
    }

    func moveToTrash() {
        guard let url = current else { return }
        if url == (player?.currentItem?.asset as? AVURLAsset)?.url { stopVideo() }
        do {
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            lastTrashed = (trashed as URL?).map { (url, $0) }
            cache[url] = nil
            files.remove(at: index)
            // Stay on the same spot, which now holds the next picture; at the end, step back to the new last one.
            index = max(0, min(index, files.count - 1))
            showCurrent()
        } catch {
            show(message: "Could not move \(url.lastPathComponent) to the Trash: \(error.localizedDescription)")
        }
    }

    func undoTrash() {
        guard let (original, trashed) = lastTrashed else { return }
        do {
            try FileManager.default.moveItem(at: trashed, to: original)
            lastTrashed = nil
            refreshFolder(keeping: original.lastPathComponent)
        } catch {
            show(message: "Could not put \(original.lastPathComponent) back: \(error.localizedDescription)")
        }
    }

    func revealInFinder() {
        guard let url = current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func show(message: String) {
        self.message = message
        messageTask?.cancel()
        messageTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self.message = nil }
        }
    }

    /// The same picture a quarter turn round, exactly what decoding the rotated file would give.
    private static func turn(_ image: CGImage, clockwise: Bool) -> CGImage? {
        let width = image.height, height = image.width
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: image.bitsPerComponent,
                                      bytesPerRow: 0, space: space, bitmapInfo: image.bitmapInfo.rawValue)
                ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // Core Graphics has its origin bottom left, so a clockwise turn on screen is a negative angle here.
        if clockwise {
            context.translateBy(x: 0, y: CGFloat(height))
            context.rotate(by: -.pi / 2)
        } else {
            context.translateBy(x: CGFloat(width), y: 0)
            context.rotate(by: .pi / 2)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
