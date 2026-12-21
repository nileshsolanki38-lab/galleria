import SwiftUI
import AppKit

/// The grid's window chrome, remembered for the whole viewer session.
///
/// SwiftUI recreates `ViewerView` whenever "Open With" hands us a different
/// photo. Per-instance `@State` would then capture the already-compact window
/// instead of the grid's window, so closing the viewer would leave the grid at
/// the last photo's size (and shape). This memory survives those re-creations
/// and is refreshed whenever the window is back to a normal, resizable grid
/// window.
private enum ViewerWindowMemory {
    /// AppKit aborts on setStyleMask during a full-screen visual transition;
    /// window-level guards consult this flag.
    static var fullScreenTransitioning = false
    static var frame: NSRect?
    static var styleMask: NSWindow.StyleMask?
    static var titleVisibility: NSWindow.TitleVisibility = .visible
    static var titlebarTransparent = false
    static var contentMinSize: NSSize?
    static var toolbarVisible: Bool?
}

/// Full-window, Picasa-style viewer: the photo sits on a blurred copy of itself,
/// with floating glass controls that can be hidden for a completely clean view.
struct ViewerView: View {
    @EnvironmentObject var library: LibraryStore

    let startIndex: Int
    let startPhotoID: Int64?
    let onClose: () -> Void

    @State private var index: Int
    @State private var currentPhotoID: Int64?
    @State private var image: NSImage?
    @State private var backdrop: NSImage?
    @State private var isLoading = false
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var panStart: CGSize?
    @State private var showEdit = false
    /// Hi-res rendering: the first paint decodes at 3000px for a fast open;
    /// zooming in triggers ONE sharper decode per photo (capped for memory)
    /// so text stays readable. Photos ≤ 10000px on their long side get their
    /// true pixels.
    @State private var hiResRendered = false
    @State private var hiResTask: Task<Void, Never>?
    @AppStorage("viewer.showInfo") private var showInfo = false
    @AppStorage("viewer.showFilmstrip") private var showFilmstrip = false
    @State private var chromeVisible = false
    /// Folder-scoped browsing list. The viewer only steps through photos in the
    /// same folder as the one that was opened, never the whole library.
    @State private var folderPhotos: [Photo] = []
    @State private var recipe: EditRecipe = .identity
    @State private var exif: [(String, String)] = []
    @State private var monitor: Any?
    @State private var scrollMonitor: Any?
    @State private var isCropping = false
    @State private var cropRect: CGRect = .zero
    @State private var dragStart: CGPoint?
    @State private var lastOutsideAction = Date.distantPast

    // Viewer preferences and chrome extras.
    @AppStorage("viewer.filmstripThumbSize") private var filmstripThumbSize: Double = 84
    @AppStorage("viewer.slideshowInterval") private var slideshowInterval: Double = 3
    /// Single presentation: the immersive full-screen viewer. The old compact
    /// photo-shaped window cropped the chrome on long images, so every photo
    /// now opens full screen; exiting full screen keeps the viewer open in a
    /// normal window instead of a compact one.
    private let presentation = "fullscreen"
    @AppStorage("viewer.showTopBar") private var showTopBar = false
    @AppStorage("viewer.startHidden") private var startHidden = false
    @State private var showViewerSettings = false
    @State private var showShortcuts = false
    @State private var showResize = false
    @State private var showInstantAlpha = false

    // Adjustment presets: curated looks plus the user's own saved settings.
    @State private var userPresets: [PhotoPreset] = []
    @State private var presetThumbs: [UUID: NSImage] = [:]
    @State private var showSavePreset = false
    @State private var newPresetName = ""
    // Preview-style markup + style copy/paste (compact prefs like Preview).
    @State private var isMarkup = false
    @State private var markupTool: MarkupType = .rect
    @State private var markupColor = "#FF0000"
    @State private var markupStroke: Double = 3
    @State private var markupDraft: MarkupElement?
    @State private var markupDragStart: CGPoint?
    @State private var copiedStyle: String = ""

    // Collapsible adjustment sections: main controls open by default, so the
    // panel starts short and users expand only what they need.
    @State private var openAdjustSections: Set<String> = ["presets", "light", "color"]
    @State private var showReplaceConfirm = false
    @State private var saveStatus = ""

    // Undo / redo for edits. Slider drags are coalesced by time so one drag
    // becomes one undo step, not dozens.
    @State private var recipeHistory: [EditRecipe] = []
    @State private var recipeRedo: [EditRecipe] = []
    @State private var lastCommittedRecipe: EditRecipe = .identity
    @State private var lastCommitTime: Date = .distantPast

    private func sectionOpen(_ key: String) -> Binding<Bool> {
        Binding(
            get: { openAdjustSections.contains(key) },
            set: { open in
                if open { openAdjustSections.insert(key) }
                else { openAdjustSections.remove(key) }
            }
        )
    }
    @State private var slideshow = false
    @State private var slideshowTask: Task<Void, Never>?

    // Window chrome bookkeeping for the compact presentation.
    @State private var savedWindowFrame: NSRect?
    @State private var savedStyleMask: NSWindow.StyleMask?
    @State private var savedTitleVisibility: NSWindow.TitleVisibility = .visible
    @State private var savedTitlebarTransparent = false
    @State private var savedToolbarVisible: Bool?
    @State private var savedContentMinSize: NSSize?
    @State private var compactApplied = false
    /// Two-stage outside-tap: first tap collapses to photo-sized window, second returns to grid.
    @State private var collapsedToCompact = false
    /// Mirrors the window's full-screen state so SwiftUI re-renders when it
    /// changes (AppKit notifications drive it, not a computed property).
    @State private var fullScreenActive = false
    /// Live content width, used to make the compact top bar responsive.
    @State private var contentWidth: CGFloat = 800

    init(startIndex: Int, startPhotoID: Int64?, onClose: @escaping () -> Void) {
        self.startIndex = startIndex
        self.startPhotoID = startPhotoID
        self.onClose = onClose
        _index = State(initialValue: startIndex)
    }

    /// Photos the viewer browses: the opened photo's folder only.
    private var photos: [Photo] {
        folderPhotos.isEmpty ? library.photos : folderPhotos
    }

    private func photo(at i: Int) -> Photo? {
        photos.indices.contains(i) ? photos[i] : nil
    }

    /// While a folder scan reorders `library.photos`, the index can briefly point
    /// at a different photo. Prefer the identity the viewer is actually showing.
    private var photo: Photo? {
        if let id = currentPhotoID {
            if let p = library.photos.first(where: { $0.id == id }) { return p }
            if let p = photos.first(where: { $0.id == id }) { return p }
        }
        return photo(at: index)
    }

    /// The real library window. Settings popovers and other transient panels can
    /// become the key window, so prefer the main window over `keyWindow`.
    private var targetWindow: NSWindow? {
        NSApp.mainWindow ?? NSApp.keyWindow
    }

    private var isFullScreen: Bool {
        targetWindow?.styleMask.contains(.fullScreen) ?? false
    }

    /// Compact presentation: the window is sized to the photo itself, with no
    /// blurred backdrop and no letterboxing. Full screen still uses the immersive
    /// blurred presentation, whatever mode the viewer was opened in.
    private var isCompactPresentation: Bool { presentation == "compact" }
    private var isCompactWindow: Bool { isCompactPresentation && !isFullScreen }

    private var filmstripThumb: CGFloat { CGFloat(filmstripThumbSize) }
    private var filmstripBarHeight: CGFloat { filmstripThumb + 20 }
    /// Padding under the filmstrip glass, mirrored from the strip's own layout.
    private var filmstripBottomPadding: CGFloat { isCompactWindow ? 8 : 14 }
    /// Height the bottom chrome really occupies: the filmstrip glass plus its
    /// padding, then the caption bar. The photo is fitted above exactly this, so
    /// it can never slide under the strip.
    private var bottomChromeInset: CGFloat {
        (showFilmstrip ? filmstripBarHeight + filmstripBottomPadding : 0) + statusBarInset
    }
    /// Height reserved at the compact window's bottom for the filename caption
    /// pill, so it never overlaps the photo or the filmstrip.
    private var statusBarInset: CGFloat { 24 }

    // MARK: - Body

