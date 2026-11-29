import AppKit
import AVKit
import PicViewerCore
import SwiftUI

struct ViewerView: View {
    @Bindable var model: ViewerModel

    var body: some View {
        // Everything sits below the title bar, which keeps the full width of the window. The info panel slides in
        // from the right and the picture re-centres in the space that is left.
        HStack(spacing: 0) {
            ImageCanvas(model: model)
            if model.showsInfo {
                InfoPanel(model: model)
                    .frame(width: 360)
                    .glass(in: RoundedRectangle(cornerRadius: GlassMetrics.panelCornerRadius, style: .continuous))
                    .padding([.top, .trailing, .bottom], GlassMetrics.inset)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.smooth(duration: 0.3), value: model.showsInfo)
        .background(Color.black.ignoresSafeArea())
    }
}

/// The picture, the arrows either side that show while the mouse moves, and messages.
private struct ImageCanvas: View {
    let model: ViewerModel

    @State private var controlsVisible = false
    @State private var isOverControl = false
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black

            // A swipe drags the picture sideways with the neighbouring ones either side of it, like Photos.
            GeometryReader { geometry in
                let shift = geometry.size.width + ViewerModel.swipeGap
                ZStack {
                    if model.swipeOffset != 0 {
                        neighbour(-1).offset(x: model.swipeOffset - shift)
                        neighbour(1).offset(x: model.swipeOffset + shift)
                    }
                    content.offset(x: model.swipeOffset)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .clipped()

            HStack {
                arrow("chevron.left", help: "Previous picture (←)", isEnabled: model.hasPrevious) { model.step(-1) }
                Spacer()
                arrow("chevron.right", help: "Next picture (→)", isEnabled: model.hasNext) { model.step(1) }
            }
            .padding(.horizontal, 16)
            .opacity(controlsVisible ? 1 : 0)
            .allowsHitTesting(controlsVisible)
            .animation(.easeInOut(duration: 0.2), value: controlsVisible)

            if let message = model.message {
                VStack {
                    Spacer()
                    Text(message)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glass(in: Capsule())
                        .padding(.horizontal, 40)
                        .padding(.bottom, 24)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.message)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if case .active = phase { poke() }
        }
        .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            model.open(url)
            return true
        }
    }

    @ViewBuilder
    private var content: some View {
        if let player = model.player {
            FilmView(player: player, model: model)
        } else if let image = model.image {
            ZoomableImage(image: image, pixelSize: model.currentPixelSize, identity: model.current, model: model)
        } else if model.loadFailed {
            ContentUnavailableView(model.currentIsVideo ? "Can't Play This Film" : "Can't Open This Picture",
                                   systemImage: "exclamationmark.triangle",
                                   description: Text(model.current?.lastPathComponent ?? ""))
        } else if model.folder == nil {
            VStack(spacing: 14) {
                ContentUnavailableView("No Picture Open", systemImage: "photo",
                                       description: Text("Open a picture, or drop one here."))
                    .fixedSize()
                Button("Open…") { NSApp.sendAction(#selector(AppDelegate.openDocument(_:)), to: nil, from: nil) }
                    .controlSize(.large)
                    .glassButtonStyle()
            }
        } else if model.files.isEmpty {
            ContentUnavailableView("No Pictures", systemImage: "photo.on.rectangle",
                                   description: Text("This folder has no pictures left."))
        }
    }

    /// The picture before or after, as the fitted picture view would show it, for the swipe to bring in.
    @ViewBuilder
    private func neighbour(_ delta: Int) -> some View {
        if let url = model.neighbour(delta) {
            Group {
                if let image = model.cachedImage(url) {
                    NeighbourPicture(image: image)
                } else {
                    Image(systemName: FolderScanner.isVideo(url) ? "film" : "photo")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func arrow(_ symbol: String, help: String, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .glass(in: Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .help(help)
        .opacity(isEnabled ? 1 : 0)
        .disabled(!isEnabled)
        .onHover { isOverControl = $0; poke() }
    }

    /// Shows the arrows, and hides them again after the mouse has rested for a moment (unless it rests on one).
    private func poke() {
        controlsVisible = true
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled, !isOverControl else { return }
            controlsVisible = false
            if NSApp.keyWindow?.styleMask.contains(.fullScreen) == true {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
    }
}

/// A film, with the system's own floating playback controls, like Quick Look and QuickTime Player.
private struct FilmView: NSViewRepresentable {
    let player: AVPlayer
    let model: ViewerModel

    func makeNSView(context: Context) -> SwipeablePlayerView {
        let view = SwipeablePlayerView()
        view.swipe.connect(to: model, in: view)
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        view.player = player
        return view
    }

    func updateNSView(_ view: SwipeablePlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: SwipeablePlayerView, coordinator: ()) {
        view.player = nil
        view.swipe.onChange = nil
        view.swipe.onEnd = nil
    }
}

/// The system player, plus a sideways two-finger swipe to the previous or next file.
private final class SwipeablePlayerView: AVPlayerView {
    let swipe = SwipeTracker()

    override func scrollWheel(with event: NSEvent) {
        if swipe.handle(event) { return }
        super.scrollWheel(with: event)
    }
}

/// A picture fitted to the space, never blown up past one image pixel per screen pixel, the way `ZoomableImage`
/// first shows it, so the swipe ends without a jump.
private struct NeighbourPicture: View {
    let image: CGImage
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Image(decorative: image, scale: displayScale)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: CGFloat(image.width) / displayScale, maxHeight: CGFloat(image.height) / displayScale)
    }
}
