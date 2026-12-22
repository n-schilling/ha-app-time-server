#!/bin/bash
# Runs the image through its own init under the app's AppArmor profile and
# checks what the profile promises: all four services run in the profile
# (enforce) as their users, the page, the time over HTTP and NTP answer, the
# sensor publisher reaches a broker, and the kernel logs no denial for the
# profile, from the start to the stop. Then the counter-check: a copy of the
# profile without a right the app needs, loaded under a name of its own, must
# make the start fail with a denial in the kernel log.
#
# set_system_clock is off, so the clock of the machine stays untouched:
# chronyd runs with -x and never uses sys_time, which this test leaves
# unchecked.
#
# Needs a kernel with AppArmor, sudo, and the profile loaded first:
#   sudo apparmor_parser -r -W time_server/apparmor.txt
# Usage: tests/apparmor.sh <image>
set -euo pipefail
cd "$(dirname "$0")/.."

readonly IMAGE=$1
readonly PROFILE=time_server
readonly BROKEN=time_server_check
readonly NET=time-server-apparmor-$$
readonly APP=${NET}-app
readonly BROKER=${NET}-broker
readonly SUPERVISOR=${NET}-supervisor
# Holds the socket of the Supervisor's API, as the Supervisor mounts it
readonly API=${NET}-api
readonly MOSQUITTO_IMAGE=eclipse-mosquitto:2.1.4-alpine@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4
# The Supervisor's network, so the client below is the ingress proxy at
# 172.30.32.2, the only peer the page answers
readonly SUBNET=172.30.32.0/23 APP_IP=172.30.32.10 INGRESS_IP=172.30.32.2

work=$(mktemp -d)
failed=0
fail() { echo "FAILED: $*"; failed=1; }
ok() { echo "ok: $*"; }

cleanup() {
    docker rm -f "${APP}" "${BROKER}" "${SUPERVISOR}" > /dev/null 2>&1 || true
    docker network rm "${NET}" > /dev/null 2>&1 || true
    docker volume rm "${API}" > /dev/null 2>&1 || true
    sudo apparmor_parser -R "${work}/broken.txt" > /dev/null 2>&1 || true
    sudo rm -rf "${work}"
}
trap cleanup EXIT

# Kernel lines of AppArmor denials for a profile (or its children) since $2
denials() { # denials <profile> <since, seconds since the epoch>
    sudo journalctl -k -o cat --since "@$2" --no-pager \
        | grep 'apparmor="DENIED"' | grep -E "profile=\"$1[\"/]" || true
}
# Denials the app causes without needing the right, each with its reason:
# - fsetid for install: the setup's `install -d -o <user> -g <group> -m <mode>`
#   changes the mode of a folder whose group root is not in; the kernel then
#   asks for fsetid only to decide whether to keep a setgid bit, which none of
#   these modes has. The check of the folders below shows the result is right.
expected() { grep -v -E 'comm="install" capability=4 +capname="fsetid"' || true; }

# The options of the app; set_system_clock off. The only server is
# unreachable, so the test needs no internet: chrony serves its local clock
# (serve_when_offline), which counts as synchronized for the time over HTTP.
cat > "${work}/options.json" << 'JSON'
{"set_system_clock": false, "mode": "server", "ntp_pool": "pool.ntp.org",
 "ntp_server": ["192.0.2.1"], "allowed_networks": [], "serve_when_offline": true,
 "mqtt_interval": 60, "discovery_prefix": "homeassistant", "log_level": "info"}
JSON
# A data folder of its own for each start, as the Supervisor fills it
options() {
    mkdir -p "${work}/$1"
    cp "${work}/options.json" "${work}/$1/options.json"
}

start_app() { # start_app <profile> <data folder>
    docker run -d --name "${APP}" --network "${NET}" --ip "${APP_IP}" --hostname 0123abcd-time-server \
        --security-opt "apparmor=$1" -e SUPERVISOR_TOKEN=test \
        -e SUPERVISOR_SOCKET=/run/supervisor/api/supervisor.sock -v "${API}:/run/supervisor/api" \
        -v "${work}/$2:/data" "${IMAGE}" > /dev/null
}

