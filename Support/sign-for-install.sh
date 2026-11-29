#!/bin/zsh
set -eu
umask 077

application="$1"
bundle_id="local.macassistant.app"
if [[ -n "${MAC_ASSISTANT_SIGN_IDENTITY:-}" && "$MAC_ASSISTANT_SIGN_IDENTITY" != "-" ]]; then
    /usr/bin/codesign --force --timestamp=none --sign "$MAC_ASSISTANT_SIGN_IDENTITY" "$application"
    exit
fi

certificate_name="Mac Assistant Local Signing"
signing_dir="$HOME/Library/Application Support/Mac Assistant/Signing"
certificate="$signing_dir/Certificate.pem"

find_signing_keychain() {
    local reported candidate
    reported="$(/usr/bin/security default-keychain -d user 2>/dev/null)" || reported=""
    reported="$(printf '%s\n' "$reported" | /usr/bin/sed -E 's/^[[:space:]]*"(.+)"[[:space:]]*$/\1/')"
    for candidate in "$reported" "$HOME/Library/Keychains/login.keychain-db" "$HOME/Library/Keychains/login.keychain"; do
        if [[ -f "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

if ! signing_keychain="$(find_signing_keychain)"; then
    printf '%s\n' 'No usable user keychain was found. Check the default keychain in Keychain Access.' >&2
    exit 1
fi

mkdir -p "$signing_dir"
lock="$signing_dir/.install"
if ! mkdir "$lock"; then
    printf '%s\n' 'An installation is already setting up Mac Assistant signing.' >&2
    exit 1
fi

cleanup() { /bin/rm -rf -- "$lock"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ ! -f "$certificate" ]]; then
    if ! /usr/bin/security find-certificate -c "$certificate_name" -p "$signing_keychain" > "$lock/certificate.pem" 2>/dev/null; then
        printf '%s\n' 'Creating a local Mac Assistant signing identity in your user keychain.'
        cat > "$lock/certificate.cnf" <<'EOF'
[req]
distinguished_name = subject
prompt = no
x509_extensions = signing
[subject]
CN = Mac Assistant Local Signing
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
        /usr/bin/openssl req -new -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
            -config "$lock/certificate.cnf" -keyout "$lock/key.pem" -out "$lock/certificate.pem"
        identity_password="$(/usr/bin/openssl rand -hex 24)"
        /usr/bin/openssl pkcs12 -export -name "$certificate_name" \
            -in "$lock/certificate.pem" -inkey "$lock/key.pem" -out "$lock/identity.p12" \
            -passout "pass:$identity_password"
        /usr/bin/security import "$lock/identity.p12" -f pkcs12 -k "$signing_keychain" \
            -P "$identity_password" -x -T /usr/bin/codesign
        /bin/rm -f -- "$lock/key.pem" "$lock/identity.p12"
    fi
    /bin/mv -- "$lock/certificate.pem" "$certificate"
fi

fingerprint="$(/usr/bin/openssl x509 -in "$certificate" -noout -fingerprint -sha1 | /usr/bin/sed -e 's/.*=//' -e 's/://g')"
[[ "$fingerprint" =~ '^[A-Fa-f0-9]{40}$' ]] || exit 1
requirement="identifier \"$bundle_id\" and certificate leaf = H\"$fingerprint\""
sign_application() {
    LC_ALL=C /usr/bin/codesign --force --timestamp=none --keychain "$signing_keychain" --sign "$fingerprint" \
        --requirements "=designated => $requirement" "$application"
}

if ! sign_application > "$lock/signing.log" 2>&1; then
    cat "$lock/signing.log" >&2
    if ! /usr/bin/grep -q 'unable to build chain to self-signed root' "$lock/signing.log"; then exit 1; fi
    printf '%s\n' 'Approve the macOS prompt to trust the Mac Assistant certificate for code signing.'
    /usr/bin/security add-trusted-cert -r trustRoot -p codeSign "$certificate"
    sign_application
fi
/usr/bin/codesign --verify --strict -R="$requirement" "$application"
