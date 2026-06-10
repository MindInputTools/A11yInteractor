import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct RunningApplicationInfo: Identifiable, Hashable {
    let processIdentifier: pid_t
    let name: String
    let bundleIdentifier: String?

    var id: pid_t { processIdentifier }

    var displayName: String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return "\(name) (\(bundleIdentifier))"
        }
        return name
    }
}

struct AccessibilityProperty: Identifiable {
    let id = UUID()
    let name: String
    let value: String
}

struct AccessibilityAction: Identifiable, Hashable {
    let name: String

    var id: String { name }
}

@MainActor
final class AccessibilityNode: Identifiable, Hashable {
    let id = UUID()
    let element: AXUIElement
    let role: String
    let title: String
    let value: String
    let description: String
    let frameDescription: String
    let children: [AccessibilityNode]?

    init(element: AXUIElement, role: String, title: String, value: String, description: String, frameDescription: String, children: [AccessibilityNode]?) {
        self.element = element
        self.role = role
        self.title = title
        self.value = value
        self.description = description
        self.frameDescription = frameDescription
        self.children = children
    }

    var summary: String {
        let primary = [role, title, value, description]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        return primary.isEmpty ? "Accessibility element" : primary
    }

    static func == (lhs: AccessibilityNode, rhs: AccessibilityNode) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

@MainActor
@Observable
final class AccessibilityBrowserModel {
    var applications: [RunningApplicationInfo] = []
    var selectedApplicationID: pid_t?
    var roots: [AccessibilityNode] = []
    var selectedNode: AccessibilityNode?
    var properties: [AccessibilityProperty] = []
    var actions: [AccessibilityAction] = []
    var statusMessage = "Choose an app to inspect its accessibility tree."
    var accessibilityTrusted = AXIsProcessTrusted()
    var screenRecordingTrusted = CGPreflightScreenCaptureAccess()

    private let maxDepth = 40
    private let maxChildrenPerNode = 500

    init() {
        refreshApplications()
    }

    func refreshPermissions() {
        accessibilityTrusted = AXIsProcessTrusted()
        screenRecordingTrusted = CGPreflightScreenCaptureAccess()
    }

    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        accessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        statusMessage = accessibilityTrusted
            ? "Accessibility permission is enabled."
            : "macOS opened the Accessibility permission prompt. Enable A11YInteractor in System Settings, then refresh permissions."
    }

    func requestScreenRecordingPermission() {
        screenRecordingTrusted = CGRequestScreenCaptureAccess()
        statusMessage = screenRecordingTrusted
            ? "Screen recording permission is enabled."
            : "Screen recording permission was not granted yet. Enable it in System Settings if future OCR or screenshot exploration needs it."
    }

