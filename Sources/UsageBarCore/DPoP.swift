import CryptoKit
import Foundation

extension Data {
  public var base64URLString: String {
    base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

public enum DPoPError: Error, LocalizedError, Equatable {
  case invalidURL
  case invalidPublicKey

  public var errorDescription: String? {
    switch self {
    case .invalidURL: return "Invalid DPoP target URL."
    case .invalidPublicKey: return "Invalid P-256 public key representation."
    }
  }
}

public struct DPoPSigner: Sendable {
  public let keyData: Data
  public let keyKind: KeyStorageKind

  public init(keyData: Data, keyKind: KeyStorageKind) {
    self.keyData = keyData
    self.keyKind = keyKind
  }

  public init(session: Session) {
    self.keyData = session.key
    self.keyKind = session.effectiveKeyKind
  }

  public static func generate(preferSecureEnclave: Bool = true) throws -> DPoPSigner {
    if preferSecureEnclave, SecureEnclave.isAvailable {
      if let seKey = try? SecureEnclave.P256.Signing.PrivateKey() {
        return DPoPSigner(keyData: seKey.dataRepresentation, keyKind: .secureEnclave)
      }
    }
    let key = P256.Signing.PrivateKey()
    return DPoPSigner(keyData: key.rawRepresentation, keyKind: .raw)
  }

  /// Normalizes `htu` per RFC 9449 §4.2 (strip query and fragment).
  public static func normalizeHTU(_ url: URL) throws -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.scheme != nil, components.host != nil
    else {
      throw DPoPError.invalidURL
    }
    components.query = nil
    components.fragment = nil
    guard let normalized = components.string else {
      throw DPoPError.invalidURL
    }
    return normalized
  }

  public func publicKeyX963() throws -> Data {
    switch keyKind {
    case .raw:
      let key = try P256.Signing.PrivateKey(rawRepresentation: keyData)
      return key.publicKey.x963Representation
    case .secureEnclave:
      let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: keyData)
      return key.publicKey.x963Representation
    }
  }

  public func jwkDictionary() throws -> [String: String] {
    let point = try publicKeyX963()
    guard point.count == 65, point.first == 0x04 else {
      throw DPoPError.invalidPublicKey
    }
    let x = point.dropFirst().prefix(32).base64URLString
    let y = point.suffix(32).base64URLString
    return [
      "crv": "P-256",
      "kty": "EC",
      "x": x,
      "y": y,
    ]
  }

  public func jwkThumbprint() throws -> String {
    let jwk = try jwkDictionary()
    let canonical =
      "{\"crv\":\"\(jwk["crv"]!)\",\"kty\":\"\(jwk["kty"]!)\",\"x\":\"\(jwk["x"]!)\",\"y\":\"\(jwk["y"]!)\"}"
    return Data(SHA256.hash(data: Data(canonical.utf8))).base64URLString
  }

  public func proof(
    for url: URL,
    method: String = "POST",
    accessTokenBinding: String? = nil,
    now: Date = Date(),
    jti: String = UUID().uuidString
  ) throws -> String {
    let htu = try Self.normalizeHTU(url)
    let jwk = try jwkDictionary()

    let header: [String: Any] = [
      "typ": "dpop+jwt",
      "alg": "ES256",
      "jwk": jwk,
    ]
    var claims: [String: Any] = [
      "htm": method.uppercased(),
      "htu": htu,
      "iat": Int(now.timeIntervalSince1970),
      "jti": jti,
    ]
    if let accessTokenBinding {
      claims["ath"] = Data(SHA256.hash(data: Data(accessTokenBinding.utf8))).base64URLString
    }

    let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
    let claimsData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    let signingInput = headerData.base64URLString + "." + claimsData.base64URLString
    let rawSig = try sign(Data(signingInput.utf8))
    return signingInput + "." + rawSig.base64URLString
  }

  private func sign(_ message: Data) throws -> Data {
    switch keyKind {
    case .raw:
      let key = try P256.Signing.PrivateKey(rawRepresentation: keyData)
      return try key.signature(for: message).rawRepresentation
    case .secureEnclave:
      let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: keyData)
      return try key.signature(for: message).rawRepresentation
    }
  }
}
