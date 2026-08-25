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

struct AccessibilityEventLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let notification: String
    let elementSummary: String
    let processIdentifier: pid_t?

    var timeDescription: String {
        timestamp.formatted(date: .omitted, time: .standard)
    }
}

private struct WindowVisibilityInfo {
    let windowNumber: CGWindowID
    let ownerProcessIdentifier: pid_t
    let ownerName: String
    let name: String
    let bounds: CGRect
    let layer: Int
    let alpha: Double
    let isOnScreen: Bool

    var isVisibleCandidate: Bool {
        isOnScreen && alpha > 0 && bounds.width > 0 && bounds.height > 0
    }

    var isDiagnosticOrAssistiveOverlay: Bool {
        let normalizedOwner = ownerName.lowercased()
        return ownerProcessIdentifier == ProcessInfo.processInfo.processIdentifier
            || normalizedOwner == "voiceover"
            || normalizedOwner == "notification center"
            || normalizedOwner == "a11yinteractor"
            || normalizedOwner.contains("universalaccess")
    }
}

@MainActor
final class AccessibilityNode: Identifiable, Hashable {
    let id = UUID()
    var element: AXUIElement
    let role: String
    let title: String
    let value: String
    let description: String
    let frameDescription: String
    let frame: CGRect?
    let axFrame: CGRect?
    let pathBounds: CGRect?
    let visibleTextBounds: CGRect?
    let processIdentifier: pid_t?
    let snapshotProperties: [AccessibilityProperty]
    let snapshotActions: [AccessibilityAction]
    let children: [AccessibilityNode]?