    var body: some View {
        ZStack {
            if isCompactWindow {
                // Glass (transparent) backdrop in compact mode so the photo
                // sits on the same frosted material as the floating controls,
                // instead of a flat black slab.
                Color.clear
                    .background(.ultraThinMaterial)
                    .ignoresSafeArea()
            } else {
                backdropLayer
            }

            photoLayer

            // Chrome is always mounted; its pieces decide their own visibility.
            // Nothing floats over the photo: the only way to show or hide the
            // bars is the right-click menu (or their keyboard shortcuts).
            chrome
                // Pin the floating chrome to the window: the filmstrip's
                // scroll content must never make the compact top bar wider
                // than the photo.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(Color(white: 0.06))
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { contentWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, newValue in
                        contentWidth = newValue
                    }
            }
        }
        // Live resize can leave the GeometryReader stranded on an intermediate
        // width (its final change is coalesced away), which made the top bar
        // keep a stale tier and look cropped at small sizes. The window's own
        // resize notifications always fire, including the last one, so they
        // settle `contentWidth` at the true final width.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            guard let w = note.object as? NSWindow,
                  w === targetWindow,
                  !w.styleMask.contains(.fullScreen) else { return }
            let cw = w.contentView?.frame.width ?? 0
            if cw > 0, abs(cw - contentWidth) > 0.5 { contentWidth = cw }
        }
        // Right-click anywhere for every viewer option. This is the way back if
        // the top bar (or all chrome) has been hidden.
        .contextMenu { viewerContextMenu }
        // In a compact window the photo is the window: don't let the title bar's
        // safe area introduce even a single pixel of margin.
        .ignoresSafeArea((isCompactWindow || isFullScreen) ? .container : [], edges: .all)
        .animation(.easeInOut(duration: 0.22), value: chromeVisible)
        .animation(.easeInOut(duration: 0.22), value: showFilmstrip)
        .animation(.easeInOut(duration: 0.22), value: showInfo)
        .animation(.easeInOut(duration: 0.22), value: showTopBar)
        .sheet(isPresented: $showShortcuts) {
            ViewerShortcutsSheet()
        }
        .sheet(isPresented: $showResize) {
            if let p = photo {
                ResizeSheet(photoID: p.id).environmentObject(library)
            }
        }
        .sheet(isPresented: $showInstantAlpha) {
            if let p = photo {
                RemoveBackgroundSheet(photoIDs: [p.id]).environmentObject(library)
            }
        }
        .alert("Save Preset", isPresented: $showSavePreset) {
            TextField("Preset name", text: $newPresetName)
            Button("Save") { saveUserPreset(named: newPresetName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current adjustments — not crop, straighten or markup — will be saved and can be applied to any photo.")
        }
        .alert("Replace Original?", isPresented: $showReplaceConfirm) {
            Button("Replace", role: .destructive) { replaceOriginal() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your edits will be baked permanently into the original file. A timestamped backup copy will be saved beside it first. Use Save Copy instead if you want to keep the original completely untouched.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleriaShowShortcuts)) { _ in
            showShortcuts = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            fullScreenActive = true
            zoom = 1
            offset = .zero
            // Full screen must stay chrome-free: a native title bar or the
            // grid's unified toolbar flashing over the photo reads as a
            // "second Galleria menu" overlapping the viewer and the gallery.
            // These surface toggles are safe once the transition has settled.
            if let w = targetWindow, w.styleMask.contains(.fullScreen) {
                w.toolbar?.isVisible = false
                w.titleVisibility = .hidden
                w.titlebarAppearsTransparent = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            fullScreenActive = false
            if isCompactPresentation {
                // Keep the returning window chrome-free between the exit
                // animation and the re-compact pass below.
                if let w = targetWindow {
                    w.toolbar?.isVisible = false
                    w.titleVisibility = .hidden
                    w.titlebarAppearsTransparent = true
                }
                // Returning from full screen restores the photo-sized window
                // (with whichever compact controls are selected).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard let w = targetWindow,
                          !w.styleMask.contains(.fullScreen) else { return }
                    applyCompactWindow()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { _ in
            // A photo-sized window follows the display it is on, so it never
            // spills off a smaller screen or a different resolution.
            guard isCompactWindow, compactApplied else { return }
            resizeCompactWindow()
        }
        .onAppear {
            // Resolve the photo by identity: a scan may have reordered the list
            // between the click and the viewer appearing.
            let anchor: Photo?
            if let id = startPhotoID {
                anchor = library.photos.first(where: { $0.id == id }) ?? photo(at: index)
            } else {
                anchor = photo(at: index)
            }
            if let anchor {
                currentPhotoID = anchor.id
                // Browse only the folder the opened photo lives in. Start with the
                // in-memory slice so the photo appears instantly, then replace it
                // with the full catalogue query (grid filters must not narrow the
                // viewer's folder).
                let siblings = library.photos.filter { $0.folder == anchor.folder }
                folderPhotos = siblings.isEmpty ? [anchor] : siblings
                index = folderPhotos.firstIndex(where: { $0.id == anchor.id }) ?? 0
                refreshFolderScope(anchorID: anchor.id, folder: anchor.folder)
            }
            chromeVisible = !startHidden
            fullScreenActive = isFullScreen
            installKeyMonitor()
            userPresets = PresetLibrary.loadUserPresets()
            load()
            applyPresentationOnOpen()
        }
        .onDisappear {
            slideshowTask?.cancel()
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
            ScrollZoom.resetFrames()
            restoreWindowChrome()
        }
        // Load by identity, not position: if a rescan reorders the folder the
        // index can stay the same while a different photo becomes current (or
        // vice versa), and loading on `index` alone would leave the old image,
        // EXIF and tooltip on screen.
        .onChange(of: currentPhotoID) { _, _ in
            resetView()
            load()
        }
        .onChange(of: showEdit) { _, visible in
            if !visible { ScrollZoom.editPanelFrame = nil }
        }
        .onChange(of: showInfo) { _, visible in
            if !visible { ScrollZoom.infoPanelFrame = nil }
        }
        .onChange(of: showFilmstrip) { _, visible in
            if !visible { ScrollZoom.filmstripFrame = nil }
        }
        .onChange(of: zoom) { _, z in
            // In a compact window, dragging an unzoomed photo moves the window;
            // once zoomed, drag pans the photo instead.
            guard isCompactWindow else { return }
            targetWindow?.isMovableByWindowBackground = z <= 1.001
        }
        .onChange(of: zoom) { _, z in
            // Zooming into a big photo needs more than the fast 3000px decode;
            // one debounced sharper render keeps text readable.
            if z > 1.6 {
                scheduleHiResRender()
            } else {
                hiResTask?.cancel()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            ViewerWindowMemory.fullScreenTransitioning = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            ViewerWindowMemory.fullScreenTransitioning = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            ViewerWindowMemory.fullScreenTransitioning = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            ViewerWindowMemory.fullScreenTransitioning = false
            // Native full screen can drop the window's minimum-content-size
            // constraint; re-assert the resize floor so a drag never makes the
            // window smaller than the top bar (nothing crops). Use the window
            // from the notification: NSApp.mainWindow can still be nil here.
            if let w = note.object as? NSWindow, !w.styleMask.contains(.fullScreen) {
                w.contentMinSize = NSSize(width: 460, height: 400)
            }
        }
        // The catalogue can change while the viewer is open (a folder scan after
        // "Open With"). Keep the folder scope fresh and re-anchor on the photo the
        // user is actually looking at.
        .onChange(of: library.photos.map(\.id)) { _, _ in
            guard let id = currentPhotoID else { return }
            if let p = library.photos.first(where: { $0.id == id }) {
                let fresh = library.photos.filter { $0.folder == p.folder }
                if fresh.map(\.id) != folderPhotos.map(\.id) {
                    folderPhotos = fresh.isEmpty ? [p] : fresh
                }
                refreshFolderScope(anchorID: id, folder: p.folder)
            }
            if let i = folderPhotos.firstIndex(where: { $0.id == id }) {
                if i != index { index = i }
            } else if !folderPhotos.isEmpty {
                index = min(index, folderPhotos.count - 1)
                currentPhotoID = folderPhotos[index].id
            }
        }
    }

    // MARK: - Blurred photo backdrop

    private var backdropLayer: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let backdrop {
                    Image(nsImage: backdrop)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(1.45)
                        .brightness(0.15)
                        .blur(radius: 55, opaque: true)
                        .transition(.opacity)
                }

                // Keep the photo the hero: darken and add a gentle vignette.
                Color.black.opacity(0.22)
                LinearGradient(
                    colors: [.black.opacity(0.15), .clear, .black.opacity(0.15)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                RadialGradient(
                    colors: [.clear, .black.opacity(0.15)],
                    center: .center,
                    startRadius: geo.size.width * 0.20,
                    endRadius: geo.size.width * 0.72
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        // Clicking the backdrop around the photo: collapse out of full screen,
        // and from the compact viewer go straight back to the grid.
        .onTapGesture { handleOutsideTap() }
        .animation(.easeInOut(duration: 0.32), value: photo?.id)
    }

    /// Two-stage outside-tap: first tap leaves full screen (the viewer stays
    /// open in a normal window), second tap returns to the grid. A stray
    /// double-click cannot skip a stage.
    private func handleOutsideTap() {
        if Date.now.timeIntervalSince(lastOutsideAction) < 0.35 { return }
        lastOutsideAction = Date.now
        if isFullScreen {
            toggleFullScreen()
        } else {
            onClose()
        }
    }

    // MARK: - Photo

    private var photoLayer: some View {
        GeometryReader { geo in
            let insets = contentInsets
            let available = CGSize(
                width: max(160, geo.size.width - insets.leading - insets.trailing),
                height: max(160, geo.size.height - insets.top - insets.bottom)
            )
            let fitted = image.map { fittedSize(for: $0.size, in: available) } ?? .zero

            ZStack {
                Color.clear
                    // The empty space around the photo must pass clicks through to the
                    // backdrop, so a click anywhere outside the photo collapses the viewer.
                    .allowsHitTesting(false)

                if let image {
                    // The checkerboard sits behind the photo, so transparent
                    // pixels of a PNG/SVG read as "transparent" instead of
                    // blending into the blurred backdrop. An opaque photo
                    // covers it completely.
                    ZStack {
                        TransparencyChecker.Background()

                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(zoom)
                    .offset(offset)
                    .shadow(color: isCompactWindow ? .clear : .black.opacity(0.5),
                            radius: isCompactWindow ? 0 : 28,
                            y: isCompactWindow ? 0 : 12)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                guard !isCropping else { return }
                                zoom = min(max(value, 1), 12)
                                if zoom <= 1 { offset = .zero }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                guard !isCropping, zoom > 1 else { return }
                                let base = panStart ?? offset
                                panStart = base
                                offset = CGSize(
                                    width: base.width + value.translation.width,
                                    height: base.height + value.translation.height
                                )
                            }
                            .onEnded { _ in panStart = nil }
                    )
                    .onTapGesture(count: 2) {
                        // Double-click on the photo itself goes full screen.
                        guard !isCropping else { return }
                        toggleFullScreen()
                    }

                    if isCropping {
                        cropOverlay(fitted: fitted)
                            .frame(width: fitted.width, height: fitted.height)
                    }

                    if isMarkup {
                        markupOverlay(fitted: fitted)
                            .frame(width: fitted.width, height: fitted.height)
                    }
                } else if isLoading {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 34, weight: .light))
                        Text("Can't display this file")
                            .font(.callout)
                    }
                    .foregroundStyle(.white.opacity(0.65))
                }
            }
            .frame(width: available.width, height: available.height)
            .offset(x: insets.leading, y: insets.top)
        }
    }

    /// Space the photo must leave for the floating chrome. Both presentations use
    /// the same fixed insets so the filmstrip strip stays at the window bottom
    /// and never moves when the photo aspect changes.
    private var contentInsets: EdgeInsets {
        if isCompactWindow {
            // Compact window is the photo, but the filmstrip still reserves its
            // fixed strip at the window bottom so mouse scroll stays over the
            // same pixels. Top bar overlays when chrome is visible.
            return EdgeInsets(
                top: chromeVisible && showTopBar ? 64 : 0,
                leading: showEdit ? 280 : 0,
                bottom: bottomChromeInset,
                trailing: showInfo ? 280 : 0
            )
        }
        return EdgeInsets(
            top: showTopBar && chromeVisible ? 76 : 0,
            leading: showEdit ? 288 : 0,
            bottom: bottomChromeInset,
            trailing: showInfo ? 288 : 0
        )
    }

    private func fittedSize(for imageSize: CGSize, in container: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    // MARK: - Crop overlay

    private func cropOverlay(fitted: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.45)
                .frame(width: fitted.width, height: fitted.height)
                .mask(
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(Color.white)
                        if cropRect.width > 0 {
                            Rectangle()
                                .fill(Color.black)
                                .frame(width: cropRect.width * fitted.width,
                                       height: cropRect.height * fitted.height)
                                .offset(x: cropRect.minX * fitted.width,
                                        y: cropRect.minY * fitted.height)
                        }
                    }
                    .compositingGroup()
                    .luminanceToAlpha()
                )
                .allowsHitTesting(false)

            if cropRect.width > 0 {
                Rectangle()
                    .strokeBorder(Color.white, lineWidth: 1.5)
                    .frame(width: cropRect.width * fitted.width,
                           height: cropRect.height * fitted.height)
                    .offset(x: cropRect.minX * fitted.width,
                            y: cropRect.minY * fitted.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: fitted.width, height: fitted.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    let start = dragStart ?? value.startLocation
                    dragStart = start
                    let x0 = min(start.x, value.location.x)
                    let x1 = max(start.x, value.location.x)
                    let y0 = min(start.y, value.location.y)
                    let y1 = max(start.y, value.location.y)
                    let nx = max(0, min(x0 / fitted.width, 1))
                    let ny = max(0, min(y0 / fitted.height, 1))
                    let nw = max(0, min((x1 - x0) / fitted.width, 1 - nx))
                    let nh = max(0, min((y1 - y0) / fitted.height, 1 - ny))
                    cropRect = CGRect(x: nx, y: ny, width: nw, height: nh)
                }
                .onEnded { _ in dragStart = nil }
        )
    }

    // MARK: - Markup overlay (Preview-style)

    private func markupOverlay(fitted: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(recipe.markups.enumerated()), id: \.offset) { idx, m in
                markupShape(m, fitted: fitted, live: false)
            }
            if let draft = markupDraft {
                markupShape(draft, fitted: fitted, live: true)
            }
        }
        .frame(width: fitted.width, height: fitted.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    guard fitted.width > 0 && fitted.height > 0 else { return }
                    let start = markupDragStart ?? value.startLocation
                    markupDragStart = start
                    let nx = max(0, min(value.location.x / fitted.width, 1))
                    let ny = max(0, min(value.location.y / fitted.height, 1))
                    let sx = max(0, min(start.x / fitted.width, 1))
                    let sy = max(0, min(start.y / fitted.height, 1))
                    if markupTool == .freehand {
                        var pts = markupDraft?.points ?? [CGPoint(x: sx, y: sy)]
                        pts.append(CGPoint(x: nx, y: ny))
                        markupDraft = MarkupElement(type: .freehand, x: 0, y: 0, w: 0, h: 0,
                                                     points: pts, text: "", color: markupColor,
                                                     strokeWidth: markupStroke, filled: false)
                    } else if markupTool == .text {
                        // Text is placed on tap; drag just shows a caret box.
                        markupDraft = MarkupElement(type: .text, x: nx, y: ny, w: 0.2, h: 0.08,
                                                     points: [], text: "Text", color: markupColor,
                                                     strokeWidth: markupStroke, filled: false)
                    } else {
                        let x = min(sx, nx), y = min(sy, ny)
                        let w = abs(nx - sx), h = abs(ny - sy)
                        markupDraft = MarkupElement(type: markupTool, x: x, y: y, w: w, h: h,
                                                     points: [], text: "", color: markupColor,
                                                     strokeWidth: markupStroke, filled: false)
                    }
                }
                .onEnded { _ in
                    defer { markupDragStart = nil }
                    guard var draft = markupDraft else { return }
                    // Skip tiny accidental drags.
                    if draft.type != .freehand && draft.type != .text && draft.w < 0.01 && draft.h < 0.01 { markupDraft = nil; return }
                    if draft.type == .text {
                        // Prompt for text content (Preview: double-click text to edit).
                        let panel = NSAlert()
                        panel.messageText = "Markup text"
                        panel.informativeText = "Type the text to place on the photo."
                        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
                        tf.stringValue = "Text"
                        panel.accessoryView = tf
                        panel.addButton(withTitle: "Add")
                        panel.addButton(withTitle: "Cancel")
                        if panel.runModal() == .alertFirstButtonReturn {
                            draft.text = tf.stringValue.isEmpty ? "Text" : tf.stringValue
                            recipe.markups.append(draft)
                            commit()
                        }
                    } else {
                        recipe.markups.append(draft)
                        commit()
                    }
                    markupDraft = nil
                }
        )
    }

    private func markupShape(_ m: MarkupElement, fitted: CGSize, live: Bool) -> some View {
        // Single Canvas view (no ViewBuilder branching) — keeps the 26 SDK type-checker fast.
        Canvas { ctx, size in
            let color = colorFromHex(m.color)
            let w = CGFloat(m.w) * fitted.width
            let h = CGFloat(m.h) * fitted.height
            let x = CGFloat(m.x) * fitted.width
            let y = CGFloat(m.y) * fitted.height
            let lineW = CGFloat(m.strokeWidth)
            if m.type == .rect {
                let r = CGRect(x: x, y: y, width: w, height: h)
                ctx.stroke(Path(roundedRect: r, cornerSize: CGSize(width: lineW, height: lineW)), with: .color(color), lineWidth: lineW)
            } else if m.type == .oval {
                ctx.stroke(Ellipse().path(in: CGRect(x: x, y: y, width: w, height: h)), with: .color(color), lineWidth: lineW)
            } else if m.type == .line || m.type == .arrow {
                var p = Path()
                p.move(to: CGPoint(x: x, y: y + h))
                p.addLine(to: CGPoint(x: x + w, y: y))
                ctx.stroke(p, with: .color(color), lineWidth: lineW)
            } else if m.type == .text {
                let t = Text(m.text.isEmpty ? "Text" : m.text).font(.system(size: CGFloat(m.strokeWidth * 6), weight: .bold)).foregroundColor(color)
                ctx.draw(t, at: CGPoint(x: x, y: y), anchor: .topLeading)
            } else {
                var p = Path()
                if let first = m.points.first {
                    p.move(to: CGPoint(x: first.x * fitted.width, y: first.y * fitted.height))
                    for pt in m.points.dropFirst() {
                        p.addLine(to: CGPoint(x: pt.x * fitted.width, y: pt.y * fitted.height))
                    }
                    ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: lineW, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .frame(width: fitted.width, height: fitted.height)
        .allowsHitTesting(false)
        .opacity(live ? 0.8 : 1.0)
    }

    private func colorFromHex(_ hex: String) -> Color {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var v: UInt64 = 0
        Scanner(string: h).scanHexInt64(&v)
        return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    // MARK: - Context menu

    /// Right-click menu for the whole viewer. Every hidden control can be
    /// brought back from here, so hiding the top bar (or all chrome) is never a
    /// dead end.
    @ViewBuilder
    private var viewerContextMenu: some View {
        Toggle("Show All Controls", isOn: $chromeVisible)
        Divider()
        Toggle("Top Bar", isOn: $showTopBar)
        Toggle("Filmstrip", isOn: $showFilmstrip)
        Toggle("Info Panel", isOn: $showInfo)
        Toggle("Adjustments", isOn: $showEdit)
        Divider()
        Button(isFullScreen ? "Exit Full Screen" : "Enter Full Screen") { toggleFullScreen() }
        Button("Viewer Settings…") { showViewerSettings = true }
        Divider()
        Button("Make Collage…") {
            NotificationCenter.default.post(name: .galleriaMakeCollage, object: nil)
        }
        Button("Minimize") { targetWindow?.miniaturize(nil) }
        Button("Close Viewer") { onClose() }
    }

    // MARK: - Floating chrome

    /// Chrome is anchored to the *window*, never to the photo: the top bar is
    /// pinned to the window top and the filmstrip to the window bottom with a
    /// fixed height, so changing photos (different aspect ratios) never moves
    /// the strip. Mouse scroll stays over the same pixels — over the strip it
    /// steps photos, over the photo it zooms.
    private var chrome: some View {
        ZStack {
            VStack(spacing: 0) {
                if chromeVisible && showTopBar {
                    topBar
                } else if !isFullScreen {
                    // Windowed viewer with the chrome hidden: the three window
                    // buttons stay reachable in a small floating pill, so a
                    // manually resized window can always be closed, minimized
                    // or zoomed.
                    HStack(spacing: 0) {
                        windowControls
                            .padding(.horizontal, 2)
                            .padding(.vertical, 5)
                            .glassSurface(cornerRadius: 16)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 10)
                    .padding(.top, 8)
                    .transition(.opacity)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting((chromeVisible && showTopBar) || !isFullScreen)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                // The strip is pinned on via the right-click menu (or T).
                if showFilmstrip {
                    filmstrip
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                compactStatusBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(true)

            if showEdit {
                HStack(alignment: .top, spacing: 0) {
                    editPanel
                        // Hovering inside the edit panel scrolls only the panel;
                        // the photo and filmstrip never react.
                        .background { FrameReporter { ScrollZoom.editPanelFrame = $0 } }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 16)
                .padding(.top, 84)
                .padding(.bottom, bottomChromeInset + 4)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            if showInfo {
                HStack(alignment: .top, spacing: 0) {
                    Spacer(minLength: 0)
                    infoPanel
                        .background { FrameReporter { ScrollZoom.infoPanelFrame = $0 } }
                }
                .padding(.trailing, 16)
                .padding(.top, 84)
                .padding(.bottom, bottomChromeInset + 4)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Top bar

    /// ONE bar for every mode. The compact glass bar is always shown; the
    /// rating, zoom, filmstrip, Finder and slideshow controls only append on
    /// the right while the viewer is full screen (a photo-sized window is too
    /// narrow for them). Toggling full screen no longer swaps in a different
    /// looking bar — the "second menu" is gone.
    private var topBar: some View {
        HStack(spacing: 4) {
            // The single glass bar carries the same close/minimize/maximize
            // buttons; no native title bar is stacked above it.
            windowControls
                .padding(.horizontal, 2)

            iconButton("chevron.left", help: "Previous photo (←)") { step(-1) }
                .disabled(index <= 0)
            iconButton("chevron.right", help: "Next photo (→)") { step(1) }
                .disabled(index >= photos.count - 1)

            if contentWidth >= 340, let p = photo {
                Button {
                    library.setFavorite([p.id], favorite: !p.favorite)
                } label: {
                    Image(systemName: p.favorite ? "heart.fill" : "heart")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.favorite ? Color.red : Color.primary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(ViewerIconButtonStyle(active: false))
                .help(p.favorite ? "Remove from Favorites (.)" : "Add to Favorites (.)")
                .accessibilityLabel(p.favorite ? "Remove from Favorites" : "Add to Favorites")

                if topBarShowSecondary {
                    starPicker(for: p)
                }
            }

            if !isCompactWindow && contentWidth >= 660 {
                zoomControls

                Rectangle()
                    .fill(Color.primary.opacity(0.16))
                    .frame(width: 1, height: 18)
                    .padding(.horizontal, 3)
            }

            if topBarShowSecondary {
                iconButton("rectangle.bottomthird.inset.filled",
                           help: "Show or hide filmstrip (T)",
                           active: showFilmstrip) {
                    showFilmstrip.toggle()
                }
            }
            if topBarShowUtilities {
                iconButton("folder", help: "Show in Finder") { revealInFinder() }
                iconButton(slideshow ? "pause.fill" : "play.fill",
                           help: slideshow ? "Pause slideshow (S)" : "Start slideshow (S)") {
                    toggleSlideshow()
                }
            }

            Spacer(minLength: 4)

            iconButton("info.circle", help: "Info panel (I)", active: showInfo) {
                showInfo.toggle()
            }
            iconButton("slider.horizontal.3", help: "Adjustments (E)", active: showEdit) {
                showEdit.toggle()
            }
            if topBarShowUtilities || contentWidth >= 520 {
                iconButton("wand.and.stars", help: "Remove Background — cut out the subject") {
                    showInstantAlpha = true
                }
            }
            iconButton("arrow.up.left.and.arrow.down.right", help: "Full screen (F)") {
                toggleFullScreen()
            }
            iconButton("gearshape", help: "Viewer settings", active: showViewerSettings) {
                showViewerSettings = true
            }
            .popover(isPresented: $showViewerSettings, arrowEdge: .bottom) {
                viewerSettings
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassSurface(cornerRadius: isCompactWindow ? 18 : 20)
        .padding(.leading, 10)
        .padding(.trailing, 10)
        // In full screen the native menu bar owns the top strip of the screen
        // and slides down when the pointer reaches the top edge; keeping the
        // glass bar below that strip means the two never read as a double menu.
        .padding(.top, fullScreenActive ? 26 : 8)
    }

    // Responsive top bar tiers: on narrow (small-photo) windows optional
    // controls drop out so the single bar never overflows. Thresholds are
    // measured, not guessed: each tier's bar width plus breathing room fits
    // at its lower bound (verified at 460/500/540/640), so a window at the
    // 460pt resize floor always renders the bar perfectly.
    private var topBarShowSecondary: Bool { contentWidth >= 470 }   // filmstrip toggle, star picker
    private var topBarShowUtilities: Bool { contentWidth >= 520 }   // folder, slideshow

    /// macOS Finder-style status bar for the compact window, pinned to the
    /// window's bottom edge: filename and position on the left, photo facts
    /// (dimensions, file size, type) on the right.
    private var compactStatusBar: some View {
        HStack(spacing: 10) {
            Text(photo?.filename ?? "—")
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityLabel(photo?.filename ?? "No photo")
            Text("·")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("\(index + 1) of \(photos.count)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 16)
            Text(statusDimensionText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Text(statusFileSizeText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Text(statusTypeText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: statusBarInset)
        .glassSurface(cornerRadius: 0)
    }

    private var statusDimensionText: String {
        guard let p = photo else { return "" }
        if p.width > 1 && p.height > 1 { return "\(p.width) × \(p.height) px" }
        guard let size = image?.size,
              size.width > 1, size.height > 1 else { return "" }
        let w = Int(size.width.rounded())
        let h = Int(size.height.rounded())
        return "\(w) × \(h) px"
    }

    private var statusFileSizeText: String {
        guard let p = photo else { return "" }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: p.path))?[.size] as? Int64 ?? 0
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var statusTypeText: String {
        photo.flatMap { p in
            p.path.split(separator: ".").last.map { $0.uppercased() }
        } ?? ""
    }


    /// Close / minimize / maximize, drawn like the macOS traffic lights so the
    /// compact window still behaves like a normal window.
    private var windowControls: some View {
        HStack(spacing: 8) {
            trafficLight(Color(red: 1.00, green: 0.37, blue: 0.34),
                         symbol: "xmark",
                         help: "Close viewer (Esc)") { onClose() }
            trafficLight(Color(red: 1.00, green: 0.74, blue: 0.18),
                         symbol: "minus",
                         help: "Minimize") { targetWindow?.miniaturize(nil) }
            trafficLight(Color(red: 0.15, green: 0.79, blue: 0.25),
                         symbol: "arrow.up.left.and.arrow.down.right",
                         help: isFullScreen ? "Exit full screen (F)" : "Enter full screen (F)") {
                toggleFullScreen()
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
    }

    private func trafficLight(_ color: Color,
                              symbol: String,
                              help: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(color)
                Image(systemName: symbol)
                    .font(.system(size: 6.5, weight: .black))
                    .foregroundStyle(.black.opacity(0.55))
            }
            .frame(width: 13, height: 13)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func iconButton(_ symbol: String,
                            help: String,
                            active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(ViewerIconButtonStyle(active: active))
        .help(help)
        .accessibilityLabel(help)
    }

    private func starPicker(for p: Photo) -> some View {
        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { s in
                Button {
                    library.setRating([p.id], rating: p.rating == s ? 0 : s)
                } label: {
                    Image(systemName: s <= p.rating ? "star.fill" : "star")
                        .font(.system(size: 12))
                        .foregroundStyle(s <= p.rating ? .yellow : .secondary)
                        .frame(width: 18, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(p.rating == s ? "Clear rating" : "Rate \(s) star\(s == 1 ? "" : "s")")
                .accessibilityLabel(p.rating == s ? "Clear rating" : "Rate \(s) star\(s == 1 ? "" : "s")")
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 2) {
            iconButton("minus.magnifyingglass", help: "Zoom out (−)") { zoomBy(1 / 1.25) }
                .disabled(zoom <= 1.001)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { fitToWindow() }
            } label: {
                Text(zoom > 1.001 ? "\(Int((zoom * 100).rounded()))%" : "Fit")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .frame(minWidth: 42, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Fit to window (0)")
            .accessibilityLabel("Fit to window")

            iconButton("plus.magnifyingglass", help: "Zoom in (+)") { zoomBy(1.25) }
        }
    }

    // MARK: - Viewer settings

    private var viewerSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Viewer Settings")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Filmstrip size", systemImage: "rectangle.bottomthird.inset.filled")
                        .font(.callout)
                    Spacer()
                    Text("\(Int(filmstripThumbSize)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $filmstripThumbSize, in: 48...140, step: 4)
            }

            Toggle("Show top bar", isOn: $showTopBar)
                .toggleStyle(.switch)
                .controlSize(.small)

            Toggle("Show filmstrip", isOn: $showFilmstrip)
                .toggleStyle(.switch)
                .controlSize(.small)

            Divider()

            Toggle("Start with controls hidden", isOn: $startHidden)
                .toggleStyle(.switch)
                .controlSize(.small)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Label("Slideshow interval", systemImage: "play.rectangle")
                    .font(.callout)
                Picker("Slideshow interval", selection: $slideshowInterval) {
                    Text("2 s").tag(2.0)
                    Text("3 s").tag(3.0)
                    Text("5 s").tag(5.0)
                    Text("10 s").tag(10.0)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Divider()

            Button {
                showViewerSettings = false
                showShortcuts = true
            } label: {
                Label("Keyboard Shortcuts…", systemImage: "keyboard")
                    .font(.callout)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 320)
    }

    // MARK: - Filmstrip

    private var filmstrip: some View {
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 6) {
                        ForEach(Array(photos.enumerated()), id: \.element.id) { i, p in
                            // Identify each cell by its photo, never its position:
                            // an index-based identity reuses a cell for a different
                            // file when the folder is rescanned, which used to leave
                            // the old image (and its tooltip) under the new filename.
                            FilmstripCell(photo: p,
                                          selected: p.id == currentPhotoID,
                                          size: filmstripThumb)
                                .id(p.id)
                                .onTapGesture { goTo(i) }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .frame(height: filmstripBarHeight)
                .onChange(of: currentPhotoID) { _, newValue in
                    // Mouse-wheel stepping must not shift the strip under the
                    // pointer; keep its position and just move the highlight.
                    guard Date() >= ScrollZoom.suppressAutoCenterUntil else { return }
                    guard let newValue else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newValue, anchor: .center)
                    }
                }
                .onChange(of: photos.map(\.id)) { _, _ in
                    if let id = currentPhotoID {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
                .onAppear {
                    if let id = currentPhotoID {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }

        }
        .frame(maxWidth: .infinity)
        .glassSurface(cornerRadius: 18)
        .background {
            // Report the strip's exact window frame so the scroll monitor
            // recognises it precisely (no size heuristics).
            FrameReporter { ScrollZoom.filmstripFrame = $0 }
        }
        .padding(.horizontal, isCompactWindow ? 8 : 16)
        .padding(.bottom, filmstripBottomPadding)
    }


    // MARK: - Info panel

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Info", systemImage: "info.circle")
                    .font(.headline)
                Spacer()
                iconButton("xmark", help: "Hide info (I)") { showInfo = false }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)

            Divider().opacity(0.4)

            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    if exif.isEmpty {
                        Text("No metadata")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(exif.enumerated()), id: \.offset) { _, pair in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(pair.0)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(pair.1)
                                .font(.caption)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // One accessibility element per row, otherwise VoiceOver reads the
                        // value twice (textSelection wraps it in a second element).
                        .accessibilityElement(children: .ignore)
                        .accessibilityRepresentation {
                            Text(verbatim: "\(pair.0): \(pair.1)")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }

            Divider().opacity(0.4)

            Button {
                revealInFinder()
            } label: {
                Label("Show in Finder", systemImage: "folder")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Reveal this photo in Finder")
        }
        .frame(width: 252)
        .frame(maxHeight: 520)
        .glassSurface(cornerRadius: 18)
    }

    // MARK: - Edit panel

/// A collapsible section header with a chevron arrow. Main sections start
/// expanded; everything else starts collapsed so the panel is short and the
/// important controls stay on top without endless scrolling.
private struct AdjustSection<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    let content: Content

    init(title: String, expanded: Binding<Bool>, @ViewBuilder content: () -> Content) {
        self.title = title
        self._expanded = expanded
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Collapse \(title)" : "Expand \(title)")
            if expanded { content }
        }
    }
}

/// A slider row whose value can also be typed in directly: the number beside
/// the label is a small editable field (Return commits, focus-loss commits,
/// values outside the range are clamped). Typing updates the same recipe value
/// as dragging the slider.
private struct NumericSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var numberFormat: String = "%+.2f"
    var suffix: String = ""
    let commit: () -> Void

    @State private var text = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title).font(.callout)
                Spacer()
                TextField("", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.mini)
                    .multilineTextAlignment(.trailing)
                    .font(.caption.monospacedDigit())
                    .frame(width: 54)
                    .focused($fieldFocused)
                    .onSubmit(submit)
                    .onChange(of: fieldFocused) { _, focused in
                        if focused {
                            text = String(format: numberFormat, value)
                        } else {
                            submit()
                        }
                    }
                if !suffix.isEmpty {
                    Text(suffix)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            // No `step:` — macOS 26 draws tick marks below the track, and tight
            // steps fuse into a solid white line (seen under Straighten).
            Slider(value: $value, in: range)
                .controlSize(.small)
                .onChange(of: value) { _, _ in commit() }
                .onChange(of: value) { _, newValue in
                    // Keep the field in sync while sliding, but never fight the
                    // user's typing.
                    if !fieldFocused {
                        text = String(format: numberFormat, newValue)
                    }
                }
        }
        .onAppear { text = String(format: numberFormat, value) }
    }

    private func submit() {
        // Accept "0.3" and "0,3" alike; ignore anything non-numeric.
        let normalized = text.replacingOccurrences(of: ",", with: ".")
        if let parsed = Double(normalized) {
            let clamped = min(max(parsed, range.lowerBound), range.upperBound)
            if clamped != value {
                value = clamped   // onChange fires commit()
            }
        }
        text = String(format: numberFormat, value)
    }
}

    // MARK: - Adjustment presets

    private var allPresets: [PhotoPreset] { PresetLibrary.builtins + userPresets }

    /// Curated looks + the user's saved settings, each shown with a live
    /// thumbnail of the current photo so the look is obvious before applying.
    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Presets")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button {
                    newPresetName = ""
                    showSavePreset = true
                } label: {
                    Image(systemName: "plus.square.on.square")
                }
                .buttonStyle(.plain)
                .disabled(recipe.isIdentity)
                .help("Save the current adjustments as a preset")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 6)], spacing: 6) {
                ForEach(allPresets) { preset in
                    presetTile(preset)
                }
            }
            .task(id: photo?.id) {
                // Live thumbnails: the current photo rendered with each preset's
                // look, small and cheap. Re-runs per photo, on a utility queue.
                guard let p = photo else { return }
                let path = p.path
                let presets = allPresets
                let thumbs = await Task.detached(priority: .utility) {
                    var out: [UUID: NSImage] = [:]
                    for preset in presets {
                        if let img = Editor.render(path: path, recipe: preset.recipe, maxPixel: 132) {
                            out[preset.id] = img
                        }
                    }
                    return out
                }.value
                presetThumbs = thumbs
            }
        }
    }

    private func presetTile(_ preset: PhotoPreset) -> some View {
        VStack(spacing: 3) {
            ZStack {
                Rectangle().fill(Color.gray.opacity(0.25))
                if let thumb = presetThumbs[preset.id] {
                    Image(nsImage: thumb)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: preset.isBuiltin ? "sparkles" : "heart.text.square")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 62, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
            }
            Text(preset.name)
                .font(.caption2)
                .lineLimit(1)
                .frame(width: 62)
        }
        .contentShape(Rectangle())
        .onTapGesture { applyPreset(preset) }
        .contextMenu {
            Button("Apply") { applyPreset(preset) }
            if !preset.isBuiltin {
                Divider()
                Button("Delete Preset", role: .destructive) { deleteUserPreset(preset) }
            }
        }
        .help("Apply \(preset.name)")
    }

    /// Presets carry the "look" only — the photo's own rotation, crop,
    /// straighten and markups are never touched.
    private func applyPreset(_ preset: PhotoPreset) {
        let src = preset.recipe
        recipe.exposure = src.exposure
        recipe.brightness = src.brightness
        recipe.contrast = src.contrast
        recipe.fillLight = src.fillLight
        recipe.highlights = src.highlights
        recipe.shadows = src.shadows
        recipe.warmth = src.warmth
        recipe.saturation = src.saturation
        recipe.sharpen = src.sharpen
        recipe.vignette = src.vignette
        recipe.filter = src.filter
        recipe.autoEnhance = src.autoEnhance
        commit()
    }

    private func saveUserPreset(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        // A saved preset is the current look, without this photo's geometry.
        var snapshot = recipe
        snapshot.rotation = 0
        snapshot.flipH = false
        snapshot.crop = nil
        snapshot.straighten = 0
        snapshot.markups = []
        let preset = PhotoPreset(name: name, recipe: snapshot)
        userPresets.append(preset)
        PresetLibrary.saveUserPresets(userPresets)
    }

    private func deleteUserPreset(_ preset: PhotoPreset) {
        userPresets.removeAll { $0.id == preset.id }
        PresetLibrary.saveUserPresets(userPresets)
        presetThumbs[preset.id] = nil
    }

    private func editSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String = "%+.2f", suffix: String = "") -> some View {
        NumericSliderRow(title: title, value: value, range: range,
                         numberFormat: format, suffix: suffix, commit: { commit() })
    }

    // Compact Preview-style adjustments: small like Preview's panel (248), not 280.
    private var editPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Adjust", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                // Undo / redo beside the header controls — always visible.
                Button { undoEdit() } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .disabled(recipeHistory.isEmpty)
                .help("Undo last edit (⌘Z)")
                Button { redoEdit() } label: {
                    Image(systemName: "arrow.uturn.forward")
                }
                .buttonStyle(.plain)
                .disabled(recipeRedo.isEmpty)
                .help("Redo last edit (⇧⌘Z)")
                iconButton("xmark", help: "Close adjustments (E)") { showEdit = false }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)

            Divider().opacity(0.4)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    AdjustSection(title: "Presets", expanded: sectionOpen("presets")) {
                        presetsSection
                    }

                    Divider()

                    Button {
                        previewMarkupsRepair()
                    } label: {
                        Label(isMarkup ? "Hide markup" : "Markup (Preview)", systemImage: "pencil.and.scribble")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(isMarkup ? Color.accentColor : nil)

                    if isMarkup {
                        HStack(spacing: 6) {
                            Picker("Tool", selection: $markupTool) {
                                ForEach(MarkupType.allCases, id: \.rawValue) { t in
                                    Image(systemName: markupToolIcon(t)).tag(t)
                                }
                            }
                            .pickerStyle(.menu).labelsHidden()
                            ColorPicker("", selection: Binding(
                                get: { colorFromHex(markupColor) },
                                set: { c in markupColor = hexFrom(c) }
                            ))
                            .frame(width: 28, height: 28)
                            Slider(value: $markupStroke, in: 1...10, step: 0.5)
                                .frame(width: 80)
                            Button {
                                recipe.markups.removeLast()
                                commit()
                            } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.plain)
                            .disabled(recipe.markups.isEmpty)
                            .help("Undo last markup")
                        }
                        .font(.caption)
                        Picker("Tool", selection: $markupTool) {
                            ForEach(MarkupType.allCases, id: \.rawValue) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        Text("Drag on the photo to draw. Text asks for content on drop.")
                            .font(.caption2).foregroundStyle(.secondary)
                        Button("Clear all markup", role: .destructive) {
                            recipe.markups.removeAll()
                            commit()
                        }
                        .buttonStyle(.plain).font(.caption)
                    }

                    Divider()

                    Toggle("I'm Feeling Lucky", isOn: Binding(
                        get: { recipe.autoEnhance },
                        set: { recipe.autoEnhance = $0; commit() }
                    ))
                    .font(.callout)
                    .help("One-click auto enhance")

                    Divider()

                    AdjustSection(title: "Light", expanded: sectionOpen("light")) {
                        VStack(alignment: .leading, spacing: 8) {
                            editSlider("Exposure", value: Binding(get: { recipe.exposure }, set: { recipe.exposure = $0 }), range: -2...2)
                            editSlider("Fill light", value: Binding(get: { recipe.fillLight }, set: { recipe.fillLight = $0 }), range: -1...1)
                            editSlider("Highlights", value: Binding(get: { recipe.highlights }, set: { recipe.highlights = $0 }), range: -1...1)
                            editSlider("Shadows", value: Binding(get: { recipe.shadows }, set: { recipe.shadows = $0 }), range: -1...1)
                            editSlider("Brightness", value: Binding(get: { recipe.brightness }, set: { recipe.brightness = $0 }), range: -1...1)
                            editSlider("Contrast", value: Binding(get: { recipe.contrast }, set: { recipe.contrast = $0 }), range: -1...1)
                            editSlider("Straighten", value: Binding(
                                get: { recipe.straighten },
                                set: { recipe.straighten = ($0 * 10).rounded() / 10 }), range: -8...8, format: "%+.1f", suffix: "°")
                        }
                    }

                    Divider()

                    AdjustSection(title: "Color", expanded: sectionOpen("color")) {
                        VStack(alignment: .leading, spacing: 8) {
                            editSlider("Warmth", value: Binding(get: { recipe.warmth }, set: { recipe.warmth = $0 }), range: -1...1)
                            editSlider("Saturation", value: Binding(get: { recipe.saturation }, set: { recipe.saturation = $0 }), range: -1...1)
                        }
                    }

                    Divider()

                    AdjustSection(title: "Detail", expanded: sectionOpen("detail")) {
                        VStack(alignment: .leading, spacing: 8) {
                            editSlider("Sharpen", value: Binding(get: { recipe.sharpen }, set: { recipe.sharpen = $0 }), range: 0...1)
                            editSlider("Vignette", value: Binding(get: { recipe.vignette }, set: { recipe.vignette = $0 }), range: 0...1)
                        }
                    }

                    Divider()

                    AdjustSection(title: "Filters", expanded: sectionOpen("filters")) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(PhotoFilter.allCases, id: \.rawValue) { f in
                                    Button(f.displayName) {
                                        recipe.filter = f
                                        commit()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .tint(recipe.filter == f ? Color.accentColor : nil)
                                }
                            }
                        }
                    }

                    Divider()

                    AdjustSection(title: "Preview tools", expanded: sectionOpen("previewtools")) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Button { showResize = true } label: {
                                    Label("Resize…", systemImage: "arrow.up.left.and.arrow.down.right")
                                }
                                Button { showInstantAlpha = true } label: {
                                    Label("Remove Background", systemImage: "wand.and.stars")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            HStack(spacing: 6) {
                        Button {
                            copiedStyle = recipe.encoded
                            UserDefaults.standard.set(copiedStyle, forKey: "galleria.copiedStyle")
                            library.flash("Style copied", seconds: 3)
                        } label: {
                            Label("Copy style", systemImage: "doc.on.doc")
                        }
                        Button {
                            if let s = UserDefaults.standard.string(forKey: "galleria.copiedStyle"),
                               !s.isEmpty {
                                recipe = EditRecipe.decode(s)
                                commit()
                            }
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                        }
                    }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(copiedStyle.isEmpty && UserDefaults.standard.string(forKey: "galleria.copiedStyle") == nil)
                        }
                    }

                    Divider()

                    AdjustSection(title: "Smart tools", expanded: sectionOpen("smarttools")) {
                        VStack(alignment: .leading, spacing: 5) {
                            Button {
                        guard let p = photo else { return }
                        let path = p.path
                        DispatchQueue.global(qos: .userInitiated).async {
                            if let cg = Imaging.baseCGImage(path: path, maxPixel: 1200) {
                                let eyes = FaceDetector.eyeRects(in: cg)
                                let msg = eyes.isEmpty ? "No eyes detected" : "Detected \(eyes.count) eye(s) — applied eye-friendly warmth + slight desaturation"
                                DispatchQueue.main.async {
                                    if !eyes.isEmpty {
                                        recipe.saturation = min(recipe.saturation, -0.05)
                                        recipe.warmth = min(recipe.warmth, 0.05)
                                        commit()
                                    }
                                    library.flash(msg, seconds: 5)
                                }
                            }
                        }
                    } label: {
                        Label("Red-eye assist", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                            Button {
                                NotificationCenter.default.post(name: .galleriaCompare, object: nil)
                            } label: {
                                Label("Compare…", systemImage: "photo.on.rectangle.angled")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    Divider()

                    AdjustSection(title: "Rotate & Flip", expanded: sectionOpen("rotate")) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                        Button { rotate(90) } label: {
                            Label("Left", systemImage: "rotate.left")
                        }
                        Button { rotate(270) } label: {
                            Label("Right", systemImage: "rotate.right")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                            Toggle("Flip horizontally", isOn: Binding(
                                get: { recipe.flipH },
                                set: { recipe.flipH = $0; commit() }
                            ))
                        }
                    }

                    Divider()

                    AdjustSection(title: "Crop", expanded: sectionOpen("crop")) {
                        VStack(alignment: .leading, spacing: 5) {
                            Button(isCropping ? "Cancel crop" : "Start crop") {
                        isCropping.toggle()
                        cropRect = .zero
                        zoom = 1
                        offset = .zero
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Apply crop") {
                        if cropRect.width > 0.01 && cropRect.height > 0.01 {
                            recipe.crop = EditRecipe.CropRect(x: cropRect.minX, y: cropRect.minY,
                                                              w: cropRect.width, h: cropRect.height)
                            commit()
                        }
                        isCropping = false
                        cropRect = .zero
                    }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!isCropping || cropRect.width < 0.01)
                        }
                    }

                    Divider()

                    AdjustSection(title: "More", expanded: sectionOpen("more")) {
                        VStack(alignment: .leading, spacing: 5) {
                            Button("Make Collage from folder…") {
                                NotificationCenter.default.post(name: .galleriaMakeCollage, object: nil)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Open Collage Maker")
                        }
                    }
                }
                .padding(10)
            }

            // Persistent footer — Save and Reset are always visible, never
            // hidden inside a collapsed section.
            Divider().opacity(0.4)
            VStack(alignment: .leading, spacing: 5) {
                Button { saveAdjustedCopy() } label: {
                    Label("Save Copy…", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .help("Save a copy with your edits baked in — original is untouched")

                Button { saveToLibrary() } label: {
                    Label("Save to Library", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help("Save the edited copy into Galleria Exports so it appears in the library")

                Button { showReplaceConfirm = true } label: {
                    Label("Replace Original…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(recipe.isIdentity)
                .help("Bake edits into the original file (a backup copy is kept)")

                HStack(spacing: 6) {
                    Button("Reset All") {
                        recipe = .identity
                        commit()
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .foregroundStyle(.red)
                    .help("Discard all edits on this photo")
                    Spacer(minLength: 0)
                }

                if !saveStatus.isEmpty {
                    Text(saveStatus).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(width: 248)
        .frame(maxHeight: 620)
        .glassSurface(cornerRadius: 18)
    }

    private func previewMarkupsRepair() {
        isMarkup.toggle()
        if isMarkup {
            chromeVisible = true
            showEdit = true
        }
    }

    private func markupToolIcon(_ t: MarkupType) -> String {
        switch t {
        case .rect: return "rectangle"
        case .oval: return "circle"
        case .line: return "line.3.horizontal"
        case .arrow: return "arrow.up.right"
        case .text: return "textformat"
        case .freehand: return "scribble"
        }
    }

    private func hexFrom(_ c: Color) -> String {
        // Best-effort: convert via NSColor. NSColor components.
        let ns = NSColor(c)
        let rgb = ns.usingColorSpace(.deviceRGB) ?? ns
        let r = Int(clamp(rgb.redComponent, 0, 1) * 255)
        let g = Int(clamp(rgb.greenComponent, 0, 1) * 255)
        let b = Int(clamp(rgb.blueComponent, 0, 1) * 255)
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { max(lo, min(hi, v)) }

    // MARK: - Behaviour

    /// Fetch every indexed photo in the folder straight from the catalogue so an
    /// active grid filter (search, rating, Favorites) never narrows the viewer.
    /// Re-anchors on the photo being viewed without reloading it unnecessarily.
    private func refreshFolderScope(anchorID: Int64, folder: String) {
        library.loadPhotos(inFolder: folder) { rows in
            guard !rows.isEmpty else { return }
            if rows.map(\.id) != folderPhotos.map(\.id) {
                folderPhotos = rows
            }
            if let i = rows.firstIndex(where: { $0.id == anchorID }) {
                if i != index { index = i }
            } else {
                // The anchor disappeared (file deleted or moved) between opening
                // and this refresh. Move to the nearest surviving photo and make
                // the identity follow it, so the image, filename and tooltip can
                // never disagree with the highlighted thumbnail.
                let fallback = min(max(index, 0), rows.count - 1)
                index = fallback
                let id = rows[fallback].id
                if currentPhotoID != id { currentPhotoID = id }
            }
        }
    }

    /// Change the shown photo, keeping identity and index in sync in one place.
    private func goTo(_ i: Int) {
        guard photos.indices.contains(i) else { return }
        currentPhotoID = photos[i].id
        index = i
    }

    private func step(_ delta: Int) {
        goTo(index + delta)
    }

    private func zoomBy(_ factor: CGFloat) {
        zoom = min(max(zoom * factor, 1), 12)
        if zoom <= 1 { offset = .zero }
    }

    /// Zoom while keeping the point under the pointer fixed (Google Photos-style
    /// wheel zoom). `windowPoint` is in AppKit window coordinates.
    private func zoomAnchored(to newZoom: CGFloat, at windowPoint: CGPoint) {
        let clamped = min(max(newZoom, 1), 12)
        guard let content = targetWindow?.contentView else {
            zoom = clamped
            if clamped <= 1 { offset = .zero }
            return
        }
        if clamped <= 1.001 {
            zoom = 1
            offset = .zero
            return
        }
        let bounds = content.bounds
        let d = CGSize(width: windowPoint.x - bounds.midX,
                       height: -(windowPoint.y - bounds.midY))
        let factor = clamped / max(zoom, 0.001)
        offset = CGSize(
            width: offset.width * factor + d.width * (1 - factor),
            height: offset.height * factor + d.height * (1 - factor)
        )
        zoom = clamped
    }

    private func toggleSlideshow() {
        slideshow.toggle()
        slideshowTask?.cancel()
        slideshowTask = nil
        if slideshow { startSlideshow() }
    }

    private func startSlideshow() {
        slideshowTask = Task { @MainActor in
            while !Task.isCancelled {
                let interval = max(1, slideshowInterval)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { break }
                guard !photos.isEmpty else { break }
                if index >= photos.count - 1 {
                    goTo(0)
                } else {
                    step(1)
                }
            }
        }
    }

    private func fitToWindow() {
        zoom = 1
        offset = .zero
    }

    private func toggleZoom() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if zoom > 1 {
                zoom = 1
                offset = .zero
            } else {
                zoom = 2.5
            }
        }
    }

    private func toggleFullScreen() {
        targetWindow?.toggleFullScreen(nil)
    }

    // MARK: - Window presentation

    /// Hide the native toolbar and then enter the requested presentation. The
    /// toolbar is managed through AppKit: toggling it through SwiftUI's toolbar
    /// modifier makes macOS drop out of full screen when the catalogue refreshes.
    private func applyPresentationOnOpen() {
        // The window may not be main yet when the viewer appears; the chrome
        // rules need a concrete window, so retry briefly until one resolves.
        applyViewerWindowRules(retries: 8)
        // Every photo opens full screen: the compact photo-shaped window
        // cropped the chrome on long images. A single request is enough;
        // retrying during the full-screen animation can wedge AppKit.
        enterFullScreenOnOpen()
    }

    /// Hide the native window buttons (the glass bar carries its own) and set
    /// the resize floor: never allow a window smaller than the fixed chrome
    /// (top bar + status bar) plus a usable photo area, so the photo can never
    /// be cropped or overlapped by the bars.
    private func applyViewerWindowRules(retries: Int) {
        guard let w = targetWindow else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    applyViewerWindowRules(retries: retries - 1)
                }
            }
            return
        }
        if ViewerWindowMemory.toolbarVisible == nil || w.styleMask.contains(.resizable) {
            ViewerWindowMemory.toolbarVisible = w.toolbar?.isVisible
        }
        savedToolbarVisible = ViewerWindowMemory.toolbarVisible
        w.toolbar?.isVisible = false
        // The glass bar carries its own traffic lights; the native ones would
        // duplicate them (and reappear over the photo when the pointer touches
        // the screen's top edge in full screen).
        w.standardWindowButton(.closeButton)?.isHidden = true
        w.standardWindowButton(.miniaturizeButton)?.isHidden = true
        w.standardWindowButton(.zoomButton)?.isHidden = true
        if savedContentMinSize == nil { savedContentMinSize = w.contentMinSize }
        w.contentMinSize = NSSize(width: 460, height: 400)
    }

    /// Full screen on open: used when the viewer opens in the immersive
    /// presentation, or when a long photo needs the whole screen (it never
    /// fits a compact photo-shaped window). A single request is enough;
    /// retrying during the full-screen animation can wedge AppKit's transition.
    private func enterFullScreenOnOpen() {
        guard !isFullScreen else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !isFullScreen else { return }
            guard let w = targetWindow else { return }
            // Long photos enter full screen straight from the grid window, so
            // the compact pass never ran for this window. Strip every piece of
            // native chrome BEFORE toggling, otherwise the title bar/toolbar
            // flash and can read as a second menu over the photo.
            w.toolbar?.isVisible = false
            w.styleMask.insert(.fullSizeContentView)
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            w.toggleFullScreen(nil)
        }
    }

    /// Retry compacting after a full-screen transition settles. One timer runs
    /// at a time so rapid re-entry cannot stack dozens of toggles.
    @State private var compactRetryScheduled = false
    private func scheduleCompactRetry() {
        guard !compactRetryScheduled else { return }
        compactRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            compactRetryScheduled = false
            guard isCompactPresentation else { return }
            applyCompactWindow()
        }
    }

    /// Size the window to the photo and remove every non-photo pixel from the
    /// window: transparent title bar, no toolbar, optional floating corner
    /// buttons. The result is the photo at its own aspect ratio, edge to edge.
    private func applyCompactWindow() {
        guard isCompactPresentation else { return }
        guard let w = targetWindow else { return }

        // AppKit aborts if the style mask is touched while a window is moving
        // into or out of a native full-screen state (e.g. the grid relaunched
        // into full screen). Wait until the transition itself is over, then
        // retry — a single retry chain, never a full-screen re-toggle loop.
        if ViewerWindowMemory.fullScreenTransitioning {
            scheduleCompactRetry()
            return
        }
        if w.styleMask.contains(.fullScreen) {
            w.toggleFullScreen(nil)
            scheduleCompactRetry()
            return
        }

        let firstApply = !compactApplied
        if firstApply {
            compactApplied = true
            // Reuse the grid's window chrome across photo switches. Only a
            // normal, resizable grid window is worth re-capturing.
            if ViewerWindowMemory.frame == nil || w.styleMask.contains(.resizable) {
                ViewerWindowMemory.frame = w.frame
                ViewerWindowMemory.styleMask = w.styleMask
                ViewerWindowMemory.titleVisibility = w.titleVisibility
                ViewerWindowMemory.titlebarTransparent = w.titlebarAppearsTransparent
                ViewerWindowMemory.contentMinSize = w.contentMinSize
            }
            savedWindowFrame = ViewerWindowMemory.frame
            savedStyleMask = ViewerWindowMemory.styleMask
            savedTitleVisibility = ViewerWindowMemory.titleVisibility
            savedTitlebarTransparent = ViewerWindowMemory.titlebarTransparent
            savedContentMinSize = ViewerWindowMemory.contentMinSize
            savedToolbarVisible = ViewerWindowMemory.toolbarVisible
        }

        w.toolbar?.isVisible = false
        w.titleVisibility = .hidden
        w.backgroundColor = .black
        // Let the window shrink to a small photo; the grid's minimum must not
        // leak into the compact presentation.
        w.contentMinSize = NSSize(width: 120, height: 120)

        // The compact window always uses floating glass chrome: the photo runs
        // edge to edge and ONE top bar carries the photo controls plus the
        // traffic lights. A native title bar stacked above the glass bar gave
        // two overlapping bars — that mode is gone.
        w.styleMask.insert(.fullSizeContentView)
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = zoom <= 1.001

        w.standardWindowButton(.closeButton)?.isHidden = true
        w.standardWindowButton(.miniaturizeButton)?.isHidden = true
        w.standardWindowButton(.zoomButton)?.isHidden = true

        // The compact window is the photo. Lock its shape so a stray resize can
        // never letterbox or distort the image.
        if !w.styleMask.contains(.fullScreen) {
            w.styleMask.remove(.resizable)
        }

        resizeCompactWindow(animated: !firstApply)
    }

    /// Resize the window so its content is exactly the photo's shape. The window
    /// is anchored to the bottom centre of the visible frame (not the centre),
    /// so the filmstrip — pinned to the window bottom — stays at the same screen
    /// Y when photos of different aspect ratios change the window height.
    private func resizeCompactWindow(animated: Bool = true) {
        // Only size the window after the compact presentation has captured the
        // grid's frame and chrome. Otherwise a fast image load would resize the
        // window first, and closing the viewer would "restore" the compact size.
        guard isCompactWindow, compactApplied, let w = targetWindow else { return }
        guard let contentSize = compactContentSize(for: photo) else { return }

        let screen = w.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1470, height: 900)

        // With a transparent full-size content view the frame is the photo; with
        // the native title bar the content area must be the photo's size. Add the
        // fixed chrome strips so the photo itself stays photo-sized inside a
        // window that also contains its filmstrip/top bar.
        let titlebar: CGFloat = 0
        let chromeH: CGFloat = (showFilmstrip ? filmstripBarHeight + filmstripBottomPadding : 0)
            + (chromeVisible && showTopBar ? 64 : 0)
            + statusBarInset

        // Shrink the content until the whole frame (photo + chrome strips) fits
        // the visible screen: a tall photo used to push its filmstrip and caption
        // below the screen edge.
        var size = NSSize(width: contentSize.width, height: contentSize.height)
        let availH = max(300, visible.height * 0.96 - titlebar - chromeH)
        if size.height > availH {
            let factor = availH / size.height
            size = NSSize(width: (size.width * factor).rounded(),
                          height: (size.height * factor).rounded())
        }

        let frameSize = NSSize(width: size.width,
                               height: size.height + titlebar + chromeH)
        // Bottom-anchored: filmstrip stays at a fixed screen Y while photo grows/shrinks above it.
        let origin = NSPoint(x: visible.midX - frameSize.width / 2,
                             y: visible.minY + 24)
        let frame = NSRect(origin: origin, size: frameSize)

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                w.animator().setFrame(frame, display: true)
            }
        } else {
            w.setFrame(frame, display: true)
        }

    }

    /// The photo's own pixel size, scaled down only when it would not fit on the
    /// screen. Small photos are shown at 1:1 rather than blown up.
    private func compactContentSize(for photo: Photo?) -> NSSize? {
        guard let photo else { return nil }
        var pixel = CGSize(width: photo.width, height: photo.height)
        if pixel.width <= 0 || pixel.height <= 0,
           let size = Imaging.pixelSize(path: photo.path) {
            pixel = size
        }
        if pixel.width <= 0 || pixel.height <= 0,
           let img = image {
            pixel = img.size
        }
        guard pixel.width > 1, pixel.height > 1 else { return nil }

        let screen = targetWindow?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1470, height: 900)
        let maxW = visible.width * 0.9
        let maxH = visible.height * 0.9
        let scale = min(1, maxW / pixel.width, maxH / pixel.height)
        var size = NSSize(width: (pixel.width * scale).rounded(),
                          height: (pixel.height * scale).rounded())

        // Never open a postage stamp — but never grow past the screen either.
        let minSide: CGFloat = 360
        if size.width < minSide || size.height < minSide {
            let grow = max(minSide / max(size.width, 1), minSide / max(size.height, 1))
            size = NSSize(width: (size.width * grow).rounded(),
                          height: (size.height * grow).rounded())
            let clamp = min(1, maxW / max(size.width, 1), maxH / max(size.height, 1))
            if clamp < 1 {
                size = NSSize(width: (size.width * clamp).rounded(),
                              height: (size.height * clamp).rounded())
            }
        }
        return size
    }

    /// Undo everything the viewer changed on the shared window, so the grid
    /// gets its normal window (frame, title bar, traffic lights, toolbar) back.
    private func restoreWindowChrome() {
        guard let w = targetWindow else { return }
        if ViewerWindowMemory.fullScreenTransitioning {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { restoreWindowChrome() }
            return
        }
        if w.styleMask.contains(.fullScreen) {
            // Leave full screen first, then put the grid's window back the way it was.
            w.toggleFullScreen(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
                restoreCompactState(on: w)
            }
        } else {
            restoreCompactState(on: w)
        }
    }

    private func restoreCompactState(on w: NSWindow) {
        // Always restore the grid's native chrome: with every photo opening
        // full screen, the viewer hides the window buttons up front, so the
        // grid gets them back unconditionally on close.
        w.styleMask.remove(.fullSizeContentView)
        w.titleVisibility = .visible
        w.titlebarAppearsTransparent = false
        w.isMovableByWindowBackground = false
        w.standardWindowButton(.closeButton)?.isHidden = false
        w.standardWindowButton(.miniaturizeButton)?.isHidden = false
        w.standardWindowButton(.zoomButton)?.isHidden = false
        if let mask = savedStyleMask { w.styleMask = mask; savedStyleMask = nil }
        if let frame = savedWindowFrame, !w.styleMask.contains(.fullScreen) {
            w.setFrame(frame, display: true)
            savedWindowFrame = nil
        }
        w.contentMinSize = savedContentMinSize ?? NSSize(width: 0, height: 0)
        savedContentMinSize = nil
        compactApplied = false
        if let visible = savedToolbarVisible {
            w.toolbar?.isVisible = visible
            savedToolbarVisible = nil
        }
    }

    private func revealInFinder() {
        guard let p = photo else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p.path)])
    }

    private func rotate(_ deg: Int) {
        recipe.rotation = (recipe.rotation + deg) % 360
        commit()
    }

    private func commit() {
        guard let p = photo else { return }
        // Record the previous state as one undo step. Rapid slider changes are
        // coalesced into a single step so one drag = one undo.
        if recipe != lastCommittedRecipe {
            let now = Date()
            if recipeHistory.isEmpty || now.timeIntervalSince(lastCommitTime) > 0.5 {
                recipeHistory.append(lastCommittedRecipe)
                if recipeHistory.count > 60 { recipeHistory.removeFirst() }
            }
            recipeRedo.removeAll()
            lastCommittedRecipe = recipe
            lastCommitTime = now
        }
        library.saveEdit(recipe, for: p.id)
        reloadImage()
    }

    /// Applies a recipe from undo/redo without touching the history stacks.
    private func applyRecipe(_ r: EditRecipe) {
        recipe = r
        lastCommittedRecipe = r
        guard let p = photo else { return }
        library.saveEdit(r, for: p.id)
        reloadImage()
    }

    private func undoEdit() {
        guard let previous = recipeHistory.popLast() else { return }
        recipeRedo.append(recipe)
        applyRecipe(previous)
        library.flash("Undo", seconds: 1.5)
    }

    private func redoEdit() {
        guard let next = recipeRedo.popLast() else { return }
        recipeHistory.append(recipe)
        applyRecipe(next)
        library.flash("Redo", seconds: 1.5)
    }

    /// New photo: start a fresh history (its edits are loaded separately).
    private func resetEditHistory() {
        recipeHistory.removeAll()
        recipeRedo.removeAll()
        lastCommittedRecipe = recipe
        lastCommitTime = .distantPast
    }

    // MARK: - Save adjusted copies

    private var exportFolder: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Galleria Exports", isDirectory: true)
    }

    /// Saves a full-resolution copy with edits baked in wherever the user
    /// chooses. The original file is never touched.
    private func saveAdjustedCopy() {
        guard let p = photo else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\( (p.filename as NSString).deletingPathExtension )-edited.png"
        panel.allowedContentTypes = [.png, .jpeg]
        panel.message = "Save a copy with your edits baked in (original stays untouched)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saveStatus = "Saving…"
        let recipeSnapshot = recipe
        let path = p.path
        let isJPEG = url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "jpeg"
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Editor.export(path: path, recipe: recipeSnapshot, to: url,
                                   maxPixel: 6000, quality: isJPEG ? 0.92 : 1.0)
            DispatchQueue.main.async {
                saveStatus = ok ? "Saved copy to \(url.lastPathComponent)" : "Save failed — check file permissions"
            }
        }
    }

    /// Saves the edited copy into the watched Galleria Exports folder so it
    /// appears in the library automatically a second later.
    private func saveToLibrary() {
        guard let p = photo else { return }
        try? FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        let stem = (p.filename as NSString).deletingPathExtension
        var dest = exportFolder.appendingPathComponent("\(stem)-edited.png")
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = exportFolder.appendingPathComponent("\(stem)-edited-\(n).png")
            n += 1
        }
        saveStatus = "Saving…"
        let recipeSnapshot = recipe
        let path = p.path
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Editor.export(path: path, recipe: recipeSnapshot, to: dest,
                                   maxPixel: 6000, quality: 1.0)
            DispatchQueue.main.async {
                saveStatus = ok ? "Saved to Galleria Exports — appears in library shortly" : "Save failed"
            }
        }
    }

    /// Bakes the edits into the original file, keeping a timestamped backup
    /// beside it first. Confirmation is requested by the caller.
    private func replaceOriginal() {
        guard let p = photo else { return }
        let original = URL(fileURLWithPath: p.path)
        let backup = original.deletingPathExtension()
            .appendingPathExtension("\(original.pathExtension).galleria-backup-\(Int(Date().timeIntervalSince1970))")
        saveStatus = "Replacing original…"
        let recipeSnapshot = recipe
        let path = p.path
        DispatchQueue.global(qos: .userInitiated).async {
            // Keep a backup first — never lose the original pixels.
            try? FileManager.default.copyItem(at: original, to: backup)
            let tmp = original.deletingLastPathComponent()
                .appendingPathComponent(".\(UUID().uuidString).\(original.pathExtension)")
            let ok = Editor.export(path: path, recipe: recipeSnapshot, to: tmp,
                                   maxPixel: 6000, quality: 0.92)
            if ok {
                _ = try? FileManager.default.replaceItemAt(original, withItemAt: tmp)
            } else {
                try? FileManager.default.removeItem(at: tmp)
            }
            DispatchQueue.main.async {
                saveStatus = ok
                    ? "Original updated — backup at \(backup.lastPathComponent)"
                    : "Replace failed — original untouched"
                if ok { reloadImage() }
            }
        }
    }

    private func resetView() {
        zoom = 1
        offset = .zero
        panStart = nil
        isCropping = false
        cropRect = .zero
        exif = []
        hiResTask?.cancel()
        hiResTask = nil
        hiResRendered = false
        recipeHistory.removeAll()
        recipeRedo.removeAll()
        lastCommitTime = .distantPast
    }

    /// Decode cap for the on-screen render. The first paint uses 3000px (fast
    /// open); once the user zooms in, one sharper decode replaces it so text is
    /// readable. The cap keeps memory bounded: ≤ 10000px on the long side and
    /// ≤ 48 MP overall.
    private var hiResPixelCap: CGFloat {
        guard let p = photo else { return 3000 }
        let w = CGFloat(max(p.width, 1)), h = CGFloat(max(p.height, 1))
        if w <= 0 || h <= 0 { return 3000 }
        let long = max(w, h)
        var cap = min(long, 10000)
        let area = w * h
        if area > 48_000_000 {
            // Too many pixels for memory: scale the cap down proportionally.
            cap = min(cap, long * sqrt(48_000_000 / area))
        }
        return max(cap, 3000)
    }

    private func load() {
        guard let p = photo else { image = nil; backdrop = nil; return }
        isLoading = true

        let path = p.path
        let mtime = p.mtime

        // Blurred backdrop: a small thumbnail is plenty once it is blurred.
        // Load it synchronously so the backdrop (and its blur) is present on
        // the very first frame — otherwise fullscreen shows black bars until
        // the async thumbnail finishes (or forever if it fails).
        if let cached = ThumbnailService.shared.cachedThumbnail(path: path, mtime: mtime) {
            backdrop = cached
        } else if let cg = Imaging.baseCGImage(path: path, maxPixel: 420) {
            backdrop = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else {
            backdrop = nil
        }
        Task {
            let thumb = await ThumbnailService.shared.thumbnail(path: path, mtime: mtime, size: 420)
            await MainActor.run {
                if photo?.id == p.id { backdrop = thumb }
            }
        }

        Task {
            // Never block the main thread on the catalogue queue: a folder scan
            // may be using it.
            let r = await library.loadEditAsync(for: p.id)
            await MainActor.run {
                guard photo?.id == p.id else { return }
                recipe = r
                lastCommittedRecipe = r
                recipeHistory.removeAll()
                recipeRedo.removeAll()
                DispatchQueue.global(qos: .userInitiated).async {
                    let img = Editor.render(path: path, recipe: r, maxPixel: 3000)
                    let meta = Imaging.exif(path: path)
                    let size = Imaging.pixelSize(path: path)
                    DispatchQueue.main.async {
                        guard photo?.id == p.id else { return }
                        image = img
                        exif = meta
                        isLoading = false
                        if let s = size, p.width == 0 {
                            library.setDimensions(photoID: p.id, width: Int(s.width), height: Int(s.height))
                        }
                        // The compact window is the photo: keep its shape in sync.
                        if isCompactWindow { resizeCompactWindow() }
                    }
                }
            }
        }
    }

    private func reloadImage() {
        guard let p = photo else { return }
        let path = p.path
        let r = recipe
        let cap = hiResRendered ? hiResPixelCap : 3000
        DispatchQueue.global(qos: .userInitiated).async {
            let img = Editor.render(path: path, recipe: r, maxPixel: cap)
            DispatchQueue.main.async {
                guard photo?.id == p.id else { return }
                image = img
            }
        }
    }

    /// One sharper decode per photo after the user zooms in: the 3000px first
    /// paint is quick but soft on big images (a 13780px-tall screenshot is
    /// downscaled 4.6×); this restores true pixels so text is readable.
    private func scheduleHiResRender() {
        guard !hiResRendered, zoom > 1.6, let p = photo else { return }
        let path = p.path
        let id = p.id
        let cap = hiResPixelCap
        let r = recipe
        hiResTask?.cancel()
        hiResTask = Task {
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            let img = await Task.detached(priority: .userInitiated) {
                Editor.render(path: path, recipe: r, maxPixel: cap)
            }.value
            await MainActor.run {
                guard !Task.isCancelled, photo?.id == id, let img else { return }
                image = img
                hiResRendered = true
            }
        }
    }

    private func installKeyMonitor() {
        scrollMonitor = ScrollZoom.install { ctx in
            guard !isCropping else { return false }

            // Over the filmstrip: vertical wheel steps through photos, while a
            // horizontal swipe keeps the strip's own scrolling.
            if ctx.overFilmstrip {
                guard abs(ctx.deltaY) > abs(ctx.deltaX) else { return false }
                let now = Date()
                if now.timeIntervalSince(ScrollZoom.lastFilmstripStep) < 0.22 { return true }
                ScrollZoom.filmstripAccum += ctx.deltaY
                if abs(ScrollZoom.filmstripAccum) >= 8 {
                    // Scroll down on the strip = previous photo (user preference:
                    // reversed from the old mapping), scroll up = next.
                    let direction = ScrollZoom.filmstripAccum > 0 ? -1 : 1
                    ScrollZoom.filmstripAccum = 0
                    ScrollZoom.lastFilmstripStep = now
                    // Keep the strip exactly where it is while the wheel steps
                    // through photos; only the selected highlight moves.
                    ScrollZoom.suppressAutoCenterUntil = now.addingTimeInterval(0.7)
                    step(direction)
                }
                return true
            }

            // Over the info/edit panel or any other scroll view: native scrolling.
            if ctx.overScrollView || ScrollZoom.overPanel(ctx.location) { return false }

            // Over the photo: scrolling zooms toward the pointer, fit or zoomed
            // alike. Arrows (and the filmstrip wheel) step through photos.
            let factor = min(max(pow(1.0025, Double(ctx.deltaY)), 0.75), 1.33)
            zoomAnchored(to: zoom * CGFloat(factor), at: ctx.location)
            return true
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            switch event.keyCode {
            case 123: step(-1); return nil                     // ←
            case 124: step(1); return nil                      // →
            case 53:                                           // esc
                if isFullScreen {
                    targetWindow?.toggleFullScreen(nil)
                } else if isCropping {
                    isCropping = false
                    cropRect = .zero
                } else {
                    onClose()
                }
                return nil
            case 49: toggleZoom(); return nil                  // space
            case 24, 69: zoomBy(1.25); return nil              // + / =
            case 27, 78:                                       // − / _
                zoomBy(1 / 1.25)
                return nil
            case 29, 18: fitToWindow(); return nil             // 0 / 1
            case 48, 4:                                        // tab / h — hide/show all chrome
                chromeVisible.toggle()
                return nil
            case 3: toggleFullScreen(); return nil             // f
            case 17: showFilmstrip.toggle(); return nil        // t
            case 11: showTopBar.toggle(); return nil           // b
            case 34: showInfo.toggle(); return nil             // i
            case 14: showEdit.toggle(); return nil             // e
            case 1: toggleSlideshow(); return nil              // s
            case 6:                                            // z — undo / redo with ⌘
                if event.modifierFlags.contains(.command) {
                    if event.modifierFlags.contains(.shift) { redoEdit() }
                    else { undoEdit() }
                    return nil
                }
                return event
            case 47:                                           // . — favorite
                if let p = photo {
                    library.setFavorite([p.id], favorite: !p.favorite)
                }
                return nil
            case 44:                                           // ? (shift-/)
                if event.modifierFlags.contains(.shift) {
                    showShortcuts = true
                    return nil
                }
                return event
            default: return event
            }
        }
    }
}

