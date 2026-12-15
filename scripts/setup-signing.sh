#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${1:-PaperStrip Local Dev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -Fq "\"$CERT_NAME\""; then
  echo "Code signing identity \"$CERT_NAME\" already exists in $KEYCHAIN."
  security find-identity -p codesigning "$KEYCHAIN" | grep -F "\"$CERT_NAME\"" || true
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = ${CERT_NAME}

[ v3_codesign ]
basicConstraints       = critical,CA:FALSE
keyUsage               = critical,digitalSignature
extendedKeyUsage       = codeSigning
subjectKeyIdentifier   = hash
EOF

echo "==> Generating self-signed code signing certificate \"$CERT_NAME\"..."
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cnf" 2>/dev/null

P12_PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export \
  -out "$TMP_DIR/identity.p12" \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -passout "pass:$P12_PASS"

echo "==> Importing into $KEYCHAIN (granting access to /usr/bin/codesign)..."
security import "$TMP_DIR/identity.p12" \
  -k "$KEYCHAIN" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "==> Identity ready:"
security find-identity -p codesigning "$KEYCHAIN" | grep -F "\"$CERT_NAME\"" || true
echo ""
echo "Now run ./scripts/bundle.sh — PaperStrip.app will automatically sign with \"$CERT_NAME\""
echo "so macOS Accessibility permission persists across rebuilds."
