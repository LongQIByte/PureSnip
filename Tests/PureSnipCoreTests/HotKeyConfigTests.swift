import AppKit
import Foundation
import Testing
@testable import PureSnipCore

@Suite("HotKeyConfig Validation & Codable Tests")
struct HotKeyConfigTests {
    @Test("Default shortcuts are valid and format cleanly")
    func testDefaultsAndFormatting() {
        #expect(HotKeyConfig.defaultCapture.displayString == "⌘⇧X")
        #expect(HotKeyConfig.defaultScrollCapture.displayString == "⌘⇧L")
        #expect(HotKeyConfig.defaultCapture.isValid)
        #expect(HotKeyConfig.defaultScrollCapture.isValid)
    }

    @Test("Modifier whitelist rejects bare Shift+letter, modifierless keys, reserved Cmd+Q, and tampered JSON")
    func testModifierWhitelistAndCodable() throws {
        // Bare Shift + A must be rejected (breaks normal typing!)
        let shiftOnlyA = HotKeyConfig(keyCode: 0, carbonModifiers: HotKeyConfig.shiftMask)
        #expect(!shiftOnlyA.isValid)

        // Modifierless key rejected
        let bareX = HotKeyConfig(keyCode: 7, carbonModifiers: 0)
        #expect(!bareX.isValid)

        // Destructive reserved Cmd+Q / Cmd+W / Cmd+Space rejected
        #expect(!HotKeyConfig(keyCode: 12, carbonModifiers: HotKeyConfig.cmdMask).isValid) // ⌘Q
        #expect(!HotKeyConfig(keyCode: 13, carbonModifiers: HotKeyConfig.cmdMask).isValid) // ⌘W
        #expect(!HotKeyConfig(keyCode: 49, carbonModifiers: HotKeyConfig.cmdMask).isValid) // ⌘Space

        // Function key with Shift is allowed
        let shiftF5 = HotKeyConfig(keyCode: 96, carbonModifiers: HotKeyConfig.shiftMask)
        #expect(shiftF5.isValid)

        // Valid round-trip
        let flags: NSEvent.ModifierFlags = [.control, .option, .shift, .command, .capsLock, .numericPad]
        let carbon = HotKeyConfig.carbonModifiers(from: flags)
        let config = HotKeyConfig(keyCode: 18, carbonModifiers: carbon) // '1'
        #expect(config.isValid)
        #expect(config.displayString == "⌃⌥⌘⇧1")
        #expect(config.cocoaModifiers == [.control, .option, .shift, .command])

        let encoded = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(HotKeyConfig.self, from: encoded)
        #expect(decoded == config)

        // Tampered JSON containing unsupported Carbon modifier bits MUST throw on decode!
        let tamperedJSON = Data(#"{"keyCode":7,"carbonModifiers":65792}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(HotKeyConfig.self, from: tamperedJSON)
        }
    }
}
