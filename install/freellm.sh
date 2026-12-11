#!/usr/bin/env bash
# =============================================================================
#  ⚡ Free-LLM Router – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/FreeLLMServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin den
#  Free-LLM Router (https://github.com/nejib1/Free-LLM, MIT): alle kostenlosen
#  LLM-APIs (Gemini, Groq, OpenRouter, NVIDIA, Cohere, 60+ weitere) hinter
#  EINER Adresse – OpenAI- UND Anthropic-kompatibel, mit automatischem
#  Failover. Der Router-Katalog aktualisiert sich selbst alle paar Stunden
#  live von free-llm.com; ein systemd-Timer im Container zieht zusätzlich
#  täglich auf den neuesten Router-Release-Tag (mit Rollback bei Fehler).
#
#  Am Ende bekommt man einen Endpoint für seine Harnesses:
#    OpenAI-API:    http://<CT-IP>:4000/v1          (Base-URL)
#    Anthropic-API: http://<CT-IP>:4000             (Claude Code & Co.)
#    API-Key:       der Router-Key aus der Summary (wird beim Install
#                   generiert oder per --router-key gesetzt)
#    Modell:        auto | auto:coding | auto:smart | auto:fast | …
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FreeLLMServer/main/install/freellm.sh)"
#
#  Provider-Keys kommen am einfachsten über die Web-UI (Dashboard → #keys).
#  Der Einzeiler läuft auch ganz ohne Keys (Gast-Modus). Wer will, gibt sie
#  schon hier mit:
#    ... " --groq-key gsk_… --gemini-key AIza… --openrouter-key sk-or-…
#
#  Update / Deinstall / Status / Logs / Debug:
#    ... " --update  |  ... " --uninstall  |  ... " --status  |  ... " --logs  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.2"
APP_NAME="freellm"
REPO_OWNER="HatchetMan111"
REPO_REPO="FreeLLMServer"

UPSTREAM_URL="https://github.com/nejib1/Free-LLM.git"
ROUTER_TAG=""                       # leer = neuestes router-v*-Tag auflösen

# Pfade im Container. Alle überschreibbar, damit der Mock-Harness (unshare)
# sie in einen schreibbaren Teststamm legen kann – produktiv bleiben die Defaults.
APP_BASE="${FREELLM_APP_BASE:-/opt/freellm}"              # repo/ (git), app/ (staged), app.old/, update.sh
FREELLM_HOME_DIR="${FREELLM_HOME_DIR:-/var/lib/freellm}"  # Router-Home: config.json (Keys verschlüsselt), catalog.json, state.json
CONFIG_DIR="${FREELLM_CONFIG_DIR:-/etc/freellm}"          # freellm.env (0600), update-mode
ENV_FILE="${CONFIG_DIR}/freellm.env"
STATE_FILE="${FREELLM_HOME_DIR}/installer-state.json"
SYSTEMD_DIR="${FREELLM_SYSTEMD_DIR:-/etc/systemd/system}"
INNER_LOG="${FREELLM_INNER_LOG:-/var/log/freellm-setup.log}"
PW_FILE="/root/freellm-root-pw.txt"   # Root-Passwort zum Zurücklesen für --status

CT_ID=""                            # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="freellm"
DEFAULT_STORAGE=""                  # leer = automatisch (Rangliste in choose_storage)
CT_ROOTFS=8                         # GB – Router + Katalog + Logs sind klein
CT_CORES=2
CT_MEMORY=2048                      # MB – Node-Router, keine Inferenz
CT_SWAP=512                         # MB
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""                       # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""                      # leer = automatisch generieren
CT_SSHKEY=""                        # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""                     # aufgelöste Key-Datei für pct create

PORT=4000                           # Router-Port (Upstream-Default)

UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
LOGS_CHECK=false
LOGS_LINES=100
PURGE=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="${FREELLM_LOG_FILE:-/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log}"
# Fertiger Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar.
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FreeLLMServer/main/install/freellm.sh)"'

# ── Keys / Update-Modus (Werte werden NIE geloggt) ──────────────────────────
ROUTER_KEY=""                       # leer = generieren (Install) / bestehend behalten (Update)
UPDATE_MODE="auto"                  # auto = Code-Tags täglich ziehen | data-only = nur Katalog
ENV_FILE_IN=""                      # --env-file PFAD mit KEY=WERT-Zeilen
KEY_GROQ=""; KEY_GEMINI=""; KEY_OPENROUTER=""; KEY_MISTRAL=""
KEY_CEREBRAS=""; KEY_COHERE=""; KEY_NVIDIA=""; KEY_SAMBANOVA=""; KEY_TOGETHER=""
CLOUDFLARE_ACCOUNT_ID=""; KEY_CLOUDFLARE=""
PROVIDER_KEYS=()                    # --provider-key slug=WERT (wiederholbar)

# Host-Architektur bestimmt die Template-Auswahl.
# Ohne diesen Filter wählt `sort -rV` auf amd64-Hosts das arm64-Template,
# `pct create --start` meldet dann Exit 0, der CT bleibt aber stehen.
RAW_ARCH="$(uname -m 2>/dev/null || echo x86_64)"
HOST_ARCH=""
case "$RAW_ARCH" in
    x86_64)          HOST_ARCH="amd64" ;;
    aarch64|arm64)   HOST_ARCH="arm64" ;;
    *)               HOST_ARCH="" ;;
esac

# ── Farben & Logging ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1
TEE_PID=$!

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den Exit-Status des Scripts.
    local rc=$?
    # tee-Puffer leeren: FDs schließen, DANN auf tee warten (umgekehrt blockiert
    # es ewig). Ohne das fehlen die letzten Zeilen.
    if [[ -n "${TEE_PID:-}" ]]; then
        exec 1>&- 2>&-
        wait "$TEE_PID" 2>/dev/null || true
    fi
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    return "$rc"
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 25 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Router + Update-Timer):"
        pct exec "$CT_ID" -- sh -c "
            tail -n 40 '${INNER_LOG}' 2>/dev/null
            echo '--- journalctl -u freellm (letzte Zeilen) ---'
            journalctl -u freellm --no-pager 2>/dev/null | tail -n 30
            echo '--- journalctl -u freellm-update (letzte Zeilen) ---'
            journalctl -u freellm-update --no-pager 2>/dev/null | tail -n 20
        " 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    # CT-IDs sind systemweit eindeutig: eine QEMU-VM blockiert dieselbe Nummer.
    # Deshalb pct- UND qm-Listen prüfen (Live-Fund: "VM 204 already exists",
    # obwohl in pct list nichts stand).
    local id="$ID_SCAN_START" used=""
    used=$( { pct list 2>/dev/null | awk 'NR>1 {print $1}'; \
              qm list 2>/dev/null | awk 'NR>1 {print $1}'; } | LC_ALL=C sort -u || true)
    while grep -qx "$id" <<<"$used"; do
        id=$((id + 1))
    done
    echo "$id"
}

ct_exists() {
    pct status "$1" &>/dev/null
}

find_ct_id_by_hostname() {
    # `pct list`-Spalten variieren (Lock-Spalte oft leer) → Name ist IMMER das
    # letzte Feld. Zusätzlich Fallback über die CT-Config, weil $NF auf
    # manchen Hosts nicht greift.
    local id=""
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)
    if [[ -n "$id" ]]; then
        echo "$id"
        return 0
    fi
    local candidate
    for candidate in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
        if pct config "$candidate" 2>/dev/null | grep -qx "hostname: ${CT_HOSTNAME}"; then
            echo "$candidate"
            return 0
        fi
    done
    return 0
}

