#!/usr/bin/with-contenv bashio
# Enrolls this installation with DZone, then opens one outbound frp tunnel per
# configured server. Each tunnel is supervised on its own and keeps retrying
# until the installation is approved.
set -e

ENROLL_URL="${ENROLL_URL:-https://www.dzone.be/ha-enroll}"
TOKEN_FILE=/data/token

# Read with jq rather than bashio::config, which needs the Supervisor API.
OPTIONS=/data/options.json
# Capitals and stray spaces are what people type most; accept them.
SUBDOMAIN="$(jq -r '.subdomain // ""' "$OPTIONS" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"

# --- Telling the user that the subdomain has to change -------------------------
# The Configuration screen cannot check a subdomain against DZone when it is
# saved, and an error in this log is easy to miss. So a refused subdomain also
# becomes a notification in Home Assistant itself (the bell in the sidebar), in
# the user's language.
CORE_API="${CORE_API:-http://supervisor/core/api}"
NOTIFICATION='dzone_remote_access'

core_api() { # core_api <GET|POST> <path> [json body]
  curl -s -m 15 -X "$1" -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" \
    -H 'Content-Type: application/json' ${3:+-d "$3"} "${CORE_API}/$2" 2>/dev/null || true
}

# refuse_subdomain <taken|reserved|format>: notifies, then stops the app.
refuse_subdomain() {
  local lang where title reason log
  lang="$(core_api GET config | jq -r '.language // "en"' 2>/dev/null || echo en)"
  case "$lang" in
    nl*) title="DZone Remote Access: kies een ander subdomein"
         where="Pas het aan onder Instellingen > Apps > DZone Remote Access > Configuratie en start de app opnieuw."
         case "$1" in
           taken)    reason="Het subdomein '${SUBDOMAIN}' is al in gebruik door een andere installatie." ;;
           reserved) reason="Het subdomein '${SUBDOMAIN}' is niet toegestaan." ;;
           *)        reason="'${SUBDOMAIN}' kan niet als subdomein gebruikt worden. Gebruik alleen letters, cijfers en koppeltekens, bijvoorbeeld: familie-janssens." ;;
         esac ;;
    fr*) title="DZone Remote Access : choisissez un autre sous-domaine"
         where="Modifiez-le sous Paramètres > Applications > DZone Remote Access > Configuration et redémarrez l'application."
         case "$1" in
           taken)    reason="Le sous-domaine '${SUBDOMAIN}' est déjà utilisé par une autre installation." ;;
           reserved) reason="Le sous-domaine '${SUBDOMAIN}' n'est pas autorisé." ;;
           *)        reason="'${SUBDOMAIN}' ne peut pas servir de sous-domaine. Utilisez uniquement des lettres, des chiffres et des traits d'union, par exemple : famille-janssens." ;;
         esac ;;
    *)   title="DZone Remote Access: choose another subdomain"
         where="Change it under Settings > Apps > DZone Remote Access > Configuration and start the app again."
         case "$1" in
           taken)    reason="The subdomain '${SUBDOMAIN}' is already used by another installation." ;;
           reserved) reason="The subdomain '${SUBDOMAIN}' is not allowed." ;;
           *)        reason="'${SUBDOMAIN}' cannot be used as a subdomain. Use only letters, digits and hyphens, for example: family-janssens." ;;
         esac ;;
  esac
  core_api POST services/persistent_notification/create \
    "$(jq -n --arg id "$NOTIFICATION" --arg t "$title" --arg m "${reason} ${where}" \
      '{notification_id: $id, title: $t, message: $m}')" >/dev/null
  case "$1" in
    taken)    log="Subdomain '${SUBDOMAIN}' is already used by another installation. Choose another one under Configuration and start the app again. Reinstalled this installation without a backup? Contact DZone." ;;
    reserved) log="Subdomain '${SUBDOMAIN}' is not allowed. Choose another one under Configuration and start the app again." ;;
    *)        log="'${SUBDOMAIN}' cannot be used as a subdomain. Use only letters, digits and hyphens, for example: family-janssens. Change it under Configuration and start the app again." ;;
  esac
  bashio::exit.nok "$log"
}

