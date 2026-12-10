//
//  SettingsWindowPresentationObserver.swift
//  Me2Tune
//
//  设置窗口展示观察器 - 仅在窗口新一轮展示时触发一次回调
//

import AppKit
import SwiftUI

struct SettingsWindowPresentationObserver: NSViewRepresentable {
    let onPresented: @MainActor () -> Void
    let onDismissed: @MainActor () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPresented: onPresented, onDismissed: onDismissed)
    }

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.coordinator = context.coordinator
    }
}

extension SettingsWindowPresentationObserver {
    final class ObserverView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attach(to: window)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                coordinator?.detach()
            }
            super.viewWillMove(toWindow: newWindow)
        }
    }

    @MainActor
    final class Coordinator {
        private let onPresented: @MainActor () -> Void
        private let onDismissed: @MainActor () -> Void

        private weak var window: NSWindow?
        private var visibilityObservation: NSKeyValueObservation?
        private var miniaturizedObservation: NSKeyValueObservation?
        private var stateEvaluationTask: Task<Void, Never>?
        private var isPresentationSessionActive = false

        init(
            onPresented: @escaping @MainActor () -> Void,
            onDismissed: @escaping @MainActor () -> Void
        ) {
            self.onPresented = onPresented
            self.onDismissed = onDismissed
        }

        func attach(to newWindow: NSWindow?) {
            if window !== newWindow {
                detach()
                window = newWindow
                guard let newWindow else { return }
                registerStateObservations(for: newWindow)
            }

            scheduleStateEvaluation()
        }

        func detach() {
            stateEvaluationTask?.cancel()
            stateEvaluationTask = nil
            endPresentationSessionIfNeeded()
            visibilityObservation?.invalidate()
            miniaturizedObservation?.invalidate()
            visibilityObservation = nil
            miniaturizedObservation = nil
            window = nil
        }

        private func registerStateObservations(for window: NSWindow) {
            visibilityObservation = window.observe(\.isVisible, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.evaluatePresentationState()
                }
            }

            miniaturizedObservation = window.observe(\.isMiniaturized, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.evaluatePresentationState()
                }
            }
        }

        private func scheduleStateEvaluation() {
            stateEvaluationTask?.cancel()
            stateEvaluationTask = Task { @MainActor [weak self] in
                await Task.yield()
                self?.evaluatePresentationState()
            }
        }

        private func evaluatePresentationState() {
            guard let window else { return }

            if window.isVisible && !window.isMiniaturized {
                beginPresentationSessionIfNeeded()
            } else {
                endPresentationSessionIfNeeded()
            }
        }

        private func beginPresentationSessionIfNeeded() {
            guard !isPresentationSessionActive else { return }
            isPresentationSessionActive = true
            onPresented()
        }

        private func endPresentationSessionIfNeeded() {
            guard isPresentationSessionActive else { return }
            isPresentationSessionActive = false
            onDismissed()
        }
    }
}