get_ct_ip() {
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    # || true INNERHALB der Substitution: unter pipefail killt sonst ein
    # pct-exec-Fehlschlag die ganze Zuweisung.
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_started() {
    # `pct create --start` bzw. `pct start` können Exit 0 liefern, obwohl der
    # Spawn scheitert (falsches Template-Arch, kein Platz). Deshalb aktiv pollen.
    local id="$1" i state=""
    for i in $(seq 1 15); do
        state=$(pct status "$id" 2>/dev/null || true)
        if [[ "$state" == *"running"* ]]; then
            return 0
        fi
        sleep 1
    done
    err "Container $id läuft nach dem Start nicht (Status: ${state:-unbekannt})."
    if [[ -z "$HOST_ARCH" ]]; then
        err "Host-Architektur konnte nicht bestimmt werden (uname -m: $RAW_ARCH) – Template-Arch prüfen."
    else
        err "Erwartete Template-Arch: ${HOST_ARCH}. Prüfe: pveam list | grep debian-13"
    fi
    err "Diagnose: pct config $id | head -20"
    err "Aufräumen:  pct destroy $id --purge"
    return 1
}

verify_ct_dns() {
    # IP allein reicht nicht – Downloads brauchen Namensauflösung. EIN Erfolg
    # ist bei flaky DNS zu wenig: 3 Erfolge in Folge verlangen.
    local id="$1" ok_count=0 tries=0 i
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 15 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    # Inhalt per stdin -> keine Quote-/Escaping-Gruben mit Sonderzeichen
    # shellcheck disable=SC2086  # $ns_list bewusst Wortgetrennt (Liste von Nameservern)
    printf 'nameserver %s\n' $ns_list | pct exec "$id" -- sh -c 'cat > /etc/resolv.conf'
    # dhclient-Hook: verhindert das Überschreiben bei Lease-Erneuerung.
    # Inhalt per stdin – ein printf-Format-String mit "{ :; }" zerbricht sonst.
    printf 'make_resolv_conf() { :; }\n' | pct exec "$id" -- sh -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && cat > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    ok_count=0
    for i in $(seq 1 3); do
        if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
        else
            ok_count=0
        fi
        sleep 1
    done
    if [[ $ok_count -ge 3 ]]; then
        ok "DNS-Fallback aktiv – Auflösung funktioniert (3x bestätigt)"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # pct exec auf einem GESTOPPTEN CT → Exit 255, unter pipefail zeigt die
    # ERR-Kette dann den letzten Pipeline-Befehl als Täter (kryptisch).
    local ct_id="$1" state i ip=""
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.
  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    verify_ct_started "$ct_id" || die "Container $ct_id startet nicht (siehe oben)."
    info "Warte auf Netzwerk des Containers ..."
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Storage-Wahl (Thin-Pools zuerst) ───────────────────────────────────────
# `pvesm status` unterscheidet sich zwischen PVE-Versionen:
#   PVE 8: "157.00 GiB"
#   PVE 9: "157.00 GiB  7.64"   (zusätzliche %-Spalte am Ende)
#   alt:   Bytes als eine Zahl
# Deshalb von HINTEN lesen. LC_ALL=C für jeden awk/sort-Schritt, sonst kommt
# "145,0" heraus und der Zahlenvergleich scheitert.
storage_table() {
    local raw
    raw="$(pvesm status --content rootdir 2>/dev/null || true)"
    [[ -n "$raw" ]] || return 0
    LC_ALL=C awk '
        function to_gb(v,  u, n) {
            n = v + 0
            u = v
            gsub(/[0-9.,]/, "", u)
            u = toupper(u)
            # Plain numbers WITHOUT a unit are KiB when the header says (KiB)
            # (live: ProxSmartHome PVE 9 – "36293511" KiB ≈ 34.6 GiB), otherwise
            # bytes (old format). Dividing KiB by the byte divisor gave "0.0 GB".
            if (u == "") return kib ? n / 1048576 : n / 1073741824
            if (u ~ /^K/) return n / 1048576
            if (u ~ /^M/) return n / 1024
            if (u ~ /^G/) return n
            if (u ~ /^T/) return n * 1024
            if (u ~ /^P/) return n / 1048576
            return kib ? n / 1048576 : n / 1073741824
        }
        NR == 1 {
            for (i = 1; i <= NF; i++) if ($i == "(KiB)") kib = 1
            next
        }
        NF >= 3 && $3 == "active" {
            nf = NF
            # PVE 9 hängt eine %-Spalte an ("63.72%" oder "63.72") – die
            # Prozentzahl ist NICHT der freie Platz. Live-Fund ProxSmartHome:
            # ohne diesen Zweig wurde der %-Wert als Bytes gelesen → "0.0 GB".
            if ($NF ~ /%$/) {
                nf = NF - 1
            } else if ($(NF - 1) ~ /^[KMGTPE]i?B?$/ && $NF ~ /^[0-9]+([.,][0-9]+)?$/) {
                nf = NF - 1
            }
            unit = $nf
            if (unit ~ /^[KMGTPE]i?B?$/) {
                v = $(nf - 1) unit
            } else {
                v = unit
                sub(/[^0-9.,KMGTPEiB]+$/, "", v)
            }
            printf "%s %s %.1f\n", $1, $2, to_gb(v)
        }
    ' <<<"$raw"
}

# Gibt "Name|Typ|VerfuegbarGB" des gewählten Storages zurück.
choose_storage() {
    local table="$1"
    if [[ -n "${DEFAULT_STORAGE:-}" ]]; then
        if awk -v w="$DEFAULT_STORAGE" '$1 == w { print $1 "|" $2 "|" $3; found = 1 } END { exit !found }' <<<"$table"; then
            return 0
        fi
        err "Storage '$DEFAULT_STORAGE' ist nicht aktiv oder unterstützt keine Container-Disks (Content 'rootdir')."
        err "Verfügbar sind:"
        if [[ -n "$table" ]]; then
            LC_ALL=C awk '{ printf "    %s (%s, %.1f GB frei)\n", $1, $2, $3 }' <<<"$table" >&2
        else
            err "    (keine – pvesm status prüfen)"
        fi
        return 1
    fi
    [[ -n "$table" ]] || return 1
    # Rangliste: 1 lvmthin · 2 zfspool · 3 lvm · 4 zfs · 5 dir (nicht "local")
    #            6 dir "local" (Host-Root-Platte) · 7 sonst.
    # Zu wenig Platz → hinten an. Gleicher Rang: größter freier Platz gewinnt.
    LC_ALL=C awk -v need="$CT_ROOTFS" '
        function rank(name, type) {
            if (type == "lvmthin") return 1
            if (type == "zfspool") return 2
            if (type == "lvm") return 3
            if (type == "zfs") return 4
            if (type == "dir" && name != "local") return 5
            if (type == "dir") return 6
            return 7
        }
        NF < 3 { next }
        $1 == "Name" { next }
        { r = rank($1, $2); if ($3 < need + 1) r += 100; printf "%d %.1f %s|%s|%s\n", r, -$3, $1, $2, $3 }
    ' <<<"$table" | LC_ALL=C sort -k1,1n -k2,2n | awk 'NR == 1 { sub(/^[^ ]+ [^ ]+ /, ""); print }'
}

# Templates liegen NICHT auf dem rootfs-Storage (LVM-Thin kann keine vztmpl
# halten → "lvm name 'vztmpl/…' contains illegal characters"). Separat suchen.
template_storages() {
    local raw
    raw="$(pvesm status --content vztmpl 2>/dev/null || true)"
    [[ -n "$raw" ]] || return 0
    awk 'NR == 1 { next } NF >= 3 && $3 == "active" { print $1 }' <<<"$raw"
}

pick_template_storage() {
    local list first=""
    list="$(template_storages)"
    [[ -n "$list" ]] || return 1
    while IFS= read -r st; do
        [[ -n "$st" ]] || continue
        [[ -z "$first" ]] && first="$st"
        if [[ "$st" == "local" ]]; then
            echo "local"
            return 0
        fi
    done <<<"$list"
    echo "$first"
}

template_pattern() { echo "debian-13-standard[_0-9.-]*_${1}\.tar\.zst"; }

provide_template() {
    # Wichtig: Diese Funktion wird in $(...) aufgerufen – Fortschrittsausgaben
    # deshalb nach >&2, nur der Template-Pfad darf auf stdout.
    local arch="$1" pattern name st
    pattern="$(template_pattern "$arch")"
    # `pveam list` druckt NAME + SIZE → Dateinamen per grep -oE holen,
    # `awk '{print $NF}'` liefert sonst "123.93MB".
    while IFS= read -r st; do
        [[ -n "$st" ]] || continue
        name="$(pveam list "$st" 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
        if [[ -n "$name" ]]; then
            echo "${st}:vztmpl/${name}"
            return 0
        fi
    done <<<"$(template_storages)"
    local tpl_store
    tpl_store="$(pick_template_storage || true)"
    if [[ -z "$tpl_store" ]]; then
        err "Kein Storage mit Content 'vztmpl' gefunden – Templates können nirgends liegen."
        err "Verfügbare Storages:"
        pvesm status 2>/dev/null | sed 's/^/    /' >&2 || true
        return 1
    fi
    info "Kein Debian-13-Template (${arch}) vorhanden – lade es nach ${tpl_store} ..." >&2
    name="$(pveam available 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
    if [[ -z "$name" ]]; then
        err "Kein passendes Debian-13-Template in der pveam-Liste (Arch ${arch})."
        err "Manuell prüfen: pveam update && pveam available | grep debian-13"
        return 1
    fi
    if ! pveam download "$tpl_store" "$name" >&2; then
        err "pveam download ${tpl_store} ${name} fehlgeschlagen."
        return 1
    fi
    echo "${tpl_store}:vztmpl/${name}"
}

# ── Env-Datei für den Router bauen (Werte nie ausgeben) ────────────────────
prepare_env_new() {
    # Schreibt $TMP_DIR/freellm.env.new aus Flags + --env-file.
    # Leere Werte werden weggelassen – das Inner-Merge behält dann den
    # bestehenden Wert aus dem CT (Update-Pfad ohne Key-Flags verliert nichts).
    ENV_NEW="$TMP_DIR/freellm.env.new"
    : > "$ENV_NEW"
    chmod 600 "$ENV_NEW" 2>/dev/null || true
    add_env() { if [[ -n "${2:-}" ]]; then printf '%s=%s\n' "$1" "$2" >> "$ENV_NEW"; fi; }
    add_env FREE_LLM_API_KEY "$ROUTER_KEY"
    add_env GROQ_API_KEY "$KEY_GROQ"
    add_env GEMINI_API_KEY "$KEY_GEMINI"
    add_env OPENROUTER_API_KEY "$KEY_OPENROUTER"
    add_env MISTRAL_API_KEY "$KEY_MISTRAL"
    add_env CEREBRAS_API_KEY "$KEY_CEREBRAS"
    add_env COHERE_API_KEY "$KEY_COHERE"
    add_env NVIDIA_API_KEY "$KEY_NVIDIA"
    add_env SAMBANOVA_API_KEY "$KEY_SAMBANOVA"
    add_env TOGETHER_API_KEY "$KEY_TOGETHER"
    add_env FREE_LLM_KEY_CLOUDFLARE_WORKERS_AI "$KEY_CLOUDFLARE"
    add_env CLOUDFLARE_ACCOUNT_ID "$CLOUDFLARE_ACCOUNT_ID"
    local entry slug val slug_uc
    for entry in "${PROVIDER_KEYS[@]:-}"; do
        [[ -n "$entry" ]] || continue
        slug="${entry%%=*}"; val="${entry#*=}"
        slug_uc="$(printf '%s' "$slug" | tr 'a-z-' 'A-Z_')"
        add_env "FREE_LLM_KEY_${slug_uc}" "$val"
    done
    if [[ -n "$ENV_FILE_IN" ]]; then
        [[ -r "$ENV_FILE_IN" ]] || die "--env-file nicht lesbar: $ENV_FILE_IN"
        local line k v
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            case "$line" in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
            k="${line%%=*}"; v="${line#*=}"
            if ! [[ "$k" =~ ^(FREE_LLM_[A-Z0-9_]+|[A-Z0-9_]+_API_KEY|CLOUDFLARE_ACCOUNT_ID)$ ]]; then
                warn "Env-Datei: unbekannter Schlüssel '${k}' – übersprungen (erlaubt: *_API_KEY, FREE_LLM_*, CLOUDFLARE_ACCOUNT_ID)."
                continue
            fi
            if [[ "$v" =~ [[:space:]] ]]; then
                die "Env-Datei: Wert von ${k} enthält Leerzeichen – bitte ohne Leerzeichen/Zeilenumbruch angeben."
            fi
            add_env "$k" "$v"
        done < "$ENV_FILE_IN"
    fi
    # Werte mit Leerzeichen würden die systemd-Env-Datei zerlegen – hart prüfen.
    local kv
    while IFS= read -r kv; do
        [[ -n "$kv" ]] || continue
        if [[ "$kv" == *=*" "* || "$kv" == *=*$'\t'* ]]; then
            die "Key-Wert mit Leerzeichen gefunden (Zeile: ${kv%%=*}). Keys bitte ohne Leerzeichen übergeben."
        fi
    done < "$ENV_NEW"
}

generate_router_key() {
    # Format wie upstream: fllm-<40 Hex-Zeichen>. openssl statt tr/urandom-Pipe
    # (SIGPIPE 141 unter pipefail bei `tr -dc … | head -c`).
    local k=""
    k="$(openssl rand -hex 20 2>/dev/null || true)"
    if [[ -z "$k" ]]; then
        k="inst$(date +%s)$RANDOM$RANDOM"
    fi
    echo "fllm-${k}"
}

read_router_key() {
    # Aktuellen Router-Key aus dem CT zurücklesen (für Summary/Status/Tests).
    local ct_id="$1" key=""
    key=$(pct exec "$ct_id" -- sed -n 's/^FREE_LLM_API_KEY=//p' "$ENV_FILE" 2>/dev/null | tail -1 || true)
    echo "${key:-$ROUTER_KEY}"
}

read_state_field() {
    # Feld aus installer-state.json im CT lesen (klein, ohne jq).
    local ct_id="$1" field="$2"
    pct exec "$ct_id" -- sed -n "s/.*\"${field}\": *\"\([^\"]*\)\".*/\1/p" "$STATE_FILE" 2>/dev/null | head -1 || true
}

active_provider_names() {
    # Nur die NAMEN der Provider-Env-Schlüssel aus dem CT (nie Werte).
    local ct_id="$1"
    pct exec "$ct_id" -- sed -n 's/^\([A-Z0-9_]*_API_KEY\)=.*/\1/p; s/^\(FREE_LLM_KEY_[A-Z0-9_]*\)=.*/\1/p' "$ENV_FILE" 2>/dev/null | LC_ALL=C sort -u || true
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)              i=$((i+1)) ;;   # Argumenttrenner (bash -c … -- --update)
            --id)            CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)      CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)       DEFAULT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)        CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)         CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)        CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)          CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)        CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)            CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)       CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)      CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)        CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)          PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --router-key)    ROUTER_KEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --router-tag)    ROUTER_TAG="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --update-mode)   UPDATE_MODE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --env-file)      ENV_FILE_IN="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --groq-key)      KEY_GROQ="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gemini-key)    KEY_GEMINI="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --openrouter-key) KEY_OPENROUTER="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --mistral-key)   KEY_MISTRAL="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cerebras-key)  KEY_CEREBRAS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cohere-key)    KEY_COHERE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --nvidia-key)    KEY_NVIDIA="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sambanova-key) KEY_SAMBANOVA="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --together-key)  KEY_TOGETHER="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cloudflare-key) KEY_CLOUDFLARE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cloudflare-account-id) CLOUDFLARE_ACCOUNT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --provider-key)
                local pk="${args[$((i+1))]:-}"
                if [[ "$pk" != *=* ]]; then
                    die "--provider-key braucht die Form slug=WERT (z. B. --provider-key kilo-gateway=…), bekommen: '${pk}'"
                fi
                if ! [[ "${pk%%=*}" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
                    die "--provider-key: ungültiger Slug '${pk%%=*}' (Kleinbuchstaben/Ziffern/Bindestrich, z. B. kilo-gateway)."
                fi
                PROVIDER_KEYS+=("$pk"); i=$((i+2)) ;;
            --force)         FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)        ASSUME_YES=true; i=$((i+1)) ;;
            --purge)         PURGE=true; i=$((i+1)) ;;
            --update)        UPDATE=true; i=$((i+1)) ;;
            --uninstall)     UNINSTALL=true; i=$((i+1)) ;;
            --status)        STATUS_CHECK=true; i=$((i+1)) ;;
            --logs)
                LOGS_CHECK=true
                local nxt="${args[$((i+1))]:-}"
                if [[ "$nxt" =~ ^[0-9]+$ ]]; then
                    LOGS_LINES="$nxt"; i=$((i+2))
                else
                    i=$((i+1))
                fi ;;
            --debug)         set -x; i=$((i+1)) ;;
            --help|-h)       print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (–help zeigt alle Optionen)" ;;
        esac
    done
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [[ "$PORT" -lt 1 || "$PORT" -gt 65535 ]]; then
        die "Ungültiger Port: '$PORT' (1–65535 erwartet)"
    fi
    if [[ "$UPDATE_MODE" != "auto" && "$UPDATE_MODE" != "data-only" ]]; then
        die "Ungültiger --update-mode: '$UPDATE_MODE' (erlaubt: auto | data-only)"
    fi
    if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
        die "Ungültige CT-ID: '$CT_ID' (Zahl erwartet, z. B. --id 210)"
    fi
    if [[ -n "$ROUTER_TAG" ]] && ! [[ "$ROUTER_TAG" =~ ^router-v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        die "Ungültiges --router-tag: '$ROUTER_TAG' (Erwartet: router-vX.Y.Z)"
    fi
    if ! [[ "$LOGS_LINES" =~ ^[0-9]+$ ]]; then
        die "Ungültige Zeilenzahl für --logs: '$LOGS_LINES'"
    fi
}

print_help() {
    cat <<'EOF'
⚡ Free-LLM Router – Proxmox-Installer (alle Gratis-LLM-APIs hinter EINER Adresse)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FreeLLMServer/main/install/freellm.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID          Container-ID (Default: nächste freie ab 200)
  --hostname NAME  Container-Hostname (Default: freellm)
  --storage NAME   Storage für rootfs (Default: automatisch, Thin-Pool zuerst)
  --rootfs GB      Disk-Größe (Default: 8)
  --cores N        vCPUs (Default: 2)
  --memory MB      RAM (Default: 2048)
  --swap MB        Swap (Default: 512)
  --bridge BR      Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR        Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW     Gateway für statische IP
  --password PW    Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD    Public-Key-Datei oder URL – ssh-Key-Login als root im CT
  --port PORT      Router-Port im LAN (Default: 4000, wie upstream)

  --router-key K   Router-Key festlegen (Default: wird generiert und in der
                   Summary gedruckt – genau dieser Key kommt in die Harnesses)
  --router-tag T   Router-Release pinnen, z. B. router-v1.6.2 (Default: neuestes)
  --update-mode M  auto (Default): täglicher Timer zieht neue Release-Tags,
                   mit Smoke-Test + Rollback. data-only: Timer aktualisiert nur
                   den Live-Katalog, Code bleibt auf der installierten Version.

  Provider-Keys (optional – am einfachsten später im Dashboard eintragen,
  siehe --status bzw. http://<CT-IP>:<PORT>/#keys; ohne Keys läuft der Gast-Modus):
  --groq-key      --gemini-key     --openrouter-key   --mistral-key
  --cerebras-key  --cohere-key     --nvidia-key       --sambanova-key
  --together-key  --cloudflare-key (+ --cloudflare-account-id)
  --provider-key slug=WERT   beliebiger weiterer Provider aus dem Katalog
                             (wiederholbar, z. B. --provider-key kilo-gateway=…)
  --env-file PFAD            Datei mit KEY=WERT-Zeilen (z. B. GROQ_API_KEY=…).
                             Keys aus der Datei haben Vorrang vor den Flags.
                             Nur Schlüssel *_API_KEY / FREE_LLM_* werden übernommen.

  --force          Vorhandenen Container mit gleichem Hostname ersetzen
  --yes / -y       Rückfragen überspringen
  --update         App im bestehenden Container aktualisieren (Keys/Settings bleiben)
  --uninstall      Dienst + App im Container entfernen (Container bleibt)
  --purge          Nur mit --uninstall: Container danach komplett löschen
  --status         Status anzeigen (inkl. Router-Key)
  --logs [N]       Journal des Routers + Update-Timers anzeigen (Default: 100 Zeilen)
  --debug          Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --logs / --debug

Endpoint danach:
  OpenAI:    http://<CT-IP>:4000/v1   + Router-Key, Modell z. B. auto:coding
  Anthropic: http://<CT-IP>:4000      + Router-Key (Claude Code: ANTHROPIC_BASE_URL)
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script
# expandiert. Alle Werte kommen als Umgebungsvariablen via `pct exec -- env`.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Free-LLM Router In-Container-Setup (idempotent – Update & Re-Run-safe)
# env: APP_BASE FREELLM_HOME_DIR CONFIG_DIR SYSTEMD_DIR INNER_LOG
#      PORT ROUTER_TAG UPDATE_MODE UPSTREAM_URL SERVICE_USER ENV_NEW
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

APP_DIR="${APP_BASE}/app"
APP_NEW="${APP_BASE}/app.new"
APP_OLD="${APP_BASE}/app.old"
REPO_DIR="${APP_BASE}/repo"
ENV_FILE="${CONFIG_DIR}/freellm.env"
STATE_FILE="${FREELLM_HOME_DIR}/installer-state.json"
UPDATE_SCRIPT="${APP_BASE}/update.sh"

echo "ℹ Free-LLM-Setup: APP_BASE=$APP_BASE PORT=$PORT TAG=${ROUTER_TAG:-<neuestes>} MODE=$UPDATE_MODE UPDATE=${UPDATE_INNER:-0}"

# ── 1) Basis-Pakete ZUERST (das nackte Template hat kein curl!) ────────────
apt_retry() {
    apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        curl ca-certificates git nodejs python3 >/dev/null
}
if ! apt_retry; then
    # Bekannte Grube „getent ok / apt tot“: Sandbox-Benutzer _apt →
    # Resolver-Dateien lesbar machen + Sandbox auf root stellen, dann erneut.
    echo "⚠ apt meldet Fehler – wende Sandbox-Fix an und versuche es erneut ..."
    chmod 0644 /etc/resolv.conf /etc/hosts /etc/hostname 2>/dev/null || true
    mkdir -p /etc/apt/apt.conf.d
    printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99freellm-sandbox
    apt_retry || { echo "✘ apt-Installation fehlgeschlagen (siehe apt-Ausgabe oben)" >&2; exit 1; }
fi
command -v curl >/dev/null || { echo "✘ curl fehlt nach apt-Installation" >&2; exit 1; }
command -v node >/dev/null || { echo "✘ nodejs fehlt nach apt-Installation" >&2; exit 1; }
NODE_MAJOR="$(node -v | sed 's/^v//; s/\..*//')"
if [ "$NODE_MAJOR" -lt 18 ]; then
    echo "✘ Node.js-Version zu alt: $(node -v) (upstream braucht >= 18.17)" >&2
    exit 1
fi
echo "✔ Node $(node -v), git $(git --version | awk '{print $3}')"

# ── 2) System-User + Verzeichnisse ─────────────────────────────────────────
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --home-dir "$FREELLM_HOME_DIR" --shell /usr/sbin/nologin "$SERVICE_USER"
fi
mkdir -p "$APP_BASE" "$CONFIG_DIR" "$FREELLM_HOME_DIR" "$SYSTEMD_DIR"
mkdir -p "$(dirname "$STATE_FILE")" "$(dirname "$INNER_LOG")"
chown "$SERVICE_USER:$SERVICE_USER" "$FREELLM_HOME_DIR" || true

write_state() {
    # $1=ref $2=sha $3=result $4=detail – via python3 (korrektes JSON)
    python3 -c 'import json,sys,time
json.dump({"ref":sys.argv[2],"sha":sys.argv[3],"version":sys.argv[2].replace("router-v",""),"result":sys.argv[4],"detail":sys.argv[5],"mode":sys.argv[6],"updated_at":time.strftime("%Y-%m-%dT%H:%M:%S%z")}, open(sys.argv[1],"w"), indent=1)' \
        "$STATE_FILE" "$1" "$2" "$3" "$4" "$UPDATE_MODE" || true
}

# ── 3) Env-Datei mergen: bestehend behalten, neue gesetzte Werte gewinnen ──
declare -A M=()
read_env_into() {
    local file="$1" skip_empty="$2" line k v
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
        k="${line%%=*}"; v="${line#*=}"
        if [ -n "$skip_empty" ] && [ -z "$v" ]; then continue; fi
        case "$v" in *[[:space:]]*)
            echo "✘ Wert mit Leerzeichen bei Schlüssel $k – abgebrochen" >&2; exit 1 ;;
        esac
        case "$k" in
            *[!A-Z0-9_]*) ;;
            *) M["$k"]="$v" ;;
        esac
    done < "$file"
}
read_env_into "$ENV_FILE" ""
read_env_into "$ENV_NEW" 1        # nur gesetzte Werte dieses Laufs übernehmen
M[FREE_LLM_HOME]="$FREELLM_HOME_DIR"
M[FREE_LLM_HOST]="0.0.0.0"
M[FREE_LLM_PORT]="$PORT"
{
    for k in "${!M[@]}"; do printf '%s=%s\n' "$k" "${M[$k]}"; done | LC_ALL=C sort
} > "$ENV_FILE.tmp"
cat "$ENV_FILE.tmp" > "$ENV_FILE"
rm -f "$ENV_FILE.tmp"
chmod 600 "$ENV_FILE"
echo "✔ Env-Datei geschrieben ($(grep -c '=' "$ENV_FILE" || true) Schlüssel, 0600)"

