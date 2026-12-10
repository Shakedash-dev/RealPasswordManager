import CryptoKit
import Flutter
import LocalAuthentication
import Security
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var keystore: RpmKeystore?
  private var system: RpmSystem?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RpmBridge") else {
      return
    }
    let messenger = registrar.messenger()
    let ks = RpmKeystore()
    let sys = RpmSystem()
    FlutterMethodChannel(name: "rpm/keystore", binaryMessenger: messenger)
      .setMethodCallHandler(ks.handle)
    FlutterMethodChannel(name: "rpm/system", binaryMessenger: messenger)
      .setMethodCallHandler(sys.handle)
    keystore = ks
    system = sys
  }
}

// MARK: - Secure Enclave keys

/// Errors reported to Dart with the same codes as the Android bridge.
struct BridgeError: Error {
  let code: String
  let message: String?
  init(_ code: String, _ message: String? = nil) {
    self.code = code
    self.message = message
  }
}

/// Elliptic-curve keys in the Secure Enclave (P-256, non-exportable).
/// Sealing is ECIES (X9.63 SHA-256, AES-GCM) to the key's public half; only
/// the enclave can open. The AAD is bound by sealing SHA-256(aad) in front of
/// the data and checking it on open.
enum Enclave {
  static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM

  /// Keys exist in the enclave on a device. The simulator has none: there
  /// (development and CI only) software keys stand in, without user
  /// presence, so the channel can be exercised.
  static var isSimulator: Bool {
    #if targetEnvironment(simulator)
      return true
    #else
      return false
    #endif
  }

  static func tag(_ name: String) -> Data { Data("dev.rpm.keeper.\(name)".utf8) }

  static func create(name: String, flags: SecAccessControlCreateFlags) throws {
    var err: Unmanaged<CFError>?
    var keyFlags = flags
    if !isSimulator { keyFlags.insert(.privateKeyUsage) }
    let accessFlags: SecAccessControlCreateFlags = isSimulator ? [] : keyFlags
    guard
      let access = SecAccessControlCreateWithFlags(
        kCFAllocatorDefault,
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        accessFlags,
        &err
      )
    else { throw BridgeError("keystore_error", "access control: \(String(describing: err))") }
    var attrs: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
      kSecPrivateKeyAttrs as String: [
        kSecAttrIsPermanent as String: true,
        kSecAttrApplicationTag as String: tag(name),
        kSecAttrAccessControl as String: access,
      ],
    ]
    if !isSimulator { attrs[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave }
    guard SecKeyCreateRandomKey(attrs as CFDictionary, &err) != nil else {
      throw BridgeError("keystore_error", "create: \(String(describing: err?.takeRetainedValue()))")
    }
  }

  static func query(_ name: String, context: LAContext? = nil) -> [String: Any] {
    var q: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrApplicationTag as String: tag(name),
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecReturnRef as String: true,
    ]
    if let c = context { q[kSecUseAuthenticationContext as String] = c }
    return q
  }

  static func find(_ name: String, context: LAContext? = nil) -> SecKey? {
    var out: CFTypeRef?
    let s = SecItemCopyMatching(query(name, context: context) as CFDictionary, &out)
    guard s == errSecSuccess, let k = out else { return nil }
    return (k as! SecKey)
  }

  static func exists(_ name: String) -> Bool {
    var q = query(name)
    q[kSecReturnRef as String] = false
    q[kSecReturnAttributes as String] = true
    // Do not ask for the user: existence only.
    let ctx = LAContext()
    ctx.interactionNotAllowed = true
    q[kSecUseAuthenticationContext as String] = ctx
    let s = SecItemCopyMatching(q as CFDictionary, nil)
    return s == errSecSuccess || s == errSecInteractionNotAllowed
  }

  static func delete(_ name: String) {
    var q = query(name)
    q.removeValue(forKey: kSecReturnRef as String)
    SecItemDelete(q as CFDictionary)
  }

  static func seal(_ name: String, data: Data, aad: Data) throws -> Data {
    guard let priv = find(name, context: noPrompt()), let pub = SecKeyCopyPublicKey(priv) else {
      throw BridgeError("no_key", name)
    }
    var payload = Data(SHA256.hash(data: aad))
    payload.append(data)
    defer { payload.resetBytes(in: 0..<payload.count) }
    var err: Unmanaged<CFError>?
    guard let out = SecKeyCreateEncryptedData(pub, algorithm, payload as CFData, &err) else {
      throw BridgeError("keystore_error", "seal: \(String(describing: err?.takeRetainedValue()))")
    }
    return out as Data
  }

  /// Opens with the private key. With [context] set, the enclave asks for
  /// Face ID / Touch ID itself (once, for this operation).
  static func open(_ name: String, sealed: Data, aad: Data, context: LAContext?) throws -> Data {
    guard let priv = find(name, context: context) else {
      if exists(name) { throw BridgeError("denied", "cancelled") }
      throw BridgeError("invalidated")
    }
    var err: Unmanaged<CFError>?
    guard let plain = SecKeyCreateDecryptedData(priv, algorithm, sealed as CFData, &err) as Data?
    else {
      let e = err?.takeRetainedValue()
      let code = e.map { CFErrorGetCode($0) } ?? 0
      if code == Int(errSecUserCanceled) || code == Int(errSecAuthFailed)
        || code == LAError.userCancel.rawValue || code == LAError.appCancel.rawValue
        || code == LAError.systemCancel.rawValue || code == LAError.authenticationFailed.rawValue
      {
        throw BridgeError("denied", "cancelled")
      }
      throw BridgeError("unwrap_failed")
    }
    var p = plain
    defer { p.resetBytes(in: 0..<p.count) }
    let want = Data(SHA256.hash(data: aad))
    guard p.count >= 32 else { throw BridgeError("unwrap_failed") }
    var diff: UInt8 = 0
    for i in 0..<32 { diff |= p[p.startIndex + i] ^ want[want.startIndex + i] }
    guard diff == 0 else { throw BridgeError("unwrap_failed") }
    return Data(p.suffix(from: p.startIndex + 32))
  }

  static func noPrompt() -> LAContext {
    let c = LAContext()
    c.interactionNotAllowed = true
    return c
  }
}