// MARK: - Glass surface

extension View {
    /// Apple's Liquid Glass on macOS 26+, with a material fallback for older systems.
    @ViewBuilder
    func glassSurface(cornerRadius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }
}

// MARK: - Icon button style

private struct ViewerIconButtonStyle: ButtonStyle {
    var active: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? Color.white : Color.primary)
            .background(
                Circle().fill(
                    active
                    ? Color.accentColor.opacity(configuration.isPressed ? 0.7 : 0.9)
                    : Color.primary.opacity(configuration.isPressed ? 0.20 : 0.08)
                )
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

// MARK: - Scroll wheel behaviour

/// Scroll-wheel / two-finger scrolling over the photo zooms toward the pointer;
/// over the filmstrip it steps previous/next; over the info panel it keeps its
/// normal behaviour. We hit-test before deciding.
private enum ScrollZoom {
    struct Context {
        let deltaX: CGFloat
        let deltaY: CGFloat
        let modifiers: NSEvent.ModifierFlags
        let location: CGPoint
        let overFilmstrip: Bool
        let overScrollView: Bool
    }

    /// Accumulates trackpad deltas so one gentle swipe moves one photo, while a
    /// mouse-wheel notch steps immediately.
    static var filmstripAccum: CGFloat = 0
    static var lastFilmstripStep = Date.distantPast
    /// While the wheel is stepping photos, the strip keeps its scroll offset
    /// instead of animating back to the selected thumbnail.
    static var suppressAutoCenterUntil = Date.distantPast

    /// Exact window frames of the filmstrip and the floating panels, kept
    /// current by FrameReporters. Scroll routing uses these instead of size
    /// heuristics, so hovering the edit panel can never be mistaken for the
    /// filmstrip (and the filmstrip is recognised however the layout changes).
    static var filmstripFrame: CGRect?
    static var editPanelFrame: CGRect?
    static var infoPanelFrame: CGRect?

    static func resetFrames() {
        filmstripFrame = nil
        editPanelFrame = nil
        infoPanelFrame = nil
    }

    static func overPanel(_ point: CGPoint) -> Bool {
        editPanelFrame?.contains(point) == true || infoPanelFrame?.contains(point) == true
    }

    static func install(_ handler: @escaping (Context) -> Bool) -> Any {
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // Synthetic events sometimes carry no window, so hit-test against the key window.
            guard let window = event.window ?? NSApp.keyWindow else { return event }
            let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            let hit = window.contentView?.hitTest(point)
            let scroll = hit.flatMap(enclosingScrollView)
            let context = Context(
                deltaX: event.scrollingDeltaX,
                deltaY: event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12,
                modifiers: event.modifierFlags,
                location: point,
                overFilmstrip: overFilmstrip(at: point, scroll: scroll),
                overScrollView: scroll != nil
            )
            guard context.deltaX != 0 || context.deltaY != 0 else { return event }
            return handler(context) ? nil : event
        }
    }

    private static func enclosingScrollView(_ view: NSView) -> NSScrollView? {
        var v: NSView? = view
        while let current = v {
            if let scroll = current as? NSScrollView { return scroll }
            v = current.superview
        }
        return nil
    }

    private static func overFilmstrip(at point: CGPoint, scroll: NSScrollView?) -> Bool {
        // Prefer the strip's real frame (kept current by a FrameReporter);
        // only fall back to the shape heuristic before the first layout pass.
        if let frame = filmstripFrame {
            return frame.contains(point)
        }
        return scroll.map(isFilmstrip) ?? false
    }

    private static func isFilmstrip(_ scroll: NSScrollView) -> Bool {
        // The filmstrip is a short, wide horizontal strip; the info panel is tall.
        guard let parent = scroll.superview else { return false }
        let frame = scroll.convert(scroll.bounds, to: parent)
        return frame.height <= 180 && frame.width > frame.height * 1.4
    }
}

