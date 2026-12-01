//
//  PlaybackPersistenceController.swift
//  Me2Tune
//
//  Coordinates debounced playback persistence scheduling.
//

import Foundation

@MainActor
final class PlaybackPersistenceController {
    private var saveTask: Task<Void, Never>?

    private let saveDebounce: Duration

    private let saveHandler: @MainActor () -> Void

    init(
        saveDebounce: Duration = .milliseconds(200),
        saveHandler: @escaping @MainActor () -> Void
    ) {
        self.saveDebounce = saveDebounce
        self.saveHandler = saveHandler
    }

    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: saveDebounce)
            guard !Task.isCancelled else { return }
            saveHandler()
        }
    }

    func cancelAll() {
        saveTask?.cancel()
        saveTask = nil
    }

    nonisolated func cancelAllFromDeinit() {
        Task { @MainActor [weak self] in
            self?.cancelAll()
        }
    }
}
