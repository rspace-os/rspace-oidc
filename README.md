# rspace-oidc
 
This is a docker container that adds single sign-on (SSO) to [RSpace](https://github.com/rspace-os/rspace-web), so your users can login to RSpace with the account they already have at your organisation.
 
It runs apache2 as a reverse proxy, which means it sits in front of RSpace and all traffic goes through it. It handles HTTPS, signs your users in, and then tells RSpace who they are.
 
Everything is setup using environment variables in your docker compose file, so you don't need to edit any apache config.
 
While this container was designed to be used with RSpace, it could be used for any other application that accepts OIDC claims like RSpace does. We have only tested it with RSpace.
 
- [Why we made our own](#why-we-made-our-own)
- [How it works](#how-it-works)
- [Set it up](#set-it-up)
- [Settings](#settings)
- [Usernames](#usernames)
- [HTTPS certificates](#https-certificates)
- [Paths that skip the login](#paths-that-skip-the-login)
- [Headers](#headers)
- [Logout](#logout)
- [Security notes](#security-notes)
- [Troubleshooting](#troubleshooting)
- [Building, testing and publishing](#building-testing-and-publishing)
- [Licences and source code](#licences-and-source-code)
- [What each file does](#what-each-file-does)
 
## Why we made our own
 
We wanted something simple and reliable to put in front of RSpace, and making our own means we can keep it that way.
 
It's a single container that you add to the docker compose file you already have. Let's Encrypt is built in, so you don't need another container just for HTTPS. It's only a Dockerfile, a startup script and some tests, so you can read through all of it if you want to know what it's doing.
 
We also haven't written any login code ourselves, as the login is handled by apache2 and mod_auth_openidc (an apache module for OIDC). If you've missed out a required setting, the container won't start and it will tell you which setting is missing.
 
Images are only published if they pass every test, including a set of attacks. We also check for Debian security updates every day, and patched images are published automatically.
 
## How it works
 
```
Browser --HTTPS--> rspace-oidc --HTTP--> rspace-app (Tomcat)
                        |
                        +--HTTPS--> your IdP
```
 
1. A user opens a page in RSpace. If they don't have a login session yet, apache sends them to your IdP.
2. Once they've logged in, the IdP sends them back to `/openidAuthRedirect`. Apache checks the response and creates a session for them.
3. On each request, apache picks out the claims you've chosen (such as `preferred_username`) and sends them to RSpace as headers (such as `OIDC_CLAIM_preferred_username`).
4. RSpace reads those headers and logs the user in.
 
You can find more information on mod_auth_openidc here - https://github.com/OpenIDC/mod_auth_openidc
 
The image is based on `debian:trixie-slim` and uses Debian's own apache packages.
 
## Set it up
 
You must already have RSpace working on Docker before you start. If you don't, follow the guide on the [rspace-docker](https://github.com/rspace-os/rspace-docker) repo first and then come back here.
 
### 1. Register RSpace at your IdP
 
You'll need to add RSpace as a new application at your IdP, using the following:
 
- Redirect URI: `https://<your host>/openidAuthRedirect`
- Flow: authorization code, with a client secret
 
Then make a note of the client ID, the client secret and the metadata URL (it ends in `/.well-known/openid-configuration`), as you'll need them in the next step.
 
### 2. Add the container
 
Paste this into the docker-compose.yaml file in your rspace-docker folder, under `services:`. The indentation already matches that file.
 
```yaml
    rspace-oidc:
      image: rspaceos/rspace-oidc:latest
      container_name: rspace-oidc
      restart: always
      security_opt:
        - no-new-privileges:true
      cap_drop:
        - ALL
      cap_add:
        - CHOWN
        - DAC_OVERRIDE
        - KILL
        - NET_BIND_SERVICE
        - SETGID
        - SETUID
      ports:
        - '80:80'
        - '443:443'
      volumes:
        - 'rspace-oidc-letsencrypt:/letsencrypt'
      environment:
        TZ: Europe/London
        SERVER_URL: https://rspace.example.org
        SERVER_BACKEND_URL: http://rspace-app:8080
        SERVER_PUBLIC_PATHS: 'public|ui|api|styles|scripts|resources|images|wopi|monitoring|ssoinfo|logout'
        SERVER_LOGOUT_PATH: /public/ssologout
 
        LETSENCRYPT_EMAIL: admin@example.org
 
        OIDC_PROVIDER_METADATA_URL: https://idp.example.org/.well-known/openid-configuration
        OIDC_CLIENT_ID: 'your-client-id'
        OIDC_CLIENT_SECRET: 'your-client-secret'
        OIDC_SCOPE: openid email profile
 
        OIDC_USERNAME: preferred_username
        OIDC_EMAIL: email
        OIDC_FIRST_NAME: given_name
        OIDC_LAST_NAME: family_name
        OIDC_ADDITIONAL_USERNAME: ''
        OIDC_ADDITIONAL_HASHED_USERNAME: ''
```
 
You also need to add the volume to the `volumes:` list at the bottom of the same file:
 
```yaml
  rspace-oidc-letsencrypt:
```
 
**You will need to change the example.org addresses, the client ID, the client secret and the claim names to match your own setup.** Have a read of [Usernames](#usernames) before you decide what to use for `OIDC_USERNAME`.
 
If your client secret has a `$` in it, write it as `$$`, as docker compose treats a single `$` as a variable. Your docker-compose.yaml file now has a secret in it, so don't commit it to a public repo.
 
See [HTTPS certificates](#https-certificates) for info on how Let's Encrypt works.
 
As both containers are in the same docker compose file, they share a docker network and can reach each other by name.
 
### 3. Close Tomcat's port
 
In the same docker-compose.yaml file, remove these lines from the `rspace-app` container:
 
```yaml
      ports:
        - '8080:8080'
```
 
**⚠️ You MUST do this step. RSpace trusts the login headers that it's sent, so anyone who can reach Tomcat directly can login as any user ⚠️**
 
### 4. Tell Tomcat it is behind HTTPS
 
Run this from inside your rspace-docker folder. It edits the 8080 connector in your server.xml file, and you should only run it once.
 
```
sed -i 's|<Connector port="8080"|<Connector port="8080" proxyPort="443" scheme="https" secure="true"|' configs/server.xml
```
 
### 5. Turn on SSO in RSpace
 
Next, you'll need to edit your deployment.properties file. `server.urls.prefix` and `user.signup` are already in there so just change those two, and then add the rest:
 
```
server.urls.prefix=https://rspace.example.org
user.signup=true
deployment.standalone=false
deployment.sso.type=openid
deployment.sso.logout.url=/openidAuthRedirect?logout=https%3A%2F%2Frspace.example.org%2Fpublic%2Fssologout
deployment.sso.openid.usernameClaim=OIDC_CLAIM_preferred_username
deployment.sso.openid.additionalUsernameClaim=
deployment.sso.openid.additionalHashedUsernameClaim=
deployment.sso.openid.emailClaim=OIDC_CLAIM_email
deployment.sso.openid.firstNameClaim=OIDC_CLAIM_given_name
deployment.sso.openid.lastNameClaim=OIDC_CLAIM_family_name
```
 
**The claims have to match in both files.** RSpace uses the same claim names as the container, but with `OIDC_CLAIM_` in front of them. For example, if I want my RSpace username to be the email claim, then I would set `OIDC_USERNAME: email` in docker-compose.yaml and `deployment.sso.openid.usernameClaim=OIDC_CLAIM_email` in deployment.properties.
 
This table shows how they match up:
 
| In `docker-compose.yaml` | In `deployment.properties` |
|---|---|
| `OIDC_USERNAME: preferred_username` | `usernameClaim=OIDC_CLAIM_preferred_username` |
| `OIDC_EMAIL: email` | `emailClaim=OIDC_CLAIM_email` |
| `OIDC_FIRST_NAME: given_name` | `firstNameClaim=OIDC_CLAIM_given_name` |
| `OIDC_LAST_NAME: family_name` | `lastNameClaim=OIDC_CLAIM_family_name` |
| `OIDC_ADDITIONAL_USERNAME: department` | `additionalUsernameClaim=OIDC_CLAIM_department` |
| `OIDC_ADDITIONAL_HASHED_USERNAME: iss` | `additionalHashedUsernameClaim=OIDC_CLAIM_iss` |
 
The container lists the headers it sends in the logs each time it starts. Once it's running, you can check them against your deployment.properties file:
 
```
docker logs rspace-oidc
```
 
Double check `usernameClaim` in particular. If it doesn't match and you've setup a suffix, then RSpace will give everyone the same username (it'll start with `null`).
 
### 6. Start it
 
```
docker compose up -d
```
 
If you're using Let's Encrypt, HTTPS will start working once the first certificate has come through, this usually takes less than a minute.
 
### 7. Update it every night
 
**⚠️ Please don't skip this step. We publish patched images automatically, but your server will keep running the old image until it pulls the new one, so without this you won't get any security fixes ⚠️**
 
Run `sudo crontab -e` on your server and add this line, changing the path to match your own rspace-docker folder:
 
```
30 5 * * * { cd /path/to/rspace-docker && docker compose pull -q rspace-oidc && docker compose up -d rspace-oidc; } >> /var/log/rspace-oidc-update.log 2>&1
```
 
This runs at 05:30 server time. New images start building at 03:17 UTC, so pick a quiet time that's at least an hour after that.
 
If there isn't a new image, then nothing gets restarted. If there is one, the container gets replaced. RSpace will be down for a few seconds when this happens, and your users will have to sign in again. Only `rspace-oidc` is updated by this, RSpace itself and the other containers are left alone.
 
Any errors go to `/var/log/rspace-oidc-update.log`, so have a look at it after the first night.
 
You also need to be on a tag that gets patches, such as `latest`. See [which tag to use](#which-tag-to-use).
 
If you want to check what version you're running:
 
```
docker inspect rspace-oidc --format '{{index .Config.Labels "org.opencontainers.image.version"}}'
```
 
## Settings
 
### Required
 
| Variable | What it is |
|---|---|
| `SERVER_URL` | The public address of your RSpace, such as `https://rspace.example.org`. It must be `https://` and can't have a path on the end |
| `SERVER_BACKEND_URL` | The address of the server behind the proxy, such as `http://rspace-app:8080`. You can use `http://`, `https://` or `h2://` |
| `SERVER_LOGOUT_PATH` | The page users see after logging out, for RSpace this is `/public/ssologout`. It must be inside `SERVER_PUBLIC_PATHS`. You don't need this if you've set `OIDC_IDP_LOGOUT: 'true'` |
| `OIDC_PROVIDER_METADATA_URL` | The metadata URL from your IdP. It must be `https://` |
| `OIDC_CLIENT_ID` | The client ID from your IdP |
| `OIDC_CLIENT_SECRET` | The client secret from your IdP |
| `OIDC_USERNAME` | The claim for the RSpace username |
| `OIDC_EMAIL` | The claim for the email address |
| `OIDC_FIRST_NAME` | The claim for the first name |
| `OIDC_LAST_NAME` | The claim for the last name |
| `LETSENCRYPT_EMAIL` | none | Your contact address. You must set this unless you've turned Let's Encrypt off |

 
The claims don't have any defaults, so you'll need to set each one here and in your [`deployment.properties`](#5-turn-on-sso-in-rspace) file.
 
### Username suffixes and scope
 
| Variable | Default | What it is |
|---|---|---|
| `OIDC_ADDITIONAL_USERNAME` | empty | A claim that gets added on to the username. See [Usernames](#usernames) |
| `OIDC_ADDITIONAL_HASHED_USERNAME` | empty | A claim that gets hashed and then added on to the username, this is normally `iss` |
| `OIDC_SCOPE` | `openid email profile` | The scopes to ask your IdP for. You might have to add more here if you're not seeing a claim |
 
### Login and session
 
| Variable | Default | What it is |
|---|---|---|
| `OIDC_CRYPTO_PASSPHRASE` | random at each start | Used to encrypt the session data. If you leave it as random, your users will be signed out when the container restarts |
| `OIDC_SESSION_INACTIVITY_TIMEOUT` | `1800` | How long a user can be inactive before their session ends, in seconds |
| `OIDC_SESSION_MAX_DURATION` | `28800` | The longest a session can last, in seconds |
| `OIDC_IDP_LOGOUT` | `false` | Logs the user out of the IdP too. See [Logout](#logout) |
| `OIDC_PKCE_METHOD` | `S256` | `S256`, `plain` or `none` |
| `OIDC_TOKEN_ENDPOINT_AUTH` | chosen from the IdP's metadata | `client_secret_basic`, `client_secret_post` or `client_secret_jwt` |
| `OIDC_ALLOW_HTTP` | `false` | Lets you use an `http://` IdP. Only use this for testing |
 
### HTTPS
 
| Variable | Default | What it is |
|---|---|---|
| `LETSENCRYPT_ENABLED` | `true` | Gets a certificate and renews it for you. By leaving this on, you're accepting the Let's Encrypt subscriber agreement. Only set it to `false` if you're using one of the [exceptions](#https-certificates) |
| `LETSENCRYPT_EMAIL` | none | Your contact address. You must set this unless you've turned Let's Encrypt off |
| `LETSENCRYPT_DIRECTORY_URL` | Let's Encrypt production | Change this if you want to use the staging server |
| `TLS_ENABLED` | `true` | Set this to `false` if you have another proxy handling HTTPS |
| `TLS_CERT_FILE` | `/certs/cert.pem` | Your own certificate |
| `TLS_KEY_FILE` | `/certs/priv.key` | The private key for your certificate |
| `TLS_CHAIN_FILE` | `/certs/chain.crt` | The chain file. This is ignored if the file doesn't exist |
 
### Connection to RSpace
 
| Variable | Default | What it is |
|---|---|---|
| `BACKEND_TLS_VERIFY` | `true` | Checks Tomcat's certificate if you're using `https://` or `h2://`. The certificate must match your public hostname |
| `SERVER_PUBLIC_PATHS` | empty, so every path needs a login | See [Paths that skip the login](#paths-that-skip-the-login) |
| `PROXY_TIMEOUT` | `300` | How long to wait for RSpace to respond, in seconds |
| `COOKIE_SAMESITE` | `None` | The `SameSite` value for RSpace's cookies, this can be `None`, `Lax` or `Strict` |
 
### Secrets from files
 
If you don't want your secrets showing up in `docker inspect`, you can have `OIDC_CLIENT_SECRET` and `OIDC_CRYPTO_PASSPHRASE` read from files instead. Set `OIDC_CLIENT_SECRET_FILE` or `OIDC_CRYPTO_PASSPHRASE_FILE` to the path of the file, and make sure you remove the normal variable, as you can't have both set.
 
### Folders you can mount
 
| Path | What it's used for |
|---|---|
| `/letsencrypt` | Your Let's Encrypt account and certificates. This must be a persistent volume |
| `/certs` | Your own certificate files |
| `/usr/local/share/ca-certificates` | Extra CA certificates (`.crt`), for when your IdP uses a private CA |
| `/etc/server-oidc/conf.d` | Extra apache config (`.conf`), this gets added to the end of the site config. It can override the security settings, so please ensure you know what you are doing before using it |
 
## Usernames
 
The username decides which RSpace account a person gets, so sort this out before anyone logs in.
 
**You must pick a claim that your users can't change themselves.** If someone can edit the claim at your IdP, then they may be able to take over another person's account.
 
`sub` never changes, but it's often a long random ID. `preferred_username` and `email` are easier to read, but check that your IdP controls them and not the user. Microsoft advises against using either of these two to decide who gets access.
 
If you already use SSO with RSpace and you're moving over to this container, then you need to keep the same claim and suffixes that you had before, otherwise your users will show up as new users.
 
RSpace adds a hash of `iss` (the address of your IdP) to usernames unless you tell it not to. If your current usernames end in a dot and 4 characters, you will need to set `OIDC_ADDITIONAL_HASHED_USERNAME: iss` and `additionalHashedUsernameClaim=OIDC_CLAIM_iss`.
 
### Suffixes
 
A suffix is a bit of extra text that gets added to the end of a username. You don't have to use them.
 
| Settings | Example username |
|---|---|
| `OIDC_USERNAME: preferred_username` | `jdoe` |
| plus `OIDC_ADDITIONAL_HASHED_USERNAME: iss` | `jdoe.68cb` |
| plus `OIDC_ADDITIONAL_USERNAME: department` | `jdoe.math.68cb` |
 
RSpace only uses the first 4 characters of each suffix. You'll need to set these up in your deployment.properties file too, see [step 5](#5-turn-on-sso-in-rspace).
 
### When a login is refused
 
Your users will see a 401 page if the username claim (or the claim for a suffix that you've setup):
 
- Isn't in the response from the IdP
- Starts or ends with a space
- Has a line break or another control character in it
 
We do this so that nobody ends up in the wrong account. If you use a suffix claim that's optional at your IdP, then any users who don't have it won't be able to login.
 
## HTTPS certificates
 
### Let's Encrypt
 
This is on by default. The container gets the certificate and renews it for you. Your users won't get signed out when it renews.
 
For this to work, your hostname needs to be in public DNS and port 80 has to be reachable from the internet. Let's Encrypt checks this every time the certificate is renewed, so you need to leave port 80 open.
 
 
### Your own certificate
 
You'll want to use this if your server can't be reached from the internet, or if your organisation issues its own certificates. Set `LETSENCRYPT_ENABLED: 'false'` and swap the Let's Encrypt volume for the folder that has your certificates in it:
 
```yaml
      volumes:
        - './certs:/certs:ro'
```
 
When you replace your certificate files, you need to reload apache as well, as it will keep on using the old certificate until you do:
 
```
docker kill -s USR1 rspace-oidc
```
 
⚠️ FOR LOCAL DEBUGGING ONLY: Set both `TLS_ENABLED: 'false'` and `LETSENCRYPT_ENABLED: 'false'`. The container will then run over plain HTTP on port 80, so make sure that your proxy is the only thing that can reach that port. This should be used for local debugging only, and must not be pushed in production. ⚠️
  
## Paths that skip the login
 
`SERVER_PUBLIC_PATHS` is a list of the paths that can be reached without going through the OIDC login. You only need the first part of each path, and they're separated by a `|`. For RSpace, you should use:
 
```
public|ui|api|styles|scripts|resources|images|wopi|monitoring|ssoinfo|logout
```
 
RSpace still does its own checks on these paths, so for example you'll still need an API key to use the API. You should not edit these manually. The RSpace team might add a new path if the path needs updated.
 

 
## Headers
 
### Sent to RSpace
 
| Header | What happens |
|---|---|
| Any `OIDC_*` header from the user | Removed |
| `OIDC_CLAIM_<claim>` | Set for each claim that you've chosen, such as `OIDC_CLAIM_email` |
| `X-Forwarded-For` | Replaced with the address that the connection came from |
| `Host`, `X-Forwarded-Host`, `X-Forwarded-Proto` | Replaced with the values from `SERVER_URL` |
| Other proxy headers that a user could fake, such as `Forwarded`, `X-Forwarded-Port`, `X-Real-IP`, `X-Original-URL` and `Remote-User` | Removed, this includes any that are spelt with a `_` instead of a `-` |
| `Connection` | Emptied, unless it's `close` or `keep-alive` |
| Login session cookie | Removed. Any other cookies are kept |
 
Only the claims that you've chosen are sent to RSpace. If a claim name has a `:` or a `/` in it, each one is changed to a `-` in the header name.
 
Paths that skip the login never get any `OIDC_*` headers, and the access token is never sent to RSpace.
 
### Sent to the browser
 
| Header | What happens |
|---|---|
| `Strict-Transport-Security` | Set to `max-age=31536000;` |
| `X-Content-Type-Options` | Set to `nosniff` |
| `Permissions-Policy` | Set to `usb=()` |
| `Referrer-Policy` | Set to `strict-origin-when-cross-origin` |
| `Set-Cookie` from RSpace | `Secure` and `SameSite` are set |
| `Location` from RSpace | `http://` addresses are changed to `https://` |
 
The first four will replace whatever RSpace sends.
 
## Logout
 
By default, logging out will end the RSpace session and the proxy session, but the user will still be logged in at your IdP. This means that if they click on login again, they may get signed straight back in.
 
If you want your users to be logged out of the IdP as well, set `OIDC_IDP_LOGOUT: 'true'` and add `https://<your host>/public/ssologout` as a post-logout redirect URI at your IdP.
 
## Security notes
 
**Tomcat must only be reachable through this container, see [step 3](#3-close-tomcats-port).**. The only port exposed in your docker network should be this container over port 443 and port 80. All the other containers will talk to eachother on the internal docker network.
 
Some other things to be aware of:
 
- `COOKIE_SAMESITE` is set to `None` so that RSpace works when it's embedded inside other sites, but this also means its cookies get sent on cross-site requests. If you don't embed RSpace anywhere, use `Lax`.
- Servers that update every night will run whatever we publish to Docker Hub. You can pin your compose file to a specific version/tag if you wish to review a release and its contents before it runs on your server.
- The apache config that gets generated has your client secret in it. Only root inside the container can read it.
- The access logs have usernames and IP addresses in them. They don't include query strings, as those can have login codes in them.
- The docker compose snippet drops every Linux capability apart from the six that apache needs, and it stops processes from gaining new privileges.
 
## Troubleshooting
 
Have a look at the logs first:
 
```
docker logs rspace-oidc
```
 
| Problem | Likely cause |
|---|---|
| The container keeps restarting | A setting is missing or isn't valid. Look for a line in the logs starting with `server-oidc: ERROR`, it will tell you which one |
| You get a white page on the RSpace side after logging in at the IdP | The username claim or a suffix claim didn't come through. Check the claim name and `OIDC_SCOPE` |
| The IdP says the redirect URI is invalid | You need to register `https://<your host>/openidAuthRedirect` exactly as it's written here |
| You get a 502 or 503 page once HTTPS is working | RSpace hasn't finished starting up yet, or `SERVER_BACKEND_URL` is wrong |
| You get a 503 page or a certificate warning on first startup | The certificate hasn't come through yet. Check your DNS and that port 80 is open |
| RSpace is showing its own login page | The SSO lines are missing from your deployment.properties file, or RSpace hasn't been restarted since you added them |
| Usernames have a suffix you didn't expect, or have lost one | Check `OIDC_ADDITIONAL_HASHED_USERNAME` and `additionalHashedUsernameClaim` |
| RSpace refuses the login, or usernames start with `null` | `usernameClaim` doesn't match `OIDC_USERNAME`. Compare it with the headers listed in `docker logs rspace-oidc` |
| `docker ps` says the container is healthy, but you can't login | The health check only looks at apache, it doesn't check your IdP or RSpace |
 
You can see the apache config that was made from your settings with the command below. Be careful where you paste the output, as it will have your client secret in it.
 
```
docker exec rspace-oidc cat /etc/apache2/sites-enabled/server-oidc.conf
```
 
## Building, testing and publishing
 
### Test locally
 
You'll need a Linux machine with Docker, Node.js, `jq`, `curl` and `openssl` installed.
 
```
docker build -t rspace-oidc:test .
test/run.sh rspace-oidc:test
```
 
This starts up the container with a mock (fake) IdP and a mock RSpace. It then tests the login, claims, headers and logout, and also runs a set of attacks against it (such as sending fake headers).
 
There's a separate test for Let's Encrypt. You'll also need [Pebble](https://github.com/letsencrypt/pebble) for this one, and `127.0.0.1 server.test` in your `/etc/hosts` file. It takes a few minutes, as it waits for a real renewal.
 
```
test/letsencrypt.sh rspace-oidc:test
```
 
### GitHub Actions
 
There are three workflows that build the image. They all run the full set of tests, and nothing gets published unless every test passes. You'll need to have `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` setup as repository secrets.
 
| Workflow | When it runs | What it publishes |
|---|---|---|
| Build and test | On every pull request | Nothing |
| Release | When a change is merged to `main` | `1.2.4`, `1.2` and `latest`, plus a GitHub release with the package list |
| Daily patch | Every day at 03:17 UTC, or when you run it by hand | `1.2.3-patch-2026-12-29`, `1.2` and `latest` |
 
The release and daily patch workflows also publish the [source code](#source-code) under a matching `-source` tag. The source gets pushed first, so there's never an image published without it.
 
**Releases**
 
Each release bumps the last number up by one. If you want to bump a different number, put one of these markers in your commit or merge message:
 
| Marker | From `1.2.3` to |
|---|---|
| none | `1.2.4` |
| `[minor]` | `1.3.0` |
| `[major]` | `2.0.0` |
 
If you've only changed documentation, tests or `.github`, then a release won't be made, as the image would be the same. The first release is `1.0.0`.
 
**Daily patches**
 
This checks the published image for any Debian package updates. If there aren't any, then nothing is built or published. If there are, it rebuilds the last release with the updates, so any changes that haven't been released yet won't end up in it.
 
GitHub turns off scheduled workflows on public repos after 60 days of no activity. To get around this, the daily patch workflow re-enables itself each time it runs, so patches should carry on even if nobody has touched the code. GitHub doesn't guarantee that this will always work though, so check the Actions tab every now and then. If it's been turned off, you can turn it back on from there.
 
#### Which tag to use
 
| Tag | Gets daily patches | Gets new releases |
|---|---|---|
| `latest` | Yes | Yes |
| `1.2` | Yes, while it's the newest release | Only `1.2.x` |
| `1.2.3` | No, it never changes | No |
 
If you're on `latest`, then your nightly update will install new releases too. This includes `[major]` releases, which may need you to change your settings. If you're the one publishing a release, read through the release notes before it goes out.
 
## Licences and source code
 
The image has Debian packages in it, and each one keeps its own licence. You can find the licence texts inside the image at `/usr/share/doc/<package>/copyright`, and Apache's `NOTICE` files are kept next to them.
 
### Source code
 
Every image has a matching tag that ends in `-source`, which has the source code for every Debian package in that image. For example, the source for `1.2.3` is `1.2.3-source`, and the source for `1.2.3-patch-2026-12-29` is `1.2.3-patch-2026-12-29-source`.
 
You can't run this as a container, it's only there to download, and it's several hundred MB in size:
 
```
docker create --name rspace-oidc-source rspaceos/rspace-oidc:1.2.3-source none
docker cp rspace-oidc-source:/ ./source
docker rm rspace-oidc-source
```
 
If you're using `latest` or `1.2`, you'll need to [check which version you're running](#7-update-it-every-night) first.
 
### Package list
 
Every image comes with a software bill of materials (SBOM), this is a list of every package in the image and what version it is. You can download it with:
 
```
docker buildx imagetools inspect rspaceos/rspace-oidc:latest --format '{{ json (index .SBOM "linux/amd64").SPDX }}' > sbom.json
```
 
There's also an `sbom.json` file on each GitHub release.
 
## What each file does
 
| File name | File role |
|---|---|
| `Dockerfile` | Installs apache and the modules it needs, and collects their source code |
| `entrypoint.sh` | Checks your settings, writes the apache config from them and then starts apache |
| `test/run.sh` | The main set of tests |
| `test/letsencrypt.sh` | Tests getting a certificate and renewing it |
| `test/mock.mjs` | The mock IdP and mock RSpace that the tests use |
| `.github/workflows/build.yml` | Builds, tests and publishes the image. It runs on pull requests, and the other two workflows use it too |
| `.github/workflows/release.yml` | Publishes a new version when a change is merged |
| `.github/workflows/patch.yml` | Publishes a patched image when Debian has updates |
| `.github/scripts/next-version.sh` | Works out what the next version number is |
| `.github/scripts/check-updates.sh` | Checks the published image for package updates |
| `.github/dependabot.yml` | Keeps the GitHub Actions versions up to date |
| `.dockerignore` | Keeps everything apart from `entrypoint.sh` out of the image build |
 