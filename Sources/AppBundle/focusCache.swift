import AppKit
import Common
import CoreGraphics
import Foundation

@MainActor private var lastKnownNativeFocusedWindowId: OpaqueWindowId? = nil

/// Context captured when macOS activates a window of another app on a different workspace.
/// Some apps (e.g. browsers opening a link from another app) are activated on their existing window first,
/// and only then create and focus a new window. Remember where the user came from so that the new window
/// can still be placed on the workspace that was focused when the activation started.
@MainActor struct CrossAppActivation {
    let generation: Int
    let appPid: Int32
    let targetWindowId: OpaqueWindowId
    let sourceWorkspace: Workspace
    let visibleWorkspaces: [(topLeftCorner: CGPoint, workspace: Workspace)]
    let timestamp: Date

    @MainActor var isExpired: Bool { timestamp.distance(to: .now) > 1.5 }
}

@MainActor private var crossAppActivationGeneration = 0
@MainActor private var pendingCrossAppActivation: CrossAppActivation? = nil

/// Updated on global mouse clicks. Used to recognise click-triggered app activations (e.g. clicking a link).
@MainActor var lastPointerClickDate: Date? = nil

@MainActor private struct DeferredActivationSwitch {
    let generation: Int
    let targetWindowId: OpaqueWindowId
}

@MainActor private var deferredActivationSwitch: DeferredActivationSwitch? = nil
private let deferredActivationSwitchDelay: Duration = .milliseconds(900)
private let pointerClickActivationWindow: TimeInterval = 0.6

@MainActor private func isDefaultHttpsHandler(_ app: any AbstractApp) -> Bool {
    guard let bundleId = app.rawAppBundleId, let url = URL(string: "https://example.com"),
          let handlerUrl = NSWorkspace.shared.urlForApplication(toOpen: url)
    else { return false }
    return Bundle(url: handlerUrl)?.bundleIdentifier == bundleId
}

@MainActor private func commitDeferredActivationSwitch(generation: Int) {
    guard let deferred = deferredActivationSwitch, deferred.generation == generation,
          pendingCrossAppActivation?.generation == generation
    else { return }
    deferredActivationSwitch = nil
    pendingCrossAppActivation = nil
    if let targetWindow = Window.get(byId: deferred.targetWindowId), targetWindow.focusWindow() {
        scheduleCancellableCompleteRefreshSession(.globalObserver("deferredActivationSwitch"))
    }
}

@MainActor func crossAppActivationForNewWindow(windowId: OpaqueWindowId, appPid: Int32) -> CrossAppActivation? {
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
        deferredActivationSwitch = nil
    }
}

@MainActor func restoreVisibleWorkspaces(_ snapshot: [(topLeftCorner: CGPoint, workspace: Workspace)]) {
    for entry in snapshot {
        guard let monitor = globalUnsortedMonitorInfos.first(where: { $0.rect.topLeftCorner == entry.topLeftCorner }) else { continue }
        if monitor.visibleWorkspace != entry.workspace {
            _ = monitor.setVisibleWorkspace(entry.workspace)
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
        let oldFocus = globalFocus
        deferredActivationSwitch = nil
        pendingCrossAppActivation = nil
        var deferSwitch = false
        if let nativeFocused, let oldWindow = oldFocus.windowOrNil,
           nativeFocused.app.pid != oldWindow.app.pid,
           let targetWorkspace = nativeFocused.visualWorkspace,
           targetWorkspace != oldFocus.workspace,
           oldFocus.workspace.isVisible
        {
            crossAppActivationGeneration += 1
            let generation = crossAppActivationGeneration
            pendingCrossAppActivation = CrossAppActivation(
                generation: generation,
                appPid: nativeFocused.app.pid,
                targetWindowId: nativeFocused.windowId,
                sourceWorkspace: oldFocus.workspace,
                visibleWorkspaces: globalUnsortedMonitorInfos.map { (topLeftCorner: $0.rect.topLeftCorner, workspace: $0.visibleWorkspace) },
                timestamp: .now,
            )
            if isDefaultHttpsHandler(nativeFocused.app),
               let clickDate = lastPointerClickDate,
               clickDate.distance(to: .now) < pointerClickActivationWindow
            {
                // Clicking a link activates the browser on its existing window first, and only then creates
                // and focuses a new window. Keep the current workspace visible during that short gap so the
                // new window can be placed without flashing the browser's old workspace.
                deferSwitch = true
                deferredActivationSwitch = DeferredActivationSwitch(generation: generation, targetWindowId: nativeFocused.windowId)
                Task.startUnstructured { @MainActor in
                    try? await Task.sleep(for: deferredActivationSwitchDelay)
                    commitDeferredActivationSwitch(generation: generation)
                }
            }
        }
        if !deferSwitch {
            _ = nativeFocused?.focusWindow()
        }
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    nativeFocused?.macAppUnsafe.lastFocusedNativeWindowOpaqueId = nativeFocused?.windowId
}