printf '%s\n' "$UPDATE_MODE" > "${CONFIG_DIR}/update-mode"

# ── 4) Daily-Update-Script + systemd-Units schreiben ──────────────────────
cat > "$UPDATE_SCRIPT" <<'UPDATEEOF'
#!/usr/bin/env bash
# =============================================================================
# Free-LLM Router – tägliches Update (systemd-Timer freellm-update.timer)
# - Modus "auto": neuestes router-v*-Tag holen, Smoke-Test, Swap mit Rollback
# - Modus "data-only": nur den Live-Katalog des Routers auffrischen
# Läuft als root (darf systemctl + /opt/freellm schreiben), floggt nach journal.
# env-Overrides nur für Tests: APP_BASE FREELLM_HOME_DIR CONFIG_DIR STATE_FILE
# =============================================================================
set -uo pipefail
APP_BASE="${APP_BASE:-/opt/freellm}"
FREELLM_HOME_DIR="${FREELLM_HOME_DIR:-/var/lib/freellm}"
CONFIG_DIR="${CONFIG_DIR:-/etc/freellm}"
REPO_DIR="${APP_BASE}/repo"
APP_DIR="${APP_BASE}/app"
APP_NEW="${APP_BASE}/app.new"
APP_OLD="${APP_BASE}/app.old"
ENV_FILE="${CONFIG_DIR}/freellm.env"
STATE_FILE="${FREELLM_HOME_DIR}/installer-state.json"
SERVICE_USER="${SERVICE_USER:-freellm}"
SERVICE_NAME="${SERVICE_NAME:-freellm}"
SMOKE_PORT="${FREELLM_SMOKE_PORT:-14099}"
LOCK_FILE="${FREELLM_UPDATE_LOCK:-/var/lock/freellm-update.lock}"

