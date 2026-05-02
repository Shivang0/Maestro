#!/usr/bin/env bash
# Creates a self-signed code-signing certificate in the user's login keychain
# named "Maestro Local". Used to sign every Maestro build with a stable
# identity so macOS TCC permissions (Screen Recording, Accessibility) survive
# rebuilds.
#
# Idempotent — re-running is a no-op once the cert exists.
set -euo pipefail

CERT_NAME="Maestro Local"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "Cert '$CERT_NAME' already exists in login keychain — done."
    exit 0
fi

TMP=$(mktemp -d)
trap "rm -rf $TMP" EXIT

cat > "$TMP/cert.cnf" <<EOF
[ req ]
default_bits        = 2048
distinguished_name  = req_distinguished_name
prompt              = no
x509_extensions     = v3_req
[ req_distinguished_name ]
CN = $CERT_NAME
[ v3_req ]
basicConstraints       = critical,CA:false
extendedKeyUsage       = critical,codeSigning
keyUsage               = critical,digitalSignature
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
    -config "$TMP/cert.cnf" >/dev/null 2>&1

# Combine into a PKCS#12 the user keychain can import.
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/cert.p12" -name "$CERT_NAME" -password pass:maestro >/dev/null

security import "$TMP/cert.p12" -k "$KEYCHAIN" -P maestro \
    -T /usr/bin/codesign -T /usr/bin/security >/dev/null

# Mark the cert trusted for code signing.
security set-key-partition-list -S "apple-tool:,apple:,codesign:" \
    -s -k "" "$KEYCHAIN" >/dev/null 2>&1 || true

echo "Created code-signing cert '$CERT_NAME' in login keychain."
echo "Use:  codesign -s '$CERT_NAME' Maestro.app"
