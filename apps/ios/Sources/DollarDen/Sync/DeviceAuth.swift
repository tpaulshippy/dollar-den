import CryptoKit
import Foundation
import Security

/// Device identity for the blind `sync` transport.
///
/// - `deviceId` is a UUID string in UserDefaults (`den.dollar.device.id`).
/// - The Ed25519 private seed (32B) lives in the Keychain as a generic
///   password (`service "den.dollar.device"`, `account "ed25519"`,
///   `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`). The public key is
///   derived, never stored.
/// - `enrollIfNeeded(baseURL:householdHash:inviteCode:)` POSTs
///   `/devices` with the household binding. Idempotent on rejoin:
///   200/201 ok; 403 means the occupied household needs a fresh server
///   invite (no rotation — ask the host); 409/410 rotate the deviceId
///   (+ fresh keypair) and retry once.
/// - `sign(method:pathAndQuery:ts:body:)` returns std-base64 Ed25519 over
///   `METHOD\npath+query\nts\nhex(SHA256(body))` (hex lowercase).
public enum DeviceAuth {
  public static let deviceIDKey = "den.dollar.device.id"
  public static let service = "den.dollar.device"
  public static let account = "ed25519"

  public enum AuthError: Error, Equatable, LocalizedError {
    case missingIdentity
    case http(Int)
    case keychain(OSStatus)
    /// Revoke reached the server (200) but rotating to fresh local
    /// credentials failed. The device IS removed; the new identity heals
    /// on the next `ensureCredentials()` (next sync).
    case rotationFailed
    /// Revoke's outcome is unknown: the request failed in transport and
    /// the follow-up probe was also inconclusive. The server may have
    /// committed the revocation.
    case revokeUncertain

    public var errorDescription: String? {
      switch self {
      case .missingIdentity:
        return "This device has no device identity yet — tap Sync again or re-install."
      case .http(let code):
        switch code {
        case 401:
          return "Not enrolled (401) — join with a fresh server code from the host."
        case 403:
          return "Forbidden (403) — the household needs a fresh server invite from the host."
        case 409:
          return "Device conflict (409) — this device was re-enrolled; try again."
        case 410:
          return "Device retired (410) — this device was removed; re-join with a fresh code."
        case 429:
          return "Rate limited (429) — wait a moment and try again."
        case 500...599:
          return "Server error (\(code)) — try again later."
        case -1:
          return "No server response — check the connection and try again."
        default:
          return "Sync failed (HTTP \(code)) — check the connection and try again."
        }
      case .keychain(let status):
        return "Keychain error (code \(status))"
      case .rotationFailed:
        return "Removed on the server, but saving the new identity failed — it will heal on the next sync."
      case .revokeUncertain:
        return "Couldn't confirm the removal — the server may have removed this device. Tap Sync now to check."
      }
    }
  }

  /// Credentials held in UserDefaults (deviceId) + Keychain (private seed).
  public struct Credentials: Sendable {
    public var deviceId: UUID
    public var privateKey: Curve25519.Signing.PrivateKey

    public init(deviceId: UUID, privateKey: Curve25519.Signing.PrivateKey) {
      self.deviceId = deviceId
      self.privateKey = privateKey
    }

    public var publicKeyData: Data {
      Data(privateKey.publicKey.rawRepresentation)
    }

    public var publicKeyB64: String {
      publicKeyData.base64EncodedString()
    }
  }

  // MARK: - Storage

  public static var currentDeviceId: UUID? {
    guard let raw = UserDefaults.standard.string(forKey: deviceIDKey) else { return nil }
    return UUID(uuidString: raw)
  }

  @discardableResult
  public static func ensureDeviceId() -> UUID {
    if let existing = currentDeviceId { return existing }
    let fresh = UUID()
    UserDefaults.standard.set(fresh.uuidString, forKey: deviceIDKey)
    return fresh
  }

