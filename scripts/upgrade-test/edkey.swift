// A throwaway update-signing key for the upgrade test (#130), so the test
// never needs the real one. Sparkle's signature is plain Ed25519 over the file.
//
//   edkey new                  <private key> <public key>, base64
//   edkey sign <file>          the signature; the private key on standard input
import CryptoKit
import Foundation

let args = CommandLine.arguments
switch args.dropFirst().first {
case "new":
    let key = Curve25519.Signing.PrivateKey()
    print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())
case "sign" where args.count == 3:
    let line = (readLine() ?? "").trimmingCharacters(in: .whitespaces)
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: line) ?? Data())
    print(try key.signature(for: Data(contentsOf: URL(fileURLWithPath: args[2]))).base64EncodedString())
default:
    exit(2)
}
