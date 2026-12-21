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
    public let title: String?
    public let label: String?
    public let value: String?
    public let enabled: Bool?
    public let frame: AXFrame?

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        label: String? = nil,
        value: String? = nil,
        enabled: Bool? = nil,
        frame: AXFrame? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.value = value
        self.enabled = enabled
        self.frame = frame
    }
}

public enum AXTreeExtractor {
    public static let defaultMaxDepth = 8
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
        "AXLink",
        "AXSlider",
        "AXIncrementor",
        "AXTab",
        "AXDisclosureTriangle",
        "AXSwitch",
        "AXSegmentedControl",
    ]

    /// Extracts a bounded list of interactive or labeled accessibility nodes
    /// for `window`, with frames expressed relative to the window's top-left corner.
    public static func extract(
        for window: WindowInfo,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> [AXNode] {
        guard AXIsProcessTrusted() else {
            return []
        }

        let appElement = AXUIElementCreateApplication(window.pid)
        let rootElement = findTargetWindowElement(appElement: appElement, window: window) ?? appElement

        var nodes: [AXNode] = []
        traverse(
            element: rootElement,
            windowOrigin: CGPoint(x: window.x, y: window.y),
            depth: 0,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            into: &nodes
        )
        return nodes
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

    private static func traverse(
        element: AXUIElement,
        windowOrigin: CGPoint,
        depth: Int,
        maxDepth: Int,
        maxNodes: Int,
        into out: inout [AXNode]
    ) {
        if depth > maxDepth || out.count >= maxNodes {
            return
        }

        let role = copyString(element, kAXRoleAttribute) ?? ""
        let subrole = copyString(element, kAXSubroleAttribute)
        let title = trimNonEmpty(copyString(element, kAXTitleAttribute))
        let desc = trimNonEmpty(copyString(element, kAXDescriptionAttribute))
        let val = trimNonEmpty(copyValueString(element), maxLength: 160)
        let enabled = copyBool(element, kAXEnabledAttribute)
        let frame = copyRelativeFrame(element, windowOrigin: windowOrigin)

        let isInteresting = interactiveRoles.contains(role)
            || title != nil
            || desc != nil
            || (role == "AXStaticText" && val != nil)

        if !role.isEmpty && isInteresting {
            out.append(AXNode(
                role: role,
                subrole: trimNonEmpty(subrole),
                title: title,
                label: desc,
                value: val,
                enabled: enabled,
                frame: frame
            ))
            if out.count >= maxNodes {
                return
            }
        }

        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                if out.count >= maxNodes { break }
                traverse(
                    element: child,
                    windowOrigin: windowOrigin,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    maxNodes: maxNodes,
                    into: &out
                )
            }
        }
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
