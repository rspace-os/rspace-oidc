#!/usr/bin/env bash
set -euo pipefail

CONFIG=/etc/apache2/sites-enabled/server-oidc.conf

log() {
  printf 'server-oidc: %s\n' "$*" >&2
}

fail() {
  log "ERROR: $*"
  exit 1
}

load_secret() {
  local name=$1
  local file_name="${name}_FILE"
  local path=${!file_name:-}
  [[ -n $path ]] || return 0
  [[ -z ${!name:-} ]] || fail "set either $name or $file_name, not both"
  [[ -r $path ]] || fail "$file_name points to $path, which cannot be read"
  printf -v "$name" '%s' "$(<"$path")"
}

require() {
  local name
  for name in "$@"; do
    [[ -n ${!name:-} ]] || fail "$name is required"
  done
}

match() {
  local name=$1 pattern=$2 hint=$3
  [[ ${!name} =~ $pattern ]] || fail "$name is invalid, expected $hint"
}

quote() {
  local name=$1
  local value=${!name}
  [[ $value != *[[:cntrl:]]* ]] || fail "$name must not contain line breaks or control characters"
  [[ $value != *"\${"* ]] || fail "$name must not contain \${"
  [[ $value != exec:* ]] || fail "$name must not start with exec:"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

is_true() {
  case ${!1,,} in
    true | on | yes | 1) return 0 ;;
    false | off | no | 0) return 1 ;;
    *) fail "$1 must be true or false" ;;
  esac
}

header_name() {
  printf 'OIDC_CLAIM_%s' "${1//[:\/]/-}"
}

claim_header() {
  local claim=${!1} header
  [[ -n $claim ]] || return 0
  header=$(header_name "$claim")
  printf '    RequestHeader set %s "expr=%%{reqenv:%s}" "expr=-n reqenv('\''%s'\'')"\n' "$header" "$header" "$header"
  printf '    RequestHeader edit* %s "[\\x00-\\x1f\\x7f]+" " "\n' "$header"
}

identity_rule() {
  local claim=${!1}
  [[ -n $claim ]] || return 0
  printf '      Require expr "-z %%{REMOTE_USER} || reqenv('\''%s'\'') =~ /\\A[^\\x00-\\x20\\x7f](?:[^\\x00-\\x1f\\x7f]*[^\\x00-\\x20\\x7f])?\\z/"\n' "$(header_name "$claim")"
}

unset_spellings() {
  local rest=$1 done=${2:-}
  if [[ $rest != *-* ]]; then
    printf '  RequestHeader unset %s early\n' "$done$rest"
    return
  fi
  unset_spellings "${rest#*-}" "$done${rest%%-*}-"
  unset_spellings "${rest#*-}" "$done${rest%%-*}_"
}

header_line() {
  local claim=${!1}
  [[ -n $claim ]] || return 0
  log "  $1: $(header_name "$claim")"
}

reload_on_new_certificate() {
  local job="/letsencrypt/staging/$hostname/job.json" current seen=
  while sleep 30; do
    grep -qs '"finished": true' "$job" || continue
    current=$(cksum <"$job")
    [[ $current != "$seen" ]] || continue
    seen=$current
    log "new certificate for $hostname, reloading Apache"
    kill -USR1 $$
  done
}

load_secret OIDC_CLIENT_SECRET
load_secret OIDC_CRYPTO_PASSPHRASE

require SERVER_URL SERVER_BACKEND_URL OIDC_PROVIDER_METADATA_URL OIDC_CLIENT_ID OIDC_CLIENT_SECRET OIDC_USERNAME OIDC_EMAIL OIDC_FIRST_NAME OIDC_LAST_NAME

SERVER_URL=${SERVER_URL%/}
SERVER_BACKEND_URL=${SERVER_BACKEND_URL%/}
: "${SERVER_PUBLIC_PATHS=}"
: "${SERVER_LOGOUT_PATH=}"
: "${OIDC_SCOPE:=openid email profile}"
: "${OIDC_ADDITIONAL_USERNAME=}"
: "${OIDC_ADDITIONAL_HASHED_USERNAME=}"
: "${OIDC_PKCE_METHOD:=S256}"
: "${OIDC_TOKEN_ENDPOINT_AUTH=}"
: "${OIDC_SESSION_INACTIVITY_TIMEOUT:=1800}"
: "${OIDC_SESSION_MAX_DURATION:=28800}"
: "${OIDC_IDP_LOGOUT:=false}"
: "${OIDC_ALLOW_HTTP:=false}"
: "${TLS_ENABLED:=true}"
: "${TLS_CERT_FILE:=/certs/cert.pem}"
: "${TLS_KEY_FILE:=/certs/priv.key}"
: "${TLS_CHAIN_FILE=/certs/chain.crt}"
: "${LETSENCRYPT_ENABLED:=true}"
: "${LETSENCRYPT_EMAIL=}"
: "${LETSENCRYPT_DIRECTORY_URL:=https://acme-v02.api.letsencrypt.org/directory}"
: "${BACKEND_TLS_VERIFY:=true}"
: "${PROXY_TIMEOUT:=300}"
: "${COOKIE_SAMESITE:=None}"

