/*
 * Copyright (c) 2026, Salesforce, Inc.
 * SPDX-License-Identifier: Apache-2.0
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import SwiftUI
import AppKit
import ObjectiveC

enum AppEnvironment {
    #if DEBUG
    static let isDevelopment = true
    static let applicationSupportDirectoryName = "Thread Dev"
    #else
    static let isDevelopment = false
    static let applicationSupportDirectoryName = "Thread"
    #endif
}

enum AppSettings {
    static let yourNamesKey = "yourNames"
    /// Thread Dev. Off until the user opts in on the Tasks settings tab.
    static let personalTasksEnabledKey = "personalTasks.enabled"
    static let selectedEnhanceTemplateKey = "selectedEnhanceTemplate"
    static let sessionNamingTemplateKey = "sessionNamingTemplate"
    static let defaultSessionNamingTemplate = "Session {date} {time}"
    // Whether the Liquid Glass notch overlay hugging the MacBook notch is shown.
    static let notchEnabledKey = "notch.enabled"
    /// How Meeting Starting and Meeting Detected appear: "notch" or "badge".
    static let notificationStyleKey = "notification.style"

    static var usesBadge: Bool {
        switch UserDefaults.standard.string(forKey: notificationStyleKey) {
        case "notch": return false
        case "badge": return true
        default: return !UserDefaults.standard.bool(forKey: notchEnabledKey)
        }
    }
    /// Hide the line while speech is still being recognized. Bubbles appear when finished.
    static let transcriptFinalOnlyKey = "transcript.finalOnly"
    /// Each finished stretch is its own bubble, even when the same person continues.
    static let transcriptBreakLinesKey = "transcript.breakLines"
    /// Point size of the live transcript bubbles. Missing means body size, 13.
    static let transcriptFontSizeKey = "transcript.fontSize"
    // Experimental: label transcript turns with on-screen speaker names read from
    // the meeting window. Off by default; needs Accessibility permission.
    static let speakerNamesKey = "speakerNames.enabled"
    // Preserve the existing storage key so users already prompted for Google
    // Meet are not prompted again when Zoom Web support is added.
    static let browserMuteAccessibilityPromptedKey =
        "googleMeetMute.accessibilityPrompted"
    // One-way copy into Apple Notes for viewing. Off until they turn it on
    // and create a Thread folder.
    static let notesSyncEnabledKey = "notesSync.enabled"
    static let notesSyncAccountKey = "notesSync.account"
    static let notesSyncFolderReadyKey = "notesSync.folderReady"
    /// Opt-in cloud LLM. Off keeps Enhance and Ask on Apple Intelligence.
    /// The API key lives in the Keychain, not here.
    static let bringYourOwnLLMEnabledKey = "llm.bringYourOwn.enabled"
    static let llmProviderKey = "llm.bringYourOwn.provider"
    static let llmModelKey = "llm.bringYourOwn.model"
    static let defaultLLMModel = "gpt-4o-mini"
    static let defaultClaudeModel = "claude-sonnet-4-6"
    static let bringYourOwnTranscriptionEnabledKey = "stt.bringYourOwn.enabled"
    static let transcriptionModelKey = "stt.bringYourOwn.model"
    static let defaultTranscriptionModel = "gpt-4o-mini-transcribe"
    /// Saved terms keep correcting the transcript. Missing means on, so a
    /// glossary people already taught is not silently switched off.
    static let glossaryEnabledKey = "glossary.enabled"
    /// Saved terms correct a meeting transcript. Missing means on, separate
    /// from the dictation switch.
    static let meetingGlossaryEnabledKey = "meeting.glossary"
    /// Extra spoken languages last chosen in the globe. A new note starts here.
    /// The note file itself keeps the set for that note.
    static let noteExtraLanguagesKey = "note.extraLanguages"
    /// Experimental. One recognizer's sentence is kept. The other is dropped.
    static let catinatKey = "language.catinat"
    /// How often a recording reads the meeting window for who is speaking.
    /// Missing means Standard, the rate Thread already used.
    static let speakerIdentificationKey = "speakerIdentification.rate"
    /// The final dictation line may become sentences, bullets, or a mix.
    /// Missing means on.
    static let dictationAutoFormatKey = "dictation.autoFormat"
    /// A dictation also hears the computer. Missing means on.
    static let dictationSystemAudioKey = "dictation.systemAudio"
    /// Names the other voice from the meeting window. Missing means on.
    static let dictationSpeakerIDKey = "dictation.speakerIdentification"
    /// How many finished dictation lines the Dictations page keeps. 5, 10, or 50.
    static let dictationKeepKey = "dictation.keep"
}

/// How often speaker identification looks at the meeting window.
enum SpeakerIdentificationRate: String, CaseIterable, Identifiable {
    case high
    case standard
    case low

    var id: String { rawValue }

    var label: String {
        switch self {
        case .high: return "High"
        case .standard: return "Standard"
        case .low: return "Low"
        }
    }

    /// Milliseconds between looks. Each look is the same. A shorter gap attaches
    /// a name sooner and can catch a short reply. A longer gap is lighter.
    var intervalMS: Int {
        switch self {
        case .high: return 100
        case .standard: return 300
        case .low: return 1000
        }
    }

    static var current: SpeakerIdentificationRate {
        let raw = UserDefaults.standard.string(forKey: AppSettings.speakerIdentificationKey) ?? ""
        return SpeakerIdentificationRate(rawValue: raw) ?? .standard
    }
}

/// Whether Thread follows the system light/dark setting or pins itself to one.
enum AppColorScheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// `nil` hands the choice back to macOS.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// App-wide appearance preferences. Backed by `UserDefaults` so any glass
/// surface can read the current style; the Setup toggle writes the same key,
/// and `ContentView` observes it via `@AppStorage` to re-render on change.
enum AppAppearance {
    static let liquidGlassKey = "liquidGlass"
    static let colorSchemeKey = "colorScheme"

    /// True → clear glass with more of the desktop visible.
    /// False → tinted glass with a stronger readability scrim.
    static var liquidGlass: Bool {
        UserDefaults.standard.bool(forKey: liquidGlassKey)
    }

    static var colorScheme: AppColorScheme {
        AppColorScheme(rawValue: UserDefaults.standard.string(forKey: colorSchemeKey) ?? "")
            ?? .system
    }

    /// Applied to `NSApplication` rather than through `preferredColorScheme` so
    /// the AppKit surfaces follow too — the notes text view, the toolbar, the
    /// visual-effect backdrops, and Sparkle's update windows.
    @MainActor
    static func applyColorScheme() {
        NSApplication.shared.appearance = colorScheme.nsAppearance
    }

    /// The glass variant to use across the app.
    static func glass(interactive: Bool = false) -> Glass {
        let base: Glass = liquidGlass ? .clear : .regular
        return interactive ? base.interactive() : base
    }
}

/// Geometry of the detail-side panel, measured off AppKit's own sidebar panel so
/// the two read as a matched pair. The sidebar insets itself and exposes no API to
/// ask, hence the constants: a 4.25pt window margin and a 15pt radius, both of
/// which the sidebar's edges fit to within half a point.
enum DetailPanel {
    static let radius: CGFloat = 15
    /// Measured from the detail column's leading edge, which already starts where
    /// the sidebar's panel ends — so one margin here puts a gutter between the two
    /// panels equal to the window's outer margin.
    static let leading: CGFloat = 4.25
    static let trailing: CGFloat = 4.25
    static let top: CGFloat = 4
    static let bottom: CGFloat = 4
    /// Width of the docked trailing column, matching the sidebar's so the note in
    /// the middle takes whatever is left between two columns of equal weight.
    static let columnWidth: CGFloat = 248
    /// Clearance between a pane's scrolling content and the panel's rounded bottom
    /// edge. Without it the last line rides over the corner and out of the surface,
    /// since the panel is a background and doesn't clip what sits on it.
    static let contentBottom: CGFloat = bottom + 8

    static var insets: EdgeInsets {
        EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: trailing)
    }

    /// The sidebar card. The note already leaves `leading` between the split and
    /// its own panel, so the sidebar's right edge sits on the split and the gutter
    /// stays one margin. The outer corners inset like the note's.
    static var sidebarInsets: EdgeInsets {
        EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: 0)
    }


    /// Drawn *over* the full-bleed page backdrop rather than replacing it, which is
    /// how AppKit treats the sidebar: without a backdrop underneath, the panel's
    /// margins expose unblurred desktop and read as a rendering seam. The extra
    /// scrim is what makes the panel visible, and what makes body text hold up
    /// against a busy desktop in Clear mode.
    @ViewBuilder
    static var surface: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let light = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .darkAqua
        if light {
            // The sidebar card is white. The same sidebar material on this panel
            // reads gray, so light mode uses a near-white base instead.
            shape.fill(Color(white: 0.985))
        } else if AppAppearance.liquidGlass {
            // Same sidebar material AppKit uses for the list, plus the clear
            // Liquid Glass highlight. An extra window-background fill here was
            // what made this panel a darker color than the sidebar.
            VisualEffectView(material: .sidebar)
                .clipShape(shape)
                .glassEffect(.clear, in: .rect(cornerRadius: radius))
        } else {
            shape.fill(Color(nsColor: .windowBackgroundColor).opacity(0.22))
        }
    }
}

extension View {
    /// Full-bleed page background governed by the appearance setting. Both
    /// choices remain glass: Clear reveals more of the desktop, while Tinted
    /// adds a stronger adaptive scrim for contrast.
    @ViewBuilder
    func pageGlassBackground(safeEdges: Edge.Set = .all) -> some View {
        if AppAppearance.liquidGlass {
            background {
                VisualEffectView(material: .underWindowBackground)
                    // Keep enough blur for legibility without turning the clear
                    // mode into an opaque frosted sheet.
                    .opacity(0.7)
                    // NSVisualEffectView supplies the desktop blur; the clear
                    // glass layer adds Liquid Glass highlights and refraction.
                    .glassEffect(.clear, in: .rect(cornerRadius: 18))
                    .ignoresSafeArea(edges: safeEdges)
            }
        } else {
            background {
                VisualEffectView(material: .sidebar)
                    .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.68))
                    .ignoresSafeArea(edges: safeEdges)
            }
        }
    }

    /// The detail-side counterpart: the page backdrop with a rounded panel inset on
    /// top of it, lined up with the sidebar's. Applied in both appearance modes on
    /// purpose — everywhere else the Liquid Glass toggle changes material, never
    /// layout, so the window shouldn't change shape when it's flipped.
    ///
    /// Pass `inset: false` for the compact window, where there is no sidebar panel
    /// to pair with and a floating card would just strand the content.
    /// The rounded card only. The liquid-glass page behind it is drawn once, on
    /// the detail column, so a docked Tasks card shares that same backdrop and
    /// the same outer margin instead of bringing a second sheet.
    @ViewBuilder
    func detailPanelBackground(inset: Bool = true) -> some View {
        if inset {
            background {
                DetailPanel.surface
                    .padding(DetailPanel.insets)
                    // Top and bottom only. The top has to reach under the transparent
                    // toolbar, while the leading safe area is the sidebar and the
                    // trailing one is whatever panel is docked there — ignoring
                    // either would slide this panel underneath it, out of sight.
                    .ignoresSafeArea(edges: [.top, .bottom])
            }
        } else {
            self
        }
    }

    /// The sidebar as a rounded card, matching the note. The page backdrop stays
    /// full-bleed behind the margin. The list is clipped to the card so a row
    /// cannot draw through the corner. Compact leaves the column full-bleed.
    @ViewBuilder
    func sidebarCard(active: Bool) -> some View {
        if active {
            sidebarCard()
        } else {
            self
        }
    }

    @ViewBuilder
    private func sidebarCard() -> some View {
        mask {
            RoundedRectangle(cornerRadius: DetailPanel.radius, style: .continuous)
                .padding(DetailPanel.sidebarInsets)
                .ignoresSafeArea(edges: [.top, .bottom, .leading])
        }
        .background {
            Group {
                if NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                    DetailPanel.surface
                } else {
                    RoundedRectangle(cornerRadius: DetailPanel.radius, style: .continuous)
                        .fill(Color.white)
                }
            }
            .padding(DetailPanel.sidebarInsets)
            .ignoresSafeArea(edges: [.top, .bottom, .leading])
        }
    }

    /// Confines scrolling content to the detail panel. The panel is a background, not
    /// a container, so a list left unclipped scrolls over its rounded corners and out
    /// through its margins. A mask rather than padding, so the panel's own background
    /// still lines up with the content instead of being inset twice.
    ///
    /// `topOverhang` lifts the mask that far above the view's own top edge, up over
    /// the title band to the panel's edge. Content then fills the panel and scrolls
    /// behind the toolbar, as it does in any document window — whatever sits up there
    /// needs its own backdrop, or a frost across the band, to stay readable. Left at
    /// zero the mask stops at the safe area and the band stays empty panel.
    @ViewBuilder
    func clippedToDetailPanel(_ active: Bool = true,
                              topOverhang: CGFloat = 0) -> some View {
        if active {
            mask {
                RoundedRectangle(cornerRadius: DetailPanel.radius, style: .continuous)
                    .padding(DetailPanel.insets)
                    // Outside the insets, so this is the panel margin less the band:
                    // the shape's top corners land on the panel's, not the window's.
                    .padding(.top, -topOverhang)
            }
        } else {
            self
        }
    }
}

/// Bridges `NSVisualEffectView` so the window blurs whatever is behind it
/// (the desktop / other apps) for a true Liquid Glass look.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .underWindowBackground
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
    }
}

/// Makes the hosting window fully transparent (no opaque backing, no titlebar
/// fill) so the blur reads as edge-to-edge Liquid Glass.
struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            configure(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window { configure(window) }
    }

    private func configure(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isOpaque = false
        window.backgroundColor = .clear
        // Don't let macOS restore a stale frame; WindowSizer owns the size.
        window.isRestorable = false
        disableSplitViewAutosave(in: window)
        Self.disableSplitViewAnimation(in: window)
        // Keep the traffic lights even when the toolbar is hidden (compact idle).
        window.standardWindowButton(.closeButton)?.isHidden = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = false
        window.standardWindowButton(.zoomButton)?.isHidden = false
        // Lock the toolbar to icon-only and drop the right-click customization
        // menu (the "Icon and Text / Icon Only" toggle). Text labels don't fit
        // our narrow, icon-first layout and pushed items into the overflow menu.
        if let toolbar = window.toolbar {
            toolbar.allowsUserCustomization = false
            toolbar.displayMode = .iconOnly
        }
    }

    /// AppKit autosaves the split divider into user defaults, and that saved width
    /// outranks the column width set in code — a plain `navigationSplitViewColumnWidth`
    /// is simply ignored once a value exists. This window switches between a 300pt
    /// compact rail and an A4 page but gets one shared divider, so the
    /// remembered width is always wrong for whichever mode didn't write it. Dropping
    /// the autosave leaves the widths deterministic; dragging still works for the
    /// session, it just isn't persisted across launches.
    private func disableSplitViewAutosave(in window: NSWindow) {
        guard !SplitViewAutosave.isDisabled,
              let split = window.contentView?.firstDescendant(ofType: NSSplitView.self)
        else { return }
        split.autosaveName = nil
        SplitViewAutosave.isDisabled = true
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("NSSplitView Subview Frames") {
            defaults.removeObject(forKey: key)
        }
    }

    /// The sidebar toggle collapses an NSSplitViewItem with a slide. Clearing that
    /// animation makes the column appear and disappear in place.
    static func disableSplitViewAnimation(in window: NSWindow) {
        guard let content = window.contentView else { return }
        var root = content
        while let parent = root.superview { root = parent }
        func walk(_ view: NSView) {
            if let split = view as? NSSplitView {
                let off = NSNull()
                split.animations = [
                    "frame": off,
                    "bounds": off,
                    "position": off,
                    "subviews": off,
                ]
                if let controller = split.delegate as? NSSplitViewController {
                    for item in controller.splitViewItems {
                        item.animations = ["collapsed": off]
                    }
                }
            }
            for subview in view.subviews { walk(subview) }
        }
        walk(root)
    }
}

private enum SplitViewAutosave {
    static var isDisabled = false
}

private extension NSView {
    func firstDescendant<T: NSView>(ofType type: T.Type) -> T? {
        if let match = self as? T { return match }
        for subview in subviews {
            if let match = subview.firstDescendant(ofType: type) { return match }
        }
        return nil
    }
}

/// Animates the hosting window as the app moves between compact and expanded
/// layouts, anchored at its top-left corner. Width always tracks the layout;
/// height only when the caller asks for one, so the height the user dragged
/// survives wherever the layout doesn't depend on it.
/// Clears the glass disc AppKit draws behind the system's sidebar-toggle toolbar item.
///
/// The item's own `view` is nil — AppKit builds the button later, inside the title
/// bar — so a single pass during the first SwiftUI update never sees it. The
/// stripper view retries once the window exists, and again on later layouts,
/// because collapsing the sidebar rebuilds the item.
///
/// Reached through AppKit because the item belongs to the system: SwiftUI's
/// `sharedBackgroundVisibility` only governs items we declare, and substituting our own
/// toggle costs the run its layout — AppKit evicts it into the window's overflow menu
/// and squeezes the sidebar column to ~160pt.
struct SidebarToggleBezel: NSViewRepresentable {
    /// Kept so a visibility change re-runs the strip after AppKit rebuilds the item.
    var hidden: Bool
    var visibility: NavigationSplitViewVisibility

    func makeNSView(context: Context) -> NSView { SidebarToggleStripper() }

    func updateNSView(_ nsView: NSView, context: Context) {
        _ = hidden
        _ = visibility
        (nsView as? SidebarToggleStripper)?.schedule()
    }

    /// The glass plate is a private subview of `NSGlassEffectView`. Hiding that
    /// plate leaves the sidebar glyph in place.
    static func strip(in window: NSWindow?) {
        guard let window else { return }
        if let toolbar = window.toolbar {
            for item in toolbar.items
            where item.itemIdentifier.rawValue.localizedCaseInsensitiveContains("sidebar") {
                item.isBordered = false
            }
        }
        var root = window.contentView
        while let parent = root?.superview { root = parent }
        guard let root else { return }
        for button in root.descendants(ofType: NSButton.self) where button.isSidebarToggle {
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.backgroundColor = nil
            button.layer?.cornerRadius = 0
            var node = button.superview
            while let current = node, current !== window.contentView {
                if let glass = current as? NSGlassEffectView, glass.bounds.width < 120 {
                    glass.hideGlassPlate()
                }
                for subview in current.subviews where subview !== button && !button.isDescendant(of: subview) {
                    let name = String(describing: type(of: subview))
                    let plate = name.localizedCaseInsensitiveContains("glass")
                        || name.localizedCaseInsensitiveContains("bezel")
                        || name.localizedCaseInsensitiveContains("background")
                        || name.localizedCaseInsensitiveContains("effect")
                    if plate, subview.bounds.width < 120 {
                        subview.isHidden = true
                    }
                }
                node = current.superview
            }
        }
    }
}

private final class SidebarToggleStripper: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        schedule()
    }

    override func layout() {
        super.layout()
        SidebarToggleBezel.strip(in: window)
    }

    func schedule() {
        SidebarToggleBezel.strip(in: window)
        if let window { WindowConfigurator.disableSplitViewAnimation(in: window) }
        for delay in [0.05, 0.2, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                SidebarToggleBezel.strip(in: self?.window)
                if let window = self?.window {
                    WindowConfigurator.disableSplitViewAnimation(in: window)
                }
            }
        }
    }
}

private extension NSButton {
    var isSidebarToggle: Bool {
        let imageName = image?.name() ?? ""
        let label = (accessibilityLabel() ?? "") + " " + (toolTip ?? "")
        let actionName = action.map { String(describing: $0) } ?? ""
        let haystack = "\(imageName) \(label) \(actionName)"
        return haystack.localizedCaseInsensitiveContains("sidebar")
    }
}

private extension NSGlassEffectView {
    func hideGlassPlate() {
        style = .clear
        tintColor = .clear
        cornerRadius = 0
        guard let ivar = class_getInstanceVariable(NSGlassEffectView.self, "_effectsViewIfExists"),
              let plate = object_getIvar(self, ivar) as? NSView else { return }
        plate.isHidden = true
        plate.alphaValue = 0
    }
}

private extension NSView {
    func descendants<T: NSView>(ofType type: T.Type) -> [T] {
        var found: [T] = []
        if let match = self as? T { found.append(match) }
        for subview in subviews {
            found.append(contentsOf: subview.descendants(ofType: type))
        }
        return found
    }
}

struct WindowSizer: NSViewRepresentable {
    /// Idle rail. Tall enough for the sidebar and the glass button column.
    static let compactWidth: CGFloat = 300
    static let compactHeight: CGFloat = 560
    /// The working window, Home included. Roughly the size the window was
    /// dragged to on the 14-inch MacBook: a near-square page, not the old rail.
    static let pageWidth: CGFloat = 800
    static let pageHeight: CGFloat = 800
    /// Smallest expanded window. The sidebar is part of this, not added on top,
    /// so opening the list does not push a window the user already narrowed.
    static let minimumWidth: CGFloat = 480

    var targetWidth: CGFloat
    /// `nil` leaves the height as the user left it.
    var targetHeight: CGFloat?
    /// Used when `targetHeight` is nil. Applied only while the window is still
    /// the compact height, so opening a session starts as a page and a later
    /// drag is kept.
    var pageHeight: CGFloat? = nil

    /// Setup and Tasks still ease. The window itself does not: animating an 800pt
    /// page lays the whole split view out on every frame, which reads as a stall.
    static let duration: Double = 0.16
    static var contentAnimation: Animation { .easeInOut(duration: duration) }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        let box = context.coordinator
        box.view = nsView
        let changed = box.targetWidth != targetWidth
            || box.targetHeight != targetHeight
            || box.pageHeight != pageHeight
        box.targetWidth = targetWidth
        box.targetHeight = targetHeight
        box.pageHeight = pageHeight
        guard changed else { return }
        // One apply, on the next turn, reading the latest size. A second pass
        // after the old animation restarted the grow and made opening a note lag.
        DispatchQueue.main.async { box.apply() }
    }

    final class Coordinator {
        weak var view: NSView?
        var targetWidth: CGFloat = -1
        var targetHeight: CGFloat?
        var pageHeight: CGFloat?

        func apply() {
            guard let window = view?.window else { return }
            var frame = window.frame
            frame.size.width = targetWidth
            if let nextHeight = targetHeight ?? pageHeightIfCompact(frame.height) {
                frame.origin.y -= nextHeight - frame.size.height
                frame.size.height = nextHeight
            }
            frame = WindowSizer.fitted(frame, on: window.screen ?? NSScreen.main)
            let minWidth = targetWidth <= WindowSizer.compactWidth
                ? WindowSizer.compactWidth
                : WindowSizer.minimumWidth
            // Lower the minimum before shrinking, or the compact rail can't be reached.
            if frame.width < window.minSize.width || window.minSize.width > minWidth {
                window.minSize = NSSize(width: min(frame.width, minWidth), height: 420)
            }
            guard abs(frame.width - window.frame.width) > 1
                    || abs(frame.height - window.frame.height) > 1 else {
                window.minSize = NSSize(width: minWidth, height: 420)
                return
            }
            window.setFrame(frame, display: true)
            window.minSize = NSSize(width: minWidth, height: 420)
        }

        /// The short rail is 560pt. Growing that into the page is the default;
        /// any other height is one the user chose.
        private func pageHeightIfCompact(_ height: CGFloat) -> CGFloat? {
            guard let pageHeight, abs(height - WindowSizer.compactHeight) < 2 else { return nil }
            return pageHeight
        }
    }

    /// Pulls a frame back inside the visible screen so a taller page doesn't
    /// land under the Dock or the menu bar.
    private static func fitted(_ frame: NSRect, on screen: NSScreen?) -> NSRect {
        guard let visible = screen?.visibleFrame else { return frame }
        var frame = frame
        if frame.width > visible.width { frame.size.width = visible.width }
        if frame.height > visible.height { frame.size.height = visible.height }
        if frame.maxX > visible.maxX { frame.origin.x -= frame.maxX - visible.maxX }
        if frame.minX < visible.minX { frame.origin.x = visible.minX }
        if frame.maxY > visible.maxY { frame.origin.y -= frame.maxY - visible.maxY }
        if frame.minY < visible.minY { frame.origin.y = visible.minY }
        return frame
    }
}
