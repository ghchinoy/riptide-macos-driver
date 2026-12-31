// Copyright 2026 Google LLC
// Licensed under the Apache License, Version 2.0

import ApplicationServices
import CoreGraphics
import Foundation

public struct AXFrame: Sendable, Codable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct AXNode: Sendable, Codable, Equatable {
    public let role: String
    public let subrole: String?
    public let identifier: String?
    public let title: String?
    public let label: String?
    public let placeholder: String?
    public let value: String?
    public let enabled: Bool?
    public let frame: AXFrame?

    public init(
        role: String,
        subrole: String? = nil,
        identifier: String? = nil,
        title: String? = nil,
        label: String? = nil,
        placeholder: String? = nil,
        value: String? = nil,
        enabled: Bool? = nil,
        frame: AXFrame? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.label = label
        self.placeholder = placeholder
        self.value = value
        self.enabled = enabled
        self.frame = frame
    }
}

public struct AXProbeResult: Sendable, Equatable {
    public let nodes: [AXNode]
    /// Raw AXError status from the root element probe (`0` = `.success`,
    /// `-25211` = `.apiDisabled`).
    public let axErrorCode: Int32
    public let apiDisabled: Bool

    public init(nodes: [AXNode], axErrorCode: Int32 = 0, apiDisabled: Bool = false) {
        self.nodes = nodes
        self.axErrorCode = axErrorCode
        self.apiDisabled = apiDisabled
    }
}

public enum AXTreeExtractor {
    public static let defaultMaxDepth = 16
    public static let defaultMaxNodes = 250

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXSearchField",
        "AXComboBox",
        "AXCheckBox",
        "AXRadioButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXMenuItem",
        "AXMenuBarItem",
        "AXLink",
        "AXSlider",
        "AXIncrementor",
        "AXTab",
        "AXTabGroup",
        "AXDisclosureTriangle",
        "AXSwitch",
        "AXSegmentedControl",
        "AXHeading",
        "AXWebArea",
        "AXRow",
        "AXOutlineRow",
        "AXCell",
    ]

    /// Extracts a bounded list of interactive or labeled accessibility nodes
    /// for `window`, with frames expressed relative to the window's top-left corner.
    public static func extract(
        for window: WindowInfo,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> [AXNode] {
        probe(for: window, maxDepth: maxDepth, maxNodes: maxNodes).nodes
    }

    /// Probes and extracts the accessibility tree for `window`, preserving the
    /// underlying `AXError` code so callers (`doctor`) can distinguish between
    /// TCC denial (`AXError.apiDisabled == -25211`, even when `AXIsProcessTrusted()`
    /// returned `true`) and genuinely minimal custom-rendered AX trees.
    public static func probe(
        for window: WindowInfo,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> AXProbeResult {
        guard AXIsProcessTrusted() else {
            return AXProbeResult(nodes: [], axErrorCode: AXError.apiDisabled.rawValue, apiDisabled: true)
        }

        let appElement = AXUIElementCreateApplication(window.pid)

        // Wake lazy macOS accessibility bridges used by Flutter, WKWebView/Wails,
        // Electron, and Chromium windows. Give async bridges a brief settle window
        // only on the first activation so Turn 1 receives the full tree.
        let alreadyEnhanced = copyBool(appElement, "AXEnhancedUserInterface") == true
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if !alreadyEnhanced {
            usleep(120_000)
        }

        var roleRef: CFTypeRef?
        let probeErr = AXUIElementCopyAttributeValue(appElement, kAXRoleAttribute as CFString, &roleRef)
        if probeErr == .apiDisabled {
            return AXProbeResult(nodes: [], axErrorCode: probeErr.rawValue, apiDisabled: true)
        }

        let rootElement = findTargetWindowElement(appElement: appElement, window: window) ?? appElement

        // Breadth-first traversal (BFS) ensures balanced coverage across deep
        // SwiftUI / Wails / Flutter trees without starving sibling panes when
        // a dense toolbar or sidebar hits maxNodes.
        var nodes: [AXNode] = []
        var queue: [(element: AXUIElement, depth: Int)] = [(rootElement, 0)]
        var head = 0
        let windowOrigin = CGPoint(x: window.x, y: window.y)

        while head < queue.count && nodes.count < maxNodes {
            let current = queue[head]
            head += 1

            let role = copyString(current.element, kAXRoleAttribute) ?? ""
            let subrole = trimNonEmpty(copyString(current.element, kAXSubroleAttribute))
            let identifier = trimNonEmpty(copyString(current.element, kAXIdentifierAttribute))
            let title = trimNonEmpty(copyString(current.element, kAXTitleAttribute))
            let desc = trimNonEmpty(copyString(current.element, kAXDescriptionAttribute))
                ?? trimNonEmpty(copyString(current.element, kAXHelpAttribute))
            let placeholder = trimNonEmpty(copyString(current.element, kAXPlaceholderValueAttribute))
            let val = trimNonEmpty(copyValueString(current.element), maxLength: 160)
            let enabled = copyBool(current.element, kAXEnabledAttribute)
            let frame = copyRelativeFrame(current.element, windowOrigin: windowOrigin)

            let isInteresting = interactiveRoles.contains(role)
                || identifier != nil
                || title != nil
                || desc != nil
                || placeholder != nil
                || (role == "AXStaticText" && val != nil)

            if !role.isEmpty && isInteresting {
                nodes.append(AXNode(
                    role: role,
                    subrole: subrole,
                    identifier: identifier,
                    title: title,
                    label: desc,
                    placeholder: placeholder,
                    value: val,
                    enabled: enabled,
                    frame: frame
                ))
                if nodes.count >= maxNodes {
                    break
                }
            }

            if current.depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(current.element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    // Don't exhaust depth budget on transparent layout containers.
                    let nextDepth = (role == "AXGroup" && title == nil && desc == nil && identifier == nil)
                        ? current.depth
                        : current.depth + 1
                    for child in children {
                        if queue.count >= maxNodes * 8 { break }
                        queue.append((child, nextDepth))
                    }
                }
            }
        }

        return AXProbeResult(nodes: nodes, axErrorCode: probeErr.rawValue, apiDisabled: false)
    }

    private static func findTargetWindowElement(appElement: AXUIElement, window: WindowInfo) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement],
              !axWindows.isEmpty else {
            return nil
        }

        if !window.title.isEmpty {
            if let byTitle = axWindows.first(where: { copyString($0, kAXTitleAttribute) == window.title }) {
                return byTitle
            }
        }
        return axWindows.first
    }

    private static func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private static func copyValueString(_ element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
              let ref else {
            return nil
        }
        if let s = ref as? String { return s }
        if let n = ref as? NSNumber { return n.stringValue }
        return nil
    }

    private static func copyBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return (ref as? NSNumber)?.boolValue
    }

    private static func copyRelativeFrame(_ element: AXUIElement, windowOrigin: CGPoint) -> AXFrame? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        // Safe CF type verification before AXValueGetValue.
        guard CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID(),
              AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz) else {
            return nil
        }
        guard sz.width > 0 || sz.height > 0 else { return nil }
        return AXFrame(
            x: Int((pt.x - windowOrigin.x).rounded()),
            y: Int((pt.y - windowOrigin.y).rounded()),
            width: Int(sz.width.rounded()),
            height: Int(sz.height.rounded())
        )
    }

    private static func trimNonEmpty(_ s: String?, maxLength: Int = 200) -> String? {
        guard let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.count > maxLength {
            return String(trimmed.prefix(maxLength)) + "…"
        }
        return trimmed
    }
}
