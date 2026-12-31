// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import ApplicationServices
import CoreGraphics
import Foundation

public enum InputError: Error, LocalizedError, Sendable {
    case accessibilityDenied
    case postEventDenied
    case axTargetNotFound(String)
    case missingArgument(String)
    case unsupportedAction(String)
    case unknownKey(String)
    case eventCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is not granted. Enable Accessibility in System Settings -> Privacy & Security -> Accessibility for RiptideMacOSDriver.app, then retry."
        case .postEventDenied:
            return "macOS CGEvent Post Event access is denied (CGPreflightPostEventAccess=false). Enable Accessibility for RiptideMacOSDriver.app and restart the agent (`riptide-macos-driver agent stop`)."
        case .axTargetNotFound(let detail):
            return "Accessibility target not found: \(detail)"
        case .missingArgument(let name):
            return "Missing required argument: \(name)"
        case .unsupportedAction(let action):
            return "Unsupported desktop action: \(action)"
        case .unknownKey(let key):
            return "Unrecognized macOS key name: \(key)"
        case .eventCreationFailed(let detail):
            return "Failed to synthesize CGEvent: \(detail)"
        }
    }
}

public struct KeyChord: Sendable, Equatable {
    public let keyCode: CGKeyCode
    public let modifiers: CGEventFlags

