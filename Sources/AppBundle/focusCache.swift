import AppKit
import Common
import CoreGraphics
import Foundation

@MainActor private var lastKnownNativeFocusedWindowId: UInt32? = nil

/// Context captured when macOS activates a window of another app on a different workspace.
/// Some apps (e.g. browsers opening a link from another app) are activated on their existing window first,
/// and only then create and focus a new window. Remember where the user came from so that the new window
/// can still be placed on the workspace that was focused when the activation started.
@MainActor struct CrossAppActivation {
    let generation: Int
    let appPid: Int32
    let targetWindowId: UInt32
    let sourceWorkspace: Workspace
    let visibleWorkspaces: [(topLeftCorner: CGPoint, workspace: Workspace)]
    let timestamp: Date

    @MainActor var isExpired: Bool { timestamp.distance(to: .now) > 1.5 }
}

@MainActor private var crossAppActivationGeneration = 0
@MainActor private var pendingCrossAppActivation: CrossAppActivation? = nil

@MainActor func crossAppActivationForNewWindow(windowId: UInt32, appPid: Int32) -> CrossAppActivation? {
    guard let pending = pendingCrossAppActivation else { return nil }
    if pending.isExpired {
        pendingCrossAppActivation = nil
        return nil
    }
    guard pending.appPid == appPid, pending.targetWindowId != windowId else { return nil }
    return pending
}

@MainActor func consumeCrossAppActivation(_ activation: CrossAppActivation) {
    if pendingCrossAppActivation?.generation == activation.generation {
        pendingCrossAppActivation = nil
    }
}

@MainActor func restoreVisibleWorkspaces(_ snapshot: [(topLeftCorner: CGPoint, workspace: Workspace)]) {
    for entry in snapshot {
        guard let monitor = monitors.first(where: { $0.rect.topLeftCorner == entry.topLeftCorner }) else { continue }
        if monitor.activeWorkspace != entry.workspace {
            _ = monitor.setActiveWorkspace(entry.workspace)
        }
    }
}

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        let oldFocus = focus
        if let nativeFocused, let oldWindow = oldFocus.windowOrNil,
           nativeFocused.app.pid != oldWindow.app.pid,
           let targetWorkspace = nativeFocused.visualWorkspace,
           targetWorkspace != oldFocus.workspace,
           oldFocus.workspace.isVisible
        {
            crossAppActivationGeneration += 1
            pendingCrossAppActivation = CrossAppActivation(
                generation: crossAppActivationGeneration,
                appPid: nativeFocused.app.pid,
                targetWindowId: nativeFocused.windowId,
                sourceWorkspace: oldFocus.workspace,
                visibleWorkspaces: monitors.map { (topLeftCorner: $0.rect.topLeftCorner, workspace: $0.activeWorkspace) },
                timestamp: .now,
            )
        }
        _ = nativeFocused?.focusWindow()
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    nativeFocused?.macAppUnsafe.lastNativeFocusedWindowId = nativeFocused?.windowId
}
