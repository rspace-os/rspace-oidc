#!/usr/bin/env bash
set -euo pipefail

IMAGE=${1:?usage: test/run.sh image}
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
NAME=server-oidc-test-$$
HOST=server.test
PORT=18443
BASE=https://$HOST:$PORT
export ISSUER=http://idp.test:19000 CLIENT_ID=client CLIENT_SECRET='s3"cr\et x&y=1$' BACKEND_PORT=19001
USERNAME_HEADER=oidc_claim_https---example.org-uid
failures=0

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  kill "$mock" 2>/dev/null || true
  rm -rf "$WORK"
}

check() {
  local label=$1 expected=$2 actual=$3
  if [[ $actual == "$expected" ]]; then
    printf 'ok    %s\n' "$label"
  else
    printf 'FAIL  %s\n      expected: %s\n      actual:   %s\n' "$label" "$expected" "$actual"
    failures=$((failures + 1))
  fi
}

request() {
  curl -sS --noproxy '*' --max-time 20 --cacert "$WORK/cert.pem" \
    --resolve "$HOST:$PORT:127.0.0.1" --resolve "$HOST:18080:127.0.0.1" --resolve idp.test:19000:127.0.0.1 "$@"
}

status() {
  request -o /dev/null -w '%{http_code}' "$@"
}

location() {
  request -o /dev/null -w '%{redirect_url}' "$@"
}

header() {
  jq -r --arg name "$1" '.headers[$name] // "absent"'
}

set_claims() {
  curl -sS --noproxy '*' -o /dev/null --resolve idp.test:19000:127.0.0.1 -d "$1" "$ISSUER/claims"
}

node "$HERE/mock.mjs" &
mock=$!
trap cleanup EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$HOST" -addext "subjectAltName=DNS:$HOST" \
  -keyout "$WORK/priv.key" -out "$WORK/cert.pem" 2>/dev/null
chmod 0755 "$WORK"
printf '%s' "$CLIENT_SECRET" >"$WORK/client-secret"

run_args=(
  --pull never
  --add-host idp.test:host-gateway
  --add-host server-app:host-gateway
  -v "$WORK:/certs:ro"
  -e SERVER_URL="$BASE"
  -e SERVER_BACKEND_URL=http://server-app:19001
  -e 'SERVER_PUBLIC_PATHS=public|api|logout|v1.0'
  -e SERVER_LOGOUT_PATH=/public/logged-out
  -e OIDC_PROVIDER_METADATA_URL="$ISSUER/.well-known/openid-configuration"
  -e OIDC_CLIENT_ID="$CLIENT_ID"
  -e OIDC_ALLOW_HTTP=true
  -e OIDC_EMAIL=email
  -e OIDC_FIRST_NAME=given_name
  -e OIDC_LAST_NAME=family_name
  -e LETSENCRYPT_ENABLED=false
  --security-opt no-new-privileges
  --cap-drop ALL
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add KILL
  --cap-add NET_BIND_SERVICE --cap-add SETGID --cap-add SETUID
)

check "refuses to start without OIDC_USERNAME" 1 \
  "$(timeout 30 docker run --rm "${run_args[@]}" -e OIDC_CLIENT_SECRET=x "$IMAGE" >/dev/null 2>&1; echo $?)"

for name in OIDC_EMAIL OIDC_FIRST_NAME OIDC_LAST_NAME; do
  check "refuses to start without $name" 1 \
    "$(timeout 30 docker run --rm "${run_args[@]}" -e "$name=" -e OIDC_USERNAME=sub -e OIDC_CLIENT_SECRET=x "$IMAGE" 2>&1 | grep -c "$name is required")"
done

check "refuses to start without SERVER_BACKEND_URL" 1 \
  "$(timeout 30 docker run --rm "${run_args[@]}" -e SERVER_BACKEND_URL= -e OIDC_USERNAME=sub -e OIDC_CLIENT_SECRET=x "$IMAGE" 2>&1 | grep -c 'SERVER_BACKEND_URL is required')"
check "refuses a logout page that needs a login" 1 \
  "$(timeout 30 docker run --rm "${run_args[@]}" -e SERVER_LOGOUT_PATH=/private -e OIDC_USERNAME=sub -e OIDC_CLIENT_SECRET=x "$IMAGE" 2>&1 | grep -c 'SERVER_LOGOUT_PATH must be inside')"

check "refuses public paths with a leading slash" 1 \
  "$(timeout 30 docker run --rm "${run_args[@]}" -e SERVER_PUBLIC_PATHS=/public -e OIDC_USERNAME=sub -e OIDC_CLIENT_SECRET=x "$IMAGE" 2>&1 | grep -c 'SERVER_PUBLIC_PATHS is invalid')"