log() { echo "[freellm-update $(date '+%Y-%m-%d %H:%M:%S')] $*"; }

exec 9>"$LOCK_FILE" 2>/dev/null || { log "Lock-Datei nicht nutzbar – breche ab"; exit 1; }
if ! flock -n 9; then log "Ein Update läuft bereits – breche ab"; exit 0; fi

MODE="$(cat "${CONFIG_DIR}/update-mode" 2>/dev/null || echo auto)"
ROUTER_KEY=""; PORT="4000"
if [ -f "$ENV_FILE" ]; then
    ROUTER_KEY="$(sed -n 's/^FREE_LLM_API_KEY=//p' "$ENV_FILE" | tail -1)"
    p="$(sed -n 's/^FREE_LLM_PORT=//p' "$ENV_FILE" | tail -1)"; [ -n "$p" ] && PORT="$p"
fi

write_state() {
    python3 -c 'import json,sys,time
json.dump({"ref":sys.argv[2],"sha":sys.argv[3],"version":sys.argv[2].replace("router-v",""),"result":sys.argv[4],"detail":sys.argv[5],"mode":sys.argv[6],"updated_at":time.strftime("%Y-%m-%dT%H:%M:%S%z")}, open(sys.argv[1],"w"), indent=1)' \
        "$STATE_FILE" "$1" "$2" "$3" "$4" "$MODE" 2>/dev/null || true
}
cur_ref() {
    python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1])).get("ref",""))
except Exception:
    print("")' "$STATE_FILE" 2>/dev/null || true
}
cur_sha() {
    python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1])).get("sha",""))
except Exception:
    print("")' "$STATE_FILE" 2>/dev/null || true
}

stage_app() {
    # $1 = Quellverzeichnis (Repo-Checkout), $2 = Ziel (app.new)
    rm -rf "$2"; mkdir -p "$2" || return 1
    local p
    for p in package.json LICENSE router data; do
        if ! cp -a "$1/$p" "$2/$p"; then log "Upstream-Pfad fehlt: $p"; return 1; fi
    done
    chmod -R a+rX "$2" || true
    node --check "$2/router/src/server.js" >/dev/null 2>&1 || return 1
    node --check "$2/router/bin/free-llm.js" >/dev/null 2>&1 || return 1
    return 0
}