/// Per-entry keys, served on the `rpm/keystore` channel. Each entry key is
/// in the Secure Enclave and needs Face ID / Touch ID for every open
/// (`biometryCurrentSet`: invalidated when a new face or finger is enrolled).
/// Sealing asks for Face ID / Touch ID first too, as on Android.
/// `biometric+pin` also asks for the device passcode.
final class RpmKeystore {
  private let queue = DispatchQueue(label: "dev.rpm.keystore")

  func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let a = call.arguments as? [String: Any] ?? [:]
    guard let alias = a["alias"] as? String, alias.hasPrefix("rpm_e_") else {
      return result(FlutterError(code: "bad_args", message: "alias", details: nil))
    }
    let name = "entry.\(alias)"
    queue.async {
      do {
        let out: Any?
        switch call.method {
        case "createKey":
          if Enclave.exists(name) { throw BridgeError("keystore_error", "alias exists") }
          let pin = (a["auth"] as? String) == "biometric+pin"
          let flags: SecAccessControlCreateFlags =
            pin ? [.biometryCurrentSet, .and, .devicePasscode] : [.biometryCurrentSet]
          try Enclave.create(name: name, flags: flags)
          UserDefaults.standard.set(pin, forKey: "auth.\(alias)")
          out = nil
        case "containsKey":
          out = Enclave.exists(name)
        case "deleteKey":
          Enclave.delete(name)
          UserDefaults.standard.removeObject(forKey: "auth.\(alias)")
          out = nil
        case "seal", "open":
          guard let data = (a["data"] as? FlutterStandardTypedData)?.data,
            let aad = (a["aad"] as? FlutterStandardTypedData)?.data
          else { throw BridgeError("bad_args", "data") }
          let reason = Self.reason(a)
          if call.method == "seal" {
            try Self.presence(reason, pin: UserDefaults.standard.bool(forKey: "auth.\(alias)"))
            out = FlutterStandardTypedData(bytes: try Enclave.seal(name, data: data, aad: aad))
          } else {
            let ctx = LAContext()
            ctx.localizedReason = reason
            ctx.touchIDAuthenticationAllowableReuseDuration = 0
            ctx.localizedCancelTitle = "Deny"
            out = FlutterStandardTypedData(
              bytes: try Enclave.open(
                name, sealed: data, aad: aad, context: Enclave.isSimulator ? nil : ctx))
          }
        default:
          DispatchQueue.main.async { result(FlutterMethodNotImplemented) }
          return
        }
        DispatchQueue.main.async { result(out) }
      } catch let e as BridgeError {
        DispatchQueue.main.async {
          result(FlutterError(code: e.code, message: e.message, details: nil))
        }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "keystore_error", message: "\(error)", details: nil))
        }
      }
    }
  }

  static func reason(_ a: [String: Any]) -> String {
    let t = a["title"] as? String ?? "RPM"
    let s = a["subtitle"] as? String ?? ""
    return s.isEmpty ? t : "\(t). \(s)"
  }

  /// Face ID / Touch ID (and the passcode for biometric+pin), blocking.
  static func presence(_ reason: String, pin: Bool) throws {
    if Enclave.isSimulator { return }
    func eval(_ policy: LAPolicy) throws {
      let ctx = LAContext()
      ctx.localizedCancelTitle = "Deny"
      let sem = DispatchSemaphore(value: 0)
      var ok = false
      ctx.evaluatePolicy(policy, localizedReason: reason) { success, _ in
        ok = success
        sem.signal()
      }
      sem.wait()
      if !ok { throw BridgeError("denied", "cancelled") }
    }
    try eval(.deviceOwnerAuthenticationWithBiometrics)
    if pin { try eval(.deviceOwnerAuthentication) }
  }
}