check "uses Let's Encrypt by default" 1 \
  "$(timeout 30 docker run --rm "${run_args[@]}" -e LETSENCRYPT_ENABLED= -e OIDC_USERNAME=sub -e OIDC_CLIENT_SECRET=x "$IMAGE" 2>&1 | grep -c 'LETSENCRYPT_EMAIL is invalid')"

check "refuses a plain http IdP by default" 1 \
  "$(timeout 30 docker run --rm "${run_args[@]}" -e OIDC_ALLOW_HTTP=false -e OIDC_USERNAME=sub -e OIDC_CLIENT_SECRET=x "$IMAGE" >/dev/null 2>&1; echo $?)"

docker run -d --name "$NAME" "${run_args[@]}" -p "$PORT:443" -p 18080:80 \
  -e OIDC_CLIENT_SECRET_FILE=/certs/client-secret \
  -e OIDC_USERNAME=https://example.org/uid \
  -e OIDC_ADDITIONAL_HASHED_USERNAME=iss \
  "$IMAGE" >/dev/null

for _ in $(seq 30); do
  docker exec "$NAME" curl -fsS -o /dev/null http://127.0.0.1:9180/healthz 2>/dev/null && break
  sleep 1
done
check "health endpoint" 200 "$(docker exec "$NAME" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9180/healthz)"

check "ships Apache's NOTICE" found "$(docker exec "$NAME" sh -c 'ls /usr/share/doc/apache2*/NOTICE* >/dev/null 2>&1 && echo found || echo missing')"

check "log lists the headers sent" "OIDC_USERNAME: OIDC_CLAIM_https---example.org-uid OIDC_ADDITIONAL_HASHED_USERNAME: OIDC_CLAIM_iss OIDC_EMAIL: OIDC_CLAIM_email OIDC_FIRST_NAME: OIDC_CLAIM_given_name OIDC_LAST_NAME: OIDC_CLAIM_family_name" \
  "$(docker logs "$NAME" 2>&1 | grep -o 'OIDC_[A-Z_]*: OIDC_CLAIM_.*' | paste -sd' ')"
check "http redirects to https" "$BASE/workspace" "$(location http://$HOST:18080/workspace)"
login=$(location "$BASE/workspace")
check "protected path goes to the IdP" "$ISSUER/authorize" "${login%%\?*}"
check "XHR without a session gets 401" 401 "$(status -H 'X-Requested-With: XMLHttpRequest' "$BASE/workspace")"

security_headers='permissions-policy: usb=()
referrer-policy: strict-origin-when-cross-origin
strict-transport-security: max-age=31536000;
x-content-type-options: nosniff'
for target in "/public/x 200" "/workspace 302"; do
  check "security headers are sent once on a ${target#* }" "$security_headers" \
    "$(request -D - -o /dev/null "$BASE${target% *}" | tr -d '\r' | grep -iE '^(permissions-policy|referrer-policy|strict-transport-security|x-content-type-options):' | sort)"
done
check "security headers are sent once on a 401" "$security_headers" \
  "$(request -D - -o /dev/null -H 'X-Requested-With: XMLHttpRequest' "$BASE/workspace" | tr -d '\r' | grep -iE '^(permissions-policy|referrer-policy|strict-transport-security|x-content-type-options):' | sort)"

for path in /public/logged-out /logout /api/v1/status; do
  spoofed=$(request -H 'OIDC_CLAIM_sub: victim' -H 'OIDC_CLAIM_email: victim' -H 'OIDC_CLAIM_other: victim' "$BASE$path")
  check "$path needs no login" "$path" "$(jq -r .url <<<"$spoofed")"
  check "$path drops spoofed claims" 0 "$(jq '[.headers[] | select(. == "victim")] | length' <<<"$spoofed")"
done
for spelling in OIDC-CLAIM-email OIDC_CLAIM-email OIDC-CLAIM_email; do
  check "claim header spelled $spelling is dropped" absent "$(request -H "$spelling: victim" "$BASE/public/x" | header "${spelling,,}")"
done
for name in X_Forwarded_For X-Forwarded_For X-Real-IP X_Real_IP X-Forwarded-Server X-Original-URL X-Rewrite-URL Remote-User X-Forwarded-User; do
  check "$name from the user is dropped" absent "$(request -H "$name: forged" "$BASE/public/x" | header "${name,,}")"
done
check "a dot in a public path is only a dot" "200 302" "$(status "$BASE/v1.0/x") $(status "$BASE/v1X0/x")"
check "/logoutanything is protected" 302 "$(status "$BASE/logoutanything")"
check "/apianything is protected" 302 "$(status "$BASE/apianything")"

