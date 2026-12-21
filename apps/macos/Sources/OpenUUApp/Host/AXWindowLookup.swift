import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Exact AXUIElement <-> CGWindowID mapping helpers.
///
/// The old code matched AX windows by "position within N pt of the SCWindow frame" and otherwise fell back to
/// `windows[0]`. With several windows of one app (WeChat main window + chat/image windows) or content-inset
/// popovers this silently moved / raised the WRONG window. We now resolve the exact window via the long-standing
/// `_AXUIElementGetWindow` symbol (loaded dynamically, graceful fallback to strict frame matching, never `windows[0]`).
enum AXWindowLookup {
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias SetFrontProcessWithOptionsFn = @convention(c) (UnsafePointer<UInt32>, UInt32, UInt32) -> Int32

    private static let getWindowFn: GetWindowFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW),
              let sym = dlsym(handle, "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: GetWindowFn.self)
    }()

    private static let frontProcessFns: (getPSN: GetProcessForPIDFn, setFront: SetFrontProcessWithOptionsFn)? = {
        guard let appSvc = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let s1 = dlsym(appSvc, "GetProcessForPID"),
              let s2 = dlsym(sl, "_SLPSSetFrontProcessWithOptions") else {
            return nil
        }
        return (
            unsafeBitCast(s1, to: GetProcessForPIDFn.self),
            unsafeBitCast(s2, to: SetFrontProcessWithOptionsFn.self)
        )
    }()

    static func windowID(of element: AXUIElement) -> CGWindowID? {
        guard let fn = getWindowFn else { return nil }
        var wid: CGWindowID = 0
        return fn(element, &wid) == .success && wid != 0 ? wid : nil
    }

    static func windows(pid: pid_t) -> [AXUIElement] {
        let appAX = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &ref) == .success,
              let list = ref as? [AXUIElement] else {
            return []
        }
        return list
    }

    /// Returns `kAXWindowsAttribute` unioned with `kAXChildrenAttribute` (`kAXWindowRole`), `kAXMainWindowAttribute`,
    /// and `kAXFocusedWindowAttribute` (deduped) so floating `NSPanel` / Qt preview windows omitted from
    /// `kAXWindowsAttribute` (including when unfocused or minimized in the Dock) are still discovered.
    static func allWindows(pid: pid_t) -> [AXUIElement] {
        var list = windows(pid: pid)
        let appAX = AXUIElementCreateApplication(pid)
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                var roleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
                   (roleRef as? String) == (kAXWindowRole as String),
                   !list.contains(where: { CFEqual($0, child) }) {
                    list.append(child)
                }
            }
        }
        for attr in [kAXMainWindowAttribute as CFString, kAXFocusedWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, attr, &ref) == .success,
               let raw = ref,
               CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let el = raw as! AXUIElement
                if !list.contains(where: { CFEqual($0, el) }) {
                    list.append(el)
                }
            }
        }
        return list
    }

    /// Strictly returns `kAXFocusedWindowAttribute` ONLY (no `kAXMainWindowAttribute` fallback).
    /// Crucial before posting `⌘W`: floating/child preview windows (such as WeChat's Image Viewer) often cannot
    /// become `mainWindow`, so `kAXMainWindowAttribute` still points to WeChat's main window!
    static func focusedWindowID(pid: pid_t) -> CGWindowID? {
        let appAX = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &ref) == .success,
           let raw = ref,
           CFGetTypeID(raw) == AXUIElementGetTypeID(),
           let wid = windowID(of: raw as! AXUIElement),
           wid != 0 {
            return wid
        }
        return nil
    }

    static func focusedOrMainWindowID(pid: pid_t) -> CGWindowID? {
        let appAX = AXUIElementCreateApplication(pid)
        for attr in [kAXFocusedWindowAttribute as CFString, kAXMainWindowAttribute as CFString] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, attr, &ref) == .success,
               let raw = ref,
               CFGetTypeID(raw) == AXUIElementGetTypeID(),
               let wid = windowID(of: raw as! AXUIElement),
               wid != 0 {
                return wid
            }
        }
        return nil
    }

    /// Returns `true` if `element` exposes native macOS window control buttons (close/minimize/zoom) or `AXDialog` subrole.
    /// Note: Cross-platform toolkits like Qt (WeChat 4.0) report `kAXStandardWindowSubrole` even on borderless transient
    /// floating popovers (such as the `352x136` inline sticker suggestion bar), so `AXStandardWindow` alone is NOT
    /// sufficient to prove a floating-layer (`windowLayer > 0`) window is a standalone application window.
    static func hasDialogOrWindowControls(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == (kAXDialogSubrole as String) {
            return true
        }
        for attr in [
            kAXCloseButtonAttribute as CFString,
            kAXMinimizeButtonAttribute as CFString,
            kAXZoomButtonAttribute as CFString,
        ] {
            var btnRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, attr, &btnRef) == .success,
               btnRef != nil {
                return true
            }
        }
        return false
    }

    /// Distinguishes genuine interactive child/preview windows (even when pinned Always-on-Top at `windowLayer == 3`,
    /// such as WeChat 4.0's pinned Image Viewer or Built-in Browser) from borderless transient popovers/menus.
    static func isStandardOrDialogWindow(_ element: AXUIElement) -> Bool {
        if hasDialogOrWindowControls(element) {
            return true
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == (kAXStandardWindowSubrole as String) {
            // Borderless windows reporting `AXStandardWindow` without any close/minimize/zoom controls (e.g. Qt/WeChat 4.0)
            // must be large enough to be a genuine standalone window rather than a `352x136` sticker strip or `@` popover.
            if let frame = frame(of: element) {
                return frame.width >= 460 && frame.height >= 360
            }
            return true
        }
        return false
    }

    static func activateProcess(_ pid: pid_t, windowID: CGWindowID = 0) {
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let fns = frontProcessFns {
            var psn: [UInt32] = [0, 0]
            let gotPSN = psn.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return fns.getPSN(pid, base) == 0 && (buf[0] != 0 || buf[1] != 0)
            }
            if gotPSN {
                psn.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        // 0x200 == kCPSUserGenerated: forces foreground activation even when OpenUU runs in background on macOS 14+
                        _ = fns.setFront(base, windowID, 0x200)
                    }
                }
            }
        }
        if let running = NSRunningApplication(processIdentifier: pid) {
            if #available(macOS 14.0, *) {
                _ = running.activate(options: [.activateAllWindows])
            } else {
                _ = running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            }
        }
    }

    static func title(of element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str
    }

    static func unminimize(_ element: AXUIElement) {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(), CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    /// Finds the AX window for `windowID`. Falls back to a STRICT frame match (origin AND size within 3pt).
    /// Returns nil instead of guessing, so callers never move/raise an unrelated window.
    static func find(pid: pid_t, windowID: CGWindowID, frame: CGRect?) -> AXUIElement? {
        let list = allWindows(pid: pid)
        if windowID != 0, let exact = list.first(where: { self.windowID(of: $0) == windowID }) {
            return exact
        }
        guard let frame else { return nil }
        return list.first { win in
            guard let f = self.frame(of: win) else { return false }
            return abs(f.minX - frame.minX) < 3 && abs(f.minY - frame.minY) < 3 &&
                abs(f.width - frame.width) < 3 && abs(f.height - frame.height) < 3
        }
    }

    @discardableResult
    static func setPosition(_ element: AXUIElement, _ origin: CGPoint) -> Bool {
        var pt = origin
        guard let val = AXValueCreate(.cgPoint, &pt) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, val) == .success
    }

    @discardableResult
    static func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        var sz = size
        guard let val = AXValueCreate(.cgSize, &sz) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, val) == .success
    }

    static func isMinimized(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &ref) == .success,
              let num = ref as? NSNumber else {
            return false
        }
        return num.boolValue
    }

    static func isFullScreen(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &ref) == .success,
              let num = ref as? NSNumber else {
            return false
        }
        return num.boolValue
    }

    @discardableResult
    static func setFullScreen(_ element: AXUIElement, _ fullScreen: Bool) -> Bool {
        AXUIElementSetAttributeValue(
            element,
            "AXFullScreen" as CFString,
            fullScreen ? kCFBooleanTrue : kCFBooleanFalse
        ) == .success
    }

    /// Triggers the target application's native "New Window" / "新建窗口" menu item via Accessibility
    /// (supporting Safari ⌥⌘N, VS Code ⇧⌘N, Terminal submenu, Finder ⌘N, Ghostty, etc., without
    /// accidentally triggering "New Note" / "New Event" in Notes or Calendar).
    static func triggerNewWindowMenu(pid: pid_t) -> Bool {
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 1.0)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let rawBar = menuBarRef,
              CFGetTypeID(rawBar) == AXUIElementGetTypeID() else {
            return false
        }
        let menuBar = rawBar as! AXUIElement
        let exactTitles: Set<String> = [
            "新建窗口", "新窗口", "New Window", "New OS Window", "新建访达窗口", "New Finder Window"
        ]
        let prefixTitles: [String] = [
            "新建窗口（", "新建窗口 (", "New Window ("
        ]

        func searchMenu(_ element: AXUIElement, depth: Int) -> Bool {
            if depth > 4 { return false }
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else {
                return false
            }
            for item in children {
                var roleRef: CFTypeRef?
                let role = (AXUIElementCopyAttributeValue(item, kAXRoleAttribute as CFString, &roleRef) == .success)
                    ? (roleRef as? String ?? "") : ""
                if role == (kAXMenuItemRole as String) {
                    var titleRef: CFTypeRef?
                    let rawTitle = (AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleRef) == .success)
                        ? (titleRef as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    let cleanTitle = rawTitle.replacingOccurrences(of: "…", with: "")
                        .replacingOccurrences(of: "...", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let matched = exactTitles.contains(cleanTitle) ||
                        prefixTitles.contains(where: { cleanTitle.hasPrefix($0) })
                    if matched {
                        var enabledRef: CFTypeRef?
                        let enabled = (AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success)
                            ? ((enabledRef as? NSNumber)?.boolValue ?? true) : true
                        if enabled && AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                            return true
                        }
                    }
                }
                if searchMenu(item, depth: depth + 1) {
                    return true
                }
            }
            return false
        }

        return searchMenu(menuBar, depth: 0)
    }

    static func raise(_ element: AXUIElement) {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    /// Pure geometry check that filters out hidden/zero-size/off-window AppKit stub close buttons
    /// (commonly exposed by frameless Qt windows such as WeChat's Image/Video Preview).
    static func isCloseButtonFrameVisible(buttonFrame: CGRect, windowFrame: CGRect?) -> Bool {
        guard buttonFrame.width >= 6, buttonFrame.height >= 6 else {
            return false
        }
        if let windowFrame, !windowFrame.isEmpty {
            let center = CGPoint(x: buttonFrame.midX, y: buttonFrame.midY)
            if !windowFrame.insetBy(dx: -4, dy: -4).contains(center) {
                return false
            }
        }
        return true
    }

    /// Returns `true` if `element` exposes an enabled, visibly laid-out native macOS Close button.
    static func hasVisibleCloseButton(of element: AXUIElement) -> Bool {
        var closeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &closeRef) == .success,
              let raw = closeRef,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return false
        }
        let closeBtn = raw as! AXUIElement
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(closeBtn, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let enabled = enabledRef as? NSNumber,
           !enabled.boolValue {
            return false
        }
        if let btnFrame = frame(of: closeBtn) {
            return isCloseButtonFrameVisible(buttonFrame: btnFrame, windowFrame: frame(of: element))
        }
        return true
    }

    /// Presses the window's own visible Accessibility Close button (`kAXCloseButtonAttribute` -> `kAXPressAction`).
    /// Unlike `⌘W` (which AppKit routes through `keyWindow` -> `mainWindow` and can accidentally close WeChat's
    /// main window when a child/image window isn't key), `kAXPressAction` acts strictly on THIS window instance.
    @discardableResult
    static func pressCloseButton(of element: AXUIElement) -> Bool {
        guard hasVisibleCloseButton(of: element) else { return false }
        var closeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &closeRef) == .success,
              let raw = closeRef,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return false
        }
        let closeBtn = raw as! AXUIElement
        return AXUIElementPerformAction(closeBtn, kAXPressAction as CFString) == .success
    }

    struct WeChatWindowCloseDecision: Equatable {
        /// Whether to dispatch `Esc` first so WeChat's C++ `PreviewController` runs its own close lifecycle.
        let shouldTryEscFirst: Bool
        /// Whether falling through to `AXCloseButton` / `⌘W` is strictly forbidden (prevents wedging WeChat's
        /// singleton preview controller until WeChat restarts).
        let forbidNativeClose: Bool
    }

    /// Locale-broad fallback matcher for WeChat Image/Video Preview window titles (including WeChat 4.2's "图片和视频").
    static func isWeChatPreviewTitle(_ rawTitle: String) -> Bool {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        let exactMatches: Set<String> = [
            "预览", "預覽",
            "图片查看", "图片查看器", "图片和视频",
            "圖片查看", "圖片查看器", "圖片和影片",
            "preview", "image viewer", "photo viewer",
            "photos & videos", "photos and videos",
            "images & videos", "images and videos",
            "media preview", "media viewer",
        ]
        if exactMatches.contains(lower) || exactMatches.contains(trimmed) {
            return true
        }
        let hasImageWord = trimmed.contains("图片") || trimmed.contains("圖片") || lower.contains("image") || lower.contains("photo")
        let hasViewerOrVideoWord = trimmed.contains("视频") || trimmed.contains("影片") || trimmed.contains("查看") || trimmed.contains("预览") || trimmed.contains("預覽") || lower.contains("video") || lower.contains("viewer") || lower.contains("preview")
        return hasImageWord && hasViewerOrVideoWord
    }

    /// Returns `true` if `rawTitle` matches WeChat's main chat window title.
    static func isWeChatMainWindowTitle(_ rawTitle: String) -> Bool {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "微信" || trimmed.lowercased() == "wechat"
    }

    /// Pure decision policy for safely closing a window without wedging WeChat's singleton `PreviewController`:
    /// - For ANY non-main window of `com.tencent.xinWeChat` (when a sibling window exists), ALWAYS try `Esc` first
    ///   regardless of localized window title.
    /// - If the non-main WeChat window is frameless (no visible close button), floating (`windowLayer > 0`), or
    ///   matches a preview title (including empty title), strictly FORBID falling through to `AXCloseButton` or `⌘W`.
    static func weChatCloseDecision(
        bundleID: String?,
        hasSibling: Bool,
        windowLayer: Int,
        hasVisibleCloseButton: Bool,
        axTitle: String,
        cgTitle: String
    ) -> WeChatWindowCloseDecision {
        guard bundleID == WindowCatalog.weChatBundleID, hasSibling else {
            return WeChatWindowCloseDecision(shouldTryEscFirst: false, forbidNativeClose: false)
        }
        let effectiveTitle = !axTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? axTitle : cgTitle
        let isMainWindow = windowLayer == 0 && hasVisibleCloseButton && isWeChatMainWindowTitle(effectiveTitle)
        if isMainWindow {
            return WeChatWindowCloseDecision(shouldTryEscFirst: false, forbidNativeClose: false)
        }
        let isPreviewLike = !hasVisibleCloseButton || windowLayer > 0 || isWeChatPreviewTitle(effectiveTitle)
        return WeChatWindowCloseDecision(shouldTryEscFirst: true, forbidNativeClose: isPreviewLike)
    }

    /// Evaluates `weChatCloseDecision` for a live macOS window.
    static func weChatCloseDecision(
        windowID: CGWindowID,
        pid: pid_t,
        rawFrame: CGRect?,
        windowLayer: Int,
        hasSibling: Bool? = nil
    ) -> WeChatWindowCloseDecision {
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        guard bundleID == WindowCatalog.weChatBundleID else {
            return WeChatWindowCloseDecision(shouldTryEscFirst: false, forbidNativeClose: false)
        }
        let sibling = hasSibling ?? hasOtherNormalOnScreenWindow(pid: pid, excluding: windowID)
        guard sibling else {
            return WeChatWindowCloseDecision(shouldTryEscFirst: false, forbidNativeClose: false)
        }
        let cgTitle = ((CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first?[kCGWindowName as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matched = find(pid: pid, windowID: windowID, frame: rawFrame)
        let axTitle = matched.flatMap { title(of: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let visibleCloseBtn = matched.map { hasVisibleCloseButton(of: $0) } ?? false
        return weChatCloseDecision(
            bundleID: bundleID,
            hasSibling: sibling,
            windowLayer: windowLayer,
            hasVisibleCloseButton: visibleCloseBtn,
            axTitle: axTitle,
            cgTitle: cgTitle
        )
    }

    /// Activates `pid`, raises `windowID`, and polls up to ~90ms to verify `kAXFocusedWindowAttribute == windowID`.
    static func activateAndFocusWindow(windowID: CGWindowID, pid: pid_t, rawFrame: CGRect?, windowLayer: Int) -> Bool {
        let matched = find(pid: pid, windowID: windowID, frame: rawFrame)
        let wasActive = NSRunningApplication(processIdentifier: pid)?.isActive ?? false
        if !wasActive {
            activateProcess(pid, windowID: windowID)
        }
        if let matched {
            raise(matched)
        }
        for _ in 0..<6 {
            let activeNow = NSRunningApplication(processIdentifier: pid)?.isActive ?? false
            if activeNow && focusedWindowID(pid: pid) == windowID {
                return true
            }
            usleep(15_000)
        }
        let activeNow = NSRunningApplication(processIdentifier: pid)?.isActive ?? false
        return activeNow && focusedWindowID(pid: pid) == windowID
    }

    /// Dispatches a clean `Esc` key press to `pid` (via HID tap when active, or `postToPid` otherwise).
    static func postEscapeKey(to pid: pid_t) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 53 /* Esc */, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 53 /* Esc */, keyDown: false) else {
            return
        }
        down.flags = []
        up.flags = []
        if NSRunningApplication(processIdentifier: pid)?.isActive == true {
            down.post(tap: .cghidEventTap)
            usleep(12_000)
            up.post(tap: .cghidEventTap)
        } else {
            down.postToPid(pid)
            usleep(12_000)
            up.postToPid(pid)
        }
    }

    /// Polls in 25ms increments until `windowID` leaves the screen, returning `true` if closed within `maxWaitMs`.
    static func waitUntilWindowOffScreen(_ windowID: CGWindowID, maxWaitMs: Int) -> Bool {
        let steps = max(1, maxWaitMs / 25)
        for _ in 0..<steps {
            usleep(25_000)
            if !isWindowOnScreen(windowID) {
                return true
            }
        }
        return !isWindowOnScreen(windowID)
    }

    /// Unified, deterministic safe close pipeline shared by HoverBar 「关对端窗」, `⌘W` interception, and App Library `CLOSE_WINDOW`.
    /// Never invokes `AXCloseButton` or `⌘W` on WeChat preview/frameless windows so `PreviewController` is never wedged.
    static func closeWindowSafely(
        windowID: CGWindowID,
        pid: pid_t,
        rawFrame: CGRect?,
        windowLayer: Int,
        sendCmdW: (() -> Void)? = nil,
        onLog: ((String) -> Void)? = nil
    ) {
        guard windowID != 0, pid > 0 else { return }

        if let matched = find(pid: pid, windowID: windowID, frame: rawFrame),
           isFullScreen(matched) {
            _ = setFullScreen(matched, false)
            usleep(450_000)
        }

        let hasSibling = hasOtherNormalOnScreenWindow(pid: pid, excluding: windowID)
        let weChatDecision = weChatCloseDecision(
            windowID: windowID,
            pid: pid,
            rawFrame: rawFrame,
            windowLayer: windowLayer,
            hasSibling: hasSibling
        )

        // 1. For ANY non-main WeChat window, ALWAYS dispatch `Esc` first so WeChat's C++ `PreviewController`
        //    runs its own close animation and resets its singleton state cleanly (independent of localized titles).
        if weChatDecision.shouldTryEscFirst {
            _ = activateAndFocusWindow(windowID: windowID, pid: pid, rawFrame: rawFrame, windowLayer: windowLayer)
            postEscapeKey(to: pid)
            if waitUntilWindowOffScreen(windowID, maxWaitMs: 250) {
                onLog?(L10n.f("log.input_closed_preview_esc", windowID))
                return
            }
            // Hard circuit-breaker: if this is a preview/frameless/floating WeChat window, NEVER fall through to
            // `AXCloseButton` or `⌘W` (which tears down Cocoa NSWindow and wedges all future image opens until restart).
            if weChatDecision.forbidNativeClose {
                _ = activateAndFocusWindow(windowID: windowID, pid: pid, rawFrame: rawFrame, windowLayer: windowLayer)
                postEscapeKey(to: pid)
                _ = waitUntilWindowOffScreen(windowID, maxWaitMs: 175)
                onLog?(L10n.f("log.input_closed_preview_safe", windowID))
                return
            }
        }

        // 2. Press the window's own visible Accessibility Close button (ignores hidden/zero-size Qt stub buttons).
        if let matched = find(pid: pid, windowID: windowID, frame: rawFrame),
           pressCloseButton(of: matched) {
            if waitUntilWindowOffScreen(windowID, maxWaitMs: 100) {
                onLog?(L10n.f("log.input_closed_win", windowID))
                return
            }
        }

        // 3. Focus this exact window and send `⌘W` only when focus is confirmed (or there is no sibling window).
        let focusedOK = activateAndFocusWindow(windowID: windowID, pid: pid, rawFrame: rawFrame, windowLayer: windowLayer)
        if focusedOK || !hasSibling {
            if let sendCmdW {
                sendCmdW()
            } else if let down = CGEvent(keyboardEventSource: nil, virtualKey: 13 /* W */, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 13 /* W */, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.post(tap: .cghidEventTap)
                usleep(12_000)
                up.post(tap: .cghidEventTap)
            }
            if waitUntilWindowOffScreen(windowID, maxWaitMs: 100) {
                onLog?(L10n.f("log.input_closed_cmdw", windowID))
                return
            }
        }

        // 4. Safe fallback: send `Esc` (NEVER unfocused `⌘W`), which dismisses borderless viewers without touching main windows.
        postEscapeKey(to: pid)
        onLog?(L10n.f("log.input_closed_preview_safe", windowID))
    }

    /// Returns `true` if `windowID` is still visible on-screen (alpha > 0.01).
    static func isWindowOnScreen(_ windowID: CGWindowID) -> Bool {
        guard windowID != 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .optionIncludingWindow], windowID) as? [[String: Any]],
              let info = list.first else {
            return false
        }
        if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 {
            return false
        }
        return true
    }

    /// Returns `true` if `pid` owns at least one other visible normal/child window besides `windowID`.
    static func hasOtherNormalOnScreenWindow(pid: pid_t, excluding windowID: CGWindowID) -> Bool {
        guard pid != 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return list.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid else { return false }
            let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            guard wid != 0 && wid != windowID else { return false }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { return false }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer >= 0 && layer <= 25 else { return false }
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict) else { return false }
            return rect.width >= 140 && rect.height >= 120
        }
    }

    /// Live CG bounds (top-left global coordinates, same space as SCWindow.frame / CGEvent.location).
    static func cgBounds(of windowID: CGWindowID) -> CGRect? {
        guard windowID != 0,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
              let dict = info[kCGWindowBounds as String] as? NSDictionary else {
            return nil
        }
        return CGRect(dictionaryRepresentation: dict)
    }
}

