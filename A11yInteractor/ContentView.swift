import SwiftUI

struct ContentView: View {
    @State private var model = AccessibilityBrowserModel()
    @State private var expandedNodeIDs: Set<AccessibilityNode.ID> = []
    @State private var visibleRows: [TreeRow] = []
    @State private var focusedNodeID: AccessibilityNode.ID?
    @FocusState private var keyboardFocusedNodeID: AccessibilityNode.ID?
    @AccessibilityFocusState private var accessibilityFocusedNodeID: AccessibilityNode.ID?

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 320)
        } content: {
            treeView
                .navigationSplitViewColumnWidth(min: 360, ideal: 520)
        } detail: {
            detailView
                .navigationSplitViewColumnWidth(min: 360, ideal: 520)
        }
        .frame(minWidth: 980, minHeight: 620)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("A11YInteractor")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text(model.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Status: \(model.statusMessage)")
            }

            Divider()

            if !model.accessibilityTrusted {
                permissionsSection
            }
            applicationSection

            Spacer()
        }
        .padding()
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Permission Required")
                .font(.headline)

            PermissionStatusRow(
                title: "Accessibility",
                isGranted: model.accessibilityTrusted,
                grantedText: "Enabled",
                missingText: "Required to inspect other apps"
            )

            HStack {
                Button {
                    model.requestAccessibilityPermission()
                } label: {
                    Label("Request Accessibility", systemImage: "hand.raised")
                }

                Button {
                    model.refreshPermissions()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .accessibilityLabel("Refresh permissions")
            }
        }
    }

    private var applicationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Target App")
                .font(.headline)

            Picker("Running app", selection: $model.selectedApplicationID) {
                ForEach(model.applications) { application in
                    Text(application.displayName)
                        .tag(Optional(application.processIdentifier))
                }
            }
            .labelsHidden()
            .accessibilityLabel("Running app")

            HStack {
                Button {
                    model.refreshApplications()
                } label: {
                    Label("Refresh Apps", systemImage: "arrow.triangle.2.circlepath")
                }

                Button {
                    model.loadSelectedApplicationTree()
                    resetTreeFocus()
                } label: {
                    Label("Load Tree", systemImage: "list.bullet.indent")
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(model.selectedApplicationID == nil)
            }

            Button {
                model.probeSelectedApplicationWindows()
                resetTreeFocus()
            } label: {
                Label("Probe App Windows", systemImage: "scope")
            }
            .disabled(model.selectedApplicationID == nil)

            Button {
                model.probeFocusedElement()
                resetTreeFocus()
            } label: {
                Label("Probe Focused Element", systemImage: "smallcircle.filled.circle")
            }

            Button {
                Task {
                    await model.wakeAndProbeSelectedApplicationWindows()
                    resetTreeFocus()
                }
            } label: {
                Label("Wake and Probe App", systemImage: "cursorarrow.click")
            }
            .disabled(model.selectedApplicationID == nil)

            Button {
                Task {
                    await model.wakeAndLoadFocusedElementFromSelectedApplication()
                    resetTreeFocus()
                }
            } label: {
                Label("Wake and Load Focused Content", systemImage: "target")
            }
            .disabled(model.selectedApplicationID == nil)

            Divider()

            Text("Event Monitor")
                .font(.headline)

            HStack {
                Button {
                    if model.isMonitoringEvents {
                        model.stopMonitoringEvents()
                    } else {
                        model.startMonitoringSelectedApplicationEvents()
                    }
                } label: {
                    Label(model.isMonitoringEvents ? "Stop" : "Start", systemImage: model.isMonitoringEvents ? "stop.circle" : "record.circle")
                }
                .disabled(model.selectedApplicationID == nil)

                Button {
                    model.clearEventLog()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(model.eventLog.isEmpty)
            }

            Text(model.isMonitoringEvents ? "Monitoring selected app events" : "Not monitoring events")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var treeView: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Accessibility Tree")

            if model.roots.isEmpty {
                ContentUnavailableView(
                    "No Tree Loaded",
                    systemImage: "tree",
                    description: Text(model.accessibilityTrusted ? "Choose a running app and load the tree." : "Grant Accessibility permission, then load a running app's tree.")
                )
            } else {
                ScrollViewReader { proxy in
                    List(visibleRows) { row in
                        AccessibilityNodeRow(
                            row: row,
                            isSelected: model.selectedNode == row.node,
                            isFocused: focusedNodeID == row.node.id && keyboardFocusedNodeID == row.node.id,
                            isExpanded: expandedNodeIDs.contains(row.node.id),
                            select: { focusAndSelect(row.node) },
                            toggle: { toggleExpansion(for: row.node) },
                            handleKeyPress: handleTreeKeyPress
                        )
                        .id(row.node.id)
                        .focused($keyboardFocusedNodeID, equals: row.node.id)
                        .accessibilityFocused($accessibilityFocusedNodeID, equals: row.node.id)
                    }
                    .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { keyPress in
                        handleTreeKeyPress(keyPress.key)
                    }
                    .onChange(of: focusedNodeID) { _, newValue in
                        if let newValue {
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                    .onChange(of: keyboardFocusedNodeID) { _, newValue in
                        guard let newValue,
                              let row = visibleRows.first(where: { $0.node.id == newValue }) else {
                            return
                        }
                        focusedNodeID = newValue
                        accessibilityFocusedNodeID = newValue
                        model.select(row.node)
                    }
                    .onChange(of: accessibilityFocusedNodeID) { _, newValue in
                        guard let newValue,
                              let row = visibleRows.first(where: { $0.node.id == newValue }) else {
                            return
                        }
                        focusedNodeID = newValue
                        keyboardFocusedNodeID = newValue
                        model.select(row.node)
                    }
                    .accessibilityLabel("Accessibility tree")
                    .accessibilityHint("Use Right Arrow to expand or enter children, Left Arrow to collapse or return to the parent, and Up or Down Arrow to move among nodes at the same level.")
                }
            }
        }
    }

    private func rebuildVisibleRows() {
        var rows: [TreeRow] = []
        for root in model.roots {
            appendVisibleRows(for: root, depth: 0, parentID: nil, to: &rows)
        }
        visibleRows = rows
    }

    private func appendVisibleRows(for node: AccessibilityNode, depth: Int, parentID: AccessibilityNode.ID?, to rows: inout [TreeRow]) {
        rows.append(TreeRow(node: node, depth: depth, parentID: parentID))

        guard expandedNodeIDs.contains(node.id), let children = node.children else { return }
        for child in children {
            appendVisibleRows(for: child, depth: depth + 1, parentID: node.id, to: &rows)
        }
    }

    private func resetTreeFocus() {
        expandedNodeIDs = Set(model.roots.map(\.id))
        rebuildVisibleRows()
        let node = model.selectedNode ?? model.roots.first
        focusedNodeID = node?.id
        keyboardFocusedNodeID = node?.id
        if let node {
            model.select(node)
            accessibilityFocusedNodeID = node.id
        }
    }

    private func focusAndSelect(_ node: AccessibilityNode) {
        focusedNodeID = node.id
        keyboardFocusedNodeID = node.id
        accessibilityFocusedNodeID = node.id
        model.select(node)
    }

    private func toggleExpansion(for node: AccessibilityNode) {
        guard node.children?.isEmpty == false else { return }
        if expandedNodeIDs.contains(node.id) {
            expandedNodeIDs.remove(node.id)
        } else {
            expandedNodeIDs.insert(node.id)
        }
        rebuildVisibleRows()
        refocusAccessibility(on: node)
    }

    private func handleTreeKeyPress(_ key: KeyEquivalent) -> KeyPress.Result {
        guard !visibleRows.isEmpty else { return .ignored }
        if focusedNodeID == nil || focusedTreeRow == nil {
            let node = model.selectedNode.flatMap { selectedNode in
                visibleRows.first { $0.node.id == selectedNode.id }?.node
            } ?? visibleRows[0].node
            focusAndSelect(node)
            return .handled
        }

        switch key {
        case .upArrow:
            moveFocusByVisibleRowOffset(-1)
        case .downArrow:
            moveFocusByVisibleRowOffset(1)
        case .rightArrow:
            expandOrEnterFocusedNode()
        case .leftArrow:
            collapseOrLeaveFocusedNode()
        default:
            return .ignored
        }
        return .handled
    }

    private func moveFocusByVisibleRowOffset(_ offset: Int) {
        guard let focusedNodeID,
              let index = visibleRows.firstIndex(where: { $0.node.id == focusedNodeID }) else {
            return
        }
        let nextIndex = index + offset
        guard visibleRows.indices.contains(nextIndex) else { return }
        focusAndSelect(visibleRows[nextIndex].node)
    }

    private func expandOrEnterFocusedNode() {
        guard let focusedRow = focusedTreeRow else { return }
        guard let children = focusedRow.node.children, !children.isEmpty else { return }

        if expandedNodeIDs.contains(focusedRow.node.id) {
            focusAndSelect(children[0])
        } else {
            expandedNodeIDs.insert(focusedRow.node.id)
            rebuildVisibleRows()
            refocusAccessibility(on: focusedRow.node)
        }
    }

    private func collapseOrLeaveFocusedNode() {
        guard let focusedRow = focusedTreeRow else { return }

        if expandedNodeIDs.contains(focusedRow.node.id), focusedRow.node.children?.isEmpty == false {
            expandedNodeIDs.remove(focusedRow.node.id)
            rebuildVisibleRows()
            refocusAccessibility(on: focusedRow.node)
        } else if let parentID = focusedRow.parentID,
                  let parentRow = visibleRows.first(where: { $0.node.id == parentID }) {
            focusAndSelect(parentRow.node)
        }
    }

    private var focusedTreeRow: TreeRow? {
        guard let focusedNodeID else { return nil }
        return visibleRows.first { $0.node.id == focusedNodeID }
    }

    private func refocusAccessibility(on node: AccessibilityNode) {
        accessibilityFocusedNodeID = nil
        Task { @MainActor in
            accessibilityFocusedNodeID = node.id
        }
    }

    private var detailView: some View {
        VStack(alignment: .leading, spacing: 0) {
            header("Selected Node")

            if let selectedNode = model.selectedNode {
                selectedNodeDetails(selectedNode)
            } else {
                ContentUnavailableView(
                    "No Node Selected",
                    systemImage: "square.dashed",
                    description: Text("Select an item in the accessibility tree to inspect properties and actions.")
                )
            }
        }
    }

    private func selectedNodeDetails(_ selectedNode: AccessibilityNode) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(selectedNode.summary)
                    .font(.headline)
                    .textSelection(.enabled)
                if !selectedNode.frameDescription.isEmpty {
                    Text(selectedNode.frameDescription)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding([.horizontal, .top])

            actionBar
                .padding(.horizontal)

            Divider()

            List {
                if !model.interpretation.isEmpty {
                    Section("Screen Reader Interpretation") {
                        ForEach(model.interpretation) { property in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(property.name)
                                    .font(.headline)
                                Text(property.value)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                if !model.geometryInspection.isEmpty {
                    Section("Geometry Inspection") {
                        ForEach(model.geometryInspection) { property in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(property.name)
                                    .font(.headline)
                                Text(property.value)
                                    .font(.body.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                if !model.visibilityInspection.isEmpty {
                    Section("Visibility Inspection") {
                        ForEach(model.visibilityInspection) { property in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(property.name)
                                    .font(.headline)
                                Text(property.value)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                if !model.textInspection.isEmpty {
                    Section("Text Inspection") {
                        ForEach(model.textInspection) { property in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(property.name)
                                    .font(.headline)
                                Text(property.value)
                                    .font(property.name == "AXValue" ? .body : .body.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                Section("Actions") {
                    if model.actions.isEmpty {
                        Text("No accessibility actions exposed")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.actions) { action in
                            Text(action.name)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("Event Log") {
                    if model.eventLog.isEmpty {
                        Text(model.isMonitoringEvents ? "No events received yet" : "Start monitoring to record focus, selection, row, value, and window events.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.eventLog) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(entry.notification)
                                        .font(.headline)
                                    Spacer()
                                    Text(entry.timeDescription)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Text(entry.elementSummary)
                                    .font(.body.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                if let processIdentifier = entry.processIdentifier {
                                    Text("pid \(processIdentifier)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                Section("Properties") {
                    ForEach(model.properties) { property in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(property.name)
                                .font(.headline)
                            Text(property.value)
                                .font(.body.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            .accessibilityLabel("Selected node details")
        }
    }

    private var actionBar: some View {
        HStack {
            Button {
                model.performDefaultAction()
            } label: {
                Label("Default Action", systemImage: "play.fill")
            }
            .disabled(model.selectedNode == nil)

            Button {
                model.focusSelectedNode()
            } label: {
                Label("Set Focus", systemImage: "scope")
            }
            .disabled(model.selectedNode == nil)

            Button {
                model.clickSelectedNodeCenter()
            } label: {
                Label("Click Center", systemImage: "cursorarrow.click")
            }
            .disabled(model.selectedNode == nil)

            Button {
                Task {
                    await model.wakeSelectedNodeAndLoadFocusedElement()
                    resetTreeFocus()
                }
            } label: {
                Label("Wake Selected", systemImage: "target")
            }
            .disabled(model.selectedNode == nil)

            Spacer()

            Button {
                model.refreshSelectionDetails()
            } label: {
                Label("Refresh Node", systemImage: "arrow.clockwise")
            }
            .disabled(model.selectedNode == nil)

            Button {
                model.copySelectedNodeDiagnosticsToClipboard()
            } label: {
                Label("Copy Diagnostics", systemImage: "doc.on.doc")
            }
            .disabled(model.selectedNode == nil)
        }
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.bar)
    }
}

private struct TreeRow: Identifiable {
    let node: AccessibilityNode
    let depth: Int
    let parentID: AccessibilityNode.ID?

    var id: AccessibilityNode.ID { node.id }
    var hasChildren: Bool { node.children?.isEmpty == false }
}

private struct PermissionStatusRow: View {
    let title: String
    let isGranted: Bool
    let grantedText: String
    let missingText: String

    var body: some View {
        HStack {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isGranted ? .green : .orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(isGranted ? grantedText : missingText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(isGranted ? grantedText : missingText)")
    }
}

private struct AccessibilityNodeRow: View {
    let row: TreeRow
    let isSelected: Bool
    let isFocused: Bool
    let isExpanded: Bool
    let select: () -> Void
    let toggle: () -> Void
    let handleKeyPress: (KeyEquivalent) -> KeyPress.Result

    private var node: AccessibilityNode { row.node }

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: disclosureImageName)
                    .font(.caption)
                    .foregroundStyle(row.hasChildren ? Color.secondary : Color.clear)
                    .frame(width: 14, height: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(node.role.isEmpty ? "Element" : node.role)
                            .font(.body)
                            .fontWeight(isSelected ? .semibold : .regular)
                        if !node.title.isEmpty {
                            Text(node.title)
                                .foregroundStyle(.primary)
                        }
                    }

                    let secondary = [node.value, node.description, node.frameDescription]
                        .filter { !$0.isEmpty }
                        .joined(separator: " | ")
                    if !secondary.isEmpty {
                        Text(secondary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, CGFloat(row.depth) * 18)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { keyPress in
            handleKeyPress(keyPress.key)
        }
        .listRowBackground(rowBackground)
        .accessibilityLabel(node.summary)
        .accessibilityValue(accessibilityState)
        .accessibilityHint(row.hasChildren ? "Use Right Arrow and Left Arrow to expand or collapse." : "Leaf node.")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityActions {
            if row.hasChildren {
                Button(isExpanded ? "Collapse" : "Expand", action: toggle)
            }
        }
        .contextMenu {
            if row.hasChildren {
                Button(isExpanded ? "Collapse" : "Expand", action: toggle)
            }
        }
    }

    private var disclosureImageName: String {
        guard row.hasChildren else { return "chevron.right" }
        return isExpanded ? "chevron.down" : "chevron.right"
    }

    private var rowBackground: Color {
        if isFocused { return Color.accentColor.opacity(0.28) }
        if isSelected { return Color.accentColor.opacity(0.16) }
        return Color.clear
    }

    private var accessibilityState: String {
        guard row.hasChildren else { return "Leaf, level \(row.depth + 1)" }
        return "\(isExpanded ? "Expanded" : "Collapsed"), level \(row.depth + 1)"
    }
}

#Preview {
    ContentView()
}
