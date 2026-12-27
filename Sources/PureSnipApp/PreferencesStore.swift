import AppKit
import Foundation
import PureSnipCore
import ServiceManagement

/// Honest mapping of `SMAppService.Status` distinguishing `requiresApproval` from `enabled`.
enum LaunchAtLoginState: Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound

    var menuTitle: String {
        switch self {
        case .enabled: return "开机自动启动"
        case .requiresApproval: return "开机自动启动（需在系统设置批准）"
        case .notRegistered, .notFound: return "开机自动启动"
        }
    }

    var checkboxTitle: String {
        switch self {
        case .requiresApproval: return "开机自动启动 PureSnip（待系统登录项批准）"
        default: return "开机自动启动 PureSnip"
        }
    }
}

/// Persistent user settings backed by `UserDefaults`, directory bookmarks, and `SMAppService`.
@MainActor
final class PreferencesStore {
    static let shared = PreferencesStore()

    private enum Keys {
        static let captureHotKey = "PureSnip.captureHotKey"
        static let scrollCaptureHotKey = "PureSnip.scrollCaptureHotKey"
        static let saveDirectoryBookmark = "PureSnip.saveDirectoryBookmark"
        static let saveDirectoryPath = "PureSnip.saveDirectoryPath"
        static let exportFormat = "PureSnip.exportFormat"
        static let preserveRetinaDPI = "PureSnip.preserveRetinaDPI"
        static let includeWindowShadow = "PureSnip.includeWindowShadow"
        static let redactionStyle = "PureSnip.redactionStyle"
        static let playCompletionSound = "PureSnip.playCompletionSound"
    }

    private let defaults: UserDefaults

    var onPreferencesChanged: (() -> Void)?

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ToastHUD.shared.playCompletionSound = playCompletionSound
    }

    var captureHotKey: HotKeyConfig {
        get {
            guard let data = defaults.data(forKey: Keys.captureHotKey),
                  let config = try? JSONDecoder().decode(HotKeyConfig.self, from: data),
                  config.isValid else {
                return .defaultCapture
            }
            return config
        }
        set {
            guard newValue.isValid, let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Keys.captureHotKey)
            onPreferencesChanged?()
        }
    }

    var scrollCaptureHotKey: HotKeyConfig {
        get {
            guard let data = defaults.data(forKey: Keys.scrollCaptureHotKey),
                  let config = try? JSONDecoder().decode(HotKeyConfig.self, from: data),
                  config.isValid else {
                return .defaultScrollCapture
            }
            return config
        }
        set {
            guard newValue.isValid, let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Keys.scrollCaptureHotKey)
            onPreferencesChanged?()
        }
    }

    var defaultDesktopURL: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Resolves the configured save directory using bookmark first, falling back to stored path
    /// or Desktop default. Reports whether it is a custom user path so unmounted volumes are NEVER
    /// silently recreated as phantom directories.
    func resolveSaveDirectory() -> (url: URL, isDefaultDesktop: Bool, isAvailable: Bool) {
        let fm = FileManager.default
        if let bookmarkData = defaults.data(forKey: Keys.saveDirectoryBookmark) {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale, let refreshed = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    defaults.set(refreshed, forKey: Keys.saveDirectoryBookmark)
                    defaults.set(resolved.path, forKey: Keys.saveDirectoryPath)
                }
                var isDir: ObjCBool = false
                let ok = fm.fileExists(atPath: resolved.path, isDirectory: &isDir) && isDir.boolValue && fm.isWritableFile(atPath: resolved.path)
                return (resolved, false, ok)
            }
        }

        if let path = defaults.string(forKey: Keys.saveDirectoryPath), !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            var isDir: ObjCBool = false
            let ok = fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue && fm.isWritableFile(atPath: url.path)
            return (url, false, ok)
        }

        let desktop = defaultDesktopURL
        var isDir: ObjCBool = false
        let ok = fm.fileExists(atPath: desktop.path, isDirectory: &isDir) && isDir.boolValue && fm.isWritableFile(atPath: desktop.path)
        return (desktop, true, ok)
    }

    var saveDirectoryURL: URL {
        get { resolveSaveDirectory().url }
        set {
            if let bookmark = try? newValue.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(bookmark, forKey: Keys.saveDirectoryBookmark)
            } else {
                defaults.removeObject(forKey: Keys.saveDirectoryBookmark)
            }
            defaults.set(newValue.path, forKey: Keys.saveDirectoryPath)
            onPreferencesChanged?()
        }
    }

    func resetSaveDirectoryToDesktop() {
        defaults.removeObject(forKey: Keys.saveDirectoryBookmark)
        defaults.removeObject(forKey: Keys.saveDirectoryPath)
        onPreferencesChanged?()
    }

    var exportFormat: ExportFormat {
        get {
            guard let raw = defaults.string(forKey: Keys.exportFormat),
                  let format = ExportFormat(rawValue: raw) else {
                return .png
            }
            return format
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.exportFormat)
            onPreferencesChanged?()
        }
    }

    var preserveRetinaDPI: Bool {
        get {
            if defaults.object(forKey: Keys.preserveRetinaDPI) == nil { return true }
            return defaults.bool(forKey: Keys.preserveRetinaDPI)
        }
        set {
            defaults.set(newValue, forKey: Keys.preserveRetinaDPI)
            onPreferencesChanged?()
        }
    }

    /// Global default for single-window native macOS shadow (default `true`; Option-click inverts per capture).
    var includeWindowShadow: Bool {
        get {
            if defaults.object(forKey: Keys.includeWindowShadow) == nil { return true }
            return defaults.bool(forKey: Keys.includeWindowShadow)
        }
        set {
            defaults.set(newValue, forKey: Keys.includeWindowShadow)
            onPreferencesChanged?()
        }
    }

    var redactionStyle: RedactionStyle {
        get {
            guard let raw = defaults.string(forKey: Keys.redactionStyle),
                  let style = RedactionStyle(rawValue: raw) else {
                return .mosaic
            }
            return style
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.redactionStyle)
            onPreferencesChanged?()
        }
    }

    /// Optional completion sound (strictly OFF by default).
    var playCompletionSound: Bool {
        get { defaults.bool(forKey: Keys.playCompletionSound) }
        set {
            defaults.set(newValue, forKey: Keys.playCompletionSound)
            ToastHUD.shared.playCompletionSound = newValue
            onPreferencesChanged?()
        }
    }

    var launchAtLoginState: LaunchAtLoginState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notRegistered
        }
    }

    var isLaunchAtLoginEnabled: Bool {
        launchAtLoginState == .enabled
    }

    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> Error? {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            onPreferencesChanged?()
            return nil
        } catch {
            return error
        }
    }
}
