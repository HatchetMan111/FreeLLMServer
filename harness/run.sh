#!/usr/bin/env bash
# =============================================================================
# Free-LLM-Proxmox – Mock-Harness (kein echter Proxmox nötig)
#
# Führt den Installer unter `unshare -rm` (Fake-Root) mit Fakebin-Mocks für
# pct/pveam/pvesm/curl/git/node/systemctl/apt-get/… aus. pct exec läuft
# tatsächlich: das Inner-Script wird in einen gemockten Dateibaum ausgeführt
# (Pfade per FREELLM_*-Env auf die Mock-Wurzel umgebogen).
#
# Aufruf:  harness/run.sh            (Exit 0 = alle Cases grün)
# =============================================================================
set -uo pipefail
export LC_ALL=C

# Im User-Namespace als Fake-Root laufen (EUID-Check des Installers testbar)
if [[ "${EUID:-$(id -u)}" -ne 0 && "${FREELLM_HARNESS_IN_NS:-}" != "1" ]]; then
    exec unshare -rm env FREELLM_HARNESS_IN_NS=1 bash "$0" "$@"
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="${HERE}/../install/freellm.sh"
WORK="$(mktemp -d /tmp/freellm-harness.XXXXXX)"
FAKEBIN="${WORK}/fakebin"
PASS=0; FAIL=0

cleanup_work() {
    if [[ $FAIL -eq 0 ]]; then
        rm -rf "$WORK"
    else
        echo "Harness-Artefakte bleiben liegen: $WORK" >&2
    fi
}
trap cleanup_work EXIT

echo "Workdir: $WORK"
echo "Installer: $INSTALLER"

# ── Assertions ─────────────────────────────────────────────────────────────
ok()   { PASS=$((PASS+1)); echo "  ✔ $1"; }
notok(){ FAIL=$((FAIL+1)); echo "  ✘ $1" >&2; }
case_start() { echo ""; echo "━━ $1 ━━━"; }

assert_rc0() {
    if [[ "${CASE_RC:-9}" -eq 0 ]]; then ok "$1"; else notok "$1 (rc=${CASE_RC}, Log: ${CASE_LOG:-?})"; fi
}
assert_rc_ne0() {
    if [[ "${CASE_RC:-0}" -ne 0 ]]; then ok "$1"; else notok "$1 (rc war 0, erwartet != 0)"; fi
}
assert_contains() {
    # assert_contains "Text" "Beschreibung" [Datei]
    local needle="$1" desc="$2" file="${3:-${CASE_LOG:-}}"
    if grep -qF -- "$needle" "$file" 2>/dev/null; then ok "$desc"; else
        notok "$desc – '$needle' nicht gefunden in ${file}"; fi
}
assert_not_contains() {
    local needle="$1" desc="$2" file="${3:-${CASE_LOG:-}}"
    if grep -qF -- "$needle" "$file" 2>/dev/null; then
        notok "$desc – '$needle' SOLLTE NICHT enthalten sein in ${file}"; else ok "$desc"; fi
}
assert_file_exists() {
    if [[ -e "$1" ]]; then ok "$2"; else notok "$2 – fehlt: $1"; fi
}
assert_file_missing() {
    if [[ ! -e "$1" ]]; then ok "$2"; else notok "$2 – existiert noch: $1"; fi
}
assert_file_contains() {
    if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else notok "$3 – '$2' nicht in $1"; fi
}
assert_mode_600() {
    local mode
    mode="$(stat -c '%a' "$1" 2>/dev/null || echo "?")"
    if [[ "$mode" == "600" ]]; then ok "$2"; else notok "$2 – Modus ist $mode (erwartet 600)"; fi
}

