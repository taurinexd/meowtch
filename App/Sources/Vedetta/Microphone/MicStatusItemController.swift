import AppKit
import Carbon.HIToolbox

/// The microphone in the menu bar: always there while the feature is on,
/// crossed out and red when the default input is muted. A click on it, or
/// F18 anywhere, mutes or unmutes. F18 because no Mac keyboard has it: the
/// dictation key (F5) can be mapped onto it with `hidutil`, which turns the
/// key into a one-press mute instead of the dictation prompt.
@MainActor
final class MicStatusItemController {
    static let shared = MicStatusItemController()

    private var statusItem: NSStatusItem?
    private var hotKey: GlobalHotKey?

    private init() {}

    /// Follows the Settings switch (`SettingsKey.micMuteEnabled`).
    func applySetting() {
        if UserDefaults.standard.bool(forKey: SettingsKey.micMuteEnabled) {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        statusItem = item

        let mic = MicrophoneMute.shared
        mic.onChange = { [weak self] muted in self?.render(muted: muted) }
        mic.start()
        render(muted: mic.isMuted)

        let hotKey = GlobalHotKey(keyCode: UInt32(kVK_F18), modifiers: 0) {
            MicrophoneMute.shared.toggle()
        }
        hotKey.register()
        self.hotKey = hotKey
    }

    private func stop() {
        hotKey?.unregister()
        hotKey = nil
        MicrophoneMute.shared.onChange = nil
        MicrophoneMute.shared.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    @objc private func toggle() {
        MicrophoneMute.shared.toggle()
    }

    private func render(muted: Bool) {
        guard let button = statusItem?.button else { return }
        let image = NSImage(
            systemSymbolName: muted ? "mic.slash.fill" : "mic.fill",
            accessibilityDescription: muted ? "Microphone muted" : "Microphone on"
        )
        // The menu bar ignores a tint on template images: muted is drawn red
        // in the symbol itself (not a template, so it stays red in dark and
        // light bars); on, it stays a template and follows the bar.
        if muted, let red = image?.withSymbolConfiguration(.init(paletteColors: [.systemRed])) {
            red.isTemplate = false
            button.image = red
        } else {
            image?.isTemplate = true
            button.image = image
        }
        button.toolTip = muted ? "Microphone muted — click or press F18 to unmute" : "Microphone on — click or press F18 to mute"
    }
}
