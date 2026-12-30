import AVFoundation
import Capacitor
import UIKit

/// Temporarily override the output of the active WebRTC call. The WebView owns capture.
@objc(LumaAudioRoutePlugin)
public final class LumaAudioRoutePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "LumaAudioRoutePlugin"
    public let jsName = "LumaAudioRoute"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "setSpeaker", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reset", returnType: CAPPluginReturnPromise)
    ]

    private struct Original {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    private let session = AVAudioSession.sharedInstance()
    private var original: Original?
    private var wanted: Bool?
    private var pending: CAPPluginCall?
    private var headsetInUse: Bool {
        session.currentRoute.outputs.contains {
            $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
        }
    }

    public override func load() {
        NotificationCenter.default.addObserver(self, selector: #selector(suspendRoute),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumeRoute),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    private func apply(_ enabled: Bool) throws {
        if original == nil {
            original = Original(category: session.category, mode: session.mode, options: session.categoryOptions)
        }
        // voiceChat allows the system to route to an attached hands-free device.
        // The override is temporary and does not change the default for later playback.
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [])
        try session.setActive(true)
        try session.overrideOutputAudioPort(enabled ? .speaker : .none)
    }

    @objc func setSpeaker(_ call: CAPPluginCall) {
        guard let enabled = call.getBool("enabled") else {
            call.reject("Выберите режим громкой связи")
            return
        }
        DispatchQueue.main.async {
            self.pending?.reject("Переключение звука отменено")
            self.pending = nil
            do {
                let initial = call.getBool("initial") ?? (self.wanted == nil)
                let loud = enabled && !(initial && self.headsetInUse)
                try self.apply(loud)
                self.wanted = loud
                self.pending = call
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard self.pending === call else { return }
                    self.pending = nil
                    let outputs = self.session.currentRoute.outputs
                    guard !outputs.isEmpty else {
                        self.wanted = nil
                        self.suspendRoute()
                        call.reject("Сейчас нет доступного аудиовыхода")
                        return
                    }
                    call.resolve(["speaker": outputs.contains { $0.portType == .builtInSpeaker }])
                }
            } catch {
                self.wanted = nil
                self.suspendRoute()
                call.reject("Не удалось переключить звук. Проверьте гарнитуру и повторите попытку")
            }
        }
    }

    @objc private func suspendRoute() {
        pending?.reject("Переключение звука отменено")
        pending = nil
        guard let previous = original else { return }
        original = nil
        try? session.overrideOutputAudioPort(.none)
        if previous.category != .playAndRecord {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        try? session.setCategory(previous.category, mode: previous.mode, options: previous.options)
    }

    @objc private func resumeRoute() {
        guard original == nil, let enabled = wanted else { return }
        do {
            let loud = enabled && !headsetInUse
            try apply(loud)
            wanted = loud
        } catch {
            suspendRoute()
        }
    }

    @objc func reset(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.wanted = nil
            self.suspendRoute()
            call.resolve()
        }
    }
}
