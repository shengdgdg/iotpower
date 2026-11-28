import AppKit
import SwiftUI

enum WaveformPointerAction {
    case inspectTime
    case scroll(steps: Double, zoomAtPointer: Bool, fixedAxis: FixedAxisChange?)

    enum FixedAxisChange: Equatable { case scale, shift }
}

struct WaveformPointerInput: NSViewRepresentable {
    let handle: (WaveformPointerAction, CGPoint) -> Bool

    func makeNSView(context: Context) -> EventSurface { EventSurface() }

    func updateNSView(_ view: EventSurface, context: Context) { view.handle = handle }

    static func dismantleNSView(_ view: EventSurface, coordinator: ()) { view.disconnect() }

    final class EventSurface: NSView {
        var handle: ((WaveformPointerAction, CGPoint) -> Bool)?
        private var monitor: Any?
        private var heldKeys: [UInt16: WaveformPointerAction.FixedAxisChange] = [:]

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(clearKeys),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown, .keyUp]) { [weak self] event in
                self?.consume(event) == true ? nil : event
            }
        }

        func disconnect() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self)
            clearKeys()
        }

        @objc private func clearKeys() { heldKeys.removeAll() }

        private func consume(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil else { return false }
            if event.type == .keyUp {
                heldKeys.removeValue(forKey: event.keyCode)
                return false
            }
            if event.type == .keyDown {
                guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                      !(window.firstResponder is NSTextView) else { return false }
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "z": heldKeys[event.keyCode] = .scale
                case "x": heldKeys[event.keyCode] = .shift
                default: break
                }
                return false
            }

            let location = convert(event.locationInWindow, from: nil)
            guard bounds.contains(location), let handle else { return false }
            let command = event.modifierFlags.contains(.command)
            if event.type == .leftMouseDown { return command && handle(.inspectTime, location) }
            let delta = event.scrollingDeltaY == 0 ? event.scrollingDeltaX : event.scrollingDeltaY
            guard delta != 0 else { return false }
            let steps = min(3, max(-3, event.hasPreciseScrollingDeltas ? delta / 24 : delta))
            let fixedAxis: WaveformPointerAction.FixedAxisChange? = heldKeys.values.contains(.scale) ? .scale : heldKeys.values.first
            return handle(.scroll(steps: steps, zoomAtPointer: command, fixedAxis: fixedAxis), location)
        }
    }
}
