#!/usr/bin/env bash
set -euo pipefail
device="$1"
bundle="$2"
work=$(mktemp -d)
cd ../server
npm ci
npm run build
cat > "$work/tls.cnf" <<'CONFIG'
[req]
prompt=no
distinguished_name=subject
x509_extensions=extensions
[subject]
CN=DotChat Simulator
[extensions]
basicConstraints=critical,CA:TRUE
subjectAltName=IP:127.0.0.1
extendedKeyUsage=serverAuth
keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign
CONFIG
openssl req -new -newkey rsa:2048 -x509 -nodes -config "$work/tls.cnf" \
  -sha256 -days 1 -keyout "$work/key.pem" -out "$work/cert.pem"
openssl x509 -in "$work/cert.pem" -outform der -out "$work/test.cer"
xcrun simctl keychain "$device" add-root-cert "$work/test.cer"
node test/simulator.mjs "$work" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; rm -rf -- "$work"' EXIT
for _ in {1..30}; do
  if test -s "$work/ready"; then break; fi
  sleep 1
done
read -r port code images < "$work/ready"
echo "::add-mask::$code"
container=$(xcrun simctl get_app_container "$device" "$bundle" data)
marker="$container/Documents/smoke.txt"
checkpoint="$container/Documents/smoke-stage.txt"
rm -f -- "$marker" "$checkpoint"
SIMCTL_CHILD_DOTCHAT_TEST_PORT="$port" SIMCTL_CHILD_DOTCHAT_TEST_CODE="$code" SIMCTL_CHILD_DOTCHAT_IMAGE_PORT="$images" \
  xcrun simctl launch --terminate-running-process "$device" "$bundle" -smoke -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
last=''
for _ in {1..150}; do
  if test -s "$checkpoint"; then
    current=$(cat "$checkpoint")
    if [[ "$current" != "$last" ]]; then
      printf 'Simulator: %s\n' "$current"
      last="$current"
    fi
  fi
  if test -s "$marker"; then
    cat "$marker"
    grep -qx PASS "$marker"
    exit
  fi
  sleep 1
done
echo 'Simulator integration timed out' >&2
exit 1
