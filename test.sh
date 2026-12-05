#!/usr/bin/env bash
# Builds the image, starts it with sample options and checks that it creates its
# own token, that every generated frpc config is valid and that bad input is
# rejected. Enrollment is pointed at a dead address so no real request is made.
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1 # Git Bash on Windows: leave container paths alone

IMG=dzone-tunnel-test
docker build -q -t "$IMG" dzone_tunnel >/dev/null

# run_app <subdomain> [docker run flags...]: starts the app as Supervisor would.
run_app() {
  local subdomain=$1; shift
  docker run "$@" --rm --entrypoint sh -e ENROLL_URL=http://127.0.0.1:9/ -e CORE_API=http://127.0.0.1:9 \
    -e OPTS="{\"subdomain\":\"$subdomain\",\"servers\":[\"t1.example.test\",\"t2.example.test\"]}" \
    "$IMG" -c 'mkdir -p /data && printf %s "$OPTS" > /data/options.json && exec /init /run.sh'
}

id=$(run_app klant1 -d)
trap 'docker rm -f "$id" >/dev/null 2>&1' EXIT
sleep 5
docker exec "$id" grep -Eqx '[a-f0-9]{64}' /data/token || { echo "FAIL: no token was generated"; exit 1; }
n=$(docker exec "$id" sh -c 'for f in /tmp/frpc-*.toml; do frpc verify -c "$f" >&2 || exit 1; echo; done | wc -l')
[ "$n" -eq 2 ] || { echo "FAIL: expected 2 valid configs, got $n"; exit 1; }
# The log shows a readable message, once, and none of frpc's own lines.
log=$(docker logs "$id" 2>&1)
[ "$(grep -c "Cannot reach t1.example.test right now" <<<"$log")" -eq 1 ] || { echo "FAIL: no single readable message for an unreachable server"; echo "$log" | tail -5; exit 1; }
if grep -qE "client/service.go|\[W\]|\[I\]" <<<"$log"; then echo "FAIL: raw frpc lines reached the log"; exit 1; fi

