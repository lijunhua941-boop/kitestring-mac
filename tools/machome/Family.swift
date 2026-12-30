import Foundation
import Security

enum FamilyKey {
  static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: NSUserName(),
      kSecAttrService as String: "org.kitestring.MacHome.pairing",
    ]
  }
  static func check(_ code: OSStatus) throws {
    if code != errSecSuccess {
      throw NSError(
        domain: NSOSStatusErrorDomain, code: Int(code),
        userInfo: [
          NSLocalizedDescriptionKey: (SecCopyErrorMessageString(code, nil) as String?) ?? "无法访问钥匙串"
        ])
    }
  }
  static func read() throws -> String {
    var q = query
    q[kSecReturnData as String] = true
    var ref: CFTypeRef?
    let rc = SecItemCopyMatching(q as CFDictionary, &ref)
    if rc == errSecItemNotFound { return "" }
    try check(rc)
    return (ref as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
  }
  static func save(_ value: String) throws {
    var q = query
    q[kSecValueData as String] = Data(value.utf8)
    let rc = SecItemAdd(q as CFDictionary, nil)
    if rc == errSecDuplicateItem {
      try check(
        SecItemUpdate(
          query as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary))
    } else {
      try check(rc)
    }
  }
  static func clear() throws {
    let rc = SecItemDelete(query as CFDictionary)
    if rc != errSecItemNotFound { try check(rc) }
  }
}