/// Queries WindowServer's Managed Spaces table so we can reliably detect genuinely open windows on inactive
/// macOS Desktop Spaces or Full-Screen Spaces EVEN when `kAXWindowsAttribute` omits them (e.g. WeChat 4.0's
/// singleton Qt/NSPanel Image Viewer left in Full Screen or on Desktop 2 while WeChat's main window is on Desktop 1),
/// while strictly excluding ordered-out / pooled internal backing windows (`spaces == []`).
enum CGSWindowSpaceInspector {
    private typealias MainConnFn = @convention(c) () -> UInt32
    private typealias CopyDisplaySpacesFn = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindowsFn = @convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?

    private struct Symbols {
        let mainConn: MainConnFn
        let copyDisplaySpaces: CopyDisplaySpacesFn
        let copySpacesForWindows: CopySpacesForWindowsFn
    }

    private static let symbols: Symbols? = {
        let paths = [
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        ]
        for path in paths {
            guard let handle = dlopen(path, RTLD_LAZY) else { continue }
            if let s1 = dlsym(handle, "CGSMainConnectionID"),
               let s2 = dlsym(handle, "CGSCopyManagedDisplaySpaces"),
               let s3 = dlsym(handle, "CGSCopySpacesForWindows") {
                return Symbols(
                    mainConn: unsafeBitCast(s1, to: MainConnFn.self),
                    copyDisplaySpaces: unsafeBitCast(s2, to: CopyDisplaySpacesFn.self),
                    copySpacesForWindows: unsafeBitCast(s3, to: CopySpacesForWindowsFn.self)
                )
            }
        }
        return nil
    }()

