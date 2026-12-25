#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULT_KEY_FILE="${VELA_UPDATE_PRIVATE_KEY_FILE:-$HOME/.config/vela/update-signing.key}"
INFO_PLIST="$ROOT_DIR/Resources/Info.plist"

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

SAW_KEY_FILE=0

case "$1" in
    --generate-key)
        MODE="generate"
        shift
        for arg in "$@"; do
            case "$arg" in
                --force)
                    FORCE=1
                    ;;
                -h|--help)
                    usage
                    exit 0
                    ;;
                -*)
                    echo "Error: unknown option: $arg" >&2
                    exit 1
                    ;;
                *)
                    if [[ "$SAW_KEY_FILE" -eq 1 ]]; then
                        echo "Error: unexpected argument: $arg" >&2
                        exit 1
                    fi
                    KEY_FILE="$arg"
                    SAW_KEY_FILE=1
                    ;;
            esac
        done
        ;;
    --public-key)
        MODE="public"
        shift
        for arg in "$@"; do
            case "$arg" in
                -h|--help)
                    usage
                    exit 0
                    ;;
                -*)
                    echo "Error: unknown option: $arg" >&2
                    exit 1
                    ;;
                *)
                    if [[ "$SAW_KEY_FILE" -eq 1 ]]; then
                        echo "Error: unexpected argument: $arg" >&2
                        exit 1
                    fi
                    KEY_FILE="$arg"
                    SAW_KEY_FILE=1
                    ;;
            esac
        done
        ;;
    -*)
        echo "Error: unknown option: $1" >&2
        usage >&2
        exit 1
        ;;
    *)
        ARTIFACT_PATH="$1"
        shift
        for arg in "$@"; do
            case "$arg" in
                -h|--help)
                    usage
                    exit 0
                    ;;
                -*)
                    echo "Error: unknown option: $arg" >&2
                    exit 1
                    ;;
                *)
                    if [[ "$SAW_KEY_FILE" -eq 1 ]]; then
                        echo "Error: unexpected argument: $arg" >&2
                        exit 1
                    fi
                    KEY_FILE="$arg"
                    SAW_KEY_FILE=1
                    ;;
            esac
        done
        ;;
esac

if [[ "$MODE" == "generate" ]]; then
    if [[ -e "$KEY_FILE" && "$FORCE" -ne 1 ]]; then
        echo "Error: key already exists at $KEY_FILE (pass --force to overwrite)." >&2
        exit 1
    fi
    umask 077
    mkdir -p "$(dirname "$KEY_FILE")"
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

EXPECTED_PUBLIC_KEY=""
if [[ -f "$INFO_PLIST" ]]; then
    EXPECTED_PUBLIC_KEY="$(plutil -extract VelaUpdatePublicKey raw "$INFO_PLIST" 2>/dev/null || true)"
fi

swift - "$ARTIFACT_PATH" "$KEY_FILE" "$EXPECTED_PUBLIC_KEY" "$INFO_PLIST" <<'SWIFT'
import CryptoKit
import Foundation

let filePath = CommandLine.arguments[1]
let keyPath = CommandLine.arguments[2]
let expectedPublicKey = CommandLine.arguments[3].trimmingCharacters(in: .whitespacesAndNewlines)
let infoPlistPath = CommandLine.arguments[4]

let fileURL = URL(fileURLWithPath: filePath)
let rawKey = try String(contentsOfFile: keyPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
guard let keyData = Data(base64Encoded: rawKey) else {
    fputs("Error: invalid base64 private key\n", stderr)
    exit(1)
}
let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
if !expectedPublicKey.isEmpty && publicKeyBase64 != expectedPublicKey {
    fputs(
        "Error: signing key public key (\(publicKeyBase64)) does not match VelaUpdatePublicKey (\(expectedPublicKey)) in \(infoPlistPath).\n",
        stderr
    )
    exit(1)
}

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
