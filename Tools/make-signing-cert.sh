#!/bin/zsh
# Creates a local self-signed code-signing identity "Better Notch Local Signing" in a dedicated
# keychain (~/Library/Keychains/betternotch-signing.keychain-db) whose random password is stored in
# ~/.config/betternotch/signing-keychain-pass (mode 600). build.sh unlocks it and signs without any
# prompt, so macOS privacy permissions survive rebuilds.
# Remove: security delete-keychain betternotch-signing.keychain-db; rm -r ~/.config/betternotch
set -euo pipefail
KC=betternotch-signing.keychain-db
PASSFILE=~/.config/betternotch/signing-keychain-pass
if [[ -f $PASSFILE ]] && security find-identity -p codesigning ~/Library/Keychains/$KC 2>/dev/null | grep -q "Better Notch Local Signing"; then
  echo "identity already exists"; exit 0
fi
mkdir -p ~/.config/betternotch; chmod 700 ~/.config/betternotch
KCPASS=$(openssl rand -hex 24)
security delete-keychain $KC 2>/dev/null || true
security create-keychain -p "$KCPASS" $KC
security set-keychain-settings $KC   # no auto-lock timeout
( umask 077; print -r -- "$KCPASS" > $PASSFILE )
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
security unlock-keychain -p "$KCPASS" $KC
security import "$D/id.p12" -k $KC -P $P -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KCPASS" $KC >/dev/null
echo "created Better Notch Local Signing in $KC"