# From outside the app, as Home Assistant's ingress proxy and as a client on
# the network: the page, the time over HTTP, NTP and the sensor publisher's
# availability on the broker. Prints what answered; fails until all did.
probe() {
    docker run --rm -i --network "${NET}" --ip "${INGRESS_IP}" --entrypoint python3 "${IMAGE}" - "${APP_IP}" << 'PY'
import json, socket, subprocess, sys, urllib.request
app = sys.argv[1]
missing = []
try:
    with urllib.request.urlopen(f"http://{app}:8099/", timeout=3) as answer:
        assert answer.status == 200 and b"Time Server" in answer.read()
    print("page answers")
except Exception as err:
    missing.append(f"page ({err})")
try:
    with urllib.request.urlopen(f"http://{app}:8080/time", timeout=3) as answer:
        print("HTTP time answers:", json.load(answer)["iso"])
except Exception as err:
    missing.append(f"HTTP time ({err})")
try:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as ntp:
        ntp.settimeout(2)
        ntp.sendto(b"\x23" + 47 * b"\0", (app, 123))
        reply = ntp.recv(512)
    assert len(reply) >= 48 and reply[0] & 7 == 4, reply[:4]
    print("NTP answers, stratum", reply[1])
except Exception as err:
    missing.append(f"NTP ({err})")
state = subprocess.run(["mosquitto_sub", "-h", "broker", "-t", "chrony/chrony_ntp/availability",
                        "--retained-only", "-W", "2", "-C", "1"], capture_output=True, text=True).stdout.strip()
if state == "online":
    print("sensor publisher online on the broker")
else:
    missing.append(f"sensor publisher ({state or 'nothing on the broker'})")
if missing:
    print("not yet:", "; ".join(missing))
    sys.exit(1)
PY
}

wait_probe() { # wait_probe <seconds>
    local end=$((SECONDS + $1))
    while ((SECONDS < end)); do
        probe > "${work}/probe.log" 2>&1 && { cat "${work}/probe.log"; return 0; }
        sleep 2
    done
    cat "${work}/probe.log"
    return 1
}

app_log() {
    echo "--- app log"
    docker logs "${APP}" 2>&1 | tail -n 30
}

# Another app's test on this machine may hold the subnet for a while
for _ in $(seq 1 60); do
    docker network create --subnet "${SUBNET}" "${NET}" > /dev/null 2>&1 && break
    sleep 5
done
docker network inspect "${NET}" > /dev/null 2>&1 || { echo "FAILED: ${SUBNET} stays in use"; exit 1; }
docker run -d --name "${BROKER}" --network "${NET}" --ip 172.30.32.20 --network-alias broker \
    -v "${PWD}/tests/mosquitto.conf:/mosquitto/config/mosquitto.conf:ro" "${MOSQUITTO_IMAGE}" > /dev/null
# A stand-in for the Supervisor's API, for what the app asks: its options,
# the MQTT service and the ping of the base image. Like the real one it
# listens on the network and on a socket that only root may open, so a service
# that runs as its own user must not depend on the socket. AppArmor checks the
# socket by its path at the Supervisor's side, which is below /run/supervisor
docker run -d --name "${SUPERVISOR}" --network "${NET}" --ip 172.30.32.21 --network-alias supervisor \
    -v "${work}/options.json:/options.json:ro" -v "${API}:/run/supervisor/supervisor" --entrypoint python3 "${IMAGE}" -c '