smoke_test() {
    # Die neue App kurz auf Loopback starten (Wegwerf-Home) und /health pollen.
    local smoke_home pid i ok=0
    smoke_home="$(mktemp -d)"
    FREE_LLM_HOME="$smoke_home" FREE_LLM_API_KEY="smoke-test-key" FREE_LLM_HOST="127.0.0.1" \
        node "$APP_NEW/router/bin/free-llm.js" start --host 127.0.0.1 --port "$SMOKE_PORT" \
        >/dev/null 2>&1 9>&- &
    pid=$!
    for i in $(seq 1 20); do
        if curl -s -m 2 "http://127.0.0.1:${SMOKE_PORT}/health" 2>/dev/null | grep -q '"ok":true'; then
            ok=1; break
        fi
        sleep 1
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -rf "$smoke_home"
    [ "$ok" = "1" ]
}

verify_live() {
    # Echter Dienst: /health (ohne Key) + /v1/models (mit Router-Key) müssen 200 sein.
    local i code
    for i in $(seq 1 30); do
        if curl -s -m 3 "http://127.0.0.1:${PORT}/health" 2>/dev/null | grep -q '"ok":true'; then
            code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' -H "Authorization: Bearer ${ROUTER_KEY}" "http://127.0.0.1:${PORT}/v1/models" 2>/dev/null || true)"
            if [ "$code" = "200" ]; then return 0; fi
        fi
        sleep 1
    done
    return 1
}

# Selbstheilung: Crash zwischen "app -> app.old" und "app.new -> app" reparieren.
if [ ! -d "$APP_DIR" ] && [ -d "$APP_OLD" ]; then
    log "app/ fehlt, aber app.old/ liegt da – stelle wieder her"
    mv "$APP_OLD" "$APP_DIR" || true
fi

if [ "$MODE" = "data-only" ]; then
    log "Modus data-only: frische nur den Live-Katalog auf"
    runuser -u "$SERVICE_USER" -- env FREE_LLM_HOME="$FREELLM_HOME_DIR" \
        node "$APP_DIR/router/bin/free-llm.js" update \
        || log "Katalog-Update fehlgeschlagen (Router versucht es selbst alle paar Stunden erneut)"
    write_state "$(cur_ref)" "$(cur_sha)" "data-only-ok" "Katalog aufgefrischt"
    exit 0
fi

if [ ! -d "$REPO_DIR/.git" ]; then
    log "FEHLER: Repo-Klon fehlt ($REPO_DIR) – Setup erneut ausführen"
    exit 1
fi
git -C "$REPO_DIR" fetch --tags --quiet origin || { log "FEHLER: git fetch fehlgeschlagen"; exit 1; }
LATEST="$(git -C "$REPO_DIR" tag -l 'router-v*' --sort=-v:refname | grep -E '^router-v[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
CURRENT="$(cur_ref)"
if [ -z "$LATEST" ]; then
    log "FEHLER: kein router-v*-Tag im Upstream gefunden"
    write_state "$CURRENT" "$(cur_sha)" "failed" "Kein Tag gefunden"
    exit 1
fi
if [ "$LATEST" = "$CURRENT" ]; then
    log "Stand aktuell ($CURRENT) – nichts zu tun"
    write_state "$CURRENT" "$(cur_sha)" "unchanged" "Bereits auf neuestem Tag"
    exit 0
fi

log "Neuer Tag verfügbar: $CURRENT -> $LATEST"
git -C "$REPO_DIR" checkout -q "$LATEST" || { log "FEHLER: Checkout von $LATEST fehlgeschlagen"; exit 1; }
SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"

if ! stage_app "$REPO_DIR" "$APP_NEW"; then
    log "FEHLER: Staging/Syntax-Check von $LATEST fehlgeschlagen – keine Änderung"
    write_state "$CURRENT" "$(cur_sha)" "failed" "Staging von $LATEST fehlgeschlagen"
    exit 1
fi
if ! smoke_test; then
    log "FEHLER: Smoke-Test von $LATEST fehlgeschlagen – keine Änderung, alte Version läuft weiter"
    rm -rf "$APP_NEW"
    write_state "$CURRENT" "$(cur_sha)" "failed" "Smoke-Test von $LATEST fehlgeschlagen"
    exit 1
fi
log "Smoke-Test OK – tausche die App (Rollback liegt unter app.old)"

rm -rf "$APP_OLD"
if [ -d "$APP_DIR" ]; then mv "$APP_DIR" "$APP_OLD"; fi
mv "$APP_NEW" "$APP_DIR" || { log "FEHLER beim Tauschen – stelle app.old wieder her"; mv "$APP_OLD" "$APP_DIR" 2>/dev/null || true; exit 1; }

systemctl restart "$SERVICE_NAME" || true
if verify_live; then
    log "Update auf $LATEST erfolgreich"
    write_state "$LATEST" "$SHA" "updated" "Von $CURRENT aktualisiert"
    exit 0
fi

log "FEHLER: $LATEST startet nicht – ROLLBACK auf $CURRENT"
rm -rf "$APP_DIR"
mv "$APP_OLD" "$APP_DIR" || { log "FEHLER: Rollback fehlgeschlagen – manuell prüfen"; exit 1; }
systemctl restart "$SERVICE_NAME" || true
if verify_live; then
    write_state "$CURRENT" "$(cur_sha)" "rollback" "Update auf $LATEST fehlgeschlagen, zurück auf $CURRENT"
    exit 1
fi
log "FEHLER: Auch die alte Version antwortet nicht – manuell prüfen: journalctl -u $SERVICE_NAME"
write_state "$CURRENT" "$(cur_sha)" "failed" "Rollback ebenfalls nicht antwortend"
exit 1
UPDATEEOF
chmod +x "$UPDATE_SCRIPT"

cat > "${SYSTEMD_DIR}/freellm.service" <<'SVCEOF'
[Unit]
Description=Free-LLM Router (alle Gratis-LLM-APIs hinter einer Adresse)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=freellm
Group=freellm
WorkingDirectory=/opt/freellm/app
EnvironmentFile=/etc/freellm/freellm.env
Environment=FREE_LLM_HOME=/var/lib/freellm
ExecStart=/usr/bin/node /opt/freellm/app/router/bin/free-llm.js start
Restart=on-failure
RestartSec=5
TimeoutStartSec=60
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/var/lib/freellm
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK

[Install]
WantedBy=multi-user.target
SVCEOF

cat > "${SYSTEMD_DIR}/freellm-update.service" <<'SVCEOF'
[Unit]
Description=Free-LLM Router – tägliches Update (neuestes Release-Tag, mit Rollback)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/freellm/update.sh
TimeoutStartSec=900
SVCEOF

cat > "${SYSTEMD_DIR}/freellm-update.timer" <<'TIMEREOF'
[Unit]
Description=Täglich den Free-LLM Router aktualisieren (~04:17, ±30 Min zufällig)

[Timer]
OnCalendar=*-*-* 04:17:00
RandomizedDelaySec=30min
Persistent=true
Unit=freellm-update.service

[Install]
WantedBy=timers.target
TIMEREOF

# Hinweis: In den Units stehen die produktiven Pfade fix (/opt/freellm, /etc/freellm).
# Nur für den Mock-Harness (abweichende Pfade) werden sie unten auf die env-Pfade
# umgeschrieben – sonst bleiben sie unverändert.
if [ "$APP_BASE" != "/opt/freellm" ] || [ "$CONFIG_DIR" != "/etc/freellm" ] || [ "$FREELLM_HOME_DIR" != "/var/lib/freellm" ]; then
    sed -i "s|/opt/freellm|${APP_BASE}|g; s|/etc/freellm|${CONFIG_DIR}|g; s|/var/lib/freellm|${FREELLM_HOME_DIR}|g" \
        "${SYSTEMD_DIR}/freellm.service" "${SYSTEMD_DIR}/freellm-update.service" \
        "${SYSTEMD_DIR}/freellm-update.timer" "$UPDATE_SCRIPT" 2>/dev/null || true
    sed -i "s|/opt/freellm|${APP_BASE}|g; s|/etc/freellm|${CONFIG_DIR}|g; s|/var/lib/freellm|${FREELLM_HOME_DIR}|g; s|^SERVICE_USER=.*|SERVICE_USER=${SERVICE_USER}|" \
        "$UPDATE_SCRIPT" 2>/dev/null || true
fi

systemctl daemon-reload

# ── 5) Upstream holen + Tag auflösen ───────────────────────────────────────
resolve_latest_tag() {
    git ls-remote --tags --sort=-v:refname "$UPSTREAM_URL" 2>/dev/null \
        | awk '{print $2}' | sed 's|refs/tags/||; s|\^{}$||' \
        | grep -E '^router-v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true
}

if [ -d "$REPO_DIR/.git" ]; then
    git -C "$REPO_DIR" fetch --tags --quiet origin || { echo "✘ git fetch fehlgeschlagen" >&2; exit 1; }
else
    echo "ℹ Klone Upstream ($UPSTREAM_URL) ..."
    rm -rf "$REPO_DIR"
    git clone --quiet "$UPSTREAM_URL" "$REPO_DIR" || { echo "✘ git clone fehlgeschlagen" >&2; exit 1; }
fi

TAG="$ROUTER_TAG"
if [ -z "$TAG" ]; then
    TAG="$(git -C "$REPO_DIR" tag -l 'router-v*' --sort=-v:refname | grep -E '^router-v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
    if [ -z "$TAG" ]; then TAG="$(resolve_latest_tag)"; fi