  /// Mint a fresh deviceId + keypair, replacing the old ones. Used on
  /// 409/410 from enrollment (server rejected this device).
  @discardableResult
  public static func rotateCredentials() throws -> Credentials {
    let fresh = UUID()
    UserDefaults.standard.set(fresh.uuidString, forKey: deviceIDKey)
    deletePrivateSeed()
    let key = Curve25519.Signing.PrivateKey()
    try storePrivateSeed(Data(key.rawRepresentation))
    return Credentials(deviceId: fresh, privateKey: key)
  }

  public static func loadCredentials() throws -> Credentials {
    guard let id = currentDeviceId else { throw AuthError.missingIdentity }
    guard let seed = loadPrivateSeed() else { throw AuthError.missingIdentity }
    do {
      let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
      return Credentials(deviceId: id, privateKey: key)
    } catch {
      throw AuthError.missingIdentity
    }
  }

  @discardableResult
  public static func ensureCredentials() throws -> Credentials {
    if let creds = try? loadCredentials() { return creds }
    let id = ensureDeviceId()
    if let seed = loadPrivateSeed(), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) {
      return Credentials(deviceId: id, privateKey: key)
    }
    let key = Curve25519.Signing.PrivateKey()
    try storePrivateSeed(Data(key.rawRepresentation))
    return Credentials(deviceId: id, privateKey: key)
  }

  static func loadPrivateSeed() -> Data? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
      return nil
    }
    guard let data = item as? Data, data.count == 32 else { return nil }
    return data
  }

  static func storePrivateSeed(_ seed: Data) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
    let add: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecValueData as String: seed,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess else { throw AuthError.keychain(status) }
  }

  static func deletePrivateSeed() {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
  }

  /// For test cleanup.
  static func deleteIdentity() {
    UserDefaults.standard.removeObject(forKey: deviceIDKey)
    deletePrivateSeed()
  }

  // MARK: - Canonical + signing

  /// Lowercase hex of SHA256(body).
  public static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  /// `METHOD\npath+query\nts\nhex(SHA256(body))`.
  public static func canonicalString(
    method: String, pathAndQuery: String, ts: String, body: Data
  ) -> String {
    "\(method)\n\(pathAndQuery)\n\(ts)\n\(sha256Hex(body))"
  }

  /// Sign the canonical string for a request. Returns the deviceId used and
  /// the std-base64 signature.
  public static func sign(
    method: String, pathAndQuery: String, ts: String, body: Data
  ) throws -> (deviceId: UUID, signature: String) {
    let creds = try loadCredentials()
    let canonical = canonicalString(method: method, pathAndQuery: pathAndQuery, ts: ts, body: body)
    let sig = try creds.privateKey.signature(for: Data(canonical.utf8))
    return (creds.deviceId, Data(sig).base64EncodedString())
  }

  // MARK: - Enrollment

  struct EnrollRequest: Encodable {
    var deviceId: String
    var publicKey: String
    var householdHash: String
    var inviteCode: String?
  }

  struct InviteResponse: Decodable {
    var status: String
    var data: InviteData
  }

  struct InviteData: Decodable {
    var code: String
    var expiresAt: String
  }

  struct DevicesResponse: Decodable {
    var status: String
    var data: DevicesData
  }

  struct DevicesData: Decodable {
    var devices: [EnrolledDevicePayload]
  }

  struct EnrolledDevicePayload: Decodable {
    var deviceId: String
    // Optional on the wire: one null row must not fail the whole list
    // decode (schema says NOT NULL today, but decode stays forgiving).
    var displayName: String?
    var boundAt: Int?
  }

  /// One enrolled device as listed by `GET /sync/:hash/devices`:
  /// active (non-revoked) devices bound to the household, ordered by
  /// `bound_at` (device_id tie-break for same-second binds).
  /// `boundAt` is the server's unix-seconds bind time (nil when missing).
  public struct EnrolledDevice: Sendable, Equatable, Identifiable {
    public var id: String { deviceId }
    public var deviceId: String
    public var displayName: String
    public var boundAt: Date?

    /// Human label: the display name when set, else a short device-id
    /// prefix (never the full id — it is a bearer-adjacent identifier).
    public var label: String {
      displayName.isEmpty ? "Device …\(deviceId.suffix(4))" : displayName
    }
  }

  /// Household-bound server invite minted by `mintInviteCode` (single-use,
  /// 24h). Distinct from the kc3 file-key invite: this authorizes
  /// *enrollment* and carries no key material.
  public struct ServerInvite: Sendable {
    public var code: String
    public var expiresAt: String
  }

  /// POST `{baseURL}/devices` with `{deviceId, publicKey, householdHash,
  /// inviteCode?}`. The first device claims the household openly; later
  /// joins and household switches need the `inviteCode` from
  /// `mintInviteCode` on an already-bound device.
  /// 200/201 → ok. 403 → the household is occupied and the code is missing
  /// or invalid: surfaces as `AuthError.http(403)` (rotating cannot fix it —
  /// ask the host for a fresh code). 409/410 → rotate deviceId (+ fresh
  /// keypair) and retry once; only 200/201 return — a rejected retry throws
  /// `AuthError.http(retry)`. Anything else → `AuthError.http(status)`.
  public static func enrollIfNeeded(
    baseURL: URL, householdHash: String, inviteCode: String? = nil,
    session: URLSession = .shared
  ) async throws {
    var creds = try ensureCredentials()
    let url = baseURL.appendingPathComponent("devices")
    func post(_ c: Credentials, code: String?) async throws -> Int {
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(
        EnrollRequest(
          deviceId: c.deviceId.uuidString, publicKey: c.publicKeyB64,
          householdHash: householdHash, inviteCode: code))
      let (_, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else { return -1 }
      return http.statusCode
    }
    let status = try await post(creds, code: inviteCode)
    switch status {
    case 200, 201:
      return
    case 403:
      throw AuthError.http(status)
    case 409, 410:
      creds = try rotateCredentials()
      let retry = try await post(creds, code: inviteCode)
      switch retry {
      case 200, 201:
        return
      default:
        throw AuthError.http(retry)
      }
    default:
      throw AuthError.http(status)
    }
  }

  /// POST `{baseURL}/sync/:hash/invites` (device-signed): mint a
  /// single-use 24h server invite for a joining device. The caller must
  /// already be enrolled and bound to `householdHash` (else 401/403).
  public static func mintInviteCode(
    baseURL: URL, householdHash: String, session: URLSession = .shared
  ) async throws -> ServerInvite {
    let creds = try ensureCredentials()
    let url = baseURL.appendingPathComponent("sync/\(householdHash)/invites")
    let (data, http) = try await signedRequest(
      method: "POST", url: url, credentials: creds, session: session)
    guard http.statusCode == 201 else { throw AuthError.http(http.statusCode) }
    let decoded = try JSONDecoder().decode(InviteResponse.self, from: data)
    return ServerInvite(code: decoded.data.code, expiresAt: decoded.data.expiresAt)
  }

  /// Sign a device-authenticated request with an (usually empty) body.
  /// Shared by the mint + list + revoke calls. The server requires a
  /// strictly-increasing timestamp, so a 401 may just mean this attempt
  /// signed within the same millisecond as the previous request — retry
  /// ONCE with a fresh timestamp before surfacing the 401 (a 401 means
  /// the request was not authenticated, so nothing was committed).
  private static func signedRequest(
    method: String, url: URL, credentials: Credentials, session: URLSession = .shared
  ) async throws -> (Data, HTTPURLResponse) {
    var attempt = 0
    while true {
      attempt += 1
      let body = Data()
      let ts = String(Int(Date().timeIntervalSince1970 * 1000))
      let pathAndQuery = SyncClient.signedPath(for: url)
      let canonical = canonicalString(
        method: method, pathAndQuery: pathAndQuery, ts: ts, body: body)
      let sig = Data(try credentials.privateKey.signature(for: Data(canonical.utf8)))
        .base64EncodedString()
      var request = URLRequest(url: url)
      request.httpMethod = method
      request.httpBody = body
      request.setValue(credentials.deviceId.uuidString, forHTTPHeaderField: "x-device-id")
      request.setValue(ts, forHTTPHeaderField: "x-device-ts")
      request.setValue(sig, forHTTPHeaderField: "x-device-sig")
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        throw AuthError.http(-1)
      }
      if http.statusCode != 401 || attempt >= 2 {
        return (data, http)
      }
    }
  }

  /// GET `{baseURL}/sync/:hash/devices` (device-signed): the active
  /// (non-revoked) devices bound to `householdHash`, ordered by `bound_at`
  /// (device_id tie-break). The caller must already be enrolled and
  /// bound (else 401/403).
  public static func listDevices(
    baseURL: URL, householdHash: String, session: URLSession = .shared
  ) async throws -> [EnrolledDevice] {
    let creds = try ensureCredentials()
    let url = baseURL.appendingPathComponent("sync/\(householdHash)/devices")
    let (data, http) = try await signedRequest(
      method: "GET", url: url, credentials: creds, session: session)
    guard http.statusCode == 200 else { throw AuthError.http(http.statusCode) }
    let decoded = try JSONDecoder().decode(DevicesResponse.self, from: data)
    return decoded.data.devices.map {
      EnrolledDevice(
        deviceId: $0.deviceId, displayName: $0.displayName ?? "",
        boundAt: ($0.boundAt ?? 0) > 0
          ? Date(timeIntervalSince1970: Double($0.boundAt ?? 0)) : nil)
    }
  }

  /// POST `{baseURL}/devices/:id/revoke` (device-signed): revoke THIS
  /// device's enrollment. The server only allows self-revocation (signer
  /// must equal the target), so there is no `target` parameter — the
  /// device list shows every enrolled device, but only this device's row
  /// offers removal. On success the local credentials rotate to a fresh
  /// deviceId + keypair: a revoked device re-enrolling gets 410, so
  /// rejoining means a NEW deviceId plus a fresh server code from the
  /// host — unless this was the household's only device, in which case
  /// the next Sync re-claims the empty household openly with the fresh
  /// deviceId.
  ///
  /// Outcome phases (a lost response must never strand the device
  /// half-revoked — retrying with revoked credentials can only 401):
  /// - a non-200 HTTP response is definite: nothing committed, rethrown;
  /// - a transport failure is ambiguous (the server may have committed
  ///   and the 200 died on the wire): probe with a signed device-list
  ///   GET — 200 means still enrolled (rethrow the original error),
  ///   401 means the revocation committed (rotate locally, succeed),
  ///   anything else throws `.revokeUncertain`;
  /// - after a committed revocation, a failed rotation throws
  ///   `.rotationFailed` (the device IS removed; the identity heals on
  ///   the next sync) — never a false "could not remove".
  public static func revokeThisDevice(
    baseURL: URL, householdHash: String, session: URLSession = .shared
  ) async throws {
    let creds = try ensureCredentials()
    let url = baseURL.appendingPathComponent("devices/\(creds.deviceId.uuidString)/revoke")
    var committed = false
    do {
      let (_, http) = try await signedRequest(
        method: "POST", url: url, credentials: creds, session: session)
      guard http.statusCode == 200 else { throw AuthError.http(http.statusCode) }
      committed = true
    } catch let authError as AuthError where authError != .http(-1) {
      // The server answered and did not commit (or signing failed
      // locally before anything was sent): definite, surface as-is.
      throw authError
    } catch {
      // Transport failure: the revocation may have committed. Probe with
      // a signed device-list GET under the same credentials: 200 means
      // still enrolled (surface the original error), 401 means revoked.
      let probeURL = baseURL.appendingPathComponent(
        "sync/\(householdHash)/devices")
      var probeStatus: Int?
      do {
        let (_, probe) = try await signedRequest(
          method: "GET", url: probeURL, credentials: creds, session: session)
        probeStatus = probe.statusCode
      } catch {
        probeStatus = nil
      }
      switch probeStatus {
      case .some(401):
        committed = true
      case .some(200):
        throw error
      default:
        throw AuthError.revokeUncertain
      }
    }
    if committed {
      do {
        _ = try rotateCredentials()
      } catch {
        throw AuthError.rotationFailed
      }
    }
  }
}
