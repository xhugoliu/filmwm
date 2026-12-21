import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import FilmWMCore

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(
    _ element: AXUIElement,
    _ outWindowID: UnsafeMutablePointer<CGWindowID>
) -> AXError

/// Thread-safe box around CoreFoundation's `AXUIElement`.
final class AXElementBox: @unchecked Sendable {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }
}

struct LiveWindowRecord: Sendable {
    let metadata: WindowMetadata
    let element: AXElementBox
}

struct FrameWriteResult: Sendable {
    let observedFrame: Rect?
    /// `true` when size either matched already, `kAXSizeAttribute` succeeded without a transient AX error,
    /// or the window explicitly reports `kAXSizeAttribute` as non-settable.
    let sizeVerified: Bool
}

enum AXBridge {
    static func isAccessibilityTrusted(prompt: Bool) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: prompt ? kCFBooleanTrue! : kCFBooleanFalse!] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func windowID(for element: AXUIElement) -> WindowID? {
        var wid: CGWindowID = 0
        let err = _AXUIElementGetWindow(element, &wid)
        if err == .success, wid != 0 {
            return wid
        }
        return nil
    }

    static func copyStringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    static func copyBoolAttribute(_ attribute: String, from element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return false }
        return (value as? Bool) ?? ((value as? NSNumber)?.boolValue ?? false)
    }

    static func readFrame(of element: AXUIElement) -> Rect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        else {
            return nil
        }
        return Rect(x: point.x, y: point.y, width: size.width, height: size.height)
    }

    @discardableResult
    static func setPosition(_ point: Point, of element: AXUIElement) -> Bool {
        var cgPoint = CGPoint(x: point.x, y: point.y)
        guard let axVal = AXValueCreate(.cgPoint, &cgPoint) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, axVal) == .success
    }

    @discardableResult
    static func setSize(_ size: Size, of element: AXUIElement) -> Bool {
        var cgSize = CGSize(width: size.width, height: size.height)
        guard let axVal = AXValueCreate(.cgSize, &cgSize) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, axVal) == .success
    }

    static func isSizeSettable(of element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success else {
            return true
        }
        return settable.boolValue
    }

    /// Disables `AXEnhancedUserInterface` on an app PID if currently enabled.
    /// Returns `true` if it was previously enabled and should be restored later.
    @discardableResult
    static func disableEnhancedUserInterface(for pid: pid_t) -> Bool {
        let appElement = AXUIElementCreateApplication(pid)
        let wasEnabled = copyBoolAttribute("AXEnhancedUserInterface", from: appElement)
        if wasEnabled {
            _ = AXUIElementSetAttributeValue(
                appElement,
                "AXEnhancedUserInterface" as CFString,
                kCFBooleanFalse
            )
        }
        return wasEnabled
    }

    /// Unconditionally sets `AXEnhancedUserInterface = false` on a PID (single 0.05ms AX write,
    /// no read round-trip). Prevents macOS 27 / Electron from silently re-enabling slow AX animation
    /// after `app.activate()`.
    static func forceDisableEnhancedUserInterface(for pid: pid_t) {
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(
            appElement,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanFalse
        )
    }

    static func restoreEnhancedUserInterface(for pid: pid_t) {
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(
            appElement,
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
    }

    /// Ultra-low-overhead AX write for intermediate VSync animation frames (no readback round-trip).
    /// Slides use a single `kAXPositionAttribute` write; resizes choose position/size order without stalling.
    static func applyAnimationStep(
        _ target: Rect,
        previousFrame: Rect?,
        to element: AXUIElement,
        positionOnly: Bool
    ) {
        if positionOnly {
            _ = setPosition(target.origin, of: element)
            return
        }

        let isExpanding = previousFrame.map {
            target.width > $0.width + 0.5 || target.height > $0.height + 0.5
        } ?? true

        if isExpanding {
            _ = setPosition(target.origin, of: element)
            _ = setSize(target.size, of: element)
        } else {
            _ = setSize(target.size, of: element)
            _ = setPosition(target.origin, of: element)
        }
    }

    /// Applies target Quartz frame to an AX window element atomically:
    /// - Optionally disables `AXEnhancedUserInterface` during the write so Chromium/Electron/AppKit
    ///   windows do not animate or lag behind rapid keyboard resizes.
    /// - Uses position-before-size when expanding (prevents right-edge clamping on full-width toggle)
    ///   and size-before-position when shrinking.
    static func applyFrame(
        _ target: Rect,
        to element: AXUIElement,
        pid: pid_t,
        manageEnhancedUI: Bool = true
    ) -> Rect? {
        applyFrameDetailed(target, to: element, pid: pid, manageEnhancedUI: manageEnhancedUI).observedFrame
    }

    static func applyFrameDetailed(
        _ target: Rect,
        to element: AXUIElement,
        pid: pid_t,
        manageEnhancedUI: Bool = true
    ) -> FrameWriteResult {
        let current = readFrame(of: element)
        if let current, current.isApproximatelyEqual(to: target, tolerance: 1.0) {
            return FrameWriteResult(observedFrame: current, sizeVerified: true)
        }

        let wasEnhanced = manageEnhancedUI ? disableEnhancedUserInterface(for: pid) : false
        defer {
            if wasEnhanced {
                restoreEnhancedUserInterface(for: pid)
            }
        }

        let isExpanding = current.map {
            target.width > $0.width + 1.0 || target.height > $0.height + 1.0
        } ?? true

        var sizeWriteSucceeded = false
        if isExpanding {
            _ = setPosition(target.origin, of: element)
            sizeWriteSucceeded = setSize(target.size, of: element)
            // Re-apply position once if WindowServer nudged origin while expanding.
            if let after = readFrame(of: element),
               abs(after.x - target.x) > 1.5 || abs(after.y - target.y) > 1.5
            {
                _ = setPosition(target.origin, of: element)
            }
        } else {
            sizeWriteSucceeded = setSize(target.size, of: element)
            _ = setPosition(target.origin, of: element)
            // Re-apply size once if moving off an edge unblocked a size clamp.
            if let after = readFrame(of: element),
               abs(after.width - target.width) > 2.0 || abs(after.height - target.height) > 2.0
            {
                sizeWriteSucceeded = setSize(target.size, of: element) || sizeWriteSucceeded
                _ = setPosition(target.origin, of: element)
            }
        }

        let sizeVerified = sizeWriteSucceeded || !isSizeSettable(of: element)
        return FrameWriteResult(observedFrame: readFrame(of: element), sizeVerified: sizeVerified)
    }

    /// Probes whether a window can resize past a previously learned min/max width bound without
    /// causing layout bounce on genuinely fixed-width windows (e.g. System Settings).
    static func probeWidth(
        _ targetWidth: Double,
        within usableFrame: Rect,
        to element: AXUIElement,
        pid: pid_t
    ) -> (before: Rect, after: Rect)? {
        forceDisableEnhancedUserInterface(for: pid)
        guard let before = readFrame(of: element) else { return nil }

        let clampedWidth = max(120.0, min(usableFrame.width, targetWidth.rounded()))
        var targetOrigin = before.origin
        if clampedWidth > before.width {
            let maxX = usableFrame.maxX - clampedWidth
            targetOrigin.x = max(usableFrame.minX, min(before.x, maxX)).rounded()
            if abs(targetOrigin.x - before.x) > 0.5 {
                _ = setPosition(targetOrigin, of: element)
            }
        }

        let sizeOK = setSize(Size(width: clampedWidth, height: before.height), of: element)
        guard sizeOK || !isSizeSettable(of: element),
              let after = readFrame(of: element)
        else {
            return nil
        }

        // Restore X cleanly if we nudged origin for an expand probe and the window stayed fixed.
        if abs(after.width - before.width) <= 2.0, abs(targetOrigin.x - before.x) > 0.5 {
            _ = setPosition(before.origin, of: element)
            if let restored = readFrame(of: element) {
                return (before, restored)
            }
        }
        return (before, after)
    }

    static func focusedWindowID(for pid: pid_t) -> WindowID? {
        let appElement = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef,
              CFGetTypeID(ref) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return windowID(for: ref as! AXUIElement)
    }

    static func enumerateWindows(
        pid: pid_t,
        bundleID: String,
        appName: String
    ) -> [LiveWindowRecord] {
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard err == .success, let axWindows = windowsRef as? [AXUIElement] else {
            return []
        }

        var records: [LiveWindowRecord] = []
        records.reserveCapacity(axWindows.count)

        for axWin in axWindows {
            guard let wid = windowID(for: axWin),
                  let frame = readFrame(of: axWin)
            else {
                continue
            }

            let role = copyStringAttribute(kAXRoleAttribute, from: axWin) ?? ""
            let subrole = copyStringAttribute(kAXSubroleAttribute, from: axWin) ?? ""
            let title = copyStringAttribute(kAXTitleAttribute, from: axWin) ?? ""
            let isMinimized = copyBoolAttribute(kAXMinimizedAttribute, from: axWin)
            let isFullscreen = copyBoolAttribute("AXFullScreen", from: axWin)

            let meta = WindowMetadata(
                windowID: wid,
                pid: pid,
                bundleID: bundleID,
                appName: appName,
                title: title,
                axRole: role,
                axSubrole: subrole,
                frame: frame,
                isMinimized: isMinimized,
                isFullscreen: isFullscreen
            )
            records.append(LiveWindowRecord(metadata: meta, element: AXElementBox(axWin)))
        }

        return records
    }

    @MainActor
    static func focusWindow(element: AXElementBox, pid: pid_t, warpMouseTo center: Point?) {
        _ = AXUIElementSetAttributeValue(element.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(element.element, kAXRaiseAction as CFString)

        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
        }

        if let center {
            let cgPoint = CGPoint(x: center.x, y: center.y)
            CGWarpMouseCursorPosition(cgPoint)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    /// Reads primary display geometry in Quartz coordinates (respecting macOS menu bar & Dock).
    /// Ignores tiny headless fallback framebuffers (e.g. 1x1 when an external monitor sleeps).
    @MainActor
    static func primaryDisplaySnapshot(layout: LayoutConfig) -> DisplaySnapshot? {
        let validScreens = NSScreen.screens.filter { $0.frame.width >= 320 && $0.frame.height >= 240 }
        guard let primary = validScreens.first(where: { $0.frame.origin == .zero })
            ?? (NSScreen.main.flatMap { $0.frame.width >= 320 && $0.frame.height >= 240 ? $0 : nil })
            ?? validScreens.first
        else {
            return nil
        }

        let primaryHeight = primary.frame.height
        let fullFrame = Rect(
            x: primary.frame.origin.x,
            y: 0,
            width: primary.frame.width,
            height: primary.frame.height
        )
        let appKitVisible = Rect(
            x: primary.visibleFrame.origin.x,
            y: primary.visibleFrame.origin.y,
            width: primary.visibleFrame.width,
            height: primary.visibleFrame.height
        )
        let usableQuartz = ScreenCoordinates.appKitToQuartz(
            appKitFrame: appKitVisible,
            primaryScreenHeight: primaryHeight
        )
        guard usableQuartz.width >= 320, usableQuartz.height >= 240 else {
            return nil
        }

        return DisplaySnapshot(
            name: primary.localizedName,
            frame: fullFrame,
            usableFrame: usableQuartz,
            gap: layout.gap,
            outerTop: layout.outerTop,
            outerBottom: layout.outerBottom,
            outerLeft: layout.outerLeft,
            outerRight: layout.outerRight
        )
    }
}
