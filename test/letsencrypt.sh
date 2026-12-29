#!/usr/bin/env bash
set -euo pipefail

IMAGE=${1:?usage: test/letsencrypt.sh image}
WORK=$(mktemp -d)
NAME=server-oidc-letsencrypt-$$
HOST=server.test
failures=0

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker volume rm "$NAME" >/dev/null 2>&1 || true
  kill "$pebble" 2>/dev/null || true
  rm -rf "$WORK"
}

check() {
  if [[ $3 == "$2" ]]; then
    printf 'ok    %s\n' "$1"
  else
    printf 'FAIL  %s\n      expected: %s\n      actual:   %s\n' "$1" "$2" "$3"
    failures=$((failures + 1))
  fi
}

serial() {
  { openssl s_client -connect 127.0.0.1:18443 -servername "$HOST" </dev/null 2>/dev/null || true; } |
    openssl x509 -noout -issuer -serial 2>/dev/null | grep -A1 Pebble | sed -n 's/^serial=//p' || true
}

wait_for_change() {
  local old=$1 new
  for _ in $(seq 60); do
    new=$(serial)
    [[ -n $new && $new != "$old" ]] && break
    sleep 5
  done
  printf '%s' "$new"
}

start() {
  docker run -d --name "$NAME" --pull never --add-host acme.test:host-gateway \
    --security-opt no-new-privileges --cap-drop ALL \
    --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add KILL \
    --cap-add NET_BIND_SERVICE --cap-add SETGID --cap-add SETUID \
    -p 18443:443 -p 18080:80 \
    -v "$NAME:/letsencrypt" \
    -v "$WORK/interval.conf:/etc/apache2/conf-enabled/interval.conf:ro" \
    -v "$WORK/acme.crt:/usr/local/share/ca-certificates/acme.crt:ro" \
    -e SERVER_URL="https://$HOST" -e SERVER_BACKEND_URL=http://server-app:8080 \
    -e SERVER_PUBLIC_PATHS=public -e SERVER_LOGOUT_PATH=/public/logged-out \
    -e OIDC_PROVIDER_METADATA_URL=https://idp.test/.well-known/openid-configuration \
    -e OIDC_CLIENT_ID=client -e OIDC_CLIENT_SECRET=secret -e OIDC_USERNAME=sub \
    -e OIDC_EMAIL=email -e OIDC_FIRST_NAME=given_name -e OIDC_LAST_NAME=family_name \
    -e LETSENCRYPT_EMAIL=admin@example.org \
    -e LETSENCRYPT_DIRECTORY_URL=https://acme.test:14000/dir \
    "$IMAGE" >/dev/null
}

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=acme.test" -addext "subjectAltName=DNS:acme.test" \
  -keyout "$WORK/acme.key" -out "$WORK/acme.crt" 2>/dev/null
chmod 0755 "$WORK"
printf 'MDCheckInterval 10s\n<IfDirective MDRenewViaARI>\nMDRenewViaARI off\n</IfDirective>\n' >"$WORK/interval.conf"
jq -n --arg dir "$WORK" '{pebble: {
  listenAddress: "0.0.0.0:14000",
  managementListenAddress: "127.0.0.1:15000",
  certificate: "\($dir)/acme.crt",
  privateKey: "\($dir)/acme.key",
  httpPort: 18080,
  tlsPort: 18443,
  certificateValidityPeriod: 240,
  profiles: {default: {description: "short", validityPeriod: 240}}
}}' >"$WORK/pebble.json"
PEBBLE_VA_NOSLEEP=1 pebble -config "$WORK/pebble.json" >"$WORK/pebble.log" 2>&1 &
pebble=$!
trap cleanup EXIT

start
first=$(wait_for_change "")
check "first certificate is issued and activated" true "$([[ -n $first ]] && echo true || echo false)"
check "http still redirects to https" "https://$HOST/workspace" \
  "$(curl -s --noproxy '*' -o /dev/null -w '%{redirect_url}' "http://$HOST:18080/workspace")"
check "certificate status page is off" false \
  "$(curl -sk --noproxy '*' --resolve "$HOST:18443:127.0.0.1" "https://$HOST:18443/.httpd/certificate-status" | grep -q valid && echo true || echo false)"

docker rm -f "$NAME" >/dev/null
start
sleep 4
check "certificate is reused by a new container" "$first" "$(serial)"

check "unencrypted private keys are not world readable" 0 \
  "$(docker exec "$NAME" find /letsencrypt -name "*.pem" -path "*key*" -perm /044 -exec grep -L 'BEGIN ENCRYPTED PRIVATE KEY' {} + | wc -l)"

second=$(wait_for_change "$first")
check "certificate is renewed and activated unattended" true "$([[ -n $second && $second != "$first" ]] && echo true || echo false)"
check "container never restarted" "true 0" "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$NAME")"

if ((failures)); then
  docker logs "$NAME" 2>&1 | tail -40
  tail -20 "$WORK/pebble.log"
  exit 1
fi