    func refreshApplications() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        applications = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID }
            .map {
                RunningApplicationInfo(
                    processIdentifier: $0.processIdentifier,
                    name: $0.localizedName ?? $0.bundleIdentifier ?? "Process \($0.processIdentifier)",
                    bundleIdentifier: $0.bundleIdentifier
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if selectedApplicationID == nil {
            selectedApplicationID = applications.first?.processIdentifier
        } else if let selectedApplicationID, !applications.contains(where: { $0.processIdentifier == selectedApplicationID }) {
            self.selectedApplicationID = applications.first?.processIdentifier
            roots = []
            selectedNode = nil
        }
    }

    func loadSelectedApplicationTree() {
        refreshPermissions()
        guard accessibilityTrusted else {
            roots = []
            selectedNode = nil
            statusMessage = "Accessibility permission is required before A11YInteractor can inspect other apps."
            return
        }
        guard let selectedApplicationID else {
            roots = []
            selectedNode = nil
            statusMessage = "No running app is selected."
            return
        }

        let appElement = AXUIElementCreateApplication(selectedApplicationID)
        roots = [makeNode(from: appElement, depth: 0)]
        selectedNode = roots.first
        refreshSelectionDetails()
        let appName = applications.first(where: { $0.processIdentifier == selectedApplicationID })?.name ?? "selected app"
        statusMessage = "Loaded accessibility tree for \(appName)."
    }

    func select(_ node: AccessibilityNode) {
        selectedNode = node
        refreshSelectionDetails()
    }

    func refreshSelectionDetails() {
        guard let selectedNode else {
            properties = []
            actions = []
            return
        }
        properties = copyProperties(from: selectedNode.element)
        actions = copyActions(from: selectedNode.element)
    }

    func performDefaultAction() {
        guard let selectedNode else { return }
        let availableActions = actions.map(\.name)
        let actionName = availableActions.contains(kAXPressAction as String) ? kAXPressAction as String : availableActions.first
        guard let actionName else {
            statusMessage = "The selected node does not expose an accessibility action."
            return
        }
        let result = AXUIElementPerformAction(selectedNode.element, actionName as CFString)
        statusMessage = result == .success ? "Performed \(actionName)." : "Could not perform \(actionName): \(result.readableDescription)."
        refreshSelectionDetails()
    }

    func focusSelectedNode() {
        guard let selectedNode else { return }
        let result = AXUIElementSetAttributeValue(selectedNode.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        statusMessage = result == .success ? "Focused selected node." : "Could not focus selected node: \(result.readableDescription)."
        refreshSelectionDetails()
    }

    func clickSelectedNodeCenter() {
        guard let selectedNode else { return }
        guard let frame = frame(of: selectedNode.element) else {
            statusMessage = "The selected node does not expose a usable screen frame."
            return
        }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            statusMessage = "Could not create mouse click events."
            return
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        statusMessage = "Clicked selected node at x \(Int(point.x)), y \(Int(point.y))."
    }

    private func makeNode(from element: AXUIElement, depth: Int) -> AccessibilityNode {
        let role = stringAttribute(kAXRoleAttribute, from: element)
        let title = stringAttribute(kAXTitleAttribute, from: element)
        let value = stringAttribute(kAXValueAttribute, from: element)
        let description = stringAttribute(kAXDescriptionAttribute, from: element)
        let frameDescription = frame(of: element).map { "x \(Int($0.minX)), y \(Int($0.minY)), width \(Int($0.width)), height \(Int($0.height))" } ?? ""
        let children = depth < maxDepth ? childElements(of: element).prefix(maxChildrenPerNode).map { makeNode(from: $0, depth: depth + 1) } : []

        return AccessibilityNode(
            element: element,
            role: role,
            title: title,
            value: value,
            description: description,
            frameDescription: frameDescription,
            children: children.isEmpty ? nil : Array(children)
        )
    }

    private func childElements(of element: AXUIElement) -> [AXUIElement] {
        let childAttributes = [
            kAXChildrenAttribute,
            kAXVisibleChildrenAttribute,
            kAXContentsAttribute,
            kAXRowsAttribute,
            kAXVisibleRowsAttribute,
            kAXColumnsAttribute,
            kAXVisibleColumnsAttribute,
            kAXDisclosedRowsAttribute,
            kAXWindowsAttribute,
            kAXTabsAttribute
        ]

        var children: [AXUIElement] = []
        for attribute in childAttributes {
            guard let elements: [AXUIElement] = copyAttribute(attribute, from: element) else { continue }
            appendUnique(elements, to: &children)
        }
        return children
    }

    private func appendUnique(_ elements: [AXUIElement], to children: inout [AXUIElement]) {
        for element in elements where !children.contains(where: { CFEqual($0, element) }) {
            children.append(element)
        }
    }

    private func copyProperties(from element: AXUIElement) -> [AccessibilityProperty] {
        var names: CFArray?
        let result = AXUIElementCopyAttributeNames(element, &names)
        guard result == .success, let names = names as? [String] else {
            return [AccessibilityProperty(name: "Error", value: result.readableDescription)]
        }

        return names.sorted().map { name in
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            let description = result == .success ? describe(value) : result.readableDescription
            return AccessibilityProperty(name: name, value: description)
        }
    }

    private func copyActions(from element: AXUIElement) -> [AccessibilityAction] {
        var names: CFArray?
        let result = AXUIElementCopyActionNames(element, &names)
        guard result == .success, let names = names as? [String] else { return [] }
        return names.sorted().map { AccessibilityAction(name: $0) }
    }

    private func stringAttribute(_ attribute: String, from element: AXUIElement) -> String {
        guard let value: CFTypeRef = copyAttribute(attribute, from: element) else { return "" }
        return describe(value)
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue: AXValue = copyAttribute(kAXPositionAttribute, from: element),
              let sizeValue: AXValue = copyAttribute(kAXSizeAttribute, from: element) else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private func copyAttribute<T>(_ attribute: String, from element: AXUIElement) -> T? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success else { return nil }
        return value as? T
    }

    private func describe(_ value: CFTypeRef?) -> String {
        guard let value else { return "nil" }

        if CFGetTypeID(value) == AXUIElementGetTypeID() {
            let element = value as! AXUIElement
            let role = stringAttribute(kAXRoleAttribute, from: element)
            let title = stringAttribute(kAXTitleAttribute, from: element)
            return [role, title].filter { !$0.isEmpty }.joined(separator: ", ").emptyFallback("AXUIElement")
        }

        if CFGetTypeID(value) == AXValueGetTypeID() {
            let axValue = value as! AXValue
            return describe(axValue)
        }

        if let array = value as? [Any] {
            if array.isEmpty { return "[]" }
            let preview = array.prefix(8).map { item -> String in
                if CFGetTypeID(item as CFTypeRef) == AXUIElementGetTypeID() {
                    return "AXUIElement"
                }
                return String(describing: item)
            }.joined(separator: ", ")
            return array.count > 8 ? "[\(preview), ...] (\(array.count) items)" : "[\(preview)]"
        }

        return String(describing: value)
    }

    private func describe(_ value: AXValue) -> String {
        switch AXValueGetType(value) {
        case .cgPoint:
            var point = CGPoint.zero
            AXValueGetValue(value, .cgPoint, &point)
            return "x \(Int(point.x)), y \(Int(point.y))"
        case .cgSize:
            var size = CGSize.zero
            AXValueGetValue(value, .cgSize, &size)
            return "width \(Int(size.width)), height \(Int(size.height))"
        case .cgRect:
            var rect = CGRect.zero
            AXValueGetValue(value, .cgRect, &rect)
            return "x \(Int(rect.minX)), y \(Int(rect.minY)), width \(Int(rect.width)), height \(Int(rect.height))"
        case .cfRange:
            var range = CFRange()
            AXValueGetValue(value, .cfRange, &range)
            return "location \(range.location), length \(range.length)"
        default:
            return String(describing: value)
        }
    }
}

private extension String {
    func emptyFallback(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}

private extension AXError {
    var readableDescription: String {
        switch self {
        case .success: return "Success"
        case .failure: return "General failure"
        case .illegalArgument: return "Illegal argument"
        case .invalidUIElement: return "Invalid UI element"
        case .invalidUIElementObserver: return "Invalid UI element observer"
        case .cannotComplete: return "Cannot complete request"
        case .attributeUnsupported: return "Attribute unsupported"
        case .actionUnsupported: return "Action unsupported"
        case .notificationUnsupported: return "Notification unsupported"
        case .notImplemented: return "Not implemented by target app"
        case .notificationAlreadyRegistered: return "Notification already registered"
        case .notificationNotRegistered: return "Notification not registered"
        case .apiDisabled: return "Accessibility API disabled"
        case .noValue: return "No value"
        case .parameterizedAttributeUnsupported: return "Parameterized attribute unsupported"
        case .notEnoughPrecision: return "Not enough precision"
        @unknown default: return "Unknown AX error \(rawValue)"
        }
    }
}