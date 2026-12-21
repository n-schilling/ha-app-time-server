# shellcheck shell=bash
# ==============================================================================
# Device based MQTT discovery: one retained message per device announces all
# its entities (components). Takes over entities that versions before
# announced one by one, and removes components that are gone.
# Needs DISCOVERY_PREFIX and the array MQ with the mosquitto options; MQ may be
# empty when the clients read the broker from their configuration files
# (XDG_CONFIG_HOME).
# Shared: unchanged in every app with MQTT discovery from the shell; a change
# is made in the template repository first and then copied into every app.
# ==============================================================================

md_pub()   { mosquitto_pub "${MQ[@]}" -r -q 1 -t "$1" -s; }
md_clear() { mosquitto_pub "${MQ[@]}" -r -q 1 -t "$1" -n; }

# Retained messages on a topic filter as "topic<TAB>payload"; waits $2 s.
# A payload may end in a newline (older versions published jq's output as it
# was), so only lines with a topic and a tab count. Fails when the broker could
# not be asked: an empty answer then would be no answer.
md_retained() {
    local out rc=0
    out=$(mosquitto_sub "${MQ[@]}" -t "$1" --retained-only -W "${2:-2}" -F '%t	%p' 2>/dev/null) || rc=$?
    # 27: the wait ended, the usual end of a read of retained messages
    (( rc == 0 || rc == 27 )) || return 1
    awk -F '\t' 'NF >= 2 && $1 != ""' <<< "${out}"
}

# md_announce <device ID> <payload> [<filter of the single entity topics>]
# The payload holds device, origin and components; each component has its
# platform and unique ID. Fails when the broker cannot be read or does not
# take the device message, so the caller tries again, hand-over included.
md_announce() {
    local id=$1 payload=$2 legacy=${3:-} topic="${DISCOVERY_PREFIX}/device/$1/config"
    local -a singles=()
    local t found before gone

    # 1. Entities announced one by one before: Home Assistant hands them over
    #    to the device discovery, with their entity IDs and history
    if [[ -n "${legacy}" ]]; then
        found=$(md_retained "${legacy}") || return 1
        [[ -n "${found}" ]] && mapfile -t singles < <(cut -f1 <<< "${found}")
        for t in "${singles[@]}"; do
            printf '{"migrate_discovery":true}' | md_pub "${t}"
        done
    fi

    # 2. Components of the previous announcement that are gone: first announced
    #    with their platform only, which removes them, then left out
    found=$(md_retained "${topic}") || return 1
    before=$(cut -f2- <<< "${found}" | head -1)
    [[ -n "${before}" ]] || before='{}'
    gone=$(jq -c --argjson new "${payload}" '
        (.components // .cmps // {})
        | with_entries(select(.key as $k | ($new.components | has($k)) | not))
        | map_values({platform: (.platform // .p)})' <<< "${before}" 2>/dev/null) || gone=''
    if [[ -n "${gone}" && "${gone}" != '{}' ]]; then
        jq -c --argjson gone "${gone}" '.components += $gone' <<< "${payload}" | md_pub "${topic}" || return 1
    fi
    printf '%s' "${payload}" | md_pub "${topic}" || return 1

    # 3. The single entity topics go once Home Assistant has taken them over
    if (( ${#singles[@]} > 0 )); then
        sleep 2
        for t in "${singles[@]}"; do
            md_clear "${t}"
        done
        bashio::log.info "${#singles[@]} entities of ${id} moved to device discovery"
    fi
}
