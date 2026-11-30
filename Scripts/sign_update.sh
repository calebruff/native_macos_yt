#!/usr/bin/env bash
set -euo pipefail

DEFAULT_KEY_FILE="${VELA_UPDATE_PRIVATE_KEY_FILE:-$HOME/.config/vela/update-signing.key}"

usage() {
    cat <<'EOF'
Usage:
  Scripts/sign_update.sh --generate-key [key_path] [--force]
  Scripts/sign_update.sh --public-key [key_path]
  Scripts/sign_update.sh <dmg_or_zip_path> [key_path]

Defaults:
  key_path defaults to ${VELA_UPDATE_PRIVATE_KEY_FILE:-$HOME/.config/vela/update-signing.key}
EOF
}

if [[ "${1:-}" == "" || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

if [[ "${DEVELOPER_DIR:-}" == "" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

MODE="sign"
KEY_FILE="$DEFAULT_KEY_FILE"
ARTIFACT_PATH=""
FORCE=0

case "$1" in
    --generate-key)
        MODE="generate"
        shift
        for arg in "$@"; do
            if [[ "$arg" == "--force" ]]; then
                FORCE=1
            else
                KEY_FILE="$arg"
            fi
        done
        ;;
    --public-key)
        MODE="public"
        shift
        if [[ "${1:-}" != "" ]]; then
            KEY_FILE="$1"
        fi
        ;;
    *)
        ARTIFACT_PATH="$1"
        shift
        if [[ "${1:-}" != "" ]]; then
            KEY_FILE="$1"
        fi
        ;;
esac

if [[ "$MODE" == "generate" ]]; then
    if [[ -e "$KEY_FILE" && "$FORCE" -ne 1 ]]; then
        echo "Error: key already exists at $KEY_FILE (pass --force to overwrite)." >&2
        exit 1
    fi
    mkdir -p "$(dirname "$KEY_FILE")"
    umask 077
    swift - "$KEY_FILE" <<'SWIFT'
import CryptoKit
import Foundation

let keyPath = CommandLine.arguments[1]
let privateKey = Curve25519.Signing.PrivateKey()
let encoded = privateKey.rawRepresentation.base64EncodedString() + "\n"
try encoded.write(toFile: keyPath, atomically: true, encoding: .utf8)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
let publicBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
print("Generated Ed25519 private key: \(keyPath)")
print("VelaUpdatePublicKey: \(publicBase64)")
SWIFT
    exit 0
fi

if [[ ! -f "$KEY_FILE" ]]; then
    echo "Error: Ed25519 private key not found at $KEY_FILE. Run --generate-key first." >&2
    exit 1
fi

if [[ "$MODE" == "public" ]]; then
    swift - "$KEY_FILE" <<'SWIFT'
import CryptoKit
import Foundation

let keyPath = CommandLine.arguments[1]
let rawText = try String(contentsOfFile: keyPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
guard let keyData = Data(base64Encoded: rawText) else {
    fputs("Error: invalid base64 private key\n", stderr)
    exit(1)
}
let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
print(privateKey.publicKey.rawRepresentation.base64EncodedString())
SWIFT
    exit 0
fi

if [[ ! -f "$ARTIFACT_PATH" ]]; then
    echo "Error: file not found: $ARTIFACT_PATH" >&2
    exit 1
fi

swift - "$ARTIFACT_PATH" "$KEY_FILE" <<'SWIFT'
import CryptoKit
import Foundation

let filePath = CommandLine.arguments[1]
let keyPath = CommandLine.arguments[2]

let fileURL = URL(fileURLWithPath: filePath)
let rawKey = try String(contentsOfFile: keyPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
guard let keyData = Data(base64Encoded: rawKey) else {
    fputs("Error: invalid base64 private key\n", stderr)
    exit(1)
}
let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)

let handle = try FileHandle(forReadingFrom: fileURL)
defer { try? handle.close() }
var hasher = SHA256()
while true {
    let chunk = try handle.read(upToCount: 64 * 1024)
    guard let chunk, !chunk.isEmpty else { break }
    hasher.update(data: chunk)
}
let sha256Hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
let payload = Data("vela-update-v1:\(sha256Hex)".utf8)
let signature = try privateKey.signature(for: payload)
let signatureBase64 = signature.base64EncodedString()
let assetName = fileURL.lastPathComponent

print("Asset: \(assetName)")
print("SHA-256: \(sha256Hex)")
print("Signature: ed25519:\(signatureBase64)")
print("PublicKey: \(privateKey.publicKey.rawRepresentation.base64EncodedString())")
print("")
print("Release Checksum markdown lines:")
print("- **SHA-256 (`\(assetName)`):** `\(sha256Hex)`")
print("- **Signature (`\(assetName)`):** `ed25519:\(signatureBase64)`")
SWIFT