set_claims '{"https://example.org/uid":"zoe","email":"zoe@example.org","given_name":"Łucja","family_name":"O\"Neil"}'
jar=(-L -b "$WORK/jar" -c "$WORK/jar")
seen=$(request "${jar[@]}" -H 'OIDC_CLAIM_sub: victim' -H "$USERNAME_HEADER: victim" -H 'X-Forwarded-For: 6.6.6.6' "$BASE/workspace?a=1")
check "login returns to the original URL" "/workspace?a=1" "$(jq -r .url <<<"$seen")"
check "username claim is mapped over a spoofed header" zoe "$(header "$USERNAME_HEADER" <<<"$seen")"
check "claims that were not chosen are not sent" absent "$(header oidc_claim_sub <<<"$seen")"
check "email claim is mapped" zoe@example.org "$(header oidc_claim_email <<<"$seen")"
check "last name claim is mapped" 'O"Neil' "$(header oidc_claim_family_name <<<"$seen")"
check "first name is passed as UTF-8" "Łucja" "$(header oidc_claim_given_name <<<"$seen" | iconv -f UTF-8 -t LATIN1)"
check "issuer is passed for the username hash" "$ISSUER" "$(header oidc_claim_iss <<<"$seen")"
check "tokens stay out of the backend request" absent "$(header oidc_access_token <<<"$seen")"
check "session cookie stays out of the backend request" false "$(jq '.headers.cookie // "" | contains("mod_auth_openidc_session")' <<<"$seen")"
check "spoofed X-Forwarded-For is dropped" false "$(jq '.headers["x-forwarded-for"] | contains("6.6.6.6")' <<<"$seen")"
check "scheme is passed" https "$(header x-forwarded-proto <<<"$seen")"
check "host is preserved" "$HOST:$PORT" "$(header host <<<"$seen")"
check "public paths get no claims with a session" absent \
  "$(request "${jar[@]}" "$BASE/public/x" | header "$USERNAME_HEADER")"

session=$(awk '$6 == "__Host-mod_auth_openidc_session" {print $7}' "$WORK/jar")
check "a session cookie planted by another subdomain is ignored" "302 200" \
  "$(status -H "Cookie: mod_auth_openidc_session=$session" "$BASE/workspace") $(status -H "Cookie: __Host-mod_auth_openidc_session=$session" "$BASE/workspace")"
check "every login cookie is locked to this host" 0 \
  "$(request -D - -o /dev/null -c "$WORK/state" "$BASE/workspace" | tr -d '\r' | grep -i '^set-cookie:' | grep -cvE '^set-cookie: __Host-[^;]+; Path=/; (.*; )?Secure; HttpOnly' || true)"

cookie=$(request -D - -o /dev/null "$BASE/public/x" | tr -d '\r' | grep -i '^set-cookie: JSESSIONID')
check "backend cookie attributes" "JSESSIONID=abc; Path=/; HttpOnly; Secure; SameSite=None" "${cookie#*: }"
check "backend redirects are rewritten to https" "$BASE/workspace" "$(location "$BASE/public/redirect")"

docker kill -s USR1 "$NAME" >/dev/null
sleep 3
check "session survives a reload" 200 "$(status -b "$WORK/jar" "$BASE/workspace")"

stripped=$(request --http1.1 -b "$WORK/jar" -H 'Connection: close, X-Forwarded-For, OIDC_CLAIM_iss' "$BASE/workspace")
check "Connection header cannot remove the issuer" "$ISSUER" "$(header oidc_claim_iss <<<"$stripped")"
check "Connection header cannot remove the client IP" true "$(jq '.headers | has("x-forwarded-for")' <<<"$stripped")"
check "host header cannot be forged" "$HOST:$PORT" "$(request -H 'Host: evil.example' "$BASE/public/x" | header host)"

