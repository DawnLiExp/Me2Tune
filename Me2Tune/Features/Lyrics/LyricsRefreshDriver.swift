import Foundation

@MainActor
final class LyricsRefreshDriver {
    private var timer: Timer?
    private var refresh: (@MainActor () -> Void)?

    var isRunning: Bool { timer != nil }

    func bind(isVisible: Bool, refresh: @escaping @MainActor () -> Void) {
        self.refresh = refresh
        setVisible(isVisible)
    }

    func setVisible(_ isVisible: Bool) {
        timer?.invalidate()
        timer = nil
        guard isVisible, let refresh else { return }
        refresh()
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh?() }
        }
        timer.tolerance = 0.06
        self.timer = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    func refreshIfRunning() {
        if isRunning { refresh?() }
    }

    func unbind() {
        setVisible(false)
        refresh = nil
    }
}
