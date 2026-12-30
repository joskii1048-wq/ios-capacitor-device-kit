import Foundation
import Capacitor
import CoreNFC

@objc(LumaNfcPlugin)
public final class LumaNfcPlugin: CAPPlugin, CAPBridgedPlugin, NFCTagReaderSessionDelegate {
    public let identifier = "LumaNfcPlugin"
    public let jsName = "LumaNfc"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "read", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise)
    ]
    private var reader: NFCTagReaderSession?
    private var pending: CAPPluginCall?

    @objc func read(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            guard self.pending == nil, NFCTagReaderSession.readingAvailable,
                  let session = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: .main)
            else { call.reject("Считывание NFC недоступно"); return }
            self.pending = call
            self.reader = session
            session.alertMessage = "Поднесите верх iPhone к телефону Android с открытой карточкой Luma"
            session.begin()
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.reader?.invalidate()
            self.pending?.reject("Сканирование завершено")
            self.pending = nil
            self.reader = nil
            call.resolve()
        }
    }

    public func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    public func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        guard session === reader else { return }
        pending?.reject("Сканирование NFC завершено")
        reader = nil
        pending = nil
    }

    public func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard session === reader, tags.count == 1, let tag = tags.first, case let .iso7816(card) = tag,
              card.initialSelectedAID.uppercased() == "F04C554D41012601"
        else { session.invalidate(errorMessage: "Откройте на Android передачу контакта в Luma"); return }
        session.connect(to: tag) { [weak self] error in
            guard error == nil else { session.invalidate(errorMessage: "Телефон вне зоны действия"); return }
            let request = NFCISO7816APDU(instructionClass: 0x80, instructionCode: 0xCA,
                                         p1Parameter: 0, p2Parameter: 0, data: Data(), expectedResponseLength: 256)
            card.sendCommand(apdu: request) { data, sw1, sw2, error in
                DispatchQueue.main.async {
                    guard let self = self, session === self.reader else { return }
                    guard error == nil, sw1 == 0x90, sw2 == 0,
                          let handle = String(data: data, encoding: .ascii),
                          handle.range(of: "^[a-z0-9_]{3,32}$", options: .regularExpression) != nil
                    else { session.invalidate(errorMessage: "Не удалось получить контакт"); return }
                    self.pending?.resolve(["handle": handle])
                    self.pending = nil
                    self.reader = nil
                    session.alertMessage = "Получен никнейм @" + handle
                    session.invalidate()
                }
            }
        }
    }
}
