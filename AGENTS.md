# A11YInteractor Agent Notes

## Purpose

A11YInteractor is a macOS SwiftUI app for inspecting and interacting with the accessibility tree of other running Mac apps. The intended primary user is a VoiceOver user who needs a friendlier alternative to Apple's Accessibility Inspector for understanding how an app exposes information through the macOS Accessibility API.

The app should make it possible to:

- Choose a running app.
- Load and navigate that app's accessibility tree.
- Use VoiceOver and plain keyboard navigation efficiently.
- Inspect the selected node's attributes and available actions.
- Perform basic actions on a selected node, including default action, setting accessibility focus, and clicking the node's screen center.

Future directions mentioned by the user include AI/OCR assistance for inaccessible areas and screenshot/screen recording workflows, but the current implementation focuses on Accessibility API tree navigation.

## Current Structure

- `A11yInteractor/A11yInteractor/A11yInteractorApp.swift`
  - Standard SwiftUI app entry point.
  - Creates `ContentView`.

- `A11yInteractor/A11yInteractor/ContentView.swift`
  - Main SwiftUI UI.
  - Three-column `NavigationSplitView`:
    - Sidebar: app title/status, conditional permission prompt, running app picker, load controls.
    - Content: keyboard/VoiceOver navigable accessibility tree.
    - Detail: selected node summary, actions, and properties.

- `A11yInteractor/A11yInteractor/AccessibilityModel.swift`
  - Accessibility API wrapper and observable app state.
  - Enumerates running apps.
  - Requests/checks Accessibility and Screen Recording permissions.
  - Builds `AccessibilityNode` trees from `AXUIElement`.
  - Probes focused and hit-tested AX elements for apps whose normal tree is incomplete.
  - Reads properties/actions from selected nodes.
  - Performs AX actions, focus, and mouse click center.

## Accessibility Permissions

The app needs macOS Accessibility permission to inspect and control other apps.

`AccessibilityBrowserModel` uses:

- `AXIsProcessTrusted()`
- `AXIsProcessTrustedWithOptions(...)`

The permission UI is hidden once Accessibility permission is granted. Screen Recording permission support exists in the model for future OCR/screenshot work, but the main UI does not currently prompt for it because tree navigation does not need it.

The project should remain unsandboxed for local/developer use. Sandboxing interferes with this kind of assistive inspection/control workflow.

## Tree Loading

The tree is currently built eagerly when the user presses **Load Tree**.

Important limits in `AccessibilityBrowserModel`:

- `maxDepth = 40`
- `maxChildrenPerNode = 500`

Child discovery intentionally checks multiple AX attributes because web areas and complex controls often expose descendants outside plain `AXChildren`.

Current child-like attributes checked:

- `AXChildren`
- `AXVisibleChildren`
- `AXContents`
- `AXRows`
- `AXVisibleRows`
- `AXColumns`
- `AXVisibleColumns`
- `AXDisclosedRows`
- `AXWindows`
- `AXTabs`

The model deduplicates elements that appear through multiple attributes.

If performance becomes a problem with large web areas, the next architectural step should be lazy child loading on expand, rather than lowering coverage.

## Focus and Hit-Test Probing

Some apps with embedded web/plugin content do not expose their useful UI through a normal app-root tree load at first. Positive Grid BIAS X was the example app that motivated these workarounds, but the workflows should remain general. Symptoms observed in this class of app:

- VoiceOver initially sees only the window or a shallow group.
- A large AX group/window may cover the plugin UI but expose no meaningful children.
- Clicking inside the app can cause VoiceOver and A11YInteractor to see useful web content.
- Restarting VoiceOver can sometimes change what the app exposes, which suggests lazy accessibility initialization inside the target app or embedded web/plugin runtime.

A11YInteractor now has diagnostic and recovery workflows for this:

- **Probe App Windows**
  - Samples points across the selected app's exposed window frames.
  - Uses `AXUIElementCopyElementAtPosition` to collect hit-tested elements.
  - Deduplicates returned elements and loads them into the same tree/detail UI.
  - This is useful for checking whether positional AX hit-testing can reach deeper content than the normal parent-child tree.

- **Probe Focused Element**
  - Reads `AXFocusedUIElement` from the system-wide AX element.
  - Loads that focused element as the tree root.
  - This is useful after manually clicking or tabbing into a problematic target app.

- **Wake and Probe App**
  - Clicks the center of the selected app's largest exposed window.
  - Waits briefly, then performs the window hit-test probe.
  - This is a diagnostic path for apps that expose more after receiving a mouse click.

- **Wake and Load Focused Content**
  - Activates the selected app, clicks the center of its largest exposed window, waits briefly, then reads the system focused AX element.
  - This turned the successful manual standalone wake/focus sequence into a one-button workflow.
  - Prefer this when the regular tree only exposes the outer window/group but clicking into the app makes VoiceOver see content.

- **Wake Selected**
  - Clicks the center of the currently selected AX node, waits briefly, then reads the system focused AX element.
  - This is the Logic/plugin-host workflow: load Logic's tree, select the known plugin window or large plugin container, then wake that selected area.

