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

## Implementation Cautions

- The app intentionally uses ApplicationServices AX APIs directly.
- Do not assume `AXChildren` is the only child source.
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