# frpc-log.awk on lines as frpc really writes them.
nice=$(printf '%s\n' \
  '2026-12-04 18:40:36.296 [I] [sub/root.go:194] start frpc service for config file [/tmp/x.toml] with aggregated configuration' \
  '2026-12-04 18:40:36.300 [W] [client/service.go:380] connect to server error: invalid subdomain or token' \
  '2026-12-04 18:40:40.300 [W] [client/service.go:380] connect to server error: invalid subdomain or token' \
  '2026-12-04 18:40:44.465 [I] [client/service.go:389] [273ce667e763677f] login to server success, get run id [273ce667e763677f]' \
  '2026-12-04 18:40:44.504 [I] [client/control.go:174] [273ce667e763677f] [ha] start proxy success' \
  '2026-12-04 18:41:28.713 [E] [client/control.go:153] [273ce667e763677f] StartWorkConn contains error: work connection pool is full, discarding' \
  '2026-12-04 18:42:00.000 [E] [proxy/proxy_wrapper.go:262] [273ce667e763677f] [ha] connect to local service [homeassistant:8123] error: dial tcp 172.30.32.1:8123: connect: connection refused' \
  '2026-12-04 18:43:00.000 [W] [client/control.go:99] [273ce667e763677f] something unexpected happened' \
  | docker run --rm -i --entrypoint awk "$IMG" -v server=tunnel1.dzone.be -v port=8123 -v url=https://klant1.ha.dzone.be -f /frpc-log.awk | sed 's/^\[[0-9:]*\] //')
expected='WARNING: Not active yet for https://klant1.ha.dzone.be. Waiting for approval or payment; trying again automatically.
INFO: Remote access is active: https://klant1.ha.dzone.be
WARNING: Home Assistant is not answering on port 8123; it may be restarting.
WARNING: something unexpected happened'
[ "$nice" = "$expected" ] || { echo "FAIL: frpc-log.awk output differs:"; echo "$nice"; exit 1; }

# A subdomain that could break out of the TOML string must stop the app, with
# a message a customer can act on.
out=$(run_app 'x\"\nserverAddr = \"evil' 2>&1 || true)
grep -q "cannot be used as a subdomain" <<<"$out" || { echo "FAIL: invalid subdomain was not rejected"; echo "$out"; exit 1; }

# Capitals and spaces are accepted and normalised.
caps=$(run_app ' TheGame ' -d)
sleep 5
docker exec "$caps" grep -q 'subdomain = "thegame"' /tmp/frpc-t1.example.test.toml || { echo "FAIL: capitals in the subdomain were not accepted"; docker logs "$caps" 2>&1 | tail -3; exit 1; }
docker rm -f "$caps" >/dev/null 2>&1
# --- Home Assistant HTTP settings ---------------------------------------------
# scenario <name> <stable config json> [extra option] [mode]
# Starts the app next to tests/fake_ha_ws.sh, a stand-in for Home Assistant's
# websocket API that keeps the HTTP config the way Home Assistant does.
DEFAULTS='"cors_allowed_origins":[],"login_attempts_threshold":-1,"ip_ban_enabled":true,"ssl_profile":"intermediate_v6","use_x_frame_options":true,"created_at":"t","error":null,"error_message":null'
scenario() {
  docker rm -f "dzt-ws-$1" >/dev/null 2>&1 || true
  docker run -d --name "dzt-ws-$1" --entrypoint sh -e ENROLL_URL=http://127.0.0.1:9/ -e CORE_API=http://127.0.0.1:9 \
    -e CORE_WS=ws://127.0.0.1:8099 -e HA_WAIT=1 -e MODE="${4:-}" -e FAKE="$(cat tests/fake_ha_ws.sh)" \
    -e STATE="{\"stable\":{$2,$DEFAULTS},\"pending\":null,\"revert_at\":null,\"active_config_type\":\"stable\",\"default\":{}}" \
    -e OPTS="{\"subdomain\":\"klant1\",\"servers\":[\"t1.example.test\"]${3:-}}" "$IMG" -c '
      mkdir -p /data
      printf %s "$OPTS" > /data/options.json
      printf %s "$STATE" > /tmp/state.json
      printf "%s\n" "$FAKE" > /tmp/fake.sh
      touch /tmp/ws_requests
      websocat -t -E ws-l:127.0.0.1:8099 cmd:"bash /tmp/fake.sh" 2>/dev/null &
      sleep 1
      exec /init /run.sh' >/dev/null
  sleep 16
}
state() { docker exec "dzt-ws-$1" jq -c "$2" /tmp/state.json; }
sent() { docker exec "dzt-ws-$1" sh -c "grep -c '\"type\":\"$2\"' /tmp/ws_requests || true"; }
check() { if eval "$2"; then :; else echo "FAIL: $1"; docker logs "dzt-ws-$3" 2>&1 | tail -8; docker logs "dzt-$3" 2>&1 | tail -8; exit 1; fi; }
trap 'docker rm -f "$id" dzt-ws-fresh dzt-ws-done dzt-ws-merge dzt-ws-stored dzt-ws-off dzt-ws-old >/dev/null 2>&1' EXIT

scenario fresh '"server_port":80'
check "the tunnel is not trusted after a fresh start" '[ "$(state fresh ".stable | [.use_x_forwarded_for, .trusted_proxies, .server_port, .ip_ban_enabled]")" = "[true,[\"172.30.33.0/24\",\"127.0.0.1/32\"],80,true]" ]' fresh
check "the change was not confirmed" '[ "$(state fresh .pending)" = "null" ] && [ "$(sent fresh http/config/promote)" -eq 1 ]' fresh
check "metadata was sent back to Home Assistant" '! docker exec dzt-ws-fresh grep configure /tmp/ws_requests | grep -q created_at' fresh
check "the tunnel does not use the Home Assistant port" 'docker exec dzt-ws-fresh grep -q "localPort = 80" /tmp/frpc-t1.example.test.toml' fresh

scenario done '"server_port":8123,"use_x_forwarded_for":true,"trusted_proxies":["172.30.33.0/24","127.0.0.1"]'
check "settings that were already right were changed" '[ "$(sent done http/config/configure)" -eq 0 ]' done
check "port 8123 was not kept" 'docker exec dzt-ws-done grep -q "localPort = 8123" /tmp/frpc-t1.example.test.toml' done

scenario merge '"server_port":8123,"use_x_forwarded_for":true,"trusted_proxies":["10.0.0.5/32","127.0.0.1/32"]'
check "an existing trusted proxy was dropped or doubled" '[ "$(state merge ".stable.trusted_proxies")" = "[\"10.0.0.5/32\",\"127.0.0.1/32\",\"172.30.33.0/24\"]" ]' merge

# What Home Assistant really stores after the settings were entered by hand or
# migrated from configuration.yaml: 127.0.0.1 with a /32 mask.
scenario stored '"server_port":8123,"use_x_forwarded_for":true,"trusted_proxies":["172.30.33.0/24","127.0.0.1/32"]'
check "settings stored by Home Assistant itself were not recognised" '[ "$(sent stored http/config/configure)" -eq 0 ] && ! docker logs dzt-ws-stored 2>&1 | grep -q "Trust X-Forwarded-For"' stored

scenario off '"server_port":8123' ',"configure_home_assistant":false'
check "the opt-out was ignored" '[ "$(sent off http/config/configure)" -eq 0 ] && [ "$(state off ".stable.use_x_forwarded_for")" = "null" ]' off

scenario old '"server_port":8123' '' old
check "no manual instruction on an older Home Assistant" 'docker logs dzt-ws-old 2>&1 | grep -q "Trust X-Forwarded-For"' old
check "the tunnel did not start on an older Home Assistant" 'docker exec dzt-ws-old grep -q "localPort = 8123" /tmp/frpc-t1.example.test.toml' old

# --- A refused subdomain becomes a notification in Home Assistant ---------------
# refused <name> <enroll answer> <language> [subdomain]: the app next to stand-ins
# for DZone's enroll endpoint and for Home Assistant's REST API (which records
# what it is sent).
refused() {
  docker rm -f "dzt-no-$1" >/dev/null 2>&1 || true
  docker run -d --name "dzt-no-$1" --entrypoint sh -e ENROLL_URL=http://127.0.0.1:8098/ha-enroll \
    -e CORE_API=http://127.0.0.1:8097 -e ENROLL="$2" -e HA="{\"language\":\"$3\"}" \
    -e OPTS="{\"subdomain\":\"${4:-klant1}\",\"servers\":[\"t1.example.test\"]}" "$IMG" -c '
      mkdir -p /data
      printf %s "$OPTS" > /data/options.json
      serve() { while true; do printf "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s" "${#2}" "$2" | nc -l -p "$1" >> "$3" 2>/dev/null; done; }
      serve 8098 "$ENROLL" /tmp/enroll_requests &
      serve 8097 "$HA" /tmp/ha_requests &
      sleep 1
      exec /init /run.sh' >/dev/null
  sleep 12
}
# The app stops when it refuses a subdomain, so read the record from the stopped container.
told() { docker cp "dzt-no-$1":/tmp/ha_requests - 2>/dev/null | tar -xO 2>/dev/null | grep -ac "$2" || true; }
running() { docker inspect -f '{{.State.Running}}' "dzt-no-$1" 2>/dev/null; }
trap 'docker rm -f "$id" dzt-ws-fresh dzt-ws-done dzt-ws-merge dzt-ws-stored dzt-ws-off dzt-ws-old dzt-no-taken dzt-no-reserved dzt-no-format dzt-no-ok >/dev/null 2>&1' EXIT

refused taken '{"status":"taken"}' nl
check "no Dutch notification for a subdomain that is taken" '[ "$(told taken "persistent_notification/create")" -ge 1 ] && [ "$(told taken "al in gebruik door een andere installatie")" -ge 1 ]' no-taken
check "the app kept running with a taken subdomain" '[ "$(running taken)" = "false" ]' no-taken

refused reserved '{"status":"invalid"}' fr
check "no French notification for a reserved subdomain" '[ "$(told reserved "est pas autoris")" -ge 1 ]' no-reserved

refused format '{"status":"pending"}' en 'not_valid!'
check "no English notification for a malformed subdomain" '[ "$(told format "cannot be used as a subdomain")" -ge 1 ]' no-format

refused ok '{"status":"pending"}' nl
check "the app stopped although the subdomain was accepted" '[ "$(running ok)" = "true" ]' no-ok
check "an accepted subdomain did not clear the notification" '[ "$(told ok "persistent_notification/dismiss")" -ge 1 ] && [ "$(told ok "persistent_notification/create")" -eq 0 ]' no-ok

echo "OK"
