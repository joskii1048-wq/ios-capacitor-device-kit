import Foundation
import Security
import Capacitor

/// Same-device foreground credential. Never sync the key through iCloud Keychain.
/// Unavailability while locked is transient, distinct from errSecItemNotFound.
@objc(LumaSessionPlugin)
public final class LumaSessionPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "LumaSessionPlugin"
    public let jsName = "LumaSession"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "read", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "save", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "forget", returnType: CAPPluginReturnPromise)
    ]

    private let queue = DispatchQueue(label: "app.luma.messenger.identity")
    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "app.luma.messenger") + ".identity",
            kSecAttrAccount as String: "active-device-v1",
            kSecAttrSynchronizable as String: false
        ]
    }

    @objc public func read(_ call: CAPPluginCall) {
        queue.async {
            var query = self.item
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound {
                call.resolve(["value": ""])
                return
            }
            guard status == errSecSuccess, let bytes = result as? Data,
                  let value = String(data: bytes, encoding: .utf8) else {
                call.reject("Связка ключей недоступна. Разблокируйте устройство и повторите попытку")
                return
            }
            call.resolve(["value": value])
        }
    }

    @objc public func save(_ call: CAPPluginCall) {
        guard let value = call.getString("value"), !value.isEmpty,
              let data = value.data(using: .utf8), data.count <= 4096 else {
            call.reject("Некорректная запись входа")
            return
        }
        queue.async {
            let item = self.item
            let update: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            var status = SecItemUpdate(item as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                let fresh = item.merging(update) { _, value in value }
                status = SecItemAdd(fresh as CFDictionary, nil)
            }
            if status == errSecSuccess {
                call.resolve()
            } else {
                call.reject("Не удалось сохранить вход в Связке ключей")
            }
        }
    }

    @objc public func forget(_ call: CAPPluginCall) {
        queue.async {
            let status = SecItemDelete(self.item as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound {
                call.resolve()
            } else {
                call.reject("Не удалось удалить сохранённый вход")
            }
        }
    }
}
