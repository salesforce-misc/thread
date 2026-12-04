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

import AppKit
import Combine
import SwiftUI

/// Meeting Starting and Meeting Detected when Notification is set to Badge.
/// A small glass card at the top right. Join or Take notes grows it into consent.
@MainActor
final class BadgeController {
    static let shared = BadgeController()

    private var panel: NSPanel?
    private var model: NotchModel?
    private var watch: AnyCancellable?
    private var focusObservers: [NSObjectProtocol] = []
    /// Hidden because the note window is in front. The alert itself is still active.
    private var parked = false

    private init() {}

    func present(_ model: NotchModel) {
        self.model = model
        observe(model)
        sync()
    }

    private func observe(_ model: NotchModel) {
        guard watch == nil else { return }
        watch = model.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.sync() }
        }
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSApplication.didChangeScreenParametersNotification,
        ]
        for name in names {
            focusObservers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] note in
                    if let window = note.object as? NSWindow, window is BadgePanel { return }
                    Task { @MainActor in self?.sync() }
                }
            )
        }
    }

    private func sync() {
        guard AppSettings.usesBadge, let model, isAlert(model.mode) else {
            parked = false
            conceal()
            return
        }
        if noteIsFront, !model.badgeShowsConsent {
            parked = true
            panel?.orderOut(nil)
            return
        }
        parked = false
        show(model)
    }

    private func isAlert(_ mode: NotchMode) -> Bool {
        if case .meeting = mode { return true }
        if case .consent = mode, let model, model.badgeShowsConsent || model.joinedFromCalendar {
            return true
        }
        if case .consent = mode { return true }
        return false
    }

    private func isConsent(_ mode: NotchMode) -> Bool {
        if case .consent = mode { return true }
        return false
    }

    private var noteIsFront: Bool {
        guard NSApp.isActive, let key = NSApp.keyWindow else { return false }
        if key is NotchPanel || key is BadgePanel { return false }
        return key.canBecomeMain && key.isVisible && !key.isMiniaturized
    }

    private func show(_ model: NotchModel) {
        let size = BadgeView.size(
            consent: model.badgeShowsConsent || isConsent(model.mode),
            mode: model.mode
        )
        if panel == nil {
            let panel = BadgePanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isFloatingPanel = true
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = false
            panel.isMovableByWindowBackground = false
            let host = NSHostingView(rootView: BadgeView(model: model))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = true
            host.autoresizingMask = [.width, .height]
            host.frame = NSRect(origin: .zero, size: size)
            panel.contentView = host
            self.panel = panel
        } else if let host = panel?.contentView as? NSHostingView<BadgeView> {
            host.rootView = BadgeView(model: model)
        }
        guard let panel, let screen = Self.mainDisplay else { return }
        let visible = screen.visibleFrame
        let frame = NSRect(
            x: visible.maxX - size.width - 12,
            y: visible.maxY - size.height - 44,
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: true)
        if let host = panel.contentView {
            host.frame = NSRect(origin: .zero, size: size)
        }
        panel.orderFrontRegardless()
    }

    /// The display chosen as main in System Settings. Its frame starts at the origin.
    private static var mainDisplay: NSScreen? {
        NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.screens.first
    }

    private func conceal() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class BadgePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct BadgeView: View {
    @ObservedObject var model: NotchModel

    static func size(consent: Bool, mode: NotchMode) -> NSSize {
        if consent { return NSSize(width: 360, height: 268) }
        return NSSize(width: 360, height: 56)
    }

    var body: some View {
        Group {
            if model.badgeShowsConsent {
                consent
            } else if case .meeting(.starting) = model.mode {
                bar(
                    title: model.badgeTitle.isEmpty ? "Meeting Starting" : model.badgeTitle,
                    actionTitle: "Join"
                ) {
                    model.joinStartingMeeting()
                }
            } else if case .meeting(.ended) = model.mode {
                bar(title: "Meeting ended", actionTitle: "End & summarize") {
                    model.endDetectedMeeting()
                }
            } else {
                bar(title: "Meeting Detected", actionTitle: "Take notes") {
                    model.showBadgeConsent()
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { glass }
    }

    private func bar(title: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(model.meetingIcon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 12)
            primaryButton(actionTitle, action: action)
                .layoutPriority(1)
            Button(action: { model.dismiss() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("Not Now")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var consent: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(model.meetingIcon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text("Meeting Detected")
                    .font(.system(size: 13, weight: .semibold))
            }
            Text("Before starting, notify everyone that:")
                .font(.system(size: 11, weight: .semibold))
                .padding(.top, 2)
            Text("This meeting is being recorded for transcription.")
            Text("No audio is retained.")
            Text("The transcript is processed and stored locally on this device only.")
            Text("Anyone may object at any time — if they do, stop immediately.")
            Text("Users are solely responsible for ensuring compliance with applicable local laws, including obtaining necessary consents prior to recording or summarizing audio/meetings.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                quietButton("Not Now") { model.dismiss() }
                primaryButton("I’ve notified everyone — Start") { model.confirmConsent() }
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func quietButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.accentColor, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var glass: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return shape
            .fill(Color(nsColor: .windowBackgroundColor))
            .glassEffect(AppAppearance.glass(), in: shape)
            .overlay { shape.stroke(Color.primary.opacity(0.12), lineWidth: 0.5) }
    }
}