fi
[ -n "$TAG" ] || { echo "✘ Kein router-v*-Tag im Upstream gefunden" >&2; exit 1; }
echo "ℹ Setze Router-Tag ein: $TAG"
git -C "$REPO_DIR" checkout -q "$TAG" || { echo "✘ Checkout von $TAG fehlgeschlagen" >&2; exit 1; }
SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"

# ── 6) App stagen + tauschen ───────────────────────────────────────────────
stage_app() {
    rm -rf "$2"; mkdir -p "$2" || return 1
    local p
    for p in package.json LICENSE router data; do
        [ -e "$1/$p" ] || { echo "✘ Upstream-Pfad fehlt: $p" >&2; return 1; }
        cp -a "$1/$p" "$2/$p" || return 1
    done
    chmod -R a+rX "$2" || true
    node --check "$2/router/src/server.js" >/dev/null 2>&1 || { echo "✘ node --check server.js fehlgeschlagen" >&2; return 1; }
    node --check "$2/router/bin/free-llm.js" >/dev/null 2>&1 || { echo "✘ node --check free-llm.js fehlgeschlagen" >&2; return 1; }
    return 0
}
stage_app "$REPO_DIR" "$APP_NEW"
rm -rf "$APP_OLD"
if [ -d "$APP_DIR" ]; then mv "$APP_DIR" "$APP_OLD"; fi
mv "$APP_NEW" "$APP_DIR"
echo "✔ App gestaged ($TAG, $(git -C "$REPO_DIR" rev-parse --short HEAD))"

write_state "$TAG" "$SHA" "installed" "Initiale Installation"

# ── 7) Dienst + Timer aktivieren und starten ──────────────────────────────
systemctl enable freellm.service freellm-update.timer >/dev/null 2>&1 || true
systemctl restart freellm.service

echo "ℹ Warte auf http://127.0.0.1:${PORT}/health ..."
HEALTH_OK=0
for i in $(seq 1 30); do
    if curl -s -m 3 "http://127.0.0.1:${PORT}/health" 2>/dev/null | grep -q '"ok":true'; then
        HEALTH_OK=1; break
    fi
    sleep 1
done
if [ "$HEALTH_OK" != "1" ]; then
    echo "✘ Router antwortet nicht auf Port $PORT. Letzte Journal-Zeilen:" >&2
    journalctl -u freellm --no-pager 2>/dev/null | tail -n 30 >&2 || true
    exit 1
fi
echo "✔ Router läuft (Tag $TAG)"

echo "INNER_DONE"
INNEREOF
}

