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
/// process id is stored with it and both must match. Process ids start over
/// at a reboot too, so the boot time is stored as well: nothing remembered
/// before the last boot is ever restored.
final class PhoneSelectionMemory {
    static let idKey = "phoneSelection.windowId"
    static let pidKey = "phoneSelection.pid"
    static let bootKey = "phoneSelection.bootTime"

    /// Seconds since 1970 at which this Mac booted; 0 if the kernel will not say.
    static func systemBootTime() -> Int {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &bootTime, &size, nil, 0) == 0 else { return 0 }
        return bootTime.tv_sec
    }

    private let defaults: UserDefaults
    private let bootTime: Int
    /// What was remembered when this process started. Offered once.
    private var candidate: (id: String, pid: Int32)?
    /// Set when the remembered selection was looked for and not taken, for the
    /// caller to log once: without it a dropped selection leaves no trace.
    private(set) var droppedCandidate: String?
    /// False until the first pass that could tell whether the candidate's
    /// window still exists.
    private var resolved = false
    private var stored: String?

    init(defaults: UserDefaults = .standard, bootTime: Int = PhoneSelectionMemory.systemBootTime()) {
        self.defaults = defaults
        self.bootTime = bootTime
        if let id = defaults.string(forKey: Self.idKey), !id.isEmpty {
            stored = id
            if defaults.integer(forKey: Self.bootKey) == bootTime {
                candidate = (id, Int32(truncatingIfNeeded: defaults.integer(forKey: Self.pidKey)))
            } else {
                droppedCandidate = "\(id) (remembered before the last boot)"
            }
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
                if let candidate {
                    if windows[candidate.id] == candidate.pid {
                        selection = candidate.id
                    } else {
                        droppedCandidate = "\(candidate.id) (no such window of that process)"
                    }
                }
            }
        }
        if selection != stored {
            stored = selection
            if let selection, let pid = windows[selection] {
                defaults.set(selection, forKey: Self.idKey)
                defaults.set(Int(pid), forKey: Self.pidKey)
                defaults.set(bootTime, forKey: Self.bootKey)
            } else {
                defaults.removeObject(forKey: Self.idKey)
                defaults.removeObject(forKey: Self.pidKey)
                defaults.removeObject(forKey: Self.bootKey)
                stored = nil
            }
        }
        return selection
    }
}
