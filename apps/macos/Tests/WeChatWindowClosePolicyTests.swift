import CoreGraphics
import Foundation

// Regression test for WeChat 4.2 "图片和视频" preview window close safety:
// - Any non-main WeChat window tries Esc first regardless of localized window title.
// - Preview / frameless / floating WeChat windows strictly forbid falling through to AXCloseButton or ⌘W.
// - Hidden/zero-size/off-window AppKit stub close buttons are rejected by `isCloseButtonFrameVisible`.

enum WindowCatalog {
    static let weChatBundleID = "com.tencent.xinWeChat"
}

enum L10n {
    static func f(_ key: String, _ args: CVarArg...) -> String { key }
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct WeChatWindowClosePolicyTests {
    static func main() {
        let wechat = WindowCatalog.weChatBundleID

        // 1. WeChat 4.2 "图片和视频" (both AX & CG titles, or AX empty + CG "图片和视频"), even if close button claims visible.
        let d1 = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: true, axTitle: "图片和视频", cgTitle: "图片和视频"
        )
        check(d1 == .init(shouldTryEscFirst: true, forbidNativeClose: true), "图片和视频 must try Esc first and forbid native close")

        let d2 = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: true, axTitle: "", cgTitle: "图片和视频"
        )
        check(d2 == .init(shouldTryEscFirst: true, forbidNativeClose: true), "AX empty + CG 图片和视频 must forbid native close")

        // 2. Future unknown / renamed / English WeChat preview titles still try Esc first.
        let d3 = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: false, axTitle: "未来新标题", cgTitle: "未来新标题"
        )
        check(d3 == .init(shouldTryEscFirst: true, forbidNativeClose: true), "frameless non-main WeChat window must forbid native close regardless of title")

        let d4 = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 3,
            hasVisibleCloseButton: true, axTitle: "Some Future Viewer", cgTitle: ""
        )
        check(d4 == .init(shouldTryEscFirst: true, forbidNativeClose: true), "floating non-main WeChat window must forbid native close")

        let d5 = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: true, axTitle: "Photos & Videos", cgTitle: ""
        )
        check(d5 == .init(shouldTryEscFirst: true, forbidNativeClose: true), "English Photos & Videos must forbid native close")

        // 3. Detached WeChat chat window (layer 0, visible close button, contact name): Esc first, fallback allowed if Esc is a no-op.
        let dChat = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: true, axTitle: "张三", cgTitle: "张三"
        )
        check(dChat == .init(shouldTryEscFirst: true, forbidNativeClose: false), "detached WeChat chat window tries Esc first then allows native close")

        // 4. WeChat main window ("微信" / "WeChat"): not intercepted by Esc-first.
        let dMainZh = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: true, axTitle: "微信", cgTitle: "微信"
        )
        check(dMainZh == .init(shouldTryEscFirst: false, forbidNativeClose: false), "WeChat main window (zh) must not be intercepted")

        let dMainEn = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: true, axTitle: "WeChat", cgTitle: "WeChat"
        )
        check(dMainEn == .init(shouldTryEscFirst: false, forbidNativeClose: false), "WeChat main window (en) must not be intercepted")

        // 5. Non-WeChat app or WeChat without sibling: untouched.
        let dOther = AXWindowLookup.weChatCloseDecision(
            bundleID: "com.apple.Safari", hasSibling: true, windowLayer: 0,
            hasVisibleCloseButton: false, axTitle: "", cgTitle: ""
        )
        check(dOther == .init(shouldTryEscFirst: false, forbidNativeClose: false), "non-WeChat app must not use WeChat policy")

        let dNoSibling = AXWindowLookup.weChatCloseDecision(
            bundleID: wechat, hasSibling: false, windowLayer: 0,
            hasVisibleCloseButton: false, axTitle: "图片和视频", cgTitle: "图片和视频"
        )
        check(dNoSibling == .init(shouldTryEscFirst: false, forbidNativeClose: false), "single WeChat window without sibling must not be intercepted")

        // 6. Close button geometry visibility guard.
        let win = CGRect(x: 100, y: 100, width: 825, height: 944)
        check(AXWindowLookup.isCloseButtonFrameVisible(buttonFrame: CGRect(x: 112, y: 112, width: 14, height: 14), windowFrame: win), "normal traffic-light close button must be visible")
        check(!AXWindowLookup.isCloseButtonFrameVisible(buttonFrame: CGRect(x: 112, y: 112, width: 0, height: 0), windowFrame: win), "zero-size hidden close button must be rejected")
        check(!AXWindowLookup.isCloseButtonFrameVisible(buttonFrame: CGRect(x: -100, y: -100, width: 14, height: 14), windowFrame: win), "off-window hidden close button must be rejected")

        print("PASS WeChatWindowClosePolicyTests")
    }
}