# Checked here, not in the option schema: Home Assistant would show the raw
# pattern as the error. The value is also written into a config file below.
[[ "$SUBDOMAIN" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || refuse_subdomain format

# --- Home Assistant's HTTP settings -------------------------------------------
# Read and changed through Home Assistant's own websocket API, the same way
# Settings > System > Network does.
CORE_WS="${CORE_WS:-ws://supervisor/core/websocket}"
HA_WAIT="${HA_WAIT:-15}" # seconds between checks while Home Assistant restarts
# Written the way Home Assistant stores them: a single address gets a /32 mask.
PROXIES='["172.30.33.0/24","127.0.0.1/32"]'
# jq helper: compare proxies regardless of that mask (127.0.0.1 = 127.0.0.1/32).
BARE='def bare: map(sub("/32$"; ""));'

# ws '<message with "id":1>': authenticates, sends one command, prints its reply.
ws() {
  { printf '%s\n' "{\"type\":\"auth\",\"access_token\":\"${SUPERVISOR_TOKEN:-}\"}" "$1"; sleep 3; } \
    | websocat -t "$CORE_WS" 2>/dev/null | jq -c 'select(.id == 1)' 2>/dev/null | head -n 1
}

# trusts_tunnel '<http config>': does this config already accept the tunnel?
trusts_tunnel() {
  jq -e --argjson want "$PROXIES" "$BARE"'
    .use_x_forwarded_for == true
    and ((($want | bare) - ((.trusted_proxies // []) | bare)) | length == 0)' \
    <<<"$1" >/dev/null 2>&1
}

manual_config_hint() {
  bashio::log.warning "$1 In Home Assistant, open Settings > System > Network > HTTP server,"
  bashio::log.warning "turn on 'Trust X-Forwarded-For' and add the trusted proxies 172.30.33.0/24 and 127.0.0.1."
}

# Without "Trust X-Forwarded-For" and these trusted proxies Home Assistant
# answers every tunnelled request with "400: Bad Request". Home Assistant stores
# a change as a trial and restarts; the app confirms it once Home Assistant is
# reachable again. Unconfirmed, Home Assistant reverts by itself after 5 minutes.
configure_home_assistant() {
  [ "$(jq -r '.configure_home_assistant' "$OPTIONS")" != "false" ] || return 0

  local reply="$1" stable pending wanted try
  if [ "$(jq -r '.success' <<<"$reply" 2>/dev/null)" != "true" ]; then
    manual_config_hint "Could not read Home Assistant's HTTP settings."
    return 0
  fi
  stable="$(jq -c '.result.stable' <<<"$reply")"
  pending="$(jq -c '.result.pending' <<<"$reply")"

  if [ "$pending" != "null" ] && [ "$(jq -r '.error' <<<"$pending")" = "null" ]; then
    if trusts_tunnel "$pending"; then
      ws '{"id":1,"type":"http/config/promote"}' >/dev/null || true
      bashio::log.info "Confirmed Home Assistant's new HTTP settings."
    else
      manual_config_hint "Home Assistant has unconfirmed HTTP settings, so they were left untouched."
    fi
    return 0
  fi
  if trusts_tunnel "$stable"; then
    return 0
  fi
  if [ "$pending" != "null" ]; then
    manual_config_hint "An earlier change to the HTTP settings failed, so it was not tried again."
    return 0
  fi

  # Keep what is there and add only the proxies that are missing.
  wanted="$(jq -c --argjson want "$PROXIES" "$BARE"'
    del(.created_at, .error, .error_message)
    | .use_x_forwarded_for = true
    | (.trusted_proxies // []) as $have
    | .trusted_proxies = $have + [$want[] | select(([.] | bare) - ($have | bare) | length > 0)]' <<<"$stable")"
  reply="$(ws "{\"id\":1,\"type\":\"http/config/configure\",\"config\":${wanted}}" || true)"
  if [ "$(jq -r '.success' <<<"$reply" 2>/dev/null)" != "true" ]; then
    manual_config_hint "Home Assistant did not accept the HTTP settings."
    return 0
  fi
  if [ "$(jq -r '.result.restart' <<<"$reply")" != "true" ]; then
    return 0 # Home Assistant saw nothing to change.
  fi
  bashio::log.info "Set Home Assistant to trust the tunnel. Home Assistant restarts once to apply this."

  # Confirm once Home Assistant is back and running on the new settings.
  for try in $(seq 1 16); do
    sleep "$HA_WAIT"
    reply="$(ws '{"id":1,"type":"http/config"}' || true)"
    [ "$(jq -r '.success' <<<"$reply" 2>/dev/null)" = "true" ] || continue
    pending="$(jq -c '.result.pending' <<<"$reply")"
    if trusts_tunnel "$(jq -c '.result.stable' <<<"$reply")"; then
      return 0
    fi
    if [ "$pending" = "null" ] || [ "$(jq -r '.error' <<<"$pending")" != "null" ]; then
      break
    fi
    if [ "$(jq -r '.result.active_config_type' <<<"$reply")" = "pending" ]; then
      ws '{"id":1,"type":"http/config/promote"}' >/dev/null || true
      bashio::log.info "Home Assistant is back; confirmed the new HTTP settings."
      return 0
    fi
  done
  manual_config_hint "The HTTP settings could not be confirmed."
}

HTTP_CONFIG="$(ws '{"id":1,"type":"http/config"}' || true)"

# The port Home Assistant listens on: 8123, or 80 on newer installations.
HA_PORT="$(jq -r '.result as $r
  | ($r[$r.active_config_type] | objects | .server_port)
    // (if $r.active_config_type == "default_legacy_port" then 8123 else null end)
    // $r.stable.server_port // empty' <<<"$HTTP_CONFIG" 2>/dev/null || true)"
[[ "$HA_PORT" =~ ^[0-9]+$ ]] || HA_PORT=8123
if [ "$(jq -r '.result.stable.ssl_certificate // empty' <<<"$HTTP_CONFIG" 2>/dev/null)" != "" ]; then
  bashio::log.warning "Home Assistant serves HTTPS itself (an SSL certificate is set under Settings > System > Network). The tunnel needs plain HTTP: remove the certificate there, DZone already provides HTTPS."
fi

# In the background: the tunnels below must not wait for a Home Assistant restart.
configure_home_assistant "$HTTP_CONFIG" &

# The token is this installation's own secret. It is generated once, kept in
# /data (part of Home Assistant backups) and only ever sent to the tunnel
# servers; DZone's website receives just its hash.
if ! grep -Eqx '[a-f0-9]{64}' "$TOKEN_FILE" 2>/dev/null; then
  (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$TOKEN_FILE")
fi
TOKEN="$(cat "$TOKEN_FILE")"
TOKEN_HASH="$(printf %s "$TOKEN" | sha256sum | cut -d' ' -f1)"
CODE="$(printf %s "${TOKEN_HASH:0:6}" | tr a-f A-F)"
# Where to take out or manage the subscription for this installation.
SUBSCRIBE_URL="${ENROLL_URL%/ha-enroll}/ha-subscribe?s=${SUBDOMAIN}&c=${CODE}"

# Ask where we stand. The website being unreachable must never keep an already
# approved installation offline, so anything but a clear refusal carries on.
ENROLLMENT="$(curl -s -m 20 -A 'Mozilla/5.0 (compatible; dzone-ha-app)' \
  -H 'Content-Type: application/json' \
  -d "{\"subdomain\":\"${SUBDOMAIN}\",\"token_hash\":\"${TOKEN_HASH}\"}" \
  "$ENROLL_URL" || true)"
STATUS="$(jq -r '.status // ""' <<<"$ENROLLMENT" 2>/dev/null || true)"
case "$STATUS" in
  active)  bashio::log.info "Active for ${SUBDOMAIN}.ha.dzone.be"
           # Only customers with a subscription have something to manage.
           if [ "$(jq -r '.subscription' <<<"$ENROLLMENT" 2>/dev/null)" = "true" ]; then
             bashio::log.info "Manage your subscription: ${SUBSCRIBE_URL}"
           fi ;;
  pending) bashio::log.warning "Not active yet. Subscribe here: ${SUBSCRIBE_URL}"
           bashio::log.warning "The connection starts by itself within a few minutes after payment. Pairing code: ${CODE}" ;;
  blocked) bashio::log.warning "Remote access is blocked. Contact DZone. Pairing code: ${CODE}" ;;
  expired) bashio::log.warning "Your subscription has ended. Renew here: ${SUBSCRIBE_URL}" ;;
  taken)   refuse_subdomain taken ;;
  invalid) refuse_subdomain reserved ;;
  busy)    bashio::log.warning "DZone cannot take the request right now; restart this app later. Pairing code: ${CODE}" ;;
  *)       bashio::log.warning "Could not reach DZone to check the status; connecting anyway. Pairing code: ${CODE}" ;;