    public init(keyCode: CGKeyCode, modifiers: CGEventFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

public enum KeyMap {
    /// Parses a single key name or modifier+key combination (e.g., ["command", "s"],
    /// ["ctrl", "shift", "k"], or "Return").
    public static func parseChord(keys: [String]) throws -> KeyChord {
        var flags: CGEventFlags = []
        var mainKey: CGKeyCode?

        for raw in keys {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if token.isEmpty { continue }

            switch token {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                guard let code = keyCode(for: token) else {
                    throw InputError.unknownKey(raw)
                }
                mainKey = code
            }
        }

        guard let finalKey = mainKey else {
            throw InputError.missingArgument("non-modifier key in \(keys)")
        }
        return KeyChord(keyCode: finalKey, modifiers: flags)
    }

    public static func keyCode(for rawName: String) -> CGKeyCode? {
        let k = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let mapped = namedKeyCodes[k] {
            return mapped
        }
        if k.count == 1, let mapped = singleCharKeyCodes[k] {
            return mapped
        }
        return nil
    }

    private static let namedKeyCodes: [String: CGKeyCode] = [
        "return": 36, "enter": 36,
        "tab": 48,
        "space": 49, " ": 49,
        "backspace": 51, "delete": 51,
        "forwarddelete": 117, "forward_delete": 117,
        "escape": 53, "esc": 53,
        "left": 123, "arrowleft": 123, "arrow_left": 123,
        "right": 124, "arrowright": 124, "arrow_right": 124,
        "down": 125, "arrowdown": 125, "arrow_down": 125,
        "up": 126, "arrowup": 126, "arrow_up": 126,
        "home": 115, "end": 119,
        "pageup": 116, "page_up": 116,
        "pagedown": 121, "page_down": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118,
        "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    private static let singleCharKeyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "`": 50,
    ]
}

public enum InputController {
    /// Accessibility roles safe for direct `AXPress` without stealing window focus
    /// (excludes text fields/containers where pointer focus placement is required).
    private static let axFirstPressRoles: Set<String> = [
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXSwitch",
        "AXTab",
        "AXPopUpButton",
        "AXMenuButton",
        "AXMenuItem",
        "AXDisclosureTriangle",
        "AXIncrementor",
        "AXLink",
    ]

    private static let axTextRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXSecureTextField",
        "AXComboBox",
    ]

    /// Executes a Riptide `ENVIRONMENT_DESKTOP` or explicit Accessibility action against `window`.
    /// By default (`ax_first != false`), standard `click` on discrete interactive controls
    /// uses non-focus-stealing `AXPress`, and `type` attempts `AXSetValue` on settable empty
    /// (or `replace: true`) text controls before activating the window for `CGEvent` input.
    public static func execute(
        action: String,
        args: [String: JSONValue],
        window: WindowInfo
    ) async throws -> String {
        guard AXIsProcessTrusted() else {
            throw InputError.accessibilityDenied
        }

        let lower = action.lowercased()
        let axFirst = args["ax_first"]?.boolValue ?? (args["focus"]?.boolValue != true)

        // 1. Explicit Accessibility-only actions (never activate or steal focus).
        switch lower {
        case "ax_press":
            if let pressed = try tryTargetedAXPress(pid: window.pid, window: window, args: args) {
                try await Task.sleep(for: .milliseconds(120))
                return "ax_pressed \(pressed)"
            }
            throw InputError.axTargetNotFound("no AXPress-capable element matched \(args)")

        case "ax_set_value":
            guard let text = args["text"]?.stringValue else {
                throw InputError.missingArgument("text")
            }
            if let updated = tryAXSetValue(pid: window.pid, window: window, args: args, text: text, onlyIfEmpty: false) {
                try await Task.sleep(for: .milliseconds(120))
                return "ax_set_value \(updated) (\(text.count) chars)"
            }
            throw InputError.axTargetNotFound("no settable AXValue element matched")

        case "click", "left_click":
            let pt = try point(args: args, window: window)
            if axFirst, let pressed = tryAXPress(pid: window.pid, screenPoint: pt, restrictToControls: true) {
                try await Task.sleep(for: .milliseconds(120))
                return "ax_pressed \(pressed) at (\(Int(pt.x)), \(Int(pt.y)))"
            }

        case "type", "type_text":
            if axFirst,
               let text = args["text"]?.stringValue,
               args["press_enter"]?.boolValue != true {
                let replace = args["replace"]?.boolValue ?? false
                if let updated = tryAXSetValue(pid: window.pid, window: window, args: args, text: text, onlyIfEmpty: !replace) {
                    try await Task.sleep(for: .milliseconds(120))
                    return "ax_set_value \(updated) (\(text.count) chars)"
                }
            }

        default:
            break
        }

        // 2. Focus-guarded CGEvent path for pointer/keyboard/canvas/drag interactions.
        try await WindowManager.activateProcess(pid: window.pid, windowTitle: window.title)
        try await Task.sleep(for: .milliseconds(60))

        let canPostEvents = CGPreflightPostEventAccess()

        let result: String
        switch lower {
        case "click", "left_click":
            let pt = try point(args: args, window: window)
            if !canPostEvents {
                if let pressed = tryAXPress(pid: window.pid, screenPoint: pt, restrictToControls: false) {
                    result = "ax_pressed \(pressed) at (\(Int(pt.x)), \(Int(pt.y)))"
                } else {
                    throw InputError.postEventDenied
                }
            } else {
                try await postClick(at: pt, button: .left, count: 1)
                result = "clicked (\(Int(pt.x)), \(Int(pt.y)))"
            }

        case "double_click":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try await postClick(at: pt, button: .left, count: 2)
            result = "double_clicked (\(Int(pt.x)), \(Int(pt.y)))"

        case "triple_click":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try await postClick(at: pt, button: .left, count: 3)
            result = "triple_clicked (\(Int(pt.x)), \(Int(pt.y)))"

        case "right_click":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try await postClick(at: pt, button: .right, count: 1)
            result = "right_clicked (\(Int(pt.x)), \(Int(pt.y)))"

        case "middle_click":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try await postClick(at: pt, button: .center, count: 1)
            result = "middle_clicked (\(Int(pt.x)), \(Int(pt.y)))"

        case "mouse_down":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            result = "mouse_down (\(Int(pt.x)), \(Int(pt.y)))"

        case "mouse_up":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            result = "mouse_up (\(Int(pt.x)), \(Int(pt.y)))"

        case "move", "hover":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = try point(args: args, window: window)
            try postMouse(type: .mouseMoved, at: pt, button: .left, clickCount: 0)
            result = "moved (\(Int(pt.x)), \(Int(pt.y)))"

        case "drag_and_drop", "left_click_drag":
            guard canPostEvents else { throw InputError.postEventDenied }
            guard let sx = args["start_x"]?.doubleValue,
                  let sy = args["start_y"]?.doubleValue,
                  let ex = args["end_x"]?.doubleValue,
                  let ey = args["end_y"]?.doubleValue else {
                throw InputError.missingArgument("start_x, start_y, end_x, end_y")
            }
            let start = window.toScreenPoint(localX: sx, localY: sy)
            let end = window.toScreenPoint(localX: ex, localY: ey)
            try await postDrag(from: start, to: end)
            result = "dragged (\(Int(start.x)), \(Int(start.y))) -> (\(Int(end.x)), \(Int(end.y)))"

        case "type", "type_text":
            guard canPostEvents else { throw InputError.postEventDenied }
            guard let text = args["text"]?.stringValue else {
                throw InputError.missingArgument("text")
            }
            try await postUnicodeText(text)
            if args["press_enter"]?.boolValue == true {
                try await postKeyChord(KeyChord(keyCode: 36, modifiers: []))
            }
            result = "typed \(text.count) char(s)"

        case "press_key", "press_keys":
            guard canPostEvents else { throw InputError.postEventDenied }
            if let key = args["key"]?.stringValue {
                let chord = try KeyMap.parseChord(keys: key.split(separator: "+").map(String.init))
                try await postKeyChord(chord)
                result = "pressed \(key)"
            } else if let keys = args["keys"]?.stringArrayValue, !keys.isEmpty {
                for k in keys {
                    let chord = try KeyMap.parseChord(keys: k.split(separator: "+").map(String.init))
                    try await postKeyChord(chord)
                    try await Task.sleep(for: .milliseconds(35))
                }
                result = "pressed \(keys.count) key(s)"
            } else {
                throw InputError.missingArgument("key or keys")
            }

        case "key_down":
            guard canPostEvents else { throw InputError.postEventDenied }
            guard let key = args["key"]?.stringValue, let code = KeyMap.keyCode(for: key) else {
                throw InputError.missingArgument("key")
            }
            try postKeyEvent(keyCode: code, down: true, flags: [])
            result = "key_down \(key)"

        case "key_up":
            guard canPostEvents else { throw InputError.postEventDenied }
            guard let key = args["key"]?.stringValue, let code = KeyMap.keyCode(for: key) else {
                throw InputError.missingArgument("key")
            }
            try postKeyEvent(keyCode: code, down: false, flags: [])
            result = "key_up \(key)"

        case "hotkey", "key_combination":
            guard canPostEvents else { throw InputError.postEventDenied }
            let keys: [String]
            if let arr = args["keys"]?.stringArrayValue, !arr.isEmpty {
                keys = arr
            } else if let combo = args["keys"]?.stringValue {
                keys = combo.split(separator: "+").map(String.init)
            } else {
                throw InputError.missingArgument("keys")
            }
            let chord = try KeyMap.parseChord(keys: keys)
            try await postKeyChord(chord)
            result = "hotkey \(keys.joined(separator: "+"))"

        case "scroll":
            guard canPostEvents else { throw InputError.postEventDenied }
            let pt = (try? point(args: args, window: window))
                ?? window.toScreenPoint(localX: window.width / 2, localY: window.height / 2)
            let dir = (args["direction"]?.stringValue ?? "down").lowercased()
            let mag = Int32(args["magnitude_in_pixels"]?.intValue ?? args["magnitude"]?.intValue ?? 300)
            try postMouse(type: .mouseMoved, at: pt, button: .left, clickCount: 0)
            try await Task.sleep(for: .milliseconds(20))
            try postScroll(direction: dir, pixels: mag)
            result = "scrolled \(dir) \(mag)px"

        case "wait":
            let secs = min(max(args["seconds"]?.intValue ?? 1, 0), 30)
            try await Task.sleep(for: .seconds(secs))
            return "waited \(secs)s"

        case "take_screenshot":
            return "screenshot requested"

        default:
            throw InputError.unsupportedAction(action)
        }

        // Allow AppKit/SwiftUI to process the event and repaint before observe_window captures.
        try await Task.sleep(for: .milliseconds(140))
        return result
    }

    private static func tryTargetedAXPress(pid: Int32, window: WindowInfo, args: [String: JSONValue]) throws -> String? {
        if args["x"]?.doubleValue != nil, args["y"]?.doubleValue != nil {
            let pt = try point(args: args, window: window)
            if let hit = tryAXPress(pid: pid, screenPoint: pt, restrictToControls: false) {
                return hit
            }
        }
        let query = args["identifier"]?.stringValue ?? args["label"]?.stringValue ?? args["title"]?.stringValue
        guard let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        let searchRoot = targetWindowElement(appElement: appElement, window: window) ?? appElement
        guard let match = findAXElement(root: searchRoot, query: q, roleFilter: args["role"]?.stringValue) else {
            return nil
        }
        if performAXPress(match) {
            return describeAXElement(match)
        }
        return nil
    }

    /// Attempts direct `kAXValueAttribute` write without activating the window.
    private static func tryAXSetValue(
        pid: Int32,
        window: WindowInfo,
        args: [String: JSONValue],
        text: String,
        onlyIfEmpty: Bool
    ) -> String? {
        let appElement = AXUIElementCreateApplication(pid)
        let searchRoot = targetWindowElement(appElement: appElement, window: window) ?? appElement
        var target: AXUIElement?

        if let x = args["x"]?.doubleValue, let y = args["y"]?.doubleValue {
            let pt = window.toScreenPoint(localX: x, localY: y)
            var hitRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(appElement, Float(pt.x), Float(pt.y), &hitRef) == .success {
                target = hitRef
            }
        }
        if target == nil, let q = (args["identifier"]?.stringValue ?? args["label"]?.stringValue ?? args["title"]?.stringValue) {
            target = findAXElement(root: searchRoot, query: q, roleFilter: args["role"]?.stringValue)
        }
        if target == nil {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let focusedRef,
               CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
                target = (focusedRef as! AXUIElement)
            }
        }
        if target == nil {
            target = findFirstEditableAXElement(root: searchRoot)
        }

        guard var current = target else { return nil }

        for _ in 0..<4 {
            let role = axString(current, kAXRoleAttribute) ?? ""
            var settable = DarwinBoolean(false)
            if axTextRoles.contains(role),
               AXUIElementIsAttributeSettable(current, kAXValueAttribute as CFString, &settable) == .success,
               settable.boolValue {
                if onlyIfEmpty {
                    let existing = axString(current, kAXValueAttribute) ?? ""
                    if !existing.isEmpty {
                        return nil
                    }
                }
                if AXUIElementSetAttributeValue(current, kAXValueAttribute as CFString, text as CFTypeRef) == .success {
                    return describeAXElement(current)
                }
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef,
                  CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            current = (parentRef as! AXUIElement)
        }
        return nil
    }

    /// Attempts a direct Accessibility `AXPress` at `screenPoint` on `pid`
    /// (walking up to 3 parent nodes if the leaf element is a static label inside a button).
    private static func tryAXPress(pid: Int32, screenPoint: CGPoint, restrictToControls: Bool) -> String? {
        let appElement = AXUIElementCreateApplication(pid)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appElement, Float(screenPoint.x), Float(screenPoint.y), &hitRef) == .success,
              var current = hitRef else {
            return nil
        }

        for _ in 0..<4 {
            let role = axString(current, kAXRoleAttribute) ?? ""
            if restrictToControls && !axFirstPressRoles.contains(role) {
                var parentRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                      let parentRef,
                      CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                    break
                }
                current = (parentRef as! AXUIElement)
                continue
            }
            if performAXPress(current) {
                return describeAXElement(current)
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef,
                  CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            current = (parentRef as! AXUIElement)
        }
        return nil
    }

    private static func performAXPress(_ element: AXUIElement) -> Bool {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(element, &actionsRef) == .success,
              let actions = actionsRef as? [String],
              actions.contains(kAXPressAction as String) else {
            return false
        }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    private static func targetWindowElement(appElement: AXUIElement, window: WindowInfo) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement],
              !axWindows.isEmpty else {
            return nil
        }
        if !window.title.isEmpty,
           let byTitle = axWindows.first(where: { axString($0, kAXTitleAttribute) == window.title }) {
            return byTitle
        }
        return axWindows.first
    }

    private static func findAXElement(root: AXUIElement, query: String, roleFilter: String?) -> AXUIElement? {
        let needle = query.lowercased()
        var queue: [AXUIElement] = [root]
        var head = 0
        while head < queue.count && head < 400 {
            let el = queue[head]
            head += 1

            let role = axString(el, kAXRoleAttribute) ?? ""
            let roleMatches = (roleFilter == nil || roleFilter == role)
            if roleMatches {
                let ident = axString(el, kAXIdentifierAttribute)?.lowercased()
                let title = axString(el, kAXTitleAttribute)?.lowercased()
                let desc = axString(el, kAXDescriptionAttribute)?.lowercased()
                if ident == needle || title == needle || desc == needle {
                    return el
                }
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    if queue.count >= 400 { break }
                    queue.append(child)
                }
            }
        }
        return nil
    }

    private static func findFirstEditableAXElement(root: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var head = 0
        while head < queue.count && head < 400 {
            let el = queue[head]
            head += 1

            let role = axString(el, kAXRoleAttribute) ?? ""
            var settable = DarwinBoolean(false)
            if axTextRoles.contains(role),
               AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success,
               settable.boolValue {
                return el
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    if queue.count >= 400 { break }
                    queue.append(child)
                }
            }
        }
        return nil
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private static func describeAXElement(_ element: AXUIElement) -> String {
        if let desc = axString(element, kAXDescriptionAttribute), !desc.isEmpty { return desc }
        if let title = axString(element, kAXTitleAttribute), !title.isEmpty { return title }
        if let ident = axString(element, kAXIdentifierAttribute), !ident.isEmpty { return ident }
        return axString(element, kAXRoleAttribute) ?? "AXElement"
    }

    private static func point(args: [String: JSONValue], window: WindowInfo) throws -> CGPoint {
        guard let x = args["x"]?.doubleValue, let y = args["y"]?.doubleValue else {
            throw InputError.missingArgument("x and y")
        }
        return window.toScreenPoint(localX: x, localY: y)
    }

    private static func postClick(at pt: CGPoint, button: CGMouseButton, count: Int64) async throws {
        let downType: CGEventType
        let upType: CGEventType
        switch button {
        case .right:
            downType = .rightMouseDown
            upType = .rightMouseUp
        case .center:
            downType = .otherMouseDown
            upType = .otherMouseUp
        default:
            downType = .leftMouseDown
            upType = .leftMouseUp
        }

        CGWarpMouseCursorPosition(pt)
        try postMouse(type: .mouseMoved, at: pt, button: button, clickCount: 0)
        try await Task.sleep(for: .milliseconds(25))
        for i in 1...count {
            try postMouse(type: downType, at: pt, button: button, clickCount: i)
            try await Task.sleep(for: .milliseconds(35))
            try postMouse(type: upType, at: pt, button: button, clickCount: i)
            if i < count {
                try await Task.sleep(for: .milliseconds(45))
            }
        }
    }

    private static func postMouse(type: CGEventType, at pt: CGPoint, button: CGMouseButton, clickCount: Int64) throws {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: pt, mouseButton: button) else {
            throw InputError.eventCreationFailed("mouse \(type.rawValue)")
        }
        if clickCount > 0 {
            ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        }
        ev.post(tap: .cghidEventTap)
    }

    private static func postDrag(from start: CGPoint, to end: CGPoint) async throws {
        CGWarpMouseCursorPosition(start)
        try postMouse(type: .mouseMoved, at: start, button: .left, clickCount: 0)
        try await Task.sleep(for: .milliseconds(25))
        try postMouse(type: .leftMouseDown, at: start, button: .left, clickCount: 1)
        try await Task.sleep(for: .milliseconds(25))
        let steps = 12
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let p = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            try postMouse(type: .leftMouseDragged, at: p, button: .left, clickCount: 1)
            try await Task.sleep(for: .milliseconds(14))
        }
        try postMouse(type: .leftMouseUp, at: end, button: .left, clickCount: 1)
    }

    private static func postUnicodeText(_ text: String) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        for scalar in text.utf16 {
            var codeUnit = scalar
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw InputError.eventCreationFailed("unicode key")
            }
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &codeUnit)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &codeUnit)
            down.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(12))
            up.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    private static func postKeyChord(_ chord: KeyChord) async throws {
        try postKeyEvent(keyCode: chord.keyCode, down: true, flags: chord.modifiers)
        try await Task.sleep(for: .milliseconds(25))
        try postKeyEvent(keyCode: chord.keyCode, down: false, flags: chord.modifiers)
    }

    private static func postKeyEvent(keyCode: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else {
            throw InputError.eventCreationFailed("keyCode \(keyCode)")
        }
        if !flags.isEmpty {
            ev.flags = flags
        }
        ev.post(tap: .cghidEventTap)
    }

    private static func postScroll(direction: String, pixels: Int32) throws {
        var dy: Int32 = 0
        var dx: Int32 = 0
        switch direction {
        case "up": dy = pixels
        case "down": dy = -pixels
        case "left": dx = pixels
        case "right": dx = -pixels
        default: dy = -pixels
        }
        guard let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else {
            throw InputError.eventCreationFailed("scroll")
        }
        ev.post(tap: .cghidEventTap)
    }
}