// MARK: - System

/// Everything else the keeper needs, on the `rpm/system` channel. iPhone
/// apps cannot run a background service: the "service" calls do nothing,
/// and a request is handled while the app is open (the computer waits).
final class RpmSystem: NSObject {
  private var cover: UIView?
  private var secure = false
  private var frontWaiters: [(Bool) -> Void] = []

  override init() {
    super.init()
    let nc = NotificationCenter.default
    nc.addObserver(
      self, selector: #selector(willResign), name: UIApplication.willResignActiveNotification,
      object: nil)
    nc.addObserver(
      self, selector: #selector(didBecomeActive),
      name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let a = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "filesDir":
      do { result(try Self.filesDir()) } catch {
        result(FlutterError(code: "io", message: "\(error)", details: nil))
      }
    case "wrapDevice", "unwrapDevice":
      guard let data = (a["data"] as? FlutterStandardTypedData)?.data else {
        return result(FlutterError(code: "bad_args", message: "data", details: nil))
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let out =
            call.method == "wrapDevice" ? try Self.wrapDevice(data) : try Self.unwrapDevice(data)
          DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: out)) }
        } catch let e as BridgeError {
          DispatchQueue.main.async {
            result(FlutterError(code: e.code, message: e.message, details: nil))
          }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "keystore_error", message: "\(error)", details: nil))
          }
        }
      }
    case "deviceName":
      result(UIDevice.current.name)
    case "startService", "stopService", "requestIgnoreBatteryOptimizations",
      "requestFullScreenIntent", "openStatusNotificationSettings":
      result(nil)
    case "isIgnoringBatteryOptimizations", "canUseFullScreenIntent":
      result(true)
    case "requestNotificationPermission":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
        DispatchQueue.main.async { result(ok) }
      }
    case "bringToFront":
      bringToFront(a, result)
    case "authenticate":
      authenticate(a, result)
    case "setSecure":
      secure = a["secure"] as? Bool ?? false
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Application Support/rpm, not backed up (the keys it refers to never
  /// leave this phone, so a backup could not open anything anyway).
  static func filesDir() throws -> String {
    let fm = FileManager.default
    var url = try fm.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("rpm", isDirectory: true)
    try fm.createDirectory(
      at: url, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    var v = URLResourceValues()
    v.isExcludedFromBackup = true
    try url.setResourceValues(v)
    return url.path
  }

  /// The keeper's Noise key at rest: sealed to an enclave key that needs no
  /// user presence (the listener uses it without a prompt), usable after the
  /// first unlock, never leaving this device.
  static let deviceKey = "device"

  static func wrapDevice(_ data: Data) throws -> Data {
    if !Enclave.exists(deviceKey) {
      try Enclave.create(name: deviceKey, flags: [])
    }
    return try Enclave.seal(deviceKey, data: data, aad: Data("rpm device".utf8))
  }

  static func unwrapDevice(_ data: Data) throws -> Data {
    try Enclave.open(deviceKey, sealed: data, aad: Data("rpm device".utf8), context: nil)
  }

  /// True at once if the app is in front. Otherwise a notification asks
  /// the user to open it; true once they do, false after the timeout.
  private func bringToFront(_ a: [String: Any], _ result: @escaping FlutterResult) {
    if UIApplication.shared.applicationState == .active { return result(true) }
    let content = UNMutableNotificationContent()
    content.title = a["title"] as? String ?? "RPM"
    content.body = a["subtitle"] as? String ?? "Open RPM to answer."
    content.sound = .default
    if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
    let id = "rpm-request"
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: id, content: content, trigger: nil))
    var done = false
    let finish: (Bool) -> Void = { ok in
      if done { return }
      done = true
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
      result(ok)
    }
    frontWaiters.append(finish)
    let ms = a["timeoutMs"] as? Int ?? 60000
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { finish(false) }
  }

  private func authenticate(_ a: [String: Any], _ result: @escaping FlutterResult) {
    if Enclave.isSimulator { return result(true) }
    let ctx = LAContext()
    ctx.localizedCancelTitle = "Deny"
    ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: RpmKeystore.reason(a)) {
      ok, _ in
      DispatchQueue.main.async { result(ok) }
    }
  }

  /// Hides the app in the app switcher while a secret screen is open
  /// (Android: FLAG_SECURE).
  @objc private func willResign() {
    guard secure, cover == nil, let w = Self.keyWindow() else { return }
    let v = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    v.frame = w.bounds
    v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    w.addSubview(v)
    cover = v
  }

  @objc private func didBecomeActive() {
    cover?.removeFromSuperview()
    cover = nil
    let waiters = frontWaiters
    frontWaiters = []
    for w in waiters { w(true) }
  }

  static func keyWindow() -> UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
  }
}