    struct SpaceSnapshot {
        let connectionID: UInt32
        let activeSpaceIDs: Set<UInt64>
        let inactiveSpaceIDs: Set<UInt64>
        let fullScreenSpaceIDs: Set<UInt64>
    }

    static func currentSpaceSnapshot() -> SpaceSnapshot? {
        guard let sym = symbols else { return nil }
        let cid = sym.mainConn()
        guard cid != 0,
              let rawArr = sym.copyDisplaySpaces(cid)?.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }
        var active: Set<UInt64> = []
        var allSpaces: Set<UInt64> = []
        var fullScreen: Set<UInt64> = []
        for displayDict in rawArr {
            if let curDict = displayDict["Current Space"] as? [String: Any],
               let curID = (curDict["ManagedSpaceID"] as? NSNumber)?.uint64Value,
               curID != 0 {
                active.insert(curID)
            }
            if let spacesList = displayDict["Spaces"] as? [[String: Any]] {
                for sp in spacesList {
                    if let spID = (sp["ManagedSpaceID"] as? NSNumber)?.uint64Value, spID != 0 {
                        allSpaces.insert(spID)
                        let spType = (sp["type"] as? NSNumber)?.intValue ?? 0
                        if spType == 4 {
                            fullScreen.insert(spID)
                        }
                    }
                }
            }
        }
        let inactive = allSpaces.subtracting(active)
        return SpaceSnapshot(
            connectionID: cid,
            activeSpaceIDs: active,
            inactiveSpaceIDs: inactive,
            fullScreenSpaceIDs: fullScreen
        )
    }

    static func spaceIDs(for windowID: CGWindowID, connectionID: UInt32) -> Set<UInt64> {
        guard windowID != 0, connectionID != 0, let sym = symbols else { return [] }
        let query = [NSNumber(value: windowID)] as CFArray
        guard let arr = sym.copySpacesForWindows(connectionID, 0x7, query)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        var out: Set<UInt64> = []
        out.reserveCapacity(arr.count)
        for n in arr {
            let v = n.uint64Value
            if v != 0 {
                out.insert(v)
            }
        }
        return out
    }
}