import http.server, json, os, socketserver, threading
MQTT = {"host": "broker", "port": 1883, "ssl": False, "protocol": "3.1.1", "username": "", "password": ""}
class Api(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/services/mqtt":
            data = MQTT
        elif self.path == "/addons/self/options/config":
            with open("/options.json") as options:
                data = json.load(options)
        elif self.path == "/supervisor/ping":
            data = {}
        else:
            self.send_error(404)
            return
        body = json.dumps({"result": "ok", "data": data}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
os.umask(0o177)
socket = socketserver.ThreadingUnixStreamServer("/run/supervisor/supervisor/supervisor.sock", Api)
threading.Thread(target=socket.serve_forever, daemon=True).start()
http.server.HTTPServer(("0.0.0.0", 80), Api).serve_forever()
' > /dev/null

echo "=== The app under ${PROFILE}"
since=$(date +%s)
options data
start_app "${PROFILE}" data
if wait_probe 90; then
    ok "page, time over HTTP, NTP and the sensor publisher answer"
else
    fail "the app does not answer under the profile"
fi

# Every process of the container, the init included, in the profile as its user
uid_of() { docker exec "${APP}" id -u "$1"; }
declare -A want=(
    [chronyd]=$(uid_of chrony)
    [chrony_web.py]=$(uid_of chrony)
    [time_http.py]=$(uid_of timehttp)
    [chrony-mqtt-kpi]=$(uid_of chronymqtt)
)
top=$(docker top "${APP}" -eo pid,uid,args | tail -n +2)
for service in "${!want[@]}"; do
    line=$(grep -F -- "${service}" <<< "${top}" | grep -v -e s6-supervise -e s6-setuidgid | head -n 1 || true)
    if [[ -z "${line}" ]]; then
        fail "${service} does not run"
        continue
    fi
    read -r pid uid _ <<< "${line}"
    [[ "${uid}" == "${want[${service}]}" ]] && ok "${service} runs as uid ${uid}" \
        || fail "${service} runs as uid ${uid}, not ${want[${service}]}"
done
while read -r pid _ args; do
    label=$(sudo cat "/proc/${pid}/attr/current" 2> /dev/null | tr -d '\0\n') || continue
    [[ -z "${label}" ]] && continue
    [[ "${label}" == "${PROFILE} (enforce)" ]] || fail "${args} runs as ${label}"
done <<< "${top}"
ok "all $(wc -l <<< "${top}") processes of the container checked for ${PROFILE} (enforce)"

# The folders the setup makes with install, as init-chrony wants them
folders=$(docker exec "${APP}" stat -c '%n %U:%G %a' /data/chrony /data/web /run/chrony-web \
    /run/chrony-mqtt /run/time-http)
want_folders='/data/chrony chrony:chrony 750
/data/web chrony:chrony 700
/run/chrony-web chrony:chrony 755
/run/chrony-mqtt chronymqtt:chronymqtt 700
/run/time-http timehttp:timehttp 755'
[[ "${folders}" == "${want_folders}" ]] && ok "the setup's folders have their users and modes" \
    || fail "the setup's folders: ${folders}"

# A regular stop, as the Supervisor does it: s6 stops the services
docker stop -t 30 "${APP}" > /dev/null
sleep 2
found=$(denials "${PROFILE}" "${since}" | expected)
if [[ -n "${found}" ]]; then
    fail "the kernel denied ${PROFILE}:"
    echo "${found}"
    app_log
else
    ok "no denial for ${PROFILE} from the start to the stop, but the expected ones"
fi
((failed)) && app_log
docker rm -f "${APP}" > /dev/null

echo "=== Counter-check: ${BROKEN}, the profile without capability setuid"
# Without it the services cannot change to their users, so the app must fail
# and the kernel must log the denial: the test sees a missing right
sed -e "s/^profile ${PROFILE} /profile ${BROKEN} /" -e '/^  capability setuid,$/d' \
    time_server/apparmor.txt > "${work}/broken.txt"
grep -q "^profile ${BROKEN} " "${work}/broken.txt" && ! grep -q 'capability setuid,' "${work}/broken.txt" \
    || fail "the copy of the profile was not made"
sudo apparmor_parser -r -W "${work}/broken.txt"
since=$(date +%s)
options broken
start_app "${BROKEN}" broken
if wait_probe 30 > /dev/null; then
    fail "the app answers under ${BROKEN} too: the test would miss a right"
else
    ok "the app does not answer under ${BROKEN}"
fi
docker rm -f "${APP}" > /dev/null
sleep 1
found=$(denials "${BROKEN}" "${since}")
if grep -q 'capname="setuid"' <<< "${found}"; then
    ok "the kernel denied setuid to ${BROKEN}: $(grep -c . <<< "${found}") lines"
else
    fail "no denial of setuid for ${BROKEN} in the kernel log"
    echo "${found}"
fi
sudo apparmor_parser -R "${work}/broken.txt"

if ((failed)); then
    exit 1
fi
echo "All AppArmor checks passed."
