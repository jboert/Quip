import Foundation

/// Remembers which window the phone last selected, across restarts of this app.
///
/// By default a device is only pushed for the phone's selected window
/// (`notifyAllWindows` off). The selection lived in memory only, so after any
/// restart of Quip (an update, a crash relaunch, a reinstall) it was nil and
/// every push was skipped `selection_mismatch … selected=nil` until the owner
/// opened the phone and tapped a window again. Seen 2026-12-08: 4 installs in
/// one afternoon, each followed by skipped pushes for every device. The phone
/// cannot be the fix: it is locked and away, which is when a push matters, and
/// resending `select_window` on reconnect would also raise that window on the
/// Mac.
///
/// The window id alone is not enough to restore on: ids are
/// `<bundle id>.<CGWindowID>` and CGWindowIDs start over after a logout or a
/// reboot, so a remembered id could name a different window. The owning
/// process id is stored with it and both must match.
final class PhoneSelectionMemory {
    static let idKey = "phoneSelection.windowId"
    static let pidKey = "phoneSelection.pid"

    private let defaults: UserDefaults
    /// What was remembered when this process started. Offered once.
    private var candidate: (id: String, pid: Int32)?
    /// False until the first pass that could tell whether the candidate's
    /// window still exists.
    private var resolved = false
    private var stored: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let id = defaults.string(forKey: Self.idKey), !id.isEmpty {
            candidate = (id, Int32(truncatingIfNeeded: defaults.integer(forKey: Self.pidKey)))
            stored = id
        }
    }

    /// Call on every window sync. `current` is the live selection, `windows`
    /// maps each window id on screen to its owning pid. Returns the selection
    /// to use: `current`, or the remembered one the first time the window list
    /// is known and still holds that window of that process.
    func reconcile(current: String?, windows: [String: Int32]) -> String? {
        var selection = current
        if !resolved {
            if current != nil {
                resolved = true            // the phone has spoken; its word wins
            } else if windows.isEmpty {
                return nil                 // windows not listed yet: decide later, forget nothing
            } else {
                resolved = true
                if let candidate, windows[candidate.id] == candidate.pid {
                    selection = candidate.id
                }
            }
        }
        if selection != stored {
            stored = selection
            if let selection, let pid = windows[selection] {
                defaults.set(selection, forKey: Self.idKey)
                defaults.set(Int(pid), forKey: Self.pidKey)
            } else {
                defaults.removeObject(forKey: Self.idKey)
                defaults.removeObject(forKey: Self.pidKey)
                stored = nil
            }
        }
        return selection
    }
}