Important process behavior:

- In standalone plugin/web apps, the focused element usually belongs to the selected app process.
- In Logic plugin mode, the useful focused element may belong to a plugin/helper process rather than Logic's PID.
- Do not reject focused content solely because its PID differs from the selected app. The current behavior intentionally loads the focused element anyway and reports that the content came from the actual focused process.
- This PID fallback is required for plugin-host scenarios where the user selects Logic but the accessible plugin content is owned by another process.

## Tree Navigation

The SwiftUI tree is not using `OutlineGroup` anymore. It uses a flattened visible-row model so the app can control keyboard and VoiceOver behavior precisely.

State in `ContentView`:

- `expandedNodeIDs`: expanded tree nodes.
- `visibleRows`: flattened visible rows rebuilt after tree load and expand/collapse.
- `focusedNodeID`: logical current tree row.
- `keyboardFocusedNodeID`: SwiftUI keyboard focus for row buttons.
- `accessibilityFocusedNodeID`: VoiceOver/accessibility focus for row buttons.

Keyboard behavior:

- Right Arrow:
  - Expands a collapsed node.
  - Moves to the first child if already expanded.
- Left Arrow:
  - Collapses an expanded node.
  - Moves to the parent if collapsed or leaf.
- Up/Down:
  - Move through visible rows.

Arrow handling is attached at the row level using `onKeyPress`, because list-level `onMoveCommand` did not receive arrow events reliably once focus was on rows. A fallback list-level `onKeyPress` also exists to repair focus if AppKit/SwiftUI places focus on the list/table container.

Manual focus entry is important:

- If the user tabs back into the tree, `keyboardFocusedNodeID` is synced into `focusedNodeID`, accessibility focus, and selected details.
- If VoiceOver navigation lands on a tree row, `accessibilityFocusedNodeID` is synced into keyboard focus, logical focus, and selected details.

This synchronization is necessary because visual selection, keyboard focus, and VoiceOver focus are distinct systems.

## VoiceOver Behavior

Each tree row exposes:

- Accessibility label: node summary.
- Accessibility value: expanded/collapsed/leaf state and level.
- Accessibility hint: arrow-key guidance or leaf indication.
- Custom accessibility action: Expand or Collapse for rows with children.

When expanding/collapsing, `ContentView` briefly clears and restores `accessibilityFocusedNodeID` through `refocusAccessibility(on:)` so VoiceOver has a chance to announce the updated expanded/collapsed state.

Do not remove the accessibility focus synchronization unless replacing it with an equivalent or better approach.

## Selected Node Details

Selecting a row calls `model.select(node)`, which refreshes:

- `properties`: all attribute names from `AXUIElementCopyAttributeNames`, each read with `AXUIElementCopyAttributeValue`.
- `actions`: available actions from `AXUIElementCopyActionNames`.

The detail pane shows:

- Node summary.
- Frame, when available.
- Available actions.
- Property list.

Actions currently supported:

- Default action:
  - Prefer `AXPress`.
  - Fall back to the first exposed action.
- Set Focus:
  - Sets `AXFocused` to true.
- Click Center:
  - Uses `AXPosition` and `AXSize` to synthesize a left mouse click at the node center.
- Wake Selected:
  - Activates the selected app, clicks the selected node's screen center, then loads the system focused AX element.
  - Intended for selected plugin windows/groups and other embedded surfaces that only expose content after focus/click wake-up.

## Implementation Cautions

- The app intentionally uses ApplicationServices AX APIs directly.
- Do not assume `AXChildren` is the only child source.
- Do not assume the useful focused element belongs to the originally selected app's PID. Logic/plugin-host workflows can legitimately focus content from another process.
- Do not remove the focus-based probing workflows unless replacing them with an equivalent or better path for apps that lazily initialize accessibility after click/focus.
- Do not reintroduce `OutlineGroup` unless keyboard and VoiceOver behavior remain at least as good as the current custom flattened tree.
- Be careful with `List` focus behavior. Making the list container focusable previously introduced an extra VoiceOver/tab stop that could be announced as empty.
- Eager tree loading can be expensive for web areas. Prefer lazy loading if this becomes a practical issue.
- Keep UI changes VoiceOver-first. The app's purpose is not just visual inspection; it must be efficient with VoiceOver and keyboard navigation.

## Validation

For changes, prefer Xcode MCP tools:

- `XcodeRefreshCodeIssuesInFile` for fast Swift diagnostics.
- `BuildProject` for full compilation.

Manual runtime checks that matter:

- Load a target app tree.
- Navigate tree rows with plain arrow keys.
- Move focus away and back with Tab; arrow navigation should still work.
- Move VoiceOver focus away and back; arrow navigation and selected details should stay synced.
- Expand/collapse web-area/list-like nodes that expose children through rows or contents.
- For standalone web/plugin-style apps: test **Wake and Load Focused Content** after a regular load exposes only the window/group.
- For plugin-host scenarios such as Logic: select the host app, load its tree, select the known plugin window/group, then test **Wake Selected**. If the focused content belongs to a helper/plugin process, the tree should still load and the status should report the actual process.