if [[ -z ${OIDC_CRYPTO_PASSPHRASE:-} ]]; then
  OIDC_CRYPTO_PASSPHRASE=$(openssl rand -hex 32)
  log "OIDC_CRYPTO_PASSPHRASE is not set, using a random one for this start"
fi

claim_settings=(OIDC_USERNAME OIDC_ADDITIONAL_USERNAME OIDC_ADDITIONAL_HASHED_USERNAME OIDC_EMAIL OIDC_FIRST_NAME OIDC_LAST_NAME)
claim_pattern='^[A-Za-z0-9_.:/-]+$'
optional_claim_pattern='^[A-Za-z0-9_.:/-]*$'
number_pattern='^[0-9]+$'
url_tail='[A-Za-z0-9.-]+(:[0-9]+)?$'

match SERVER_URL "^https://$url_tail" "https://host or https://host:port without a path"
match SERVER_BACKEND_URL "^(https?|h2)://$url_tail" "http, https or h2 followed by ://host:port"
path_pattern='[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*'
match SERVER_PUBLIC_PATHS "^($path_pattern(\|$path_pattern)*)?\$" "path prefixes separated by |, without a slash at the start or end"
SERVER_PUBLIC_PATHS=${SERVER_PUBLIC_PATHS//./\\.}
if is_true OIDC_ALLOW_HTTP; then
  match OIDC_PROVIDER_METADATA_URL '^https?://[^[:space:]"]+$' "a URL ending in /.well-known/openid-configuration"
else
  match OIDC_PROVIDER_METADATA_URL '^https://[^[:space:]"]+$' "an https URL ending in /.well-known/openid-configuration"
fi
for name in OIDC_USERNAME OIDC_EMAIL OIDC_FIRST_NAME OIDC_LAST_NAME; do
  match "$name" "$claim_pattern" "a claim name"
done
for name in OIDC_ADDITIONAL_USERNAME OIDC_ADDITIONAL_HASHED_USERNAME; do
  match "$name" "$optional_claim_pattern" "a claim name"
done
for name in OIDC_SESSION_INACTIVITY_TIMEOUT OIDC_SESSION_MAX_DURATION PROXY_TIMEOUT; do
  match "$name" "$number_pattern" "a number of seconds"
done
match OIDC_PKCE_METHOD '^(S256|plain|none)$' "S256, plain or none"
match OIDC_TOKEN_ENDPOINT_AUTH '^(client_secret_basic|client_secret_post|client_secret_jwt)?$' "client_secret_basic, client_secret_post or client_secret_jwt"
match COOKIE_SAMESITE '^(None|Lax|Strict)$' "None, Lax or Strict"

authority=${SERVER_URL#https://}
hostname=${authority%%:*}
hostname=${hostname,,}
backend_scheme=${SERVER_BACKEND_URL%%://*}
backend_authority=${SERVER_BACKEND_URL#*://}
case $backend_scheme in
  http) backend_reverse="http://$backend_authority" ;;
  *) backend_reverse="https://$backend_authority" ;;
esac

is_true TLS_ENABLED && tls=true || tls=false
is_true LETSENCRYPT_ENABLED && letsencrypt=true || letsencrypt=false
if $letsencrypt; then
  $tls || fail "LETSENCRYPT_ENABLED needs TLS_ENABLED to be true"
  match LETSENCRYPT_EMAIL '^[^[:space:]"@]+@[^[:space:]"@]+$' "an email address"
  match LETSENCRYPT_DIRECTORY_URL '^https://[^[:space:]"]+$' "an https URL"
elif $tls; then
  for name in TLS_CERT_FILE TLS_KEY_FILE; do
    [[ -r ${!name} ]] || fail "$name points to ${!name}, which cannot be read"
  done
fi
is_true OIDC_IDP_LOGOUT && idp_logout=true || idp_logout=false
if ! $idp_logout; then
  require SERVER_LOGOUT_PATH
  match SERVER_LOGOUT_PATH '^/[A-Za-z0-9_./-]+$' "a path such as /logged-out"
  [[ -n $SERVER_PUBLIC_PATHS && $SERVER_LOGOUT_PATH =~ ^/($SERVER_PUBLIC_PATHS)(/|$) ]] ||
    fail "SERVER_LOGOUT_PATH must be inside one of the SERVER_PUBLIC_PATHS"
fi
protected='(?!openidAuthRedirect\z)'
if [[ -n $SERVER_PUBLIC_PATHS ]]; then
  protected="(?!(?:$SERVER_PUBLIC_PATHS)(?:/|\z)|openidAuthRedirect\z)"
fi
is_true BACKEND_TLS_VERIFY && backend_verify=true || backend_verify=false

if compgen -G '/usr/local/share/ca-certificates/*.crt' >/dev/null; then
  update-ca-certificates >/dev/null
fi

render() {
  cat <<EOF
ServerName $hostname
ServerTokens Prod
ServerSignature Off
TraceEnable Off
ErrorLog /dev/stderr
LogFormat "%a %l %u %t \"%m %U %H\" %>s %O \"%{User-Agent}i\"" server
LimitRequestBody 0

Listen 127.0.0.1:9180
<VirtualHost 127.0.0.1:9180>
  RedirectMatch 200 "^/healthz\$"
</VirtualHost>

EOF

  if $letsencrypt; then
    cat <<EOF
MDStoreDir /letsencrypt
MDCertificateAgreement accepted
MDContactEmail $(quote LETSENCRYPT_EMAIL)
MDCertificateAuthority $(quote LETSENCRYPT_DIRECTORY_URL)
MDCAChallenges http-01
MDCertificateStatus off
MDomain $hostname

EOF
  fi

  if $tls; then
    cat <<EOF
Listen 80
Listen 443
<VirtualHost *:80>
  ServerName $hostname
  CustomLog /dev/stdout server
  Redirect permanent "/" "$SERVER_URL/"
</VirtualHost>

<VirtualHost *:443>
  Protocols h2 http/1.1
  SSLEngine on
  SSLProtocol -all +TLSv1.2 +TLSv1.3
  SSLCipherSuite ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305
  SSLSessionTickets off
EOF
    if ! $letsencrypt; then
      printf '  SSLCertificateFile %s\n' "$(quote TLS_CERT_FILE)"
      printf '  SSLCertificateKeyFile %s\n' "$(quote TLS_KEY_FILE)"
      if [[ -n $TLS_CHAIN_FILE && -r $TLS_CHAIN_FILE ]]; then
        printf '  SSLCertificateChainFile %s\n' "$(quote TLS_CHAIN_FILE)"
      fi
    fi
  else
    cat <<EOF
Listen 80
<VirtualHost *:80>
EOF
  fi

  cat <<EOF
  ServerName $hostname
  CustomLog /dev/stdout server
  Header unset Strict-Transport-Security
  Header unset X-Content-Type-Options
  Header unset Permissions-Policy
  Header unset Referrer-Policy
  Header always set Strict-Transport-Security "max-age=31536000;"
  Header always set X-Content-Type-Options "nosniff"
  Header always set Permissions-Policy "usb=()"
  Header always set Referrer-Policy "strict-origin-when-cross-origin"
  Header edit* Set-Cookie "(?i);\s*(?:SameSite=[^;]*|Secure)(?=;|\$)" ""
  Header edit Set-Cookie "^(.*)\$" "\$1; Secure; SameSite=$COOKIE_SAMESITE"

  RewriteEngine On
  RewriteRule "(?:^|[/\x5c])\.\.(?:[;/\x5c]|\$)" "-" [F]
  RewriteCond %{QUERY_STRING} "(?:^|&)(?:auth_request_params|scopes)="
  RewriteRule "^/openidAuthRedirect" "-" [F]

EOF
  for name in X-Forwarded-For X-Forwarded-Host X-Forwarded-Proto X-Forwarded-Port X-Forwarded-Server X-Forwarded-Prefix X-Forwarded-User X-Forwarded-Email X-Real-IP X-Client-IP X-Original-URL X-Rewrite-URL Remote-User X-Remote-User; do
    unset_spellings "$name"
  done
  for name in "${claim_settings[@]}"; do
    [[ -z ${!name} ]] || printf '  RequestHeader unset %s early\n' "$(header_name "${!name}")"
  done
  cat <<EOF

  RequestHeader set Host "$authority" early
  RequestHeader edit Connection "(?i)^(?!\s*(?:close|keep-alive)\s*\$).*\$" ""
  RequestHeader set X-Forwarded-Proto "https" early
  RequestHeader set X-Forwarded-Host "$authority" early
  RequestHeader unset Forwarded early
  RequestHeader set X-Forwarded-For "expr=%{REMOTE_ADDR}"

  ProxyRequests Off
  ProxyPreserveHost On
  ProxyAddHeaders Off
  ProxyTimeout $PROXY_TIMEOUT
  ProxyPass "/" "$SERVER_BACKEND_URL/" retry=0 disablereuse=On
  ProxyPassReverse "/" "$backend_reverse/"
  ProxyPassReverse "/" "http://$authority/"

EOF

  if [[ $backend_scheme != http ]]; then
    printf '  SSLProxyEngine on\n'
    if $backend_verify; then
      cat <<EOF
  SSLProxyVerify require
  SSLProxyVerifyDepth 5
  SSLProxyCACertificateFile /etc/ssl/certs/ca-certificates.crt

EOF
    else
      cat <<EOF
  SSLProxyVerify none
  SSLProxyCheckPeerName off
  SSLProxyCheckPeerExpire off

EOF
    fi
  fi

  cat <<EOF
  OIDCProviderMetadataURL $(quote OIDC_PROVIDER_METADATA_URL)
  OIDCClientID $(quote OIDC_CLIENT_ID)
  OIDCClientSecret $(quote OIDC_CLIENT_SECRET)
  OIDCCryptoPassphrase $(quote OIDC_CRYPTO_PASSPHRASE)
  OIDCRedirectURI "$SERVER_URL/openidAuthRedirect"
  OIDCScope $(quote OIDC_SCOPE)
  OIDCPKCEMethod $OIDC_PKCE_METHOD
  OIDCXForwardedHeaders X-Forwarded-Proto X-Forwarded-Host
  OIDCSessionInactivityTimeout $OIDC_SESSION_INACTIVITY_TIMEOUT
  OIDCSessionMaxDuration $OIDC_SESSION_MAX_DURATION
  OIDCStateMaxNumberOfCookies 7 true
  OIDCCacheType file
  OIDCCacheDir /var/cache/server-oidc
  OIDCCacheEncrypt On
  OIDCCookie __Host-mod_auth_openidc_session
  OIDCStateCookiePrefix __Host-mod_auth_openidc_state_
  OIDCStripCookies __Host-mod_auth_openidc_session
EOF
  if [[ -n $OIDC_TOKEN_ENDPOINT_AUTH ]]; then
    printf '  OIDCProviderTokenEndpointAuth %s\n' "$OIDC_TOKEN_ENDPOINT_AUTH"
  fi
  if ! $idp_logout; then
    cat <<EOF
  OIDCProviderEndSessionEndpoint "$SERVER_URL$SERVER_LOGOUT_PATH"
  RewriteCond %{QUERY_STRING} id_token_hint=
  RewriteRule "^${SERVER_LOGOUT_PATH//./\\.}\$" "$SERVER_URL$SERVER_LOGOUT_PATH" [QSD,R=302,L]
EOF
  fi

  cat <<EOF

  <Location "/">
    OIDCPassClaimsAs none
    Require all denied
  </Location>

  <LocationMatch "^/$protected">
    AuthType openid-connect
    OIDCPassClaimsAs environment none
    <RequireAll>
      Require valid-user
EOF
  identity_rule OIDC_USERNAME
  identity_rule OIDC_ADDITIONAL_USERNAME
  identity_rule OIDC_ADDITIONAL_HASHED_USERNAME
  cat <<EOF
    </RequireAll>
    ErrorDocument 401 "You are not signed in, or your identity provider did not send a valid value for a claim that is used as the username."
EOF
  claim_header OIDC_USERNAME
  claim_header OIDC_EMAIL
  claim_header OIDC_FIRST_NAME
  claim_header OIDC_LAST_NAME
  claim_header OIDC_ADDITIONAL_USERNAME
  claim_header OIDC_ADDITIONAL_HASHED_USERNAME
  cat <<EOF
  </LocationMatch>

EOF
  if [[ -n $SERVER_PUBLIC_PATHS ]]; then
    cat <<EOF
  <LocationMatch "^/(?:$SERVER_PUBLIC_PATHS)(?:/|\z)">
    AuthType openid-connect
    OIDCUnAuthAction pass
    OIDCPassClaimsAs none
    Require valid-user
  </LocationMatch>

EOF
  fi

  cat <<EOF
  <LocationMatch "^/openidAuthRedirect\z">
    AuthType openid-connect
    Require valid-user
  </LocationMatch>

  IncludeOptional /etc/server-oidc/conf.d/*.conf
</VirtualHost>
EOF
}

umask 077
config=$(render)
printf '%s\n' "$config" >"$CONFIG"
umask 022

unset OIDC_CLIENT_SECRET OIDC_CRYPTO_PASSPHRASE

set +u
. /etc/apache2/envvars
set -u
mkdir -p "$APACHE_RUN_DIR" "$APACHE_LOCK_DIR"
rm -f "$APACHE_PID_FILE"

apache2 -t || fail "Apache rejected the generated configuration"
log "headers sent to the server:"
for name in "${claim_settings[@]}"; do
  header_line "$name"
done
log "serving $SERVER_URL, backend $SERVER_BACKEND_URL"
if $letsencrypt; then
  reload_on_new_certificate &
fi
exec apache2 -D FOREGROUND
