import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import PureSnipCore

/// Central helper for macOS Screen Recording, Accessibility, and PostEvent permissions.
/// Manual scrolling strictly requires ONLY Screen Recording; Accessibility + PostEvent are checked
/// exclusively when the user opts into automatic scrolling.
@MainActor
enum PermissionHelper {
    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static var hasPostEventPermission: Bool {
        CGPreflightPostEventAccess()
    }

    static var autoScrollPermissions: AutoScrollStateMachine.PermissionsSnapshot {
        AutoScrollStateMachine.PermissionsSnapshot(
            accessibilityGranted: hasAccessibilityPermission,
            postEventGranted: hasPostEventPermission
        )
    }

    @discardableResult
    static func openScreenRecordingSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    @discardableResult
    static func openAccessibilitySettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    @discardableResult
    static func openLoginItemsSettings() -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    /// Ensures Screen Recording access before launching a capture session.
    @discardableResult
    static func ensureScreenRecordingPermission(onRetry: (() -> Void)? = nil) -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }

        _ = CGRequestScreenCaptureAccess()

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "需要「屏幕录制」权限"
        alert.informativeText = """
        PureSnip 使用 macOS 原生 ScreenCaptureKit 在本地捕获画面，不会上传任何截图。

        请前往「系统设置 → 隐私与安全性 → 录屏与系统录音」，开启 PureSnip（刚开启时系统可能提示重新打开应用生效）。
        """
        alert.addButton(withTitle: "前往系统设置")
        if onRetry != nil {
            alert.addButton(withTitle: "已授权，重试")
        }
        alert.addButton(withTitle: "稍后")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if !openScreenRecordingSettings() {
                ToastHUD.shared.show(
                    message: "请手动打开：系统设置 → 隐私与安全性 → 录屏与系统录音",
                    symbolName: "gearshape",
                    accent: HUDStyle.amber,
                    duration: 3.0,
                    isSuccess: false
                )
            }
        } else if response == .alertSecondButtonReturn, let retry = onRetry {
            retry()
        }
        return false
    }

    /// Guides the user through ONLY the missing auto-scroll capability (`AXIsProcessTrusted` / `CGPreflightPostEventAccess`).
    /// Never prompts both system dialogs simultaneously and never auto-resumes scrolling upon return.
    static func showAutoScrollPermissionGuide(accessibilityMissing: Bool, postEventMissing: Bool) {
        if accessibilityMissing {
            // Avoid accessing C global var `kAXTrustedCheckOptionPrompt` directly under Swift 6 concurrency
            let promptKey = "AXTrustedCheckOptionPrompt" as CFString
            let options = [promptKey: kCFBooleanTrue!] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        } else if postEventMissing {
            _ = CGRequestPostEventAccess()
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "「自动滚动」需要系统输入权限"
        var missingLines: [String] = []
        if accessibilityMissing { missingLines.append("• 辅助功能（用于定位滚动区域与发送滚动）") }
        if postEventMissing { missingLines.append("• 事件投递能力（PostEvent）") }
        alert.informativeText = """
        手动使用鼠标滚轮或触控板截长图无需任何额外权限。

        当前缺少：
        \(missingLines.joined(separator: "\n"))

        请前往「系统设置 → 隐私与安全性 → 辅助功能」勾选 PureSnip，返回后再手动点击「自动滚动」。
        """
        alert.addButton(withTitle: "前往辅助功能设置")
        alert.addButton(withTitle: "继续手动滚动")

        if alert.runModal() == .alertFirstButtonReturn {
            if !openAccessibilitySettings() {
                ToastHUD.shared.show(
                    message: "请手动打开：系统设置 → 隐私与安全性 → 辅助功能",
                    symbolName: "gearshape",
                    accent: HUDStyle.amber,
                    duration: 3.0,
                    isSuccess: false
                )
            }
        }
    }
}