// MARK: - Filmstrip cell

private struct FilmstripCell: View {
    let photo: Photo
    let selected: Bool
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            // Checkerboard backing: transparent icons stay readable on the
            // dark strip (opaque photos cover it completely).
            TransparencyChecker.Background()
                .clipShape(RoundedRectangle(cornerRadius: 6))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.14),
                              lineWidth: selected ? 2.5 : 1)
        }
        .opacity(selected ? 1 : 0.72)
        .scaleEffect(selected ? 1 : 0.96)
        .animation(.easeInOut(duration: 0.18), value: selected)
        .task(id: "\(photo.id)-\(Int(size))") {
            image = await ThumbnailService.shared.thumbnail(
                path: photo.path, mtime: photo.mtime, size: size * 2
            )
        }
    }
}

// MARK: - Filmstrip hover preview


// MARK: - Keyboard shortcuts sheet

struct ViewerShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let groups: [(String, [(String, String)])] = [
        ("Navigation", [
            ("← / →", "Previous / next photo"),
            ("Scroll on filmstrip", "Previous / next photo"),
            ("Click a thumbnail", "Jump to that photo"),
        ]),
        ("Zoom", [
            ("Scroll on photo", "Zoom in / out at the pointer"),
            ("Pinch", "Zoom in / out"),
            ("+ / −", "Zoom in / out"),
            ("Space", "Toggle fit / 250%"),
            ("0 or 1", "Fit to window"),
            ("Drag", "Pan while zoomed"),
        ]),
        ("View", [
            ("Tab / H", "Hide or show all controls"),
            ("F", "Toggle full screen"),
            ("Double-click", "Toggle full screen"),
            ("T", "Show or hide filmstrip"),
            ("B", "Show or hide top bar"),
            ("I", "Show or hide info"),
            ("E", "Show or hide adjustments"),
            ("S", "Start or pause slideshow"),
            (".", "Add or remove from Favorites"),
        ]),
        ("General", [
            ("Esc", "Exit full screen / close viewer"),
            ("?", "Show this shortcuts sheet"),
        ]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyboard Shortcuts")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(group.0)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)
                            ForEach(Array(group.1.enumerated()), id: \.offset) { _, row in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(row.0)
                                        .font(.system(.callout, design: .monospaced))
                                        .frame(width: 150, alignment: .leading)
                                    Text(row.1)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 460, height: 520)
    }
}

