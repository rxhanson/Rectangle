/// AccessibilityView.swift

import SwiftUI
import AppKit

// MARK: - SwiftUI Views

struct AccessibilityView: View {
    @ObservedObject var manager: AccessibilityAuthorization

    /// Natural heights of the scrolling content and the pinned footer. They're measured
    /// before the window is shown, so it opens at its final size and centers correctly.
    private let contentHeight: CGFloat
    private let footerHeight: CGFloat
    
    /// How tall the scrolling area currently is, which changes as the window is resized.
    @State private var visibleScrollHeight: CGFloat
    
    init(manager: AccessibilityAuthorization) {
        self.manager = manager
        let contentHeight = Self.measuredHeight(of: Self.paddedContent)
        let footerHeight = Self.measuredHeight(of: Self.paddedFooter)
        self.contentHeight = contentHeight
        self.footerHeight = footerHeight
        _visibleScrollHeight = State(initialValue: Self.openingScrollHeight(contentHeight: contentHeight, footerHeight: footerHeight))
    }
    
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Self.paddedContent
            }
            .scrollBounceBehavior(.basedOnSize)
            // The window opens at the ideal height and can be resized between the
            // minimum and the full content height.
            .frame(minHeight: min(Self.minScrollHeight, contentHeight),
                   idealHeight: Self.openingScrollHeight(contentHeight: contentHeight, footerHeight: footerHeight),
                   maxHeight: contentHeight)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleScrollHeight = $0 }
            
            // The footer is the same height whether or not the content scrolls, so
            // showing the divider never changes the layout.
            Self.paddedFooter
                .overlay(alignment: .top) {
                    if isScrolling {
                        Divider()
                    }
                }
        }
        .frame(width: Self.width)
    }
    
    private static let width: CGFloat = 420
    private static let minScrollHeight: CGFloat = 200
    
    private static var paddedContent: some View {
        content
            .padding([.horizontal, .top], 24)
            .padding(.bottom, 12)
    }
    
    private static var paddedFooter: some View {
        footer
            .padding([.horizontal, .bottom], 24)
            .padding(.top, 12)
    }
    
    private static func measuredHeight(of view: some View) -> CGFloat {
        NSHostingView(rootView: view.frame(width: width)).fittingSize.height
    }
    
    private static var content: some View {
        VStack(spacing: 16) {
            Text("Authorize Rectangle")
                .font(.system(size: 20, weight: .semibold))
            
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 64, height: 64)
                    .cornerRadius(12)
            }
            
            Text("Rectangle needs your permission to move and resize the windows of your other apps.")
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)
            
            AccessibilityUsageView()
            
            if showsProtectionOverrideSteps {
                ProtectionOverrideStepsView()
            } else {
                Text(systemSettingsPath)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 250)
            }
        }
    }
    
    private static var footer: some View {
        VStack(spacing: 16) {
            Button(action: Self.openSystemSettings) {
                Text("Open System Settings")
                    .font(.system(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.horizontal, 20)
            
            if !showsProtectionOverrideSteps {
                Text("Enable Rectangle.app")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
                    .padding(.bottom, 8)
            }
        }
    }
    
    /// The tallest the content can be and still fit on the screen it opens on,
    /// leaving room for the hidden title bar and a margin.
    private static var maxWindowHeight: CGFloat {
        let screen = NSScreen.main ?? NSScreen.screens.first
        return (screen?.visibleFrame.height ?? 800) - 80
    }
    
    /// The full content height, unless that would push the window past the screen.
    private static func openingScrollHeight(contentHeight: CGFloat, footerHeight: CGFloat) -> CGFloat {
        min(contentHeight, max(maxWindowHeight - footerHeight, minScrollHeight))
    }
    
    /// The size the window's content should open at: everything if it fits on screen,
    /// otherwise as tall as the screen allows.
    var openingSize: NSSize {
        let scrollHeight = Self.openingScrollHeight(contentHeight: contentHeight, footerHeight: footerHeight)
        return NSSize(width: Self.width, height: scrollHeight + footerHeight)
    }
    
    private var isScrolling: Bool {
        contentHeight > visibleScrollHeight + 0.5
    }
    
    /// macOS 27.3 moved this permission to System & App Protection Override and
    /// put several warning screens in front of it.
    private static var showsProtectionOverrideSteps: Bool {
        if #available(macOS 27.3, *) {
            return true
        }
        return false
    }

    private static var systemSettingsPath: String {
        if #available(macOS 27, *) {
            return String(localized: "Go to System Settings → Privacy & Security → Device Control and Data Access")
        } else {
            return String(localized: "Go to System Settings → Privacy & Security → Accessibility")
        }
    }

    private static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Says plainly what Rectangle does with the permission, and what it doesn't.
private struct AccessibilityUsageView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What Rectangle does with this access")
                .font(.system(size: 12, weight: .semibold))

            UsageRow(symbol: "macwindow.on.rectangle",
                     text: String(localized: "Moves and resizes windows when you use a shortcut, the menu, or drag a window to the edge of the screen."))
            UsageRow(symbol: "rectangle.dashed",
                     text: String(localized: "Reads the position, size, and title of open windows so it knows where they are."))
            UsageRow(symbol: "cursorarrow.motionlines",
                     text: String(localized: "Watches mouse clicks and drags to snap windows. Of the keys you press, it only responds to Esc, to cancel a snap. It never records what you type."))

            Divider()

            Text("What Rectangle doesn't do")
                .font(.system(size: 12, weight: .semibold))

            UsageRow(symbol: "xmark.circle",
                     text: String(localized: "It doesn't read your messages, email, photos, files, or browsing history."))
            UsageRow(symbol: "xmark.circle",
                     text: String(localized: "It doesn't collect your data or send it anywhere."))

            Text("Rectangle is open source, so anyone can check this.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }
}

/// Walks through the System & App Protection Override screens on macOS 27.3 and later.
private struct ProtectionOverrideStepsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("macOS shows a strong warning for every app that asks for this permission. It lists everything such an app could do, not what Rectangle does.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            StepRow(number: 1, text: String(localized: "In System Settings, go to Privacy & Security → System & App Protection Override, click +, and choose Rectangle from the menu. If it isn't there, find it in your Applications folder."))
            StepRow(number: 2, text: String(localized: "Click “Override System Protections”. Rectangle needs to work with the windows of all your apps, so “Choose Apps” isn't enough."))
            StepRow(number: 3, text: String(localized: "Click OK on each of the five items, then click “Allow System & App Protection Override”."))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageRow: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 18)
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct StepRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).")
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .frame(width: 18, alignment: .trailing)
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