# ── Inner ausführen (Tarball/Push-Muster wie bei den anderen Installern) ──
push_and_run_inner() {
    local ct_id="$1"
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    pct push "$ct_id" "$ENV_NEW" /root/freellm.env.new

    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner darf nicht durch
    # `tee` (Exit 0) maskiert werden.
    pct exec "$ct_id" -- env \
        APP_BASE="$APP_BASE" FREELLM_HOME_DIR="$FREELLM_HOME_DIR" \
        CONFIG_DIR="$CONFIG_DIR" SYSTEMD_DIR="$SYSTEMD_DIR" INNER_LOG="$INNER_LOG" \
        PORT="$PORT" ROUTER_TAG="$ROUTER_TAG" UPDATE_MODE="$UPDATE_MODE" \
        UPDATE_INNER="${UPDATE:-false}" UPSTREAM_URL="$UPSTREAM_URL" \
        SERVICE_USER="freellm" ENV_NEW="/root/freellm.env.new" \
        bash -c "set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee \"$INNER_LOG\""

    # Harter Marker-Check: pipefail reicht nicht, wenn das Inner selbst mit 0
    # endet, ohne fertig geworden zu sein.
    if ! pct exec "$ct_id" -- grep -q "^INNER_DONE$" "$INNER_LOG" 2>/dev/null; then
        die "In-Container-Setup hat keinen Abschluss-Marker geschrieben.
  Log: pct exec ${ct_id} -- tail -60 ${INNER_LOG}"
    fi
    rm -f "$TMP_DIR/setup-inner.sh" "$ENV_NEW"
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" host_code="" models_code=""
    local ct_ip="" key=""
    ct_ip="$(get_ct_ip "$ct_id")"
    key="$(read_router_key "$ct_id")"

    info "Prüfe Router im Container (Loopback) ..."
    while [[ $tries -lt 30 ]]; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${PORT}/health" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            break
        fi
        tries=$((tries + 1))
        sleep 1
    done
    if [[ "$code" != "200" ]]; then
        err "Router antwortet im Container nicht (Loopback HTTP ${code:-000})."
        err "Diagnose: pct exec $ct_id -- journalctl -u freellm --no-pager | tail -40"
        return 1
    fi
    ok "Router läuft im Container (HTTP 200)"

    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://${ct_ip}:${PORT}/health" 2>/dev/null || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${PORT} (HTTP 200)"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000}).
  Prüfe: pct config $ct_id | grep -E 'net0|firewall' und die Bridge ($CT_BRIDGE)."
        fi
        if [[ -n "$key" && "$host_code" == "200" ]]; then
            models_code=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' -H "Authorization: Bearer ${key}" "http://${ct_ip}:${PORT}/v1/models" 2>/dev/null || true)
            if [[ "$models_code" == "200" ]]; then
                ok "OpenAI-Endpoint /v1/models antwortet mit Router-Key (HTTP 200)"
            else
                warn "Endpoint /v1/models nicht OK (HTTP ${models_code:-000}) – Router-Key aus Summary prüfen."
            fi
        fi
    fi
    return 0
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "⚡  Free-LLM Router ist bereit!"
    local ct_ip="" key="" tag="" result=""
    ct_ip="$(get_ct_ip "$CT_ID")"
    [[ -n "$ct_ip" ]] || ct_ip="<IP-ADRESSE>"
    key="$(read_router_key "$CT_ID")"
    tag="$(read_state_field "$CT_ID" ref)"
    result="$(read_state_field "$CT_ID" result)"
    local providers=""
    providers="$(active_provider_names "$CT_ID" | tr '\n' ' ' | sed 's/ $//')"

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Dashboard:       http://${ct_ip}:${PORT}/${NC}"
    echo -e "  ${GREEN}  🔌 OpenAI-API:      http://${ct_ip}:${PORT}/v1${NC}"
    echo -e "  ${GREEN}  🤖 Anthropic-API:   http://${ct_ip}:${PORT}  (Claude Code & Co.)${NC}"
    echo -e "  ${GREEN}  🔑 Router-Key:      ${key:-<aus dem CT lesen, siehe unten>}${NC}"
    if [[ -n "$tag" ]]; then
        echo -e "  ${GREEN}  📦 Router-Version:  ${tag}${result:+ (Status: ${result})}${NC}"
    fi
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔐 Root-Passwort:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🐚 Terminal:        pct enter ${CT_ID}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    if [[ -n "$providers" ]]; then
        echo -e "  ${GREEN}  Provider mit Key:   ${providers}${NC}"
        echo -e "  ${GREEN}                      (weitere jederzeit im Dashboard unter #keys nachtragen)${NC}"
    else
        echo -e "  ${YELLOW}  Provider mit Key:   noch keine – Gast-Modus (langsam, wenige Modelle).${NC}"
        echo -e "  ${YELLOW}                      Keys jetzt bequem im Browser eintragen (Schritte unten).${NC}"
    fi
    echo ""
    echo -e "  ${CYAN}Keys eintragen (empfohlen – im Browser, keine Keys im Terminal nötig):${NC}"
    echo "   1. Dashboard öffnen:    http://${ct_ip}:${PORT}/"
    echo "   2. Router-Key eingeben: ${key:-<Router-Key aus der Summary oben>}  (das Dashboard fragt danach)"
    echo "   3. Keys-Seite öffnen:   http://${ct_ip}:${PORT}/#keys"
    echo "      Dort z. B. Groq-, Gemini- und OpenRouter-Key einfügen – jeder wird"
    echo "      sofort getestet, Fehler (z. B. Zahlendreher) sieht man direkt."
    echo "   4. Fertig. Die Harnesses unten funktionieren ab dem ersten Key richtig."
    echo "   Gratis-Keys gibt es hier: https://free-llm.com (je Provider ~1 Minute,"
    echo "   meist ohne Kreditkarte). Alternativ Keys per --update nachreichen:"
    echo "      ${ONE_LINER} --update --groq-key gsk_… --gemini-key AIza…"
    echo ""
    echo -e "  ${CYAN}So kommen die Harnesses dran (Modell immer z. B. auto:coding):${NC}"
    echo "  OpenAI-kompatibel (ZCode, OpenCode, Codex, Custom-Clients):"
    echo "    Base-URL:  http://${ct_ip}:${PORT}/v1"
    echo "    API-Key:   ${key:-<Router-Key aus der Summary oben>}"
    echo "    Modell:    auto:coding"
    echo "  Claude Code (Anthropic-API):"
    echo "    export ANTHROPIC_BASE_URL=http://${ct_ip}:${PORT}"
    echo "    export ANTHROPIC_AUTH_TOKEN=${key:-<Router-Key aus der Summary oben>}"
    echo "  Test mit curl:"
    echo "    curl http://${ct_ip}:${PORT}/v1/chat/completions -H \"Authorization: Bearer ${key:-<KEY>}\" -H 'Content-Type: application/json' -d '{\"model\":\"auto\",\"messages\":[{\"role\":\"user\",\"content\":\"Hallo!\"}]}'"
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Logs:      ${ONE_LINER} --logs"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Router-Key später ändern: ${ONE_LINER} --id ${CT_ID} --update --router-key <NEUERKEY>"
    echo ""
    echo -e "  ${YELLOW}Hinweis:${NC} Der Endpoint liegt offen im LAN – jeder mit dem Router-Key kann"
    echo "  deine Gratis-Keys verbrauchen. Key geheim halten; im Dashboard unter"
    echo "  „Free keys“ jederzeit weitere Provider-Keys nachtragen."
    echo "  Der Katalog aktualisiert sich selbst alle paar Stunden; der Timer zieht"
    echo "  täglich (~04:17) neue Router-Versionen (Status danach: --status)."
    echo ""
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "⚡ Installiere Free-LLM Router (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    if [[ -z "$HOST_ARCH" ]]; then
        die "Host-Architektur '$RAW_ARCH' wird nicht unterstützt (amd64/arm64 erwartet)."
    fi

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        warn "Es gibt bereits einen Container '$CT_HOSTNAME' (ID $existing)."
        if [[ "$FORCE_RECREATE" == "true" ]]; then
            # --force IST die Bestätigung ("Daten weg" steht in --help) –
            # ohne TTY (Einzeiler/SSH-Pipe) darf hier nichts hängen bleiben.
            warn "Ersetze Container $existing (--force): alle Keys/Daten im CT gehen verloren."
            pct stop "$existing" >/dev/null 2>&1 || true
            pct destroy "$existing" --purge 2>/dev/null || pct destroy "$existing" 2>/dev/null || true
            ok "Container $existing gelöscht."
        elif [[ "$UPDATE" != "true" ]]; then
            local has_app="false"
            if pct exec "$existing" -- test -f "${APP_BASE}/app/router/bin/free-llm.js" >/dev/null 2>&1; then
                has_app="true"
            fi
            if [[ "$has_app" == "true" ]]; then
                die "Bitte '--update' (aktualisieren), '--force' (ersetzen) oder '--id <NEU>' wählen."
            fi
            die "Container $existing existiert, enthält aber noch keine fertige Installation
  (abgebrochener Lauf). Weiter mit:
    ${ONE_LINER} --id $existing --force     # neu aufsetzen
    ${ONE_LINER} --update                   # im vorhandenen CT weitermachen"
        fi
    fi

    header "Storage"
    local table choice
    table="$(storage_table)"
    if [[ -z "$DEFAULT_STORAGE" ]]; then
        choice="$(choose_storage "$table" || true)"
        [[ -n "$choice" ]] || die "Kein Storage mit Content 'rootdir' gefunden.
  Prüfe: pvesm status --content rootdir   oder --storage NAME setzen."
        DEFAULT_STORAGE="${choice%%|*}"
    else
        choice="$(choose_storage "$table")" || die "Storage '$DEFAULT_STORAGE' ist nicht nutzbar."
    fi
    # Harte Platz-Prüfung statt blind loszulegen: mit zu wenig Platz scheitert
    # pct create erst nach Minuten – oder der CT landet halb angelegt.
    local free_gb
    free_gb="$(cut -d'|' -f3 <<<"$choice")"
    if awk -v a="$free_gb" -v b="$CT_ROOTFS" 'BEGIN { exit !(a < b) }'; then
        err "Storage '${DEFAULT_STORAGE}' hat nur ${free_gb} GB frei – der Container braucht ${CT_ROOTFS} GB."
        err "Aktuelle Storages (pvesm status --content rootdir):"
        pvesm status --content rootdir 2>/dev/null | sed 's/^/    /' >&2 || true
        die "Kein Storage mit genug Platz wurde gewählt.
  --rootfs kleiner setzen (z. B. --rootfs 6) oder mit --storage NAME einen großen wählen.
  Neu starten z. B.: ${ONE_LINER} --storage <NAME>"
    fi
    ok "Storage: ${DEFAULT_STORAGE} ($(cut -d'|' -f2 <<<"$choice"), ${free_gb} GB frei)"

    header "Container anlegen"
    local tpl
    local tpl_log="$TMP_DIR/template.log"
    if ! tpl="$(provide_template "$HOST_ARCH" 2>"$tpl_log")"; then
        [[ -s "$tpl_log" ]] && sed 's/^/  /' "$tpl_log" >&2
        die "Kein passendes Debian-13-Template gefunden (Details oben)."
    fi
    if [[ -s "$tpl_log" ]]; then
        sed 's/^/  /' "$tpl_log"
    fi
    ok "Template: $tpl"

    if [[ -z "$CT_ID" ]]; then
        CT_ID="$(find_free_id)"
        ok "Nächste freie CT-ID: $CT_ID"
    else
        if ct_exists "$CT_ID"; then
            die "CT-ID $CT_ID ist bereits vergeben.
  Andere ID wählen (--id N) oder den Container mit --update aktualisieren."
        fi
        ok "CT-ID: $CT_ID (explizit)"
    fi

    if [[ -z "$CT_PASSWORD" ]]; then
        # openssl statt `tr -dc </dev/urandom | head -c N` (SIGPIPE/141 unter pipefail)
        CT_PASSWORD="$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | cut -c1-16)"
        [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD="freellm$(date +%s)"
    fi

    if [[ -n "$CT_SSHKEY" ]]; then
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        if [[ "$CT_SSHKEY" == http* ]]; then
            curl -fsSL --connect-timeout 15 "$CT_SSHKEY" -o "$SSH_KEY_FILE" || die "SSH-Key konnte nicht geladen werden: $CT_SSHKEY"
        else
            cp "$CT_SSHKEY" "$SSH_KEY_FILE" || die "SSH-Key nicht lesbar: $CT_SSHKEY"
        fi
    fi

    # Env-Datei vorbereiten (Router-Key generieren, falls keiner kam)
    prepare_env_new
    if ! grep -q '^FREE_LLM_API_KEY=' "$ENV_NEW"; then
        ROUTER_KEY="$(generate_router_key)"
        # Neu generiert ganz oben einsetzen (Env-Merge im CT: letzte Zeile gewinnt
        # nicht – wir schreiben ihn deshalb als erste Zeile und lassen den Rest folgen)
        local tmp_env="$TMP_DIR/freellm.env.gen"
        printf 'FREE_LLM_API_KEY=%s\n' "$ROUTER_KEY" > "$tmp_env"
        cat "$ENV_NEW" >> "$tmp_env"
        mv "$tmp_env" "$ENV_NEW"
        chmod 600 "$ENV_NEW" 2>/dev/null || true
    fi

    local pct_args=(
        "$CT_ID" "$tpl"
        --hostname "$CT_HOSTNAME"
        --cores "$CT_CORES"
        --memory "$CT_MEMORY"
        --swap "$CT_SWAP"
        --rootfs "${DEFAULT_STORAGE}:${CT_ROOTFS}"
        --unprivileged 1
        --features nesting=1
        --onboot 1
        --description "Free-LLM Router (alle Gratis-LLM-APIs hinter einer Adresse) – ${REPO_OWNER}/${REPO_REPO}"
        --password "$CT_PASSWORD"
    )
    if [[ -n "$CT_BRIDGE" ]]; then
        if [[ "$CT_IP" != "dhcp" ]]; then
            local gw="${CT_GATEWAY}"
            if [[ -z "$gw" ]]; then
                gw="$(awk -F'[./]' '{printf "%s.%s.%s.1", $1, $2, $3}' <<<"$CT_IP")"
            fi
            pct_args+=(--net0 "name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},gw=${gw},firewall=0")
        else
            pct_args+=(--net0 "name=eth0,bridge=${CT_BRIDGE},ip=dhcp,firewall=0")
        fi
    fi
    if [[ -n "$SSH_KEY_FILE" ]]; then
        pct_args+=(--ssh-public-keys "$SSH_KEY_FILE")
    fi

    info "pct create ${CT_ID} (${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB, ${DEFAULT_STORAGE}) ..."
    local create_out=""
    if ! create_out="$(pct create "${pct_args[@]}" 2>&1)"; then
        if [[ -n "$create_out" ]]; then printf '    %s\n' "${create_out//$'\n'/$'\n    '}" >&2; fi
        if grep -q "already exists" <<<"$create_out"; then
            # IDs sind systemweit eindeutig (CT + QEMU) – die belegte ID wurde
            # vermutlich von einer bestehenden VM genutzt. NICHTS löschen.
            die "Die ID ${CT_ID} ist schon vergeben (CT- oder VM-ID).
  Belegte IDs ansehen: pct list ; qm list
  Neu starten mit der nächsten freien Nummer, z. B.:
    ${ONE_LINER} --id 205
  (ohne --id wählt der Installer selbst eine über pct UND qm freie ID.)
  Die bestehende VM/den CT bitte nicht löschen, wenn er nicht von diesem Lauf ist."
        fi
        # Ein gescheitertes pct create kann eine halbe CT-Config hinterlassen →
        # die ID ist danach für jeden Re-Run blockiert.
        err "pct create fehlgeschlagen (Template ${tpl}, rootfs ${DEFAULT_STORAGE}:${CT_ROOTFS})."
        if ct_exists "$CT_ID"; then
            warn "Räume unvollständigen Container ${CT_ID} auf ..."
            pct stop "$CT_ID" >/dev/null 2>&1 || true
            pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID" 2>/dev/null || \
                warn "Konnte ${CT_ID} nicht aufräumen – bitte manuell: pct destroy ${CT_ID} --purge"
        fi
        die "Container ${CT_ID} wurde nicht angelegt."
    fi
    if [[ -n "$create_out" ]]; then printf '    %s\n' "${create_out//$'\n'/$'\n    '}"; fi
    ok "Container ${CT_ID} angelegt."

    info "Starte Container ..."
    if ! pct start "$CT_ID" 2>&1 | tail -2; then
        warn "pct start meldete einen Fehler – prüfe den Status."
    fi
    if ! verify_ct_started "$CT_ID"; then
        warn "Räume nicht startbaren Container ${CT_ID} auf ..."
        pct stop "$CT_ID" >/dev/null 2>&1 || true
        pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID" 2>/dev/null || true
        die "Container ${CT_ID} startet nicht (siehe Diagnose oben) – wurde aufgeräumt."
    fi
    ok "Container läuft."

    wait_for_ct_network "$CT_ID" || die "Kein Netzwerk im Container – Bridge/DHCP prüfen."
    verify_ct_dns "$CT_ID"

    # Root-Passwort im CT ablegen, damit --status es zeigen kann.
    printf '%s\n' "$CT_PASSWORD" | pct exec "$CT_ID" -- bash -c "umask 077; cat > ${PW_FILE}"

    header "App installieren (im Container)"
    UPDATE=false
    write_inner_script
    push_and_run_inner "$CT_ID"
    ok "In-Container-Setup abgeschlossen"

    if ! verify_installation "$CT_ID"; then
        die "Der Router antwortet nicht – siehe Diagnose oben.
  Setup-Log: pct exec ${CT_ID} -- tail -60 ${INNER_LOG}
  Journal:   pct exec ${CT_ID} -- journalctl -u freellm --no-pager | tail -40"
    fi
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Aktualisiere Free-LLM Router"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."
    command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – auf dem Proxmox-Host ausführen."

    local ct_id="${CT_ID}"
    if [[ -z "$ct_id" ]]; then
        ct_id="$(find_ct_id_by_hostname || true)"
    fi
    [[ -n "$ct_id" ]] || die "Kein Container '$CT_HOSTNAME' gefunden.
  Mit --id <ID> explizit angeben (Liste: pct list)."

    info "Ziel-Container: $ct_id"
    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    # Gespeichertes Root-Passwort übernehmen (nicht neu setzen).
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(pct exec "$ct_id" -- cat "$PW_FILE" 2>/dev/null | tail -1 || true)
    fi

    prepare_env_new

    header "App aktualisieren (im Container)"
    write_inner_script
    push_and_run_inner "$ct_id"
    ok "In-Container-Update abgeschlossen"

    CT_ID="$ct_id"
    if ! verify_installation "$ct_id"; then
        die "Der Router antwortet nach dem Update nicht – siehe Diagnose oben.
  Setup-Log: pct exec ${ct_id} -- tail -60 ${INNER_LOG}"
    fi
    print_summary
}

# ── Deinstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Free-LLM Router"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."

    local ct_id="${CT_ID}"
    if [[ -z "$ct_id" ]]; then
        ct_id="$(find_ct_id_by_hostname || true)"
    fi
    [[ -n "$ct_id" ]] || die "Kein Container '$CT_HOSTNAME' gefunden (--id <ID> angeben)."

    ensure_ct_running "$ct_id"

    if [[ "$PURGE" == "true" ]]; then
        warn "Container $ct_id ('$CT_HOSTNAME') wird gestoppt und komplett gelöscht – inklusive aller Provider-Keys."
    else
        warn "Dienst, Timer, App und Keys werden im Container $ct_id entfernt. Der Container selbst bleibt (mit --purge wird er gelöscht)."
    fi
    if [[ "$ASSUME_YES" != "true" ]]; then
        confirm "Wirklich deinstallieren?" || die "Abgebrochen."
    fi

    pct exec "$ct_id" -- sh -c "
        systemctl disable --now freellm.service freellm-update.timer >/dev/null 2>&1 || true
        rm -f '${SYSTEMD_DIR}/freellm.service' '${SYSTEMD_DIR}/freellm-update.service' '${SYSTEMD_DIR}/freellm-update.timer'
        rm -rf '${APP_BASE}' '${CONFIG_DIR}' '${FREELLM_HOME_DIR}'
        systemctl daemon-reload >/dev/null 2>&1 || true
    " || die "Deinstallation im Container ist fehlgeschlagen (siehe oben)."

    if [[ "$PURGE" == "true" ]]; then
        pct stop "$ct_id" >/dev/null 2>&1 || true
        pct destroy "$ct_id" --purge 2>/dev/null || pct destroy "$ct_id" || die "Container $ct_id konnte nicht gelöscht werden."
        ok "Container $ct_id gelöscht."
    else
        ok "Free-LLM Router entfernt – Container $ct_id bleibt bestehen."
        info "Wieder installieren: ${ONE_LINER} --update   oder   ${ONE_LINER} --force"
    fi
}