# ── Mocks schreiben ────────────────────────────────────────────────────────
write_mocks() {
    mkdir -p "$FAKEBIN"
    cat > "${FAKEBIN}/mock-pct" <<'MOCKEOF'
#!/usr/bin/env bash
STATE="${MOCK_STATE:?MOCK_STATE fehlt}"
mkdir -p "${STATE}/cts" "${STATE}/ctroot/root"
echo "pct $*" >> "${STATE}/calls.log"
cmd="${1:-}"; shift || true
ctfile() { echo "${STATE}/cts/$1.status"; }
# Argumente umschreiben OHNE sie zu zerlegen (mehrzeilige sh -c-Strings!)
rewrite_args() {
    local a
    REWRITTEN=()
    for a in "$@"; do
        REWRITTEN+=("${a//\/root\//$STATE/ctroot/root/}")
    done
}
case "$cmd" in
    list)
        echo "VMID        Status    Lock         Name"
        for f in "${STATE}"/cts/*.status; do
            [ -e "$f" ] || continue
            id="$(basename "$f" .status)"
            printf '%s %s freellm\n' "$id" "$(cat "$f")"
        done ;;
    status)
        f="$(ctfile "${1:-}")"
        if [ -f "$f" ]; then echo "status: $(cat "$f")"; exit 0; fi
        echo "no such container" >&2; exit 1 ;;
    config)
        f="$(ctfile "${1:-}")"
        [ -f "$f" ] || exit 1
        echo "hostname: freellm"
        echo "cores: 2" ;;
    create)
        id="$1"; tpl="$2"; shift 2
        printf '%s\n' "$tpl" > "${STATE}/cts/${id}.tpl"
        printf '%s\n' "$*" >> "${STATE}/create.args"
        if [ -n "${FAIL_CREATE:-}" ]; then
            # halbe CT-Config bleibt zurück (echtes PVE-Verhalten)
            echo running > "$(ctfile "$id")"
            echo "create failed" >&2; exit 1
        fi
        if [ -n "${FAIL_SPAWN:-}" ]; then echo stopped > "$(ctfile "$id")"
        else echo running > "$(ctfile "$id")"; fi
        exit 0 ;;
    start)
        f="$(ctfile "${1:-}")"; [ -f "$f" ] || exit 1
        if [ -n "${FAIL_SPAWN:-}" ]; then echo "spawn failed" >&2; exit 1; fi
        echo running > "$f" ;;
    stop)
        f="$(ctfile "${1:-}")"; [ -f "$f" ] && echo stopped > "$f"; exit 0 ;;
    destroy)
        rm -f "$(ctfile "${1:-}")"; exit 0 ;;
    push)
        id="$1"; src="$2"; dst="$3"
        dst="${dst//\/root\//$STATE/ctroot/root/}"
        mkdir -p "$(dirname "$dst")"
        cp "$src" "$dst" ;;
    exec)
        id="$1"; shift
        [ "${1:-}" = "--" ] && shift
        f="$(ctfile "$id")"
        if [ ! -f "$f" ] || [ "$(cat "$f")" != "running" ]; then
            echo "pct exec: container not running" >&2; exit 255
        fi
        rewrite_args "$@"
        if [ "${REWRITTEN[0]:-}" = "hostname" ]; then echo "10.99.0.55"; exit 0; fi
        exec "${REWRITTEN[@]}" ;;
    *) echo "mock-pct: unbekannt: $cmd" >&2; exit 1 ;;
esac
MOCKEOF

    cat > "${FAKEBIN}/mock-qm" <<'MOCKEOF'
#!/usr/bin/env bash
if [ "${1:-}" = "list" ]; then
    echo "      VMID NAME                 STATUS     MEM(MB) BOOT DISK(s)           ignored?"
    cat "${MOCK_STATE:-/tmp}/qms" 2>/dev/null || true
fi
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-pveam" <<'MOCKEOF'
#!/usr/bin/env bash
echo "pveam $*" >> "${MOCK_STATE:-/tmp}/calls.log"
case "${1:-}" in
    list|available)
        echo "debian-13-standard_13.1-1_amd64.tar.zst        123.45MB"
        echo "debian-13-standard_13.1-1_arm64.tar.zst        123.45MB" ;;
    download) exit 0 ;;
    *) exit 0 ;;
esac
MOCKEOF

    cat > "${FAKEBIN}/mock-pvesm" <<'MOCKEOF'
#!/usr/bin/env bash
case "$*" in
    *vztmpl*)
        echo "Name    Type   Status Total Used Available %"
        echo "local   dir    active 100.00 GiB 40.00 GiB 60.00 GiB 40.00%"
        echo "vmstore lvmthin active 500.00 GiB 10.00 GiB 490.00 GiB 2.00%" ;;
    *)
        if [ -n "${MOCK_PVESM_GIB:-}" ]; then
            # GiB-Format (manche Hosts/PVE-Versionen)
            echo "Name    Type    Status Total Used Available %"
            echo "local   dir     active 100.00 GiB 40.00 GiB 60.00 GiB 40.00%"
            echo "vmstore lvmthin active 500.00 GiB 10.00 GiB 490.00 GiB 2.00%"
        else
            # KiB-Ganzzahlen wie live auf ProxSmartHome (PVE 9): Header "(KiB)"
            echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
            echo "local             dir     active        71126168        39190020        28277396   55.10%"
            echo "local-lvm     lvmthin     active       165195776       128902264        36293511   78.03%"
        fi ;;
esac
MOCKEOF

    cat > "${FAKEBIN}/mock-curl" <<'MOCKEOF'
#!/usr/bin/env bash
out=""; fmt=""; url=""; hdr_next=0; max_next=0; out_next=0; fmt_next=0
for a in "$@"; do
    if [ "$hdr_next" = 1 ]; then hdr_next=0; continue; fi
    if [ "$max_next" = 1 ]; then max_next=0; continue; fi
    if [ "$out_next" = 1 ]; then out="$a"; out_next=0; continue; fi
    if [ "$fmt_next" = 1 ]; then fmt="$a"; fmt_next=0; continue; fi
    case "$a" in
        -o) out_next=1 ;;
        -w) fmt_next=1 ;;
        -H) hdr_next=1 ;;
        --max-time|--connect-timeout) max_next=1 ;;
        -m) max_next=1 ;;
        http://*|https://*) url="$a" ;;
        -*o) out_next=1 ;;
    esac
done
# Smoke-Fail-Lever: Port 14099 (update.sh-Smoke) nicht erreichbar simulieren
case "$url" in
    *14099*) [ -n "${MOCK_SMOKE_FAIL:-}" ] && exit 7 ;;
esac
body='{"ok":true}'
case "$url" in
    *"/v1/models"*) body='{"object":"list","data":[]}' ;;
    *"/health"*) body='{"ok":true,"version":"1.6.2"}' ;;
    "") body='{}' ;;
esac
if [ -n "$out" ] && [ "$out" != "/dev/null" ]; then
    printf '%s' "$body" > "$out"
    [ -n "$fmt" ] && printf '200'
elif [ -n "$fmt" ]; then
    printf '200'
else
    printf '%s' "$body"
fi
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-git" <<'MOCKEOF'
#!/usr/bin/env bash
STATE="${MOCK_STATE:-/tmp}"
echo "git $*" >> "${STATE}/calls.log"
if [ "${1:-}" = "--version" ]; then echo "git version 2.43.0"; exit 0; fi
if [ "${1:-}" = "-C" ]; then shift 2; fi
sub="${1:-}"; shift || true
case "$sub" in
    ls-remote)
        [ -f "${STATE}/git-tags" ] || exit 1
        while IFS= read -r t; do
            [ -n "$t" ] && printf 'abc1234\trefs/tags/%s\n' "$t"
        done < "${STATE}/git-tags" ;;
    clone)
        dest="${@: -1}"
        mkdir -p "$dest/.git" "$dest/router/bin" "$dest/router/src" "$dest/router/public" "$dest/data"
        printf '{"name":"free-llm","version":"1.6.2"}\n' > "$dest/package.json"
        printf 'MIT License\n' > "$dest/LICENSE"
        printf '# CHANGELOG\n' > "$dest/CHANGELOG.md"
        printf '// free-llm bin fixture\n' > "$dest/router/bin/free-llm.js"
        printf '// server fixture\n' > "$dest/router/src/server.js"
        printf '{}\n' > "$dest/router/catalog.snapshot.json"
        printf '{}\n' > "$dest/data/providers.json" ;;
    fetch) [ -n "${MOCK_GIT_FETCH_FAIL:-}" ] && exit 1; exit 0 ;;
    checkout) exit 0 ;;
    rev-parse)
        case "$*" in
            *--short*) echo "abc1234" ;;
            *) cat "${STATE}/head-sha" 2>/dev/null || echo "deadbeefcafe" ;;
        esac ;;
    tag)
        [ -f "${STATE}/git-tags" ] && cat "${STATE}/git-tags" ;;
    *) echo "fixture-ok" ;;
esac
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-node" <<'MOCKEOF'
#!/usr/bin/env bash
case "${1:-}" in
    -v|--version) echo "v20.19.2"; exit 0 ;;
esac
case "$*" in
    *--check*) exit "${MOCK_NODE_CHECK_FAIL:-0}" ;;
    *"free-llm.js start"*) exec sleep 30 ;;
    *update*) exit 0 ;;
    *version*) echo "1.6.2"; exit 0 ;;
    *) exit 0 ;;
esac
MOCKEOF

    cat > "${FAKEBIN}/mock-systemctl" <<'MOCKEOF'
#!/usr/bin/env bash
STATE="${MOCK_STATE:-/tmp}"
mkdir -p "${STATE}/svc"
echo "systemctl $*" >> "${STATE}/calls.log"
joined="$*"
svcs=""
for a in "$@"; do
    case "$a" in
        *.service|*.timer) svcs="$svcs $a" ;;
        freellm|freellm-update) svcs="$svcs $a" ;;
    esac
done
case "$joined" in
    *daemon-reload*) exit 0 ;;
    *is-active*)
        target="$(echo "$svcs" | awk '{print $1}')"
        target="${target%.service}"; target="${target%.timer}"
        if [ -f "${STATE}/svc/${target}.active" ]; then echo "active"; exit 0; fi
        echo "inactive"; exit 3 ;;
    *list-timers*)
        echo "NEXT LEFT LAST PASSED UNIT ACTIVATES"
        echo "Mon 2026-12-14 04:17:00 3h left - - freellm-update.timer freellm-update.service" ;;
    *enable*)
        for s in $svcs; do touch "${STATE}/svc/${s}.enabled"; done ;;
    *disable*)
        for s in $svcs; do
            n="${s%.service}"; n="${n%.timer}"
            rm -f "${STATE}/svc/${s}.enabled" "${STATE}/svc/${n}.active"
        done ;;
    *restart*)
        for s in $svcs; do
            n="${s%.service}"; n="${n%.timer}"
            touch "${STATE}/svc/${n}.active"
        done ;;
    *) exit 0 ;;
esac
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-apt-get" <<'MOCKEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "${MOCK_STATE:-/tmp}/calls.log"
exit "${MOCK_APT_FAIL:-0}"
MOCKEOF

    cat > "${FAKEBIN}/mock-useradd" <<'MOCKEOF'
#!/usr/bin/env bash
touch "${MOCK_STATE:-/tmp}/user-created"
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-id" <<'MOCKEOF'
#!/usr/bin/env bash
case "$*" in
    *freellm*) [ -f "${MOCK_STATE:-/tmp}/user-created" ] && exit 0 || exit 1 ;;
    *) exec /usr/bin/id "$@" ;;
esac
MOCKEOF

    cat > "${FAKEBIN}/mock-getent" <<'MOCKEOF'
#!/usr/bin/env bash
[ -n "${FAIL_DNS:-}" ] && exit 2
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-hostname" <<'MOCKEOF'
#!/usr/bin/env bash
echo "10.99.0.55"
MOCKEOF

    cat > "${FAKEBIN}/mock-chown" <<'MOCKEOF'
#!/usr/bin/env bash
exit 0
MOCKEOF

    cat > "${FAKEBIN}/mock-runuser" <<'MOCKEOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
    case "$1" in
        -u) shift 2 ;;
        --) shift; break ;;
        *) break ;;
    esac
done
exec "$@"
MOCKEOF

    cat > "${FAKEBIN}/mock-journalctl" <<'MOCKEOF'
#!/usr/bin/env bash
echo "Mock-Journalzeile (freellm)"
exit 0
MOCKEOF

    local pair name
    for pair in pct:mock-pct qm:mock-qm pveam:mock-pveam pvesm:mock-pvesm curl:mock-curl \
                git:mock-git node:mock-node systemctl:mock-systemctl \
                apt-get:mock-apt-get useradd:mock-useradd id:mock-id \
                getent:mock-getent hostname:mock-hostname chown:mock-chown \
                runuser:mock-runuser journalctl:mock-journalctl; do
        name="${pair%%:*}"
        chmod +x "${FAKEBIN}/${pair##*:}"
        ln -sf "${pair##*:}" "${FAKEBIN}/${name}"
    done
}

# ── State / Runner ─────────────────────────────────────────────────────────
MOCK_STATE=""; MOCK_ROOT=""
reset_state() {
    local name="$1"
    MOCK_STATE="${WORK}/state-${name}"
    MOCK_ROOT="${MOCK_STATE}/rootfs"
    mkdir -p "${MOCK_STATE}" "${MOCK_STATE}/cts" "${MOCK_STATE}/svc" \
             "${MOCK_STATE}/ctroot/root" \
             "${MOCK_ROOT}/opt" "${MOCK_ROOT}/etc" "${MOCK_ROOT}/var/log" \
             "${MOCK_ROOT}/var/lib" "${MOCK_ROOT}/etc/systemd/system"
    printf 'router-v1.6.2\nrouter-v1.6.1\nrouter-v1.5.0\n' > "${MOCK_STATE}/git-tags"
    printf 'deadbeefcafe1234\n' > "${MOCK_STATE}/head-sha"
    : > "${MOCK_STATE}/calls.log"
    : > "${MOCK_STATE}/qms"
    export MOCK_STATE
    export FREELLM_APP_BASE="${MOCK_ROOT}/opt/freellm"
    export FREELLM_CONFIG_DIR="${MOCK_ROOT}/etc/freellm"
    export FREELLM_HOME_DIR="${MOCK_ROOT}/var/lib/freellm"
    export FREELLM_SYSTEMD_DIR="${MOCK_ROOT}/etc/systemd/system"
    export FREELLM_INNER_LOG="${MOCK_ROOT}/var/log/freellm-setup.log"
    export FREELLM_LOG_FILE="${MOCK_STATE}/installer.log"
    unset FAIL_SPAWN FAIL_CREATE FAIL_DNS MOCK_SMOKE_FAIL MOCK_NODE_CHECK_FAIL MOCK_APT_FAIL MOCK_GIT_FETCH_FAIL MOCK_PVESM_GIB
    CASE_LOG="${MOCK_STATE}/out.log"
}

# Startet den Installer terminlos (setsid) – gibt IMMER 0 zurück, rc in CASE_RC.
run_installer() {
    CASE_RC=0
    setsid -w env PATH="${FAKEBIN}:${PATH}" MOCK_STATE="${MOCK_STATE}" \
        FREELLM_APP_BASE="${FREELLM_APP_BASE}" \
        FREELLM_CONFIG_DIR="${FREELLM_CONFIG_DIR}" \
        FREELLM_HOME_DIR="${FREELLM_HOME_DIR}" \
        FREELLM_SYSTEMD_DIR="${FREELLM_SYSTEMD_DIR}" \
        FREELLM_INNER_LOG="${FREELLM_INNER_LOG}" \
        FREELLM_LOG_FILE="${FREELLM_LOG_FILE}" \
        bash "${INSTALLER}" "$@" > "${CASE_LOG}" 2>&1 || CASE_RC=$?
    return 0
}

# Wie run_installer, aber in echter Einzeiler-Form: bash -c '<script>' <args…>
# (das erste Argument danach belegt $0 – genau die Grube aus der Konvention).
run_installer_oneliner() {
    CASE_RC=0
    setsid -w env PATH="${FAKEBIN}:${PATH}" MOCK_STATE="${MOCK_STATE}" \
        FREELLM_APP_BASE="${FREELLM_APP_BASE}" \
        FREELLM_CONFIG_DIR="${FREELLM_CONFIG_DIR}" \
        FREELLM_HOME_DIR="${FREELLM_HOME_DIR}" \
        FREELLM_SYSTEMD_DIR="${FREELLM_SYSTEMD_DIR}" \
        FREELLM_INNER_LOG="${FREELLM_INNER_LOG}" \
        FREELLM_LOG_FILE="${FREELLM_LOG_FILE}" \
        bash -c "$(cat "${INSTALLER}")" "$@" > "${CASE_LOG}" 2>&1 || CASE_RC=$?
    return 0
}

# ── Cases ──────────────────────────────────────────────────────────────────
case_syntax() {
    case_start "Syntax + ShellCheck"
    if bash -n "${INSTALLER}"; then ok "bash -n install/freellm.sh"; else notok "bash -n install/freellm.sh"; fi
    if command -v shellcheck >/dev/null 2>&1; then
        if shellcheck -x "${INSTALLER}" > "${WORK}/shellcheck.log" 2>&1; then
            ok "ShellCheck sauber"
        else
            # Nur Informational (SC2034/Setzungen) zählen nicht als Fail –
            # Fehler (error) zählen.
            if grep -q "(error)" "${WORK}/shellcheck.log"; then
                notok "ShellCheck-Fehler (siehe ${WORK}/shellcheck.log)"
            else
                ok "ShellCheck ohne Errors (Hinweise ignoriert)"
            fi
        fi
    else
        echo "  (shellcheck nicht vorhanden – übersprungen)"
    fi
}

ROUTER_KEY_SAVED=""
run_case_install() {
    case_start "Case 1: Install (Happy Path, Keys per Flag)"
    reset_state install
    run_installer --groq-key gsk_test123 --openrouter-key sk-or-test456
    assert_rc0 "Install Exit 0"
    assert_contains "http://10.99.0.55:4000/v1" "Summary zeigt OpenAI-Base-URL"
    assert_contains "Storage: local-lvm (lvmthin, 34.6 GB frei)" "Storage-Parser liest KiB-Format richtig (34.6 GB statt 0.0)"
    assert_not_contains " 0.0 GB frei" "Kein 0.0-GB-Parser-Artefakt (490.0 wuerde sonst Teilstring-matchen)"
    assert_contains "Keys eintragen (empfohlen" "Summary erklärt Keys per UI"
    assert_contains "http://10.99.0.55:4000/#keys" "Summary zeigt Direktlink zur Keys-Seite"
    assert_contains "Router-Key:" "Summary zeigt Router-Key-Zeile"
    assert_not_contains "gsk_test123" "Provider-Key taucht NICHT im Log auf"
    assert_not_contains "sk-or-test456" "OpenRouter-Key taucht NICHT im Log auf"
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "GROQ_API_KEY=gsk_test123" "Env-Datei hat Groq-Key"
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "OPENROUTER_API_KEY=sk-or-test456" "Env-Datei hat OpenRouter-Key"
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "FREE_LLM_PORT=4000" "Env-Datei hat Port 4000"
    assert_mode_600 "${FREELLM_CONFIG_DIR}/freellm.env" "Env-Datei ist 0600"
    assert_file_contains "${FREELLM_SYSTEMD_DIR}/freellm.service" "free-llm.js start" "Service startet den Router"
    assert_file_contains "${FREELLM_SYSTEMD_DIR}/freellm-update.timer" "OnCalendar=" "Timer gesetzt"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"ref": "router-v1.6.2"' "State kennt das Tag"
    assert_file_exists "${FREELLM_APP_BASE}/app/router/bin/free-llm.js" "App gestaged"
    assert_file_exists "${FREELLM_APP_BASE}/repo/.git" "Upstream-Repo geklont"
    if [[ -x "${FREELLM_APP_BASE}/update.sh" ]]; then ok "update.sh ausführbar"; else notok "update.sh ausführbar"; fi
    if grep -q "_amd64" "${MOCK_STATE}/cts/200.tpl" 2>/dev/null; then
        ok "Template ist amd64 (Host-Arch-Filter)"
    else
        notok "Template ist amd64 (Tpl: $(cat "${MOCK_STATE}/cts/200.tpl" 2>/dev/null))"
    fi
    if [[ -f "${FREELLM_SYSTEMD_DIR}/freellm-update.timer" && -f "${MOCK_STATE}/svc/freellm-update.timer.enabled" ]]; then
        ok "Timer aktiviert"
    else
        notok "Timer aktiviert"
    fi
    ROUTER_KEY_SAVED="$(sed -n 's/^FREE_LLM_API_KEY=//p' "${FREELLM_CONFIG_DIR}/freellm.env" | tail -1)"
    if [[ "$ROUTER_KEY_SAVED" == fllm-* ]]; then ok "Router-Key generiert (fllm-…)"; else notok "Router-Key generiert (ist: ${ROUTER_KEY_SAVED})"; fi
}

run_case_status() {
    case_start "Case 2: --status zeigt Key + Endpoint, keine Provider-Werte"
    run_installer --status
    assert_rc0 "--status Exit 0"
    assert_contains "http://10.99.0.55:4000/v1" "Status zeigt OpenAI-API"
    assert_contains "Router-Key: ${ROUTER_KEY_SAVED}" "Status zeigt Router-Key"
    assert_contains "GROQ_API_KEY" "Status nennt Provider"
    assert_not_contains "gsk_test123" "Provider-Keywert steht NICHT im Status"
}

run_case_update_stopped() {
    case_start "Case 3: --update auf gestopptem CT (startet ihn, Keys bleiben)"
    echo stopped > "${MOCK_STATE}/cts/200.status"
    : > "${MOCK_STATE}/calls.log"
    run_installer --id 200 --update --mistral-key mis_test999
    assert_rc0 "--update Exit 0"
    if grep -q "pct start 200" "${MOCK_STATE}/calls.log"; then
        ok "CT wurde vor pct exec gestartet"
    else
        notok "CT wurde vor pct exec gestartet"
    fi
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "GROQ_API_KEY=gsk_test123" "Groq-Key aus Case 1 erhalten"
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "MISTRAL_API_KEY=mis_test999" "Mistral-Key neu gesetzt"
    local key_now
    key_now="$(sed -n 's/^FREE_LLM_API_KEY=//p' "${FREELLM_CONFIG_DIR}/freellm.env" | tail -1)"
    if [[ "${key_now}" == "${ROUTER_KEY_SAVED}" ]]; then ok "Router-Key unverändert"; else notok "Router-Key unverändert (${key_now} != ${ROUTER_KEY_SAVED})"; fi
}

run_case_spawn_fail() {
    case_start "Case 4: FAIL_SPAWN (CT startet nicht → Abbruch + Cleanup)"
    reset_state spawn
    export FAIL_SPAWN=1
    run_installer --id 210
    assert_rc_ne0 "Install bricht ab"
    assert_contains "startet nicht" "Fehlermeldung nennt den Start-Fehler"
    if grep -q "pct destroy 210" "${MOCK_STATE}/calls.log"; then
        ok "Defekter CT wurde aufgeräumt (destroy)"
    else
        notok "Defekter CT wurde aufgeräumt (destroy)"
    fi
    unset FAIL_SPAWN
}

run_case_oneliner_forms() {
    case_start "Case 5: Einzeiler-Form ($0-Fallback + '--'-Trenner)"
    # $0 = --status (erste Option nach Script-String landet in $0)
    run_installer_oneliner --status
    assert_rc0 "bash -c 'script' --status Exit 0"
    assert_contains "Router-Key:" "Status-Ausgabe trotz $0-Trick"
    # $0 = -- , dann --status
    run_installer_oneliner -- --status
    assert_rc0 "bash -c 'script' -- --status Exit 0"
    assert_contains "Router-Key:" "Status-Ausgabe mit '--'-Trenner"
}

run_case_unknown_option() {
    case_start "Case 6: Unbekannte Option wird abgelehnt"
    run_installer --frobnicate
    assert_rc_ne0 "Exit != 0"
    assert_contains "Unbekannte Option" "Fehlermeldung nennt die Option"
}

run_update_sh() {
    CASE_RC=0
    env PATH="${FAKEBIN}:${PATH}" MOCK_STATE="${MOCK_STATE}" \
        APP_BASE="${FREELLM_APP_BASE}" \
        FREELLM_HOME_DIR="${FREELLM_HOME_DIR}" \
        CONFIG_DIR="${FREELLM_CONFIG_DIR}" \
        STATE_FILE="${FREELLM_HOME_DIR}/installer-state.json" \
        ENV_FILE="${FREELLM_CONFIG_DIR}/freellm.env" \
        FREELLM_UPDATE_LOCK="${MOCK_STATE}/update.lock" \
        bash "${FREELLM_APP_BASE}/update.sh" > "${CASE_LOG}" 2>&1 || CASE_RC=$?
    return 0
}

run_case_update_sh() {
    case_start "Case 7: CT-update.sh (unchanged / neuer Tag / Smoke-Fail-Rollback / data-only)"
    # Auf dem installierten Stand aus Case 5 (MOCK_STATE wie in Case 3)
    echo "marker-v2" > "${FREELLM_APP_BASE}/app/MARKER"
    run_update_sh
    assert_rc0 "Unverändert: Exit 0"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"result": "unchanged"' "State: unchanged"
    assert_file_contains "${FREELLM_APP_BASE}/app/MARKER" "marker-v2" "App wurde nicht angefasst"

    printf 'router-v1.6.3\nrouter-v1.6.2\n' > "${MOCK_STATE}/git-tags"
    printf 'cafe0123abcd\n' > "${MOCK_STATE}/head-sha"
    run_update_sh
    assert_rc0 "Neuer Tag: Exit 0"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"ref": "router-v1.6.3"' "State: neuer Ref"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"result": "updated"' "State: updated"
    assert_file_exists "${FREELLM_APP_BASE}/app/router/bin/free-llm.js" "App auf neuem Tag gestaged"
    assert_file_exists "${FREELLM_APP_BASE}/app.old/router/bin/free-llm.js" "Rollback-Kopie app.old vorhanden"

    echo "marker-v3" > "${FREELLM_APP_BASE}/app/MARKER"
    printf 'router-v1.6.4\nrouter-v1.6.3\n' > "${MOCK_STATE}/git-tags"
    export MOCK_SMOKE_FAIL=1
    run_update_sh
    assert_rc_ne0 "Smoke-Fail: Exit != 0"
    unset MOCK_SMOKE_FAIL
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"result": "failed"' "State: failed"
    assert_file_contains "${FREELLM_APP_BASE}/app/MARKER" "marker-v3" "Alte App läuft weiter (kein Swap)"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"ref": "router-v1.6.3"' "Ref unverändert v1.6.3"

    printf 'data-only\n' > "${FREELLM_CONFIG_DIR}/update-mode"
    printf 'router-v1.6.9\nrouter-v1.6.3\n' > "${MOCK_STATE}/git-tags"
    run_update_sh
    assert_rc0 "data-only: Exit 0"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"result": "data-only-ok"' "State: data-only-ok"
    assert_file_contains "${FREELLM_HOME_DIR}/installer-state.json" '"ref": "router-v1.6.3"' "data-only fasst Code nicht an"
}

run_case_env_file() {
    case_start "Case 8: --env-file (Keys + fester Router-Key, Unbekannte überspringen)"
    reset_state envfile
    local ef="${MOCK_STATE}/keys.env"
    printf 'GROQ_API_KEY=fromfile1\nUNKNOWN_THING=x\nFREE_LLM_API_KEY=fllm-fixedkey42\n' > "$ef"
    run_installer --id 220 --env-file "$ef"
    assert_rc0 "Install mit Env-Datei Exit 0"
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "GROQ_API_KEY=fromfile1" "Key aus Datei übernommen"
    assert_file_contains "${FREELLM_CONFIG_DIR}/freellm.env" "FREE_LLM_API_KEY=fllm-fixedkey42" "Fester Router-Key übernommen"
    assert_not_contains "UNKNOWN_THING" "Unbekannter Schlüssel nicht in Env-Datei (Sanity: Datei)" "${FREELLM_CONFIG_DIR}/freellm.env"
    assert_contains "fllm-fixedkey42" "Summary zeigt den festen Router-Key"
}

run_case_uninstall() {
    case_start "Case 9: --uninstall (ohne und mit --purge)"
    run_installer --id 220 --uninstall --yes
    assert_rc0 "Uninstall (ohne Purge) Exit 0"
    assert_file_missing "${FREELLM_APP_BASE}/app" "App-Verzeichnis entfernt"
    assert_file_missing "${FREELLM_CONFIG_DIR}/freellm.env" "Env-Datei entfernt"
    if grep -q "^220" <(PATH="${FAKEBIN}:${PATH}" pct list); then
        ok "Container bleibt ohne --purge bestehen"
    else
        notok "Container bleibt ohne --purge bestehen"
    fi
    run_installer --id 220 --uninstall --yes --purge
    assert_rc0 "Uninstall mit --purge Exit 0"
    if grep -q "^220" <(PATH="${FAKEBIN}:${PATH}" pct list); then
        notok "Container nach --purge weg"
    else
        ok "Container nach --purge weg"
    fi
}

run_case_qm_collision() {
    case_start "Case 10: VM-ID belegt (qm) -> nächste freie CT-ID wird gewählt"
    reset_state qm
    printf '200        bestehende-vm        running    4096    0                  \n' > "${MOCK_STATE}/qms"
    run_installer
    assert_rc0 "Install ohne --id bei belegter 200 Exit 0"
    assert_file_exists "${MOCK_STATE}/cts/201.tpl" "CT 201 wurde angelegt (200 von QEMU belegt)"
    assert_contains "Nächste freie CT-ID: 201" "Summary/Log nennt die gewählte ID 201"
}

run_case_pvesm_gib() {
    case_start "Case 11: pvesm im GiB-Format (anderer Host) parst ebenfalls richtig"
    reset_state gib
    export MOCK_PVESM_GIB=1
    run_installer --id 230
    assert_rc0 "Install im GiB-Format Exit 0"
    assert_contains "Storage: vmstore (lvmthin, 490.0 GB frei)" "GiB-Parser liefert 490.0 GB"
    unset MOCK_PVESM_GIB
}

main() {
    write_mocks
    export PATH="${FAKEBIN}:${PATH}"
    case_syntax
    run_case_install
    run_case_status
    run_case_update_stopped
    run_case_spawn_fail
    # Spawn-Case hat den State ersetzt – für Case 5/6 auf Install-Stand zurück:
    # (einfach: der install-State von Case 3 ist noch in $WORK/state-install)
    # Wir wechseln die Env-Pfade zurück:
    MOCK_STATE="${WORK}/state-install"
    MOCK_ROOT="${MOCK_STATE}/rootfs"
    export MOCK_STATE FREELLM_APP_BASE="${MOCK_ROOT}/opt/freellm" \
        FREELLM_CONFIG_DIR="${MOCK_ROOT}/etc/freellm" \
        FREELLM_HOME_DIR="${MOCK_ROOT}/var/lib/freellm" \
        FREELLM_SYSTEMD_DIR="${MOCK_ROOT}/etc/systemd/system" \
        FREELLM_INNER_LOG="${MOCK_ROOT}/var/log/freellm-setup.log" \
        FREELLM_LOG_FILE="${MOCK_STATE}/installer.log"
    CASE_LOG="${MOCK_STATE}/out.log"
    unset FAIL_SPAWN FAIL_CREATE FAIL_DNS MOCK_SMOKE_FAIL MOCK_NODE_CHECK_FAIL MOCK_APT_FAIL MOCK_GIT_FETCH_FAIL MOCK_PVESM_GIB
    run_case_oneliner_forms
    run_case_unknown_option
    run_case_update_sh
    run_case_env_file
    run_case_uninstall
    run_case_qm_collision
    run_case_pvesm_gib

    echo ""
    echo "════════════════════════════════════════════════════════════"
    echo " Ergebnis: ✔ ${PASS} gepasst · ✘ ${FAIL} fehlgeschlagen"
    echo "════════════════════════════════════════════════════════════"
    [[ $FAIL -eq 0 ]]
}

main "$@"