    init(
        element: AXUIElement,
        role: String,
        title: String,
        value: String,
        description: String,
        frameDescription: String,
        frame: CGRect?,
        axFrame: CGRect?,
        pathBounds: CGRect?,
        visibleTextBounds: CGRect?,
        processIdentifier: pid_t?,
        snapshotProperties: [AccessibilityProperty],
        snapshotActions: [AccessibilityAction],
        children: [AccessibilityNode]?
    ) {
        self.element = element
        self.role = role
        self.title = title
        self.value = value
        self.description = description
        self.frameDescription = frameDescription
        self.frame = frame
        self.axFrame = axFrame
        self.pathBounds = pathBounds
        self.visibleTextBounds = visibleTextBounds
        self.processIdentifier = processIdentifier
        self.snapshotProperties = snapshotProperties
        self.snapshotActions = snapshotActions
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
    var interpretation: [AccessibilityProperty] = []
    var textInspection: [AccessibilityProperty] = []
    var geometryInspection: [AccessibilityProperty] = []
    var visibilityInspection: [AccessibilityProperty] = []
    var eventLog: [AccessibilityEventLogEntry] = []
    var isMonitoringEvents = false
    var statusMessage = "Choose an app to inspect its accessibility tree."
    var accessibilityTrusted = AXIsProcessTrusted()
    var screenRecordingTrusted = CGPreflightScreenCaptureAccess()

    private let maxDepth = 80
    private let maxChildrenPerNode = 1000
    private let maxSnapshotPropertiesPerNode = 80
    private let maxSnapshotValueLength = 4000
    private let maxEventLogEntries = 300
    private let maxObservedElements = 300
    private let probeColumns = 24
    private let probeRows = 50
    private var eventObserver: AXObserver?
    private var eventObserverRunLoopSource: CFRunLoopSource?
    private var eventObservedElements: [AXUIElement] = []
    private let eventNotificationNames = [
        kAXFocusedUIElementChangedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
        kAXWindowCreatedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXValueChangedNotification as String,
        kAXTitleChangedNotification as String,
        kAXSelectedChildrenChangedNotification as String,
        kAXSelectedRowsChangedNotification as String,
        kAXSelectedColumnsChangedNotification as String,
        "AXSelectedCellsChanged",
        "AXSelectedTextChanged",
        "AXSelectedTextSelectionChanged",
        "AXRowCountChanged",
        "AXRowExpanded",
        "AXRowCollapsed",
        "AXMoved",
        "AXResized"
    ]
    private let childAttributeNames = [
        kAXChildrenAttribute,
        "AXChildrenInNavigationOrder",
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
        roots = [makeNode(from: appElement, depth: 0, ancestors: [])]
        selectedNode = roots.first
        refreshSelectionDetails()
        let appName = applications.first(where: { $0.processIdentifier == selectedApplicationID })?.name ?? "selected app"
        statusMessage = "Loaded accessibility tree for \(appName)."
    }

    func probeSelectedApplicationWindows() {
        refreshPermissions()
        guard accessibilityTrusted else {
            roots = []
            selectedNode = nil
            statusMessage = "Accessibility permission is required before A11YInteractor can probe other apps."
            return
        }
        guard let selectedApplicationID else {
            roots = []
            selectedNode = nil
            statusMessage = "No running app is selected."
            return
        }

        let appElement = AXUIElementCreateApplication(selectedApplicationID)
        let windows: [AXUIElement] = copyAttribute(kAXWindowsAttribute, from: appElement) ?? []
        let windowFrames = windows.compactMap { frame(of: $0) }

        guard !windowFrames.isEmpty else {
            roots = []
            selectedNode = nil
            statusMessage = "The selected app does not expose any window frames to probe."
            return
        }

        var probedElements: [AXUIElement] = []
        for frame in windowFrames {
            for point in probePoints(in: frame) {
                var hitElement: AXUIElement?
                let result = AXUIElementCopyElementAtPosition(appElement, Float(point.x), Float(point.y), &hitElement)
                guard result == .success, let hitElement else { continue }
                appendUnique([hitElement], to: &probedElements)
            }
        }

        roots = probedElements.map { makeNode(from: $0, depth: 0, ancestors: []) }
        selectedNode = roots.first
        refreshSelectionDetails()

        let appName = applications.first(where: { $0.processIdentifier == selectedApplicationID })?.name ?? "selected app"
        statusMessage = roots.isEmpty
            ? "Probe found no accessibility elements inside \(appName)'s window frames."
            : "Probe found \(roots.count) unique accessibility elements inside \(appName)'s window frames."
    }

    func probeFocusedElement() {
        refreshPermissions()
        guard accessibilityTrusted else {
            roots = []
            selectedNode = nil
            statusMessage = "Accessibility permission is required before A11YInteractor can inspect the focused element."
            return
        }

        loadFocusedElement(expectedProcessIdentifier: nil)
    }

    private func loadFocusedElement(expectedProcessIdentifier: pid_t?) {
        let systemElement = AXUIElementCreateSystemWide()
        guard let focusedElement: AXUIElement = copyAttribute(kAXFocusedUIElementAttribute, from: systemElement) else {
            roots = []
            selectedNode = nil
            statusMessage = "No focused accessibility element was exposed by the system."
            return
        }

        var focusedProcessIdentifier: pid_t = 0
        AXUIElementGetPid(focusedElement, &focusedProcessIdentifier)

        roots = [makeNode(from: focusedElement, depth: 0, ancestors: [])]
        selectedNode = roots.first
        refreshSelectionDetails()
        if let expectedProcessIdentifier, focusedProcessIdentifier != expectedProcessIdentifier {
            let expectedAppName = applications.first(where: { $0.processIdentifier == expectedProcessIdentifier })?.name ?? "selected app"
            let focusedAppName = applicationName(for: focusedProcessIdentifier)
            statusMessage = "Loaded focused content from \(focusedAppName) instead of \(expectedAppName)."
        } else if expectedProcessIdentifier == nil {
            statusMessage = "Loaded the current system focused accessibility element."
        } else {
            statusMessage = "Woke the selected app and loaded its focused accessibility element."
        }
    }

    func wakeAndProbeSelectedApplicationWindows() async {
        refreshPermissions()
        guard accessibilityTrusted else {
            roots = []
            selectedNode = nil
            statusMessage = "Accessibility permission is required before A11YInteractor can wake and probe other apps."
            return
        }
        guard let selectedApplicationID else {
            roots = []
            selectedNode = nil
            statusMessage = "No running app is selected."
            return
        }

        let appElement = AXUIElementCreateApplication(selectedApplicationID)
        let windows: [AXUIElement] = copyAttribute(kAXWindowsAttribute, from: appElement) ?? []
        guard let largestFrame = windows.compactMap({ frame(of: $0) }).max(by: { $0.width * $0.height < $1.width * $1.height }) else {
            roots = []
            selectedNode = nil
            statusMessage = "The selected app does not expose any window frames to wake."
            return
        }

        click(at: CGPoint(x: largestFrame.midX, y: largestFrame.midY))
        try? await Task.sleep(for: .milliseconds(700))
        probeSelectedApplicationWindows()
    }

    func wakeAndLoadFocusedElementFromSelectedApplication() async {
        refreshPermissions()
        guard accessibilityTrusted else {
            roots = []
            selectedNode = nil
            statusMessage = "Accessibility permission is required before A11YInteractor can wake and inspect other apps."
            return
        }
        guard let selectedApplicationID else {
            roots = []
            selectedNode = nil
            statusMessage = "No running app is selected."
            return
        }

        let appElement = AXUIElementCreateApplication(selectedApplicationID)
        let windows: [AXUIElement] = copyAttribute(kAXWindowsAttribute, from: appElement) ?? []
        guard let largestFrame = windows.compactMap({ frame(of: $0) }).max(by: { $0.width * $0.height < $1.width * $1.height }) else {
            roots = []
            selectedNode = nil
            statusMessage = "The selected app does not expose any window frames to wake."
            return
        }

        activateApplication(with: selectedApplicationID)
        try? await Task.sleep(for: .milliseconds(300))
        click(at: CGPoint(x: largestFrame.midX, y: largestFrame.midY))
        try? await Task.sleep(for: .milliseconds(700))
        loadFocusedElement(expectedProcessIdentifier: selectedApplicationID)
    }

    func wakeSelectedNodeAndLoadFocusedElement() async {
        refreshPermissions()
        guard accessibilityTrusted else {
            roots = []
            selectedNode = nil
            statusMessage = "Accessibility permission is required before A11YInteractor can wake and inspect the selected node."
            return
        }
        guard let selectedApplicationID else {
            statusMessage = "No running app is selected."
            return
        }
        guard let selectedNode else {
            statusMessage = "No accessibility node is selected."
            return
        }
        guard let frame = frame(of: selectedNode.element) else {
            statusMessage = "The selected node does not expose a usable screen frame to wake."
            return
        }

        activateApplication(with: selectedApplicationID)
        try? await Task.sleep(for: .milliseconds(300))
        click(at: CGPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(700))
        loadFocusedElement(expectedProcessIdentifier: selectedApplicationID)
    }

    func select(_ node: AccessibilityNode) {
        selectedNode = node
        refreshSelectionDetails()
    }

    func refreshSelectionDetails() {
        guard let selectedNode else {
            properties = []
            actions = []
            interpretation = []
            textInspection = []
            geometryInspection = []
            visibilityInspection = []
            return
        }
        refreshStaleElementIfPossible(selectedNode)
        let selectedElementIsInvalid = isInvalidElement(selectedNode.element)
        interpretation = interpretationProperties(for: selectedNode, liveElementIsValid: !selectedElementIsInvalid)
        textInspection = textInspectionProperties(for: selectedNode)
        geometryInspection = geometryInspectionProperties(for: selectedNode)
        visibilityInspection = visibilityInspectionProperties(for: selectedNode)

        guard !selectedElementIsInvalid else {
            properties = cachedProperties(for: selectedNode, error: .invalidUIElement)
            actions = selectedNode.snapshotActions
            statusMessage = "The selected accessibility element is no longer valid; showing the cached tree snapshot."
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
        click(at: point)
        statusMessage = "Clicked selected node at x \(Int(point.x)), y \(Int(point.y))."
    }

    func copySelectedNodeDiagnosticsToClipboard() {
        guard let selectedNode else {
            statusMessage = "No accessibility node is selected."
            return
        }

        let diagnostics = diagnosticsDescription(for: selectedNode)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnostics, forType: .string)
        statusMessage = "Copied selected node diagnostics to the clipboard."
    }

    func startMonitoringSelectedApplicationEvents() {
        refreshPermissions()
        guard accessibilityTrusted else {
            statusMessage = "Accessibility permission is required before A11YInteractor can monitor app events."
            return
        }
        guard let selectedApplicationID else {
            statusMessage = "No running app is selected."
            return
        }

        stopMonitoringEvents()

        var observer: AXObserver?
        let createResult = AXObserverCreate(selectedApplicationID, accessibilityEventObserverCallback, &observer)
        guard createResult == .success, let observer else {
            statusMessage = "Could not create event monitor: \(createResult.readableDescription)."
            return
        }

        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        eventObserver = observer
        eventObserverRunLoopSource = source
        isMonitoringEvents = true

        let appElement = AXUIElementCreateApplication(selectedApplicationID)
        eventObservedElements = observedElementsForEventMonitoring(appElement: appElement)
        let registeredCount = registerEventNotifications(observer: observer, elements: eventObservedElements)
        appendEventLogEntry(
            notification: "A11YInteractorEventMonitoringStarted",
            element: appElement,
            fallbackSummary: "Registered \(registeredCount) notification observer(s) on \(eventObservedElements.count) element(s)."
        )
        statusMessage = "Monitoring accessibility events for \(applicationName(for: selectedApplicationID))."
    }

    func stopMonitoringEvents() {
        if let source = eventObserverRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        eventObserver = nil
        eventObserverRunLoopSource = nil
        eventObservedElements = []
        isMonitoringEvents = false
    }

    func clearEventLog() {
        eventLog = []
        statusMessage = "Cleared event log."
    }

    private func makeNode(from element: AXUIElement, depth: Int, ancestors: [AXUIElement]) -> AccessibilityNode {
        let role = stringAttribute(kAXRoleAttribute, from: element)
        let title = stringAttribute(kAXTitleAttribute, from: element)
        let value = stringAttribute(kAXValueAttribute, from: element)
        let description = stringAttribute(kAXDescriptionAttribute, from: element)
        let frame = frame(of: element)
        let frameDescription = frame.map { "x \(Int($0.minX)), y \(Int($0.minY)), width \(Int($0.width)), height \(Int($0.height))" } ?? ""
        let axFrame = rectAttribute("AXFrame", from: element)
        let pathBounds = pathBoundsAttribute("AXPath", from: element)
        let visibleTextBounds = visibleTextBounds(from: element)
        let processIdentifier = axProcessIdentifier(of: element)
        let snapshotProperties = copySnapshotProperties(from: element)
        let snapshotActions = copyActions(from: element)
        let nextAncestors = ancestors + [element]
        let children = depth < maxDepth
            ? childElements(of: element)
                .filter { child in !nextAncestors.contains(where: { CFEqual($0, child) }) }
                .prefix(maxChildrenPerNode)
                .map { makeNode(from: $0, depth: depth + 1, ancestors: nextAncestors) }
            : []

        return AccessibilityNode(
            element: element,
            role: role,
            title: title,
            value: value,
            description: description,
            frameDescription: frameDescription,
            frame: frame,
            axFrame: axFrame,
            pathBounds: pathBounds,
            visibleTextBounds: visibleTextBounds,
            processIdentifier: processIdentifier,
            snapshotProperties: snapshotProperties,
            snapshotActions: snapshotActions,
            children: children.isEmpty ? nil : Array(children)
        )
    }

    private func childElements(of element: AXUIElement) -> [AXUIElement] {
        var children: [AXUIElement] = []
        for attribute in childAttributeNames {
            guard let elements: [AXUIElement] = copyAttribute(attribute, from: element) else { continue }
            appendUnique(elements, to: &children)
        }
        return children
    }

    private func appendUnique(_ elements: [AXUIElement], to children: inout [AXUIElement]) {
        for element in elements where !isInvalidElement(element) && !children.contains(where: { CFEqual($0, element) }) {
            children.append(element)
        }
    }

    private func observedElementsForEventMonitoring(appElement: AXUIElement) -> [AXUIElement] {
        var elements: [AXUIElement] = [appElement]
        for root in roots {
            appendObservedElements(from: root, to: &elements)
            if elements.count >= maxObservedElements { break }
        }
        return Array(elements.prefix(maxObservedElements))
    }

    private func appendObservedElements(from node: AccessibilityNode, to elements: inout [AXUIElement]) {
        guard elements.count < maxObservedElements else { return }
        appendUnique([node.element], to: &elements)
        guard let children = node.children else { return }
        for child in children {
            appendObservedElements(from: child, to: &elements)
            if elements.count >= maxObservedElements { break }
        }
    }

    private func registerEventNotifications(observer: AXObserver, elements: [AXUIElement]) -> Int {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var registeredCount = 0
        for element in elements {
            for notification in eventNotificationNames {
                let result = AXObserverAddNotification(observer, element, notification as CFString, refcon)
                if result == .success {
                    registeredCount += 1
                }
            }
        }
        return registeredCount
    }

    fileprivate func handleObservedEvent(element: AXUIElement, notification: String) {
        appendEventLogEntry(notification: notification, element: element, fallbackSummary: nil)
    }

    private func appendEventLogEntry(notification: String, element: AXUIElement, fallbackSummary: String?) {
        let summary = fallbackSummary ?? eventElementSummary(element)
        let entry = AccessibilityEventLogEntry(
            timestamp: Date(),
            notification: notification,
            elementSummary: summary,
            processIdentifier: axProcessIdentifier(of: element)
        )

        eventLog.insert(entry, at: 0)
        if eventLog.count > maxEventLogEntries {
            eventLog.removeLast(eventLog.count - maxEventLogEntries)
        }
    }

    private func eventElementSummary(_ element: AXUIElement) -> String {
        let role = attributeResultDescription(kAXRoleAttribute, from: element)
        let title = attributeResultDescription(kAXTitleAttribute, from: element)
        let value = attributeResultDescription(kAXValueAttribute, from: element).limited(to: 180)
        let frame = frame(of: element).map(frameDescription) ?? "<none>"
        return "role=\(role), title=\(title), value=\(value), frame=\(frame)"
    }

    private func diagnosticsDescription(for node: AccessibilityNode) -> String {
        var lines: [String] = []
        lines.append("A11YInteractor Selected Node Diagnostics")
        lines.append("Generated: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("")
        lines.append("Cached Node")
        lines.append("  Summary: \(node.summary)")
        lines.append("  Role: \(node.role.emptyFallback("<empty>"))")
        lines.append("  Title: \(node.title.emptyFallback("<empty>"))")
        lines.append("  Value: \(node.value.emptyFallback("<empty>"))")
        lines.append("  Description: \(node.description.emptyFallback("<empty>"))")
        lines.append("  Frame: \(node.frameDescription.emptyFallback("<none>"))")
        lines.append("  Cached PID: \(node.processIdentifier.map(String.init) ?? "<unknown>")")
        lines.append("  Current PID: \(axProcessIdentifier(of: node.element).map(String.init) ?? "<unknown>")")
        lines.append("")
        lines.append("Current Element")
        lines.append("  Validity check: \(elementValidityDescription(node.element))")
        appendAttributeDiagnostics(for: node.element, to: &lines)
        appendActionDiagnostics(for: node.element, to: &lines)
        appendParameterizedAttributeDiagnostics(for: node.element, to: &lines)
        appendChildSourceDiagnostics(for: node.element, to: &lines)
        appendInterpretationDiagnostics(for: node, to: &lines)
        appendGeometryDiagnostics(for: node, to: &lines)
        appendVisibilityDiagnostics(for: node, to: &lines)
        appendSnapshotDiagnostics(for: node, to: &lines)
        appendCachedChildDiagnostics(for: node, to: &lines)

        if let refreshedElement = refreshedElementForDiagnostics(from: node) {
            lines.append("")
            lines.append("Element At Cached Frame Center")
            lines.append("  Validity check: \(elementValidityDescription(refreshedElement))")
            lines.append("  Role: \(attributeResultDescription(kAXRoleAttribute, from: refreshedElement))")
            lines.append("  Title: \(attributeResultDescription(kAXTitleAttribute, from: refreshedElement))")
            lines.append("  Value: \(attributeResultDescription(kAXValueAttribute, from: refreshedElement))")
            lines.append("  Description: \(attributeResultDescription(kAXDescriptionAttribute, from: refreshedElement))")
            lines.append("  PID: \(axProcessIdentifier(of: refreshedElement).map(String.init) ?? "<unknown>")")
            appendChildSourceDiagnostics(for: refreshedElement, to: &lines)
        }

        return lines.joined(separator: "\n")
    }

    private func appendAttributeDiagnostics(for element: AXUIElement, to lines: inout [String]) {
        var names: CFArray?
        let namesResult = AXUIElementCopyAttributeNames(element, &names)
        lines.append("")
        lines.append("Attributes")
        lines.append("  AXUIElementCopyAttributeNames: \(namesResult.readableDescription)")

        guard namesResult == .success, let names = names as? [String] else {
            return
        }

        for name in names.sorted() {
            lines.append("  \(name): \(attributeResultDescription(name, from: element))")
        }
    }

    private func appendActionDiagnostics(for element: AXUIElement, to lines: inout [String]) {
        var names: CFArray?
        let result = AXUIElementCopyActionNames(element, &names)
        lines.append("")
        lines.append("Actions")
        lines.append("  AXUIElementCopyActionNames: \(result.readableDescription)")
        guard result == .success, let names = names as? [String] else { return }
        for name in names.sorted() {
            lines.append("  \(name)")
        }
    }

    private func appendParameterizedAttributeDiagnostics(for element: AXUIElement, to lines: inout [String]) {
        var names: CFArray?
        let result = AXUIElementCopyParameterizedAttributeNames(element, &names)
        lines.append("")
        lines.append("Parameterized Attributes")
        lines.append("  AXUIElementCopyParameterizedAttributeNames: \(result.readableDescription)")
        guard result == .success, let names = names as? [String] else { return }
        for name in names.sorted() {
            lines.append("  \(name)")
        }
    }

    private func appendChildSourceDiagnostics(for element: AXUIElement, to lines: inout [String]) {
        lines.append("")
        lines.append("Child Sources")
        for attribute in childAttributeNames {
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            let countDescription = (value as? [Any]).map { "\($0.count) item(s)" } ?? describe(value)
            lines.append("  \(attribute): \(result.readableDescription), \(countDescription)")

            guard result == .success, let children = value as? [AXUIElement] else { continue }
            for (index, child) in children.prefix(20).enumerated() {
                lines.append("    [\(index)] \(compactElementDescription(child))")
            }
            if children.count > 20 {
                lines.append("    ... \(children.count - 20) more")
            }
        }
    }

    private func appendCachedChildDiagnostics(for node: AccessibilityNode, to lines: inout [String]) {
        lines.append("")
        lines.append("Cached Child Nodes")
        guard let children = node.children, !children.isEmpty else {
            lines.append("  <none>")
            return
        }

        for (index, child) in children.prefix(40).enumerated() {
            lines.append("  [\(index)] \(child.summary)")
            lines.append("      role=\(child.role.emptyFallback("<empty>")), frame=\(child.frameDescription.emptyFallback("<none>")), validity=\(elementValidityDescription(child.element))")
        }
        if children.count > 40 {
            lines.append("  ... \(children.count - 40) more")
        }
    }

    private func appendSnapshotDiagnostics(for node: AccessibilityNode, to lines: inout [String]) {
        lines.append("")
        lines.append("Snapshot Attributes")
        if node.snapshotProperties.isEmpty {
            lines.append("  <none>")
        } else {
            for property in node.snapshotProperties {
                lines.append("  \(property.name): \(property.value)")
            }
        }

        lines.append("")
        lines.append("Snapshot Actions")
        if node.snapshotActions.isEmpty {
            lines.append("  <none>")
        } else {
            for action in node.snapshotActions {
                lines.append("  \(action.name)")
            }
        }
    }

    private func appendInterpretationDiagnostics(for node: AccessibilityNode, to lines: inout [String]) {
        lines.append("")
        lines.append("Screen Reader Interpretation")
        let liveElementIsValid = !isInvalidElement(node.element)
        for property in interpretationProperties(for: node, liveElementIsValid: liveElementIsValid) {
            lines.append("  \(property.name): \(property.value)")
        }

        let textProperties = textInspectionProperties(for: node)
        guard !textProperties.isEmpty else { return }
        lines.append("")
        lines.append("Text Inspection")
        for property in textProperties {
            lines.append("  \(property.name): \(property.value)")
        }
    }

    private func appendGeometryDiagnostics(for node: AccessibilityNode, to lines: inout [String]) {
        lines.append("")
        lines.append("Geometry Inspection")
        for property in geometryInspectionProperties(for: node) {
            lines.append("  \(property.name): \(property.value)")
        }
    }

    private func appendVisibilityDiagnostics(for node: AccessibilityNode, to lines: inout [String]) {
        lines.append("")
        lines.append("Visibility Inspection")
        for property in visibilityInspectionProperties(for: node) {
            lines.append("  \(property.name): \(property.value)")
        }
    }

    private func interpretationProperties(for node: AccessibilityNode, liveElementIsValid: Bool) -> [AccessibilityProperty] {
        var result: [AccessibilityProperty] = []
        let role = node.role.emptyFallback(snapshotValue(kAXRoleAttribute, for: node) ?? "")
        let childCount = node.children?.count ?? 0
        let invalidChildCount = node.children?.filter { isInvalidElement($0.element) }.count ?? 0
        let hasTextValue = !(snapshotValue(kAXValueAttribute, for: node) ?? node.value).isEmpty
        let hasTextRanges = snapshotValue(kAXNumberOfCharactersAttribute, for: node) != nil
            || snapshotValue(kAXVisibleCharacterRangeAttribute, for: node) != nil
            || snapshotValue(kAXSelectedTextRangeAttribute, for: node) != nil

        result.append(
            AccessibilityProperty(
                name: "Element Lifetime",
                value: liveElementIsValid
                    ? "Live AXUIElement is currently valid."
                    : "Live AXUIElement is invalid now; use the captured snapshot and re-query from an ancestor for live interaction."
            )
        )

        if isTextRole(role) || hasTextRanges || hasTextValue {
            result.append(
                AccessibilityProperty(
                    name: "Best Content Source",
                    value: "Use text attributes on this container, especially AXValue, AXNumberOfCharacters, AXVisibleCharacterRange, AXSelectedTextRange, and text parameterized attributes when available."
                )
            )
        }

        if childCount > 0 {
            let reliability = invalidChildCount == 0
                ? "Cached children are still live."
                : "\(invalidChildCount) of \(childCount) cached children are invalid; treat these descendants as transient layout/text fragments, not durable controls."
            result.append(AccessibilityProperty(name: "Child Reliability", value: reliability))
        }

        if let frame = node.frame, !isUsableFrame(frame) {
            result.append(
                AccessibilityProperty(
                    name: "Geometry",
                    value: node.bestAvailableFrame != nil
                        ? "AXPosition/AXSize produce a zero-size frame, but alternate geometry is available. Prefer Geometry Inspection over click-center recovery from AXPosition/AXSize."
                        : "AXPosition/AXSize produce a zero-size frame and no alternate usable bounds were found. Use a stable ancestor for spatial interaction."
                )
            )
        }

        if snapshotValue(kAXSharedTextUIElementsAttribute, for: node) != nil {
            result.append(
                AccessibilityProperty(
                    name: "Shared Text",
                    value: "AXSharedTextUIElements is present. A screen reader should consider the shared text container/range model instead of relying only on child nodes."
                )
            )
        }

        result.append(
            AccessibilityProperty(
                name: "Recommended Inspector Strategy",
                value: "Keep this node visible as a snapshot, surface its text model, and use parent or ancestor re-querying for live follow-up."
            )
        )

        return result
    }

    private func geometryInspectionProperties(for node: AccessibilityNode) -> [AccessibilityProperty] {
        var result: [AccessibilityProperty] = []
        let positionSizeStatus = node.frame.map { frameDescription($0) } ?? "<none>"
        result.append(
            AccessibilityProperty(
                name: "AXPosition + AXSize",
                value: node.frame.map(isUsableFrame) == true ? "\(positionSizeStatus) (usable)" : "\(positionSizeStatus) (not usable for hit-testing)"
            )
        )

        if let axFrame = node.axFrame {
            result.append(
                AccessibilityProperty(
                    name: "AXFrame",
                    value: isUsableFrame(axFrame) ? "\(frameDescription(axFrame)) (usable)" : "\(frameDescription(axFrame)) (not usable)"
                )
            )
        }

        if let pathBounds = node.pathBounds {
            result.append(
                AccessibilityProperty(
                    name: "AXPath Bounds",
                    value: isUsableFrame(pathBounds) ? "\(frameDescription(pathBounds)) (usable approximation)" : "\(frameDescription(pathBounds)) (not usable)"
                )
            )
        }

        if let visibleTextBounds = node.visibleTextBounds {
            result.append(
                AccessibilityProperty(
                    name: "Visible Text Bounds",
                    value: isUsableFrame(visibleTextBounds) ? "\(frameDescription(visibleTextBounds)) (usable text-range bounds)" : "\(frameDescription(visibleTextBounds)) (not usable)"
                )
            )
        }

        result.append(
            AccessibilityProperty(
                name: "Best Available Bounds",
                value: node.bestAvailableFrame.map(frameDescription) ?? "<none>"
            )
        )

        result.append(
            AccessibilityProperty(
                name: "Screen Reader Note",
                value: "For spatial navigation, prefer AXFrame or text range bounds when AXPosition/AXSize are zero. If all child geometry is unreliable, anchor on a stable ancestor and use text offsets/ranges for reading."
            )
        )

        return result
    }

    private func visibilityInspectionProperties(for node: AccessibilityNode) -> [AccessibilityProperty] {
        var result: [AccessibilityProperty] = []
        let application = (node.processIdentifier ?? selectedApplicationID).flatMap(NSRunningApplication.init(processIdentifier:))
        let appElement = (node.processIdentifier ?? selectedApplicationID).map(AXUIElementCreateApplication)
        let appHidden = application?.isHidden
        let axHidden = appElement.map { attributeResultDescription(kAXHiddenAttribute, from: $0) } ?? "<unknown>"
        let axFrontmost = appElement.map { attributeResultDescription(kAXFrontmostAttribute, from: $0) } ?? "<unknown>"

        result.append(AccessibilityProperty(name: "App Hidden", value: appHidden.map { $0 ? "true" : "false" } ?? "<unknown>"))
        result.append(AccessibilityProperty(name: "AXHidden", value: axHidden))
        result.append(AccessibilityProperty(name: "AXFrontmost", value: axFrontmost))

        if let selectedApplicationID {
            let selectedAppElement = AXUIElementCreateApplication(selectedApplicationID)
            result.append(AccessibilityProperty(name: "Selected App AXFocusedWindow", value: attributeResultDescription(kAXFocusedWindowAttribute, from: selectedAppElement)))
            result.append(AccessibilityProperty(name: "Selected App AXMainWindow", value: attributeResultDescription(kAXMainWindowAttribute, from: selectedAppElement)))
        }

        guard let nodeBounds = node.bestAvailableFrame else {
            result.append(AccessibilityProperty(name: "Node Visibility Estimate", value: "No usable bounds are available for the selected node. Use Geometry Inspection or a stable ancestor before estimating screen visibility."))
            return result
        }

        result.append(AccessibilityProperty(name: "Node Bounds Used", value: frameDescription(nodeBounds)))

        let windows = visibleWindowInfos()
        let candidateWindows = windows.filter { window in
            window.ownerProcessIdentifier == (node.processIdentifier ?? selectedApplicationID ?? 0)
                && window.bounds.intersects(nodeBounds)
        }

        guard let owningWindow = candidateWindows.max(by: { intersectionArea($0.bounds, nodeBounds) < intersectionArea($1.bounds, nodeBounds) }) else {
            result.append(AccessibilityProperty(name: "Owning Window Estimate", value: "No on-screen CoreGraphics window from the selected node's PID intersects the selected bounds. The app may be hidden/minimized, the coordinate spaces may disagree, or the node bounds may be stale."))
            return result
        }

        result.append(AccessibilityProperty(name: "Owning Window Estimate", value: windowDescription(owningWindow)))
        result.append(AccessibilityProperty(name: "Owning Window On Screen", value: owningWindow.isOnScreen ? "true" : "false"))

        let windowsAbove = windows.prefix { $0.windowNumber != owningWindow.windowNumber }
        let coveringWindows = windowsAbove.filter { window in
            window.isVisibleCandidate
                && window.bounds.intersects(nodeBounds)
                && window.alpha >= 0.95
        }
        let diagnosticOverlayWindows = coveringWindows.filter(\.isDiagnosticOrAssistiveOverlay)
        let countedCoveringWindows = coveringWindows.filter { !$0.isDiagnosticOrAssistiveOverlay }
        let coveredArea = countedCoveringWindows.reduce(CGFloat.zero) { partialResult, window in
            partialResult + intersectionArea(window.bounds, nodeBounds)
        }
        let overlayCoveredArea = diagnosticOverlayWindows.reduce(CGFloat.zero) { partialResult, window in
            partialResult + intersectionArea(window.bounds, nodeBounds)
        }
        let nodeArea = max(nodeBounds.width * nodeBounds.height, 1)
        let approximateCoverage = min(1, coveredArea / nodeArea)
        let approximateOverlayCoverage = min(1, overlayCoveredArea / nodeArea)

        result.append(AccessibilityProperty(name: "Covered By Higher Windows", value: countedCoveringWindows.isEmpty ? "none detected" : "\(countedCoveringWindows.count) window(s), approximately \(Int(approximateCoverage * 100))% of bounds"))
        for window in countedCoveringWindows.prefix(8) {
            result.append(AccessibilityProperty(name: "Covering Window", value: windowDescription(window)))
        }
        if countedCoveringWindows.count > 8 {
            result.append(AccessibilityProperty(name: "Covering Window List", value: "... \(countedCoveringWindows.count - 8) more"))
        }

        result.append(AccessibilityProperty(name: "Assistive/System Overlays Above", value: diagnosticOverlayWindows.isEmpty ? "none detected" : "\(diagnosticOverlayWindows.count) window(s), approximately \(Int(approximateOverlayCoverage * 100))% of bounds"))
        for window in diagnosticOverlayWindows.prefix(8) {
            result.append(AccessibilityProperty(name: "Overlay Window", value: windowDescription(window)))
        }
        if diagnosticOverlayWindows.count > 8 {
            result.append(AccessibilityProperty(name: "Overlay Window List", value: "... \(diagnosticOverlayWindows.count - 8) more"))
        }

        let estimate: String
        if appHidden == true || axHidden == "1" {
            estimate = "Probably not visible: app is hidden."
        } else if !owningWindow.isOnScreen {
            estimate = "Probably not visible: owning window is not on screen."
        } else if approximateCoverage >= 0.95 {
            estimate = "Probably covered: higher opaque windows cover most of the selected bounds."
        } else if approximateCoverage > 0 {
            estimate = "Partially visible: higher opaque windows overlap the selected bounds."
        } else if approximateOverlayCoverage > 0 {
            estimate = "Probably visible to the user app model; only assistive or system diagnostic overlays were detected above it."
        } else {
            estimate = "Probably visible within its owning window; this does not prove pixels are unobscured by in-window drawing layers."
        }
        result.append(AccessibilityProperty(name: "Visibility Estimate", value: estimate))
        result.append(AccessibilityProperty(name: "Limitations", value: "AX does not expose compositor-level occlusion. CoreGraphics estimates window overlap, but in-window overlays, transparency, clipping, Spaces, Stage Manager, and screen-capture privacy can still affect actual pixels."))

        return result
    }

    private func textInspectionProperties(for node: AccessibilityNode) -> [AccessibilityProperty] {
        let textAttributeNames = [
            kAXValueAttribute,
            kAXNumberOfCharactersAttribute,
            kAXVisibleCharacterRangeAttribute,
            kAXSelectedTextAttribute,
            kAXSelectedTextRangeAttribute,
            kAXSelectedTextRangesAttribute,
            kAXInsertionPointLineNumberAttribute,
            kAXSharedCharacterRangeAttribute,
            kAXSharedTextUIElementsAttribute,
            "AXTextInputMarkedRange",
            "AXTextualContext"
        ]

        let properties = textAttributeNames.compactMap { name -> AccessibilityProperty? in
            guard let value = snapshotValue(name, for: node) else { return nil }
            return AccessibilityProperty(name: name, value: value)
        }

        guard !properties.isEmpty || isTextRole(node.role) else { return [] }
        return properties
    }

    private func visibleWindowInfos() -> [WindowVisibilityInfo] {
        guard let rawWindows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        return rawWindows.compactMap { dictionary in
            guard let windowNumber = dictionary[kCGWindowNumber as String] as? UInt32,
                  let ownerProcessIdentifier = dictionary[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDictionary = dictionary[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) else {
                return nil
            }

            let ownerName = dictionary[kCGWindowOwnerName as String] as? String ?? "process \(ownerProcessIdentifier)"
            let name = dictionary[kCGWindowName as String] as? String ?? "<untitled>"
            let layer = dictionary[kCGWindowLayer as String] as? Int ?? 0
            let alpha = dictionary[kCGWindowAlpha as String] as? Double ?? 1
            let isOnScreen = (dictionary[kCGWindowIsOnscreen as String] as? Bool) ?? true

            return WindowVisibilityInfo(
                windowNumber: windowNumber,
                ownerProcessIdentifier: ownerProcessIdentifier,
                ownerName: ownerName,
                name: name,
                bounds: bounds,
                layer: layer,
                alpha: alpha,
                isOnScreen: isOnScreen
            )
        }
    }

    private func windowDescription(_ window: WindowVisibilityInfo) -> String {
        let category = window.isDiagnosticOrAssistiveOverlay ? ", category assistive/system overlay" : ""
        return "window \(window.windowNumber), pid \(window.ownerProcessIdentifier), app \(window.ownerName), name \(window.name), layer \(window.layer), alpha \(window.alpha), bounds \(frameDescription(window.bounds))\(category)"
    }

    private func intersectionArea(_ first: CGRect, _ second: CGRect) -> CGFloat {
        let intersection = first.intersection(second)
        guard !intersection.isNull else { return 0 }
        return max(0, intersection.width) * max(0, intersection.height)
    }

    private func snapshotValue(_ name: String, for node: AccessibilityNode) -> String? {
        node.snapshotProperties.first { $0.name == name }?.value
    }

    private func isTextRole(_ role: String) -> Bool {
        [
            kAXTextAreaRole,
            kAXTextFieldRole,
            kAXStaticTextRole
        ].contains(role)
    }

    private func attributeResultDescription(_ attribute: String, from element: AXUIElement) -> String {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return result == .success ? describe(value) : result.readableDescription
    }

    private func compactElementDescription(_ element: AXUIElement) -> String {
        let role = attributeResultDescription(kAXRoleAttribute, from: element)
        let title = attributeResultDescription(kAXTitleAttribute, from: element)
        let description = attributeResultDescription(kAXDescriptionAttribute, from: element)
        let frame = frame(of: element).map { "x \(Int($0.minX)), y \(Int($0.minY)), width \(Int($0.width)), height \(Int($0.height))" } ?? "<none>"
        return "role=\(role), title=\(title), description=\(description), frame=\(frame), validity=\(elementValidityDescription(element))"
    }

    private func elementValidityDescription(_ element: AXUIElement) -> String {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        return result == .success ? "Valid" : result.readableDescription
    }

    private func refreshedElementForDiagnostics(from node: AccessibilityNode) -> AXUIElement? {
        guard let frame = node.frame,
              isUsableFrame(frame),
              let processIdentifier = node.processIdentifier ?? selectedApplicationID else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(processIdentifier)
        var hitElement: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(appElement, Float(frame.midX), Float(frame.midY), &hitElement)
        guard result == .success else { return nil }
        return hitElement
    }

    private func refreshStaleElementIfPossible(_ node: AccessibilityNode) {
        guard isInvalidElement(node.element),
              let frame = node.frame,
              isUsableFrame(frame),
              let processIdentifier = node.processIdentifier ?? selectedApplicationID else {
            return
        }

        let appElement = AXUIElementCreateApplication(processIdentifier)
        var hitElement: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(appElement, Float(frame.midX), Float(frame.midY), &hitElement)
        guard result == .success,
              let hitElement,
              !isInvalidElement(hitElement),
              rolesMatch(node.role, hitElement) else {
            return
        }

        node.element = hitElement
        statusMessage = "Refreshed a stale accessibility element from its screen position."
    }

    private func rolesMatch(_ expectedRole: String, _ element: AXUIElement) -> Bool {
        expectedRole.isEmpty || stringAttribute(kAXRoleAttribute, from: element) == expectedRole
    }

    private func isInvalidElement(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        return result == .invalidUIElement || result == .illegalArgument
    }

    private func isUsableFrame(_ frame: CGRect) -> Bool {
        frame.width > 0 && frame.height > 0 && frame.isNull == false && frame.isInfinite == false
    }

    private func probePoints(in frame: CGRect) -> [CGPoint] {
        guard frame.width > 0, frame.height > 0 else { return [] }

        let insetFrame = frame.insetBy(dx: min(8, frame.width / 4), dy: min(8, frame.height / 4))
        let usableFrame = insetFrame.isNull || insetFrame.isEmpty ? frame : insetFrame
        let columnCount = max(1, probeColumns)
        let rowCount = max(1, probeRows)

        var points: [CGPoint] = [
            CGPoint(x: usableFrame.midX, y: usableFrame.midY)
        ]

        for row in 0..<rowCount {
            let yRatio = rowCount == 1 ? 0.5 : CGFloat(row) / CGFloat(rowCount - 1)
            for column in 0..<columnCount {
                let xRatio = columnCount == 1 ? 0.5 : CGFloat(column) / CGFloat(columnCount - 1)
                points.append(
                    CGPoint(
                        x: usableFrame.minX + usableFrame.width * xRatio,
                        y: usableFrame.minY + usableFrame.height * yRatio
                    )
                )
            }
        }

        return points
    }

    private func click(at point: CGPoint) {
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func activateApplication(with processIdentifier: pid_t) {
        guard let application = NSRunningApplication(processIdentifier: processIdentifier) else { return }
        application.activate(options: [.activateAllWindows])
    }

    private func applicationName(for processIdentifier: pid_t) -> String {
        if let knownApplication = applications.first(where: { $0.processIdentifier == processIdentifier }) {
            return knownApplication.name
        }
        if let runningApplication = NSRunningApplication(processIdentifier: processIdentifier) {
            return runningApplication.localizedName ?? runningApplication.bundleIdentifier ?? "process \(processIdentifier)"
        }
        return "process \(processIdentifier)"
    }

    private func axProcessIdentifier(of element: AXUIElement) -> pid_t? {
        var processIdentifier: pid_t = 0
        let result = AXUIElementGetPid(element, &processIdentifier)
        return result == .success ? processIdentifier : nil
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

    private func copySnapshotProperties(from element: AXUIElement) -> [AccessibilityProperty] {
        var names: CFArray?
        let result = AXUIElementCopyAttributeNames(element, &names)
        guard result == .success, let names = names as? [String] else {
            return [AccessibilityProperty(name: "Snapshot Error", value: result.readableDescription)]
        }

        var properties = names.sorted().prefix(maxSnapshotPropertiesPerNode).map { name in
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            let description = result == .success ? describe(value).limited(to: maxSnapshotValueLength) : result.readableDescription
            return AccessibilityProperty(name: name, value: description)
        }

        if names.count > maxSnapshotPropertiesPerNode {
            properties.append(
                AccessibilityProperty(
                    name: "Snapshot Truncated",
                    value: "Captured \(maxSnapshotPropertiesPerNode) of \(names.count) attributes."
                )
            )
        }

        return properties
    }

    private func cachedProperties(for node: AccessibilityNode, error: AXError) -> [AccessibilityProperty] {
        let snapshotNote = [
            AccessibilityProperty(name: "Error", value: error.readableDescription),
            AccessibilityProperty(name: "Snapshot Note", value: "The live AXUIElement became invalid after the tree was loaded. These values were captured while building the tree."),
            AccessibilityProperty(name: kAXRoleAttribute, value: node.role.emptyFallback("<empty>")),
            AccessibilityProperty(name: kAXTitleAttribute, value: node.title.emptyFallback("<empty>")),
            AccessibilityProperty(name: kAXValueAttribute, value: node.value.emptyFallback("<empty>")),
            AccessibilityProperty(name: kAXDescriptionAttribute, value: node.description.emptyFallback("<empty>")),
            AccessibilityProperty(name: "Cached Frame", value: node.frameDescription.emptyFallback("<none>")),
            AccessibilityProperty(name: "Cached PID", value: node.processIdentifier.map(String.init) ?? "<unknown>"),
            AccessibilityProperty(name: "Cached Child Count", value: String(node.children?.count ?? 0))
        ]

        return snapshotNote + node.snapshotProperties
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

    private func rectAttribute(_ attribute: String, from element: AXUIElement) -> CGRect? {
        guard let value: AXValue = copyAttribute(attribute, from: element),
              AXValueGetType(value) == .cgRect else {
            return nil
        }

        var rect = CGRect.zero
        guard AXValueGetValue(value, .cgRect, &rect) else { return nil }
        return rect
    }

    private func pathBoundsAttribute(_ attribute: String, from element: AXUIElement) -> CGRect? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success,
              let value,
              CFGetTypeID(value) == CGPath.typeID else {
            return nil
        }

        let path = value as! CGPath
        let bounds = path.boundingBoxOfPath
        return bounds.isNull || bounds.isEmpty ? path.boundingBox : bounds
    }

    private func visibleTextBounds(from element: AXUIElement) -> CGRect? {
        guard let visibleRange = rangeAttribute(kAXVisibleCharacterRangeAttribute, from: element),
              visibleRange.length > 0 else {
            return nil
        }

        return bounds(for: visibleRange, from: element)
    }

    private func rangeAttribute(_ attribute: String, from element: AXUIElement) -> CFRange? {
        guard let value: AXValue = copyAttribute(attribute, from: element),
              AXValueGetType(value) == .cfRange else {
            return nil
        }

        var range = CFRange()
        guard AXValueGetValue(value, .cfRange, &range) else { return nil }
        return range
    }

    private func bounds(for range: CFRange, from element: AXUIElement) -> CGRect? {
        var range = range
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }

        var value: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXBoundsForRange" as CFString,
            rangeValue,
            &value
        )
        guard result == .success,
              let boundsValue = value,
              CFGetTypeID(boundsValue) == AXValueGetTypeID() else {
            return nil
        }

        let axValue = boundsValue as! AXValue
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect) else { return nil }
        return rect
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

        if CFGetTypeID(value) == CGPath.typeID {
            let path = value as! CGPath
            let bounds = path.boundingBoxOfPath
            let usableBounds = bounds.isNull || bounds.isEmpty ? path.boundingBox : bounds
            return "Path bounds \(frameDescription(usableBounds))"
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

    private func frameDescription(_ frame: CGRect) -> String {
        "x \(Int(frame.minX)), y \(Int(frame.minY)), width \(Int(frame.width)), height \(Int(frame.height))"
    }
}

private let accessibilityEventObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let model = Unmanaged<AccessibilityBrowserModel>.fromOpaque(refcon).takeUnretainedValue()
    let notificationName = notification as String
    Task { @MainActor in
        model.handleObservedEvent(element: element, notification: notificationName)
    }
}

@MainActor
private extension AccessibilityNode {
    var bestAvailableFrame: CGRect? {
        [frame, axFrame, visibleTextBounds, pathBounds].compactMap { $0 }.first { candidate in
            candidate.width > 0 && candidate.height > 0 && candidate.isNull == false && candidate.isInfinite == false
        }
    }
}

private extension String {
    func emptyFallback(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }

    func limited(to maxLength: Int) -> String {
        guard count > maxLength else { return self }
        return String(prefix(maxLength)) + "\n... truncated to \(maxLength) characters"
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
