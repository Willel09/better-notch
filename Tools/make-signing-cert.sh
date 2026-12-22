#!/bin/zsh
# Creates a local self-signed code-signing identity "Better Notch Local Signing" in the login
# keychain. build.sh uses it so privacy permissions survive rebuilds.
# Remove later with: security delete-identity -c "Better Notch Local Signing"
set -euo pipefail
if security find-identity -p codesigning | grep -q "Better Notch Local Signing"; then
  echo "identity already exists"; exit 0
fi
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
cat > "$D/cfg" <<'EOF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=Better Notch Local Signing
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$D/key.pem" -out "$D/cert.pem" -config "$D/cfg" 2>/dev/null
P=$(openssl rand -hex 12)
openssl pkcs12 -export -legacy -inkey "$D/key.pem" -in "$D/cert.pem" -out "$D/id.p12" -passout pass:$P 2>/dev/null \
  || openssl pkcs12 -export -inkey "$D/key.pem" -in "$D/cert.pem" -out "$D/id.p12" -passout pass:$P
security import "$D/id.p12" -k ~/Library/Keychains/login.keychain-db -P $P -T /usr/bin/codesign
echo "created Better Notch Local Signing"
