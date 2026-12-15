import CryptoKit
import Foundation
import UsageBarCore

enum DPoPTests {
  static func rawKeyProofSignatureAndClaims() throws {
    let signer = try DPoPSigner.generate(preferSecureEnclave: false)
    try expectEqual(signer.keyKind, .raw)

    let targetURL = URL(string: "https://server.example.com/ws?wsTicket=abc&dpop=xyz#frag")!
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let jwt = try signer.proof(
      for: targetURL,
      method: "get",
      accessTokenBinding: "my-secret-token",
      now: now,
      jti: "test-jti-123"
    )

    let parts = jwt.split(separator: ".").map(String.init)
    try expectEqual(parts.count, 3)

    let headerData = try decodeBase64URL(parts[0])
    let payloadData = try decodeBase64URL(parts[1])
    let sigData = try decodeBase64URL(parts[2])

    let header = try unwrap(JSONSerialization.jsonObject(with: headerData) as? [String: Any])
    try expectEqual(header["typ"] as? String, "dpop+jwt")
    try expectEqual(header["alg"] as? String, "ES256")
    let jwk = try unwrap(header["jwk"] as? [String: String])
    try expectEqual(jwk["kty"], "EC")
    try expectEqual(jwk["crv"], "P-256")
    let xBytes = try decodeBase64URL(try unwrap(jwk["x"]))
    let yBytes = try decodeBase64URL(try unwrap(jwk["y"]))
    try expectEqual(xBytes.count, 32)
    try expectEqual(yBytes.count, 32)

    let payload = try unwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
    try expectEqual(payload["htm"] as? String, "GET")
    try expectEqual(payload["htu"] as? String, "https://server.example.com/ws")
    try expectEqual(payload["iat"] as? Int, 1_750_000_000)
    try expectEqual(payload["jti"] as? String, "test-jti-123")
    let expectedAth = Data(SHA256.hash(data: Data("my-secret-token".utf8))).base64URLString
    try expectEqual(payload["ath"] as? String, expectedAth)

    var uncompressed = Data([0x04])
    uncompressed.append(xBytes)
    uncompressed.append(yBytes)
    let pubKey = try P256.Signing.PublicKey(x963Representation: uncompressed)
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: sigData)
    let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
    try expect(pubKey.isValidSignature(signature, for: signingInput), "ES256 signature must verify")
  }

  static func secureEnclaveProofWhenAvailable() throws {
    guard SecureEnclave.isAvailable else { return }
    let signer = try DPoPSigner.generate(preferSecureEnclave: true)
    try expectEqual(signer.keyKind, .secureEnclave)

    let url = URL(string: "https://server.example.com/oauth/token")!
    let jwt = try signer.proof(for: url, method: "POST")
    let parts = jwt.split(separator: ".").map(String.init)
    try expectEqual(parts.count, 3)

    let pubKey = try P256.Signing.PublicKey(x963Representation: try signer.publicKeyX963())
    let sig = try P256.Signing.ECDSASignature(rawRepresentation: try decodeBase64URL(parts[2]))
    try expect(pubKey.isValidSignature(sig, for: Data("\(parts[0]).\(parts[1])".utf8)), "SE signature must verify")
  }

  private static func decodeBase64URL(_ s: String) throws -> Data {
    var base64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let rem = base64.count % 4
    if rem > 0 {
      base64.append(String(repeating: "=", count: 4 - rem))
    }
    return try unwrap(Data(base64Encoded: base64), "Invalid base64url")
  }
}