esac
# The subdomain is accepted: an earlier notification about it no longer applies.
core_api POST services/persistent_notification/dismiss "{\"notification_id\":\"${NOTIFICATION}\"}" >/dev/null

trap 'exit 0' TERM INT

started=0
for SERVER in $(jq -r '.servers[]?' "$OPTIONS"); do
  [[ "$SERVER" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
    || bashio::exit.nok "Invalid server name: ${SERVER}"

  CONF="/tmp/frpc-${SERVER}.toml"
  (umask 077; cat > "$CONF" <<EOF
serverAddr = "${SERVER}"
serverPort = 7000
user = "${SUBDOMAIN}"
metadatas.token = "${TOKEN}"
loginFailExit = false
log.disablePrintColor = true
transport.tls.useSystemCa = true
transport.tls.serverName = "${SERVER}"

[[proxies]]
name = "ha"
type = "http"
localIP = "homeassistant"
localPort = ${HA_PORT}
subdomain = "${SUBDOMAIN}"
# Visitors always arrive over HTTPS; frps would otherwise report plain HTTP and
# Home Assistant would build http:// links for media and text-to-speech.
requestHeaders.set.x-forwarded-proto = "https"
EOF
  )

  bashio::log.info "Connecting to ${SERVER}"
  (
    while true; do
      # frpc's own log is written for developers; frpc-log.awk turns it into
      # the few messages a customer needs.
      frpc -c "$CONF" 2>&1 | awk -v server="$SERVER" -v port="$HA_PORT" \
        -v url="https://${SUBDOMAIN}.ha.dzone.be" -f /frpc-log.awk || true
      bashio::log.warning "The connection to ${SERVER} stopped; starting it again in 5 seconds."
      sleep 5
    done
  ) &
  started=$((started + 1))
done

[ "$started" -gt 0 ] || bashio::exit.nok "No servers configured."
wait