for query in auth_request_params=redirect_uri%3Dhttps%3A%2F%2Fevil.example scopes=evil; do
  check "a login link cannot add ${query%%=*}" 403 "$(status "$BASE/openidAuthRedirect?iss=${ISSUER//:/%3A}&target_link_uri=https%3A%2F%2F$HOST%3A$PORT%2F&$query")"
done
for path in /workspace /openidAuthRedirect/x; do
  check "a preflight to $path needs a login" 302 \
    "$(status -X OPTIONS -H 'Origin: https://evil.example' -H 'Access-Control-Request-Method: GET' -H "$USERNAME_HEADER: victim" "$BASE$path")"
done
check "a preflight cannot forge the username" absent \
  "$(request -X OPTIONS -H 'Origin: https://evil.example' -H 'Access-Control-Request-Method: GET' -H "$USERNAME_HEADER: victim" "$BASE/public/x" | header "$USERNAME_HEADER")"

callback=$(request --path-as-is -b "$WORK/jar" "$BASE/openidAuthRedirect/x")
check "callback subpath uses the mapped username" zoe "$(header "$USERNAME_HEADER" <<<"$callback")"
check "callback subpath gets no token" absent "$(header oidc_access_token <<<"$callback")"
for path in '/public/..%5cworkspace' '/public/%2e%2e%5cworkspace' '/public/..;/workspace' '/api/%2e%2e;/workspace' '/openidAuthRedirect/..;/workspace'; do
  check "$path is refused" 403 "$(status --path-as-is "$BASE$path")"
done

for target in https%3A%2F%2Fevil.example%2F %2F%2Fevil.example https%3A%2F%2F$HOST%3A$PORT%40evil.example%2F https%3A%2F%2F$HOST.evil.example%2F; do
  check "logout does not redirect to $target" absent \
    "$(request -D - -o /dev/null "$BASE/openidAuthRedirect?logout=$target" | tr -d '\r' | grep -iE '^location:.*evil' || echo absent)"
done

for cipher in AES128-SHA AES256-GCM-SHA384 ECDHE-RSA-AES128-SHA; do
  check "TLS cipher $cipher is refused" refused \
    "$(openssl s_client -tls1_2 -cipher "$cipher" -connect "127.0.0.1:$PORT" </dev/null 2>/dev/null | grep -q "Cipher is $cipher" && echo accepted || echo refused)"
done

out=$(request "${jar[@]}" -w '\n%{url_effective}' "$BASE/openidAuthRedirect?logout=https%3A%2F%2F$HOST%3A$PORT%2Fpublic%2Flogged-out")
check "logout leaves no token in the address bar" "$BASE/public/logged-out" "$(tail -1 <<<"$out")"
out=$(head -1 <<<"$out")
check "logout lands on the logout page without a token" /public/logged-out "$(jq -r .url <<<"$out")"
check "session is gone after logout" 302 "$(status -b "$WORK/jar" "$BASE/workspace")"

for name in '"M\r\nOIDC_CLAIM_https---example.org-uid: admin\r\nX-Injected: yes"' '"M\nX-Injected: yes"' '"M\r\n\r\nGET /smuggled HTTP/1.1\r\nX-Injected: yes"'; do
  set_claims "{\"https://example.org/uid\":\"mallory\",\"given_name\":$name}"
  injected=$(request -L -b "$WORK/none" -c "$WORK/inject" "$BASE/workspace")
  check "line breaks in a name stay in the name" "mallory absent" \
    "$(header "$USERNAME_HEADER" <<<"$injected") $(header x-injected <<<"$injected")"
done
for uid in 'admin\n' 'admin\r\nX-Injected: yes' ' admin' 'admin ' ' '; do
  set_claims "{\"https://example.org/uid\":\"$uid\"}"
  check "username '$uid' is refused" 401 "$(status -L -b "$WORK/none" -c "$WORK/inject" --max-redirs 6 "$BASE/workspace")"
done

set_claims '{"email":"nobody@example.org"}'
rm -f "$WORK/jar"
check "login without the username claim is refused" 401 "$(status "${jar[@]}" --max-redirs 6 "$BASE/workspace")"

check "no secret or token in the logs" 0 "$(docker logs "$NAME" 2>&1 | grep -cE 'id_token_hint|code=|s3"cr' || true)"
docker stop -t 20 "$NAME" >/dev/null
check "stops cleanly" 0 "$(docker inspect -f '{{.State.ExitCode}}' "$NAME")"
docker start "$NAME" >/dev/null
sleep 2
check "starts again" true "$(docker inspect -f '{{.State.Running}}' "$NAME")"

docker rm -f "$NAME" >/dev/null
docker run -d --name "$NAME" "${run_args[@]}" -p "$PORT:443" -e OIDC_CLIENT_SECRET_FILE=/certs/client-secret \
  -e OIDC_USERNAME=sub -e SERVER_PUBLIC_PATHS= -e SERVER_LOGOUT_PATH= -e OIDC_IDP_LOGOUT=true "$IMAGE" >/dev/null
sleep 3
for path in / /public/x /api/x; do
  check "with no public paths, $path needs a login" 302 "$(status "$BASE$path")"
done

if ((failures)); then
  docker logs "$NAME" 2>&1 | tail -40
  printf '%s checks failed\n' "$failures"
  exit 1
fi