# ── Status ─────────────────────────────────────────────────────────────────
resolve_target_ct() {
    local ct_id="${CT_ID}"
    if [[ -z "$ct_id" ]]; then
        ct_id="$(find_ct_id_by_hostname || true)"
    fi
    echo "$ct_id"
}

do_status() {
    header "📊 Free-LLM-Status"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."

    local ct_id state ip
    ct_id="$(resolve_target_ct)"
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container '$CT_HOSTNAME' gefunden."
        info "Installieren: ${ONE_LINER}"
        return 0
    fi

    state=$(pct status "$ct_id" 2>/dev/null || echo "unbekannt")
    ip=$(get_ct_ip "$ct_id")
    echo "  CT-ID:      $ct_id"
    echo "  Hostname:   $CT_HOSTNAME"
    echo "  Status:     $state"
    echo "  IP:         ${ip:-<keine>}"

    if [[ "$state" == *"running"* ]]; then
        local svc timer st_ref st_result st_at st_mode
        svc=$(pct exec "$ct_id" -- systemctl is-active freellm 2>/dev/null || true)
        timer=$(pct exec "$ct_id" -- systemctl is-active freellm-update.timer 2>/dev/null || true)
        st_ref=$(read_state_field "$ct_id" ref)
        st_result=$(read_state_field "$ct_id" result)
        st_at=$(read_state_field "$ct_id" updated_at)
        st_mode=$(pct exec "$ct_id" -- cat "${CONFIG_DIR}/update-mode" 2>/dev/null | tail -1 || true)
        local health_code=""
        health_code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 5 -w '%{http_code}' "http://127.0.0.1:${PORT}/health" 2>/dev/null || true)
        echo "  Router:     ${svc:-unbekannt}   (health HTTP ${health_code:-000})"
        echo "  Timer:      ${timer:-unbekannt}  (Modus: ${st_mode:-auto}, täglich ~04:17)"
        echo "  Version:    ${st_ref:-<unbekannt>}  (letzter Lauf: ${st_result:-?} ${st_at:-})"
        if [[ -n "$ip" ]]; then
            echo "  Dashboard:  http://${ip}:${PORT}/"
            echo "  OpenAI-API: http://${ip}:${PORT}/v1"
        fi
        local key
        key="$(read_router_key "$ct_id")"
        [[ -n "$key" ]] && echo "  Router-Key: $key"
        local providers=""
        providers="$(active_provider_names "$ct_id" | tr '\n' ' ' | sed 's/ $//')"
        if [[ -n "$providers" ]]; then
            echo "  Provider:   ${providers}"
        else
            echo "  Provider:   keine Keys hinterlegt (Gast-Modus)"
            if [[ -n "$ip" ]]; then
                echo "  Keys:       im Dashboard eintragen: http://${ip}:${PORT}/#keys"
            fi
        fi
    fi
    local pw
    pw=$(pct exec "$ct_id" -- cat "$PW_FILE" 2>/dev/null | tail -1 || true)
    [[ -n "$pw" ]] && echo "  Root-PW:    $pw"
    return 0
}

# ── Logs ───────────────────────────────────────────────────────────────────
do_logs() {
    header "📜 Free-LLM-Logs (letzte ${LOGS_LINES} Zeilen)"
    [[ $EUID -eq 0 ]] || die "Bitte als root ausführen."
    local ct_id
    ct_id="$(resolve_target_ct)"
    [[ -n "$ct_id" ]] || die "Kein Container '$CT_HOSTNAME' gefunden (--id <ID> angeben)."
    ensure_ct_running "$ct_id"
    pct exec "$ct_id" -- journalctl -u freellm -u freellm-update --no-pager -n "$LOGS_LINES"
}

# ── Rückfrage ──────────────────────────────────────────────────────────────
confirm() {
    local prompt="$1"
    if [[ "$ASSUME_YES" == "true" ]]; then
        return 0
    fi
    # /dev/tty kann existieren und trotzdem nicht lesbar sein (kein
    # Control-Terminal) → erst LESEN, den Fehler als "kein Terminal" werten.
    local answer=""
    if ! IFS= read -r -p "$prompt [j/N] " answer </dev/tty 2>/dev/null; then
        err "Kein Terminal für die Rückfrage – mit --yes bzw. --force erneut ausführen."
        return 1
    fi
    [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"
TMP_DIR="$(mktemp -d)"

if [[ "$UNINSTALL" == "true" ]]; then
    do_uninstall
elif [[ "$UPDATE" == "true" ]]; then
    do_update
elif [[ "$STATUS_CHECK" == "true" ]]; then
    do_status
elif [[ "$LOGS_CHECK" == "true" ]]; then
    do_logs
else
    do_install
fi
