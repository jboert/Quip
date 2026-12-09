import AVFoundation
import Foundation

/// Fixed-time-window ring buffer of PCM audio buffers.
///
/// Thread-safe. It used to leave that to the caller ("a single serial
/// queue"), but its one user never had a single queue: the microphone tap
/// appends from the audio thread while the speech worker's queue reads the
/// pre-roll and clears it. Two threads mutating one array is undefined
/// behaviour, so the storage is now behind a lock. Each call holds it for a
/// few array operations.
final class AudioRingBuffer: @unchecked Sendable {
    struct Entry {
        let buffer: AVAudioPCMBuffer
        let timestamp: Date
    }

    private let window: TimeInterval
    private let lock = NSLock()
    private var storage: [Entry] = []

    init(window: TimeInterval) {
        self.window = window
    }

    func append(buffer: AVAudioPCMBuffer, at timestamp: Date) {
        lock.lock(); defer { lock.unlock() }
        storage.append(Entry(buffer: buffer, timestamp: timestamp))
        prune(relativeTo: timestamp)
    }

    func entries(relativeTo now: Date) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        prune(relativeTo: now)
        return storage
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        storage.removeAll(keepingCapacity: true)
    }

    /// Call with `lock` held.
    private func prune(relativeTo now: Date) {
        let cutoff = now.addingTimeInterval(-window)
        storage.removeAll { $0.timestamp < cutoff }
    }
}
