#!/bin/bash
# Creates a self-signed code-signing certificate "RemoteMonitor Local" in the login keychain.
# Apps signed with it keep the same identity across rebuilds, so macOS keeps the
# Screen Recording permission instead of asking again after every update.
# Run once:  bash /path/to/RemoteMonitor/make-signing-cert.sh
set -e

NAME="RemoteMonitor Local"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning | grep -q "$NAME"; then
  echo "The certificate \"$NAME\" already exists."
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cert.cnf"
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
  -out "$TMP/id.p12" -passout pass:remotemonitor

# Import the identity (the key may only be used by codesign).
security import "$TMP/id.p12" -k "$KEYCHAIN" -P remotemonitor -T /usr/bin/codesign

# Trust it for code signing (macOS asks for your password in a window).
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

echo
echo "Done. Certificate:"
security find-identity -p codesigning | grep "$NAME"
