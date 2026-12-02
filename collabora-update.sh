#!/usr/bin/env bash
# =============================================================================
#  collabora-update.sh
#  Aktualisiert den Collabora-CODE-Docker-Container für Nextcloud
#  (Ubuntu LTS, Docker). Mit Log, Vorabprüfung, Probestart und Rollback.
#
#  Aufruf:   sudo ./collabora-update.sh --check    # alles prüfen, nichts umstellen
#            sudo ./collabora-update.sh            # prüfen, nachfragen, aktualisieren
#            sudo ./collabora-update.sh --yes      # ohne Rückfrage (z.B. für Cron)
#            sudo ./collabora-update.sh --force    # auch ohne Änderung neu erstellen
#            sudo ./collabora-update.sh --help
#
#  Log: /var/log/collabora-update.log (wird monatlich rotiert)
#
#  Sicherheitskonzept:
#   1. Vorabprüfung (identisch bei --check und Update) – alle Fehler werden
#      gesammelt; bei einem Fehler wird NICHTS umgestellt.
#   2. Probestart: die neue Version läuft zuerst als Testcontainer auf einem
#      freien Port und muss alle Tests bestehen (inkl. Rückruf zur Nextcloud).
#   3. Erst dann wird der laufende Container ersetzt; schlägt danach ein Test
#      fehl, wird automatisch auf den alten Container zurückgerollt.
#
#  Exit-Codes: 0 = alles in Ordnung, 1 = Fehler/abgebrochen, 2 = falscher Aufruf
# =============================================================================

# ============================== KONFIGURATION ================================
# Alle Werte mit "" werden AUTOMATISCH ermittelt. Nur eintragen, wenn die
# Automatik etwas Falsches findet (das Log zeigt, was gefunden wurde).
NEXTCLOUD_URL=""                  # z.B. "https://cloud.example.de"
NEXTCLOUD_DIR=""                  # z.B. "/var/www/nextcloud"
WEB_USER=""                       # z.B. "www-data" (Besitzer von config.php)
COLLABORA_PUBLIC_URL=""           # z.B. "https://office.example.de"

IMAGE="collabora/code"            # Docker-Image
IMAGE_TAG="latest"                # Image-Tag (latest = neueste Version)
CONTAINER_NAME="collabora"        # fester Name des Containers
BIND_ADDR="127.0.0.1"             # nur lokal erreichbar (Reverse Proxy davor)
PORT="9980"                       # Port von Collabora auf dem Server
FONTS_DIR="/srv/fonts"            # eigene Schriften (read-only eingebunden)

# Zusätzliche Collabora-Einstellungen. LEER LASSEN = Werte des bisherigen
# Containers werden übernommen (falls dort gesetzt).
EXTRA_PARAMS=""                   # z.B. "--o:ssl.enable=false --o:ssl.termination=true"
SERVER_NAME=""                    # z.B. "office.example.de"

LOG_FILE="/var/log/collabora-update.log"
LOCK_FILE="/run/lock/collabora-update.lock"
HEALTH_TIMEOUT=180                # Sekunden, die ein Container zum Starten hat
PROXY_TIMEOUT=120                 # Sekunden, die der Reverse Proxy nach dem Austausch
                                  # bekommt (nginx/Apache sperren ein kurz nicht
                                  # erreichbares Ziel oft 10–60 s lang)
PULL_RETRIES=3                    # Versuche für docker pull
MIN_FREE_MB=2048                  # mind. freier Speicher im Docker-Verzeichnis
MIN_RAM_MB=1024                   # mind. freier Arbeitsspeicher für den Probestart
PROBE_PORTS="19980-19999"         # Portbereich für den Probestart (nur 127.0.0.1)
KEEP_OLD_CONTAINER="no"           # "yes" = letzten alten Container (gestoppt) behalten
SETUP_LOGROTATE="yes"             # "yes" = Logrotate-Regel für LOG_FILE anlegen
# =============================================================================

set -Eeuo pipefail
umask 027

SCRIPT_NAME="$(basename "$0")"
TS="$(date +%Y%m%d-%H%M%S)"
FULL_IMAGE="${IMAGE}:${IMAGE_TAG}"
ROLLBACK_TAG="${IMAGE}:rollback"
BACKUP_PREFIX="${CONTAINER_NAME}-alt-"
PROBE_NAME="${CONTAINER_NAME}-probe-${TS}"
MANAGED_ENV_RE='^(aliasgroup[0-9]+|domain|extra_params|server_name|username|password|dictionaries)='

MODE="update"
ASSUME_YES=false
STATE="init"                      # init | stopped | started | rolledback | done
ERRORS=0
WARNINGS=0
declare -a OLD_IDS=()             # IDs der bisherigen Collabora-Container
declare -A OLD_NAME=()            # ID -> ursprünglicher Name
declare -A OLD_RUNNING=()         # ID -> war vorher aktiv (true/false)
declare -A OLD_RESTART=()         # ID -> ursprüngliche Restart-Policy
declare -A OLD_BACKUP_NAME=()     # ID -> Name während des Updates
declare -a BACKUP_IDS=()          # Sicherungen früherer Läufe (collabora-alt-*)
declare -a DESIRED_ENV=()         # Einstellungen für den neuen Container
declare -a REASONS=()             # Gründe für ein Update
OLD_IMAGE_ID=""
NEW_IMAGE_ID=""
PREV_ROLLBACK_ID=""
NEW_ID=""                         # ID des in diesem Lauf erzeugten Containers
PROBE_ID=""                       # ID des Testcontainers
PRIMARY_ID=""
TEE_PID=""
LOCAL_SCHEME=""
OLD_SCHEME=""
PHP_BIN=""
OCC_AVAILABLE=false               # occ funktioniert
RD_ENABLED=false                  # Nextcloud-App "richdocuments" (Office) aktiv
CALLBACK_URL_CFG=""               # richdocuments wopi_callback_url (wird erhalten!)
PRE_PROXY_OK=false                # Collabora über wopi_url vorher erreichbar
PROXY_STATUS=""                   # Ergebnis der letzten Proxy-Prüfung (für das Log)
WOPI_STATUS=""
NC_URL_SOURCE="fest eingetragen"
ALIASGROUP1=""

# ------------------------------- Ausgabe -------------------------------------
log()  { printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2"; }
info() { log "INFO " "$*"; }
ok()   { log "OK   " "$*"; }
warn() { WARNINGS=$(( WARNINGS + 1 )); log "WARN " "$*"; }
err()  { log "ERROR" "$*" >&2; }
fail() { ERRORS=$(( ERRORS + 1 )); log "FEHLER" "$*" >&2; }   # sammeln, weiterprüfen

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

needs_rollback() { [[ "$STATE" == "stopped" || "$STATE" == "started" ]]; }

die() {
    # In einer Subshell ($(...)) nur diese beenden – der Hauptprozess
    # entscheidet selbst über den Rollback.
    [[ "$BASHPID" == "$$" ]] || { err "$*"; exit 1; }
    trap - ERR
    trap '' HUP INT TERM
    err "$*"
    if needs_rollback; then
        rollback || true
    fi
    err "ABGEBROCHEN. Details siehe ${LOG_FILE}"
    exit 1
}

mask_secrets() { sed -E 's/^(password=).*/\1********/'; }

# ------------------------------- URL-Helfer ----------------------------------
url_ok()   { [[ "$1" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/.*)?$ ]]; }
url_host() { local r="${1#*://}"; r="${r%%/*}"; r="${r%%:*}"; printf '%s' "${r,,}"; }
is_loopback() { [[ "$1" =~ ^(localhost|127\.[0-9.]+|0\.0\.0\.0|::1|\[::1\])$ ]]; }
is_ip()       { [[ "$1" =~ ^[0-9.]+$ || "$1" == *:* || "$1" == \[* ]]; }

# URL -> schema://host:port  (Format, das Collabora für aliasgroup erwartet)
origin_of() {
    local url="${1%/}" scheme rest hostport host port
    scheme="${url%%://*}"
    rest="${url#*://}"
    hostport="${rest%%/*}"
    host="${hostport%%:*}"
    if [[ "$hostport" == *:* ]]; then
        port="${hostport##*:}"
    elif [[ "$scheme" == "https" ]]; then
        port=443
    else
        port=80
    fi
    printf '%s://%s:%s' "$scheme" "${host,,}" "$port"
}

# ------------------------------- Nextcloud / occ -----------------------------
# Ist <dir> eine installierte Nextcloud?
is_nc_dir() {
    local d=$1
    [[ -f "$d/occ" && -f "$d/version.php" && -f "$d/config/config.php" ]] || return 1
    grep -q 'OC_Version' "$d/version.php" 2>/dev/null || return 1
    grep -Eq "'installed'[[:space:]]*=>[[:space:]]*true" "$d/config/config.php" 2>/dev/null
}

occ() {
    ( cd "$NEXTCLOUD_DIR" && runuser -u "$WEB_USER" -- "$PHP_BIN" occ "$@" )
}

# Erste Zeile der occ-Ausgabe, die wie eine URL aussieht
# (occ schreibt manchmal Warnungen, z.B. zu APCu, vor den eigentlichen Wert).
occ_url() {
    occ "$@" 2>/dev/null | tr -d '\r' \
        | sed -n -E '/^[[:space:]]*https?:\/\//{s/^[[:space:]]+//;s/[[:space:]]+$//;s#/+$##;p;q;}' || true
}

# Letzte "einfache" Wortzeile (für Werte wie https, yes, host.example.de)
occ_word() {
    occ "$@" 2>/dev/null | tr -d '\r' \
        | sed -n -E 's/^[[:space:]]*([A-Za-z0-9._-]+)[[:space:]]*$/\1/p' | tail -n1 || true
}

# Lässt Nextcloud die Collabora-Konfiguration neu laden (Discovery-Cache).
# WICHTIG: ohne --callback-url würde dieser Befehl wopi_callback_url LÖSCHEN.
# Deshalb wird der vorhandene Wert immer mitgegeben.
occ_activate() {
    local -a opts=()
    [[ -n "$CALLBACK_URL_CFG" ]] && opts=(--callback-url="$CALLBACK_URL_CFG")
    occ richdocuments:activate-config "${opts[@]}" 2>&1 | sed 's/^/    occ| /'
    return "${PIPESTATUS[0]}"
}

# ------------------------------- Prüffunktionen ------------------------------
# discovery_ok <port>: 0, wenn Collabora dort antwortet. Merkt sich das Schema.
discovery_ok() {
    local port=$1 scheme body
    for scheme in https http; do
        body="$(curl -fsS -k --max-time 5 \
                "${scheme}://127.0.0.1:${port}/hosting/discovery" 2>/dev/null)" || continue
        if grep -q 'wopi-discovery' <<<"$body"; then
            LOCAL_SCHEME="$scheme"
            return 0
        fi
    done
    return 1
}

# wait_healthy <container> <port> <timeout> [quiet]
wait_healthy() {
    local cname=$1 port=$2 timeout=$3 quiet=${4:-} waited=0 running restarts
    while (( waited < timeout )); do
        if [[ "$quiet" != "quiet" ]]; then
            running="$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || echo false)"
            restarts="$(docker inspect -f '{{.RestartCount}}' "$cname" 2>/dev/null || echo 0)"
            if [[ "$running" != "true" && "$waited" -gt 10 ]]; then
                err "Container ${cname} läuft nicht (Status: $(docker inspect -f '{{.State.Status}}' "$cname" 2>/dev/null || echo unbekannt))"
                return 1
            fi
            if [[ "${restarts:-0}" -ge 3 ]]; then
                err "Container ${cname} startet ständig neu (RestartCount=${restarts})"
                return 1
            fi
        fi
        if discovery_ok "$port"; then
            return 0
        fi
        sleep 5
        waited=$(( waited + 5 ))
        [[ "$quiet" == "quiet" ]] || info "  warte auf ${cname} ... ${waited}/${timeout}s"
    done
    return 1
}

port_listening() { [[ -n "$(ss -Hltn "sport = :${1}" 2>/dev/null || true)" ]]; }

collabora_version() {   # <port>
    local json v
    json="$(curl -fsS -k --max-time 5 \
            "${LOCAL_SCHEME:-https}://127.0.0.1:${1}/hosting/capabilities" 2>/dev/null)" \
        || { echo "unbekannt"; return 0; }
    v="$(grep -o '"productVersion" *: *"[^"]*"' <<<"$json" | head -n1 | cut -d'"' -f4)" || true
    echo "${v:-unbekannt}"
}

# Nextcloud-Sicht: Discovery + Capabilities über die in Nextcloud
# eingetragene Collabora-Adresse (wie occ es tun würde, aber nur lesend)
proxy_ok() {
    local path expect resp code body
    PROXY_STATUS=""
    [[ -n "$COLLABORA_PUBLIC_URL" ]] || { PROXY_STATUS="keine Adresse"; return 2; }
    for path in discovery capabilities; do
        [[ "$path" == "discovery" ]] && expect='wopi-discovery' || expect='productVersion'
        resp="$(curl -sS --max-time 10 -w $'\n%{http_code}' \
                "${COLLABORA_PUBLIC_URL%/}/hosting/${path}" 2>/dev/null || true)"
        code="${resp##*$'\n'}"
        body="${resp%$'\n'*}"
        if [[ "$code" == "000" || -z "$code" ]]; then
            PROXY_STATUS="/hosting/${path}: keine Verbindung"
            return 1
        elif [[ "$code" != "200" ]]; then
            PROXY_STATUS="/hosting/${path}: HTTP ${code}"
            return 1
        elif ! grep -q "$expect" <<<"$body"; then
            PROXY_STATUS="/hosting/${path}: HTTP 200, aber unerwarteter Inhalt"
            return 1
        fi
    done
    PROXY_STATUS="ok"
    return 0
}

# wait_proxy <timeout>: wartet, bis der Reverse Proxy die neue Version ausliefert
wait_proxy() {
    local timeout=$1 waited=0
    while true; do
        proxy_ok && return 0
        (( waited >= timeout )) && return 1
        info "  warte auf Reverse Proxy ... ${waited}/${timeout}s (letzte Antwort: ${PROXY_STATUS})"
        sleep 5
        waited=$(( waited + 5 ))
    done
}

# Wichtige Zeilen aus einem Container-Log (Fehler/Warnungen + letzte Zeilen),
# statt seitenweise Trace-Meldungen
show_container_log() {   # <container>
    local logs label=$1
    [[ ${#label} -eq 64 ]] && label="${label:0:12}"
    logs="$(docker logs "$1" 2>&1 | tail -n 2000 || true)"
    info "Wichtige Meldungen aus dem Log von ${label}:"
    { grep -E ' (ERR|FTL|CRT|WRN) ' <<<"$logs" | tail -n 20 || true; } | cut -c1-300 | sed 's/^/    ! /'
    info "Letzte Zeilen aus dem Log von ${label}:"
    tail -n 8 <<<"$logs" | cut -c1-300 | sed 's/^/    | /'
}

# wopi_access_check <base-url>: Collabora ruft die Nextcloud zurück und prüft,
# ob sie als WOPI-Host erlaubt ist (aliasgroup). Setzt WOPI_STATUS.
# Rückgabe: 0 = Ok, 1 = nicht erlaubt/Fehler, 2 = nicht testbar
wopi_access_check() {
    local base=$1 resp code body
    WOPI_STATUS=""
    resp="$(curl -sS -k --max-time 30 -X POST -H 'Content-Type: application/json' \
            -d "{\"callbackUrl\":\"${NEXTCLOUD_URL%/}/status.php\"}" \
            -w $'\n%{http_code}' "${base}/hosting/wopiAccessCheck" 2>/dev/null)" \
        || { WOPI_STATUS="keine Verbindung"; return 2; }
    code="${resp##*$'\n'}"
    body="${resp%$'\n'*}"
    if [[ "$code" != "200" ]]; then
        WOPI_STATUS="Prüfung von dieser Collabora-Version nicht unterstützt (HTTP ${code})"
        return 2
    fi
    WOPI_STATUS="$(grep -o '"status" *: *"[^"]*"' <<<"$body" | head -n1 | cut -d'"' -f4 || true)"
    [[ -n "$WOPI_STATUS" ]] || WOPI_STATUS="unbekannte Antwort"
    [[ "$WOPI_STATUS" == "Ok" ]]
}

# Alle von diesem Skript verwalteten Collabora-Einstellungen eines Containers
container_managed_env() {   # <id>
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
        | grep -E "$MANAGED_ENV_RE" || true
}

container_env() {   # <id> <name>
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
        | sed -n "/^${2}=/{s/^${2}=//;p;q;}" || true
}

# Enthält eine aliasgroup (Komma-Liste von URLs) den Host <host>?
group_has_host() {   # <wert> <host>
    local entry
    local -a entries=()
    IFS=',' read -r -a entries <<<"$1"
    for entry in "${entries[@]}"; do
        entry="${entry// /}"
        [[ "$(url_host "$entry")" == "$2" ]] && return 0
    done
    return 1
}

# Argumente für docker run: <name> <host-port> <restart-policy>
build_run_args() {
    RUN_ARGS=(
        -t -d
        --name "$1"
        -p "${BIND_ADDR}:${2}:9980"
        -v "${FONTS_DIR}:/usr/share/fonts/custom:ro"
        --restart "$3"
        --cap-add MKNOD
    )
    local e
    for e in "${DESIRED_ENV[@]}"; do
        RUN_ARGS+=(-e "$e")
    done
}

remove_probe() {
    if [[ -n "$PROBE_ID" ]]; then
        docker rm -f "$PROBE_ID" >/dev/null 2>&1 || true
        PROBE_ID=""
    fi
}

# ------------------------------- Rollback ------------------------------------
rollback() {
    STATE="rolledback"            # verhindert doppelten Rollback
    trap - ERR
    trap '' HUP INT TERM PIPE     # Rollback darf nicht unterbrochen werden
    set +e
    warn "Starte Rollback auf den vorherigen Zustand ..."
    local problems=0 id known

    # Falls docker run selbst scheiterte, ist NEW_ID leer – dann nach Namen
    # suchen, aber nur einen Container, der NICHT zu den alten gehört.
    if [[ -z "$NEW_ID" ]]; then
        NEW_ID="$(docker ps -aq --no-trunc --filter "name=^/${CONTAINER_NAME}\$" 2>/dev/null | head -n1)"
        for id in "${OLD_IDS[@]}"; do
            [[ "$NEW_ID" == "$id" ]] && NEW_ID=""
        done
    fi

    # Nur den Container entfernen, den DIESER Lauf erzeugt hat
    if [[ -n "$NEW_ID" ]]; then
        show_container_log "$NEW_ID"
        for _ in 1 2 3; do
            docker rm -f "$NEW_ID" >/dev/null 2>&1 && break
            sleep 3
        done
        if docker inspect "$NEW_ID" >/dev/null 2>&1; then
            err "Neuen Container ${NEW_ID:0:12} konnte ich nicht entfernen!"
            problems=$(( problems + 1 ))
        else
            ok "Neuen Container entfernt"
        fi
    fi

    # Alte Container zurückbenennen, Restart-Policy wiederherstellen, starten
    for id in "${OLD_IDS[@]}"; do
        known="${OLD_NAME[$id]}"
        if [[ -n "${OLD_BACKUP_NAME[$id]:-}" ]]; then
            if docker rename "$id" "${OLD_NAME[$id]}" >/dev/null 2>&1; then
                info "Container ${id:0:12} zurückbenannt in ${OLD_NAME[$id]}"
            else
                known="${OLD_BACKUP_NAME[$id]}"
                err "Zurückbenennen fehlgeschlagen – der alte Container heißt weiterhin: ${known}"
                problems=$(( problems + 1 ))
            fi
        fi
        if docker update --restart="${OLD_RESTART[$id]:-always}" "$id" >/dev/null 2>&1; then
            info "Restart-Policy '${OLD_RESTART[$id]:-always}' von ${known} wiederhergestellt"
        else
            err "Restart-Policy von ${known} konnte nicht wiederhergestellt werden"
            problems=$(( problems + 1 ))
        fi
        if [[ "${OLD_RUNNING[$id]:-false}" == "true" ]]; then
            if docker start "$id" >/dev/null 2>&1; then
                ok "Alter Container ${known} läuft wieder"
            else
                err "Alter Container ${known} konnte nicht gestartet werden!"
                problems=$(( problems + 1 ))
            fi
        fi
    done

    if [[ "${#OLD_IDS[@]}" -gt 0 ]]; then
        if wait_healthy "-" "$PORT" "$HEALTH_TIMEOUT" quiet; then
            ok "Port ${PORT} antwortet wieder (alte Version)."
            if $RD_ENABLED; then
                if occ_activate >/dev/null 2>&1; then
                    ok "Nextcloud nutzt wieder den alten Container"
                else
                    warn "Nextcloud-Konfiguration bitte unter Verwaltung > Office einmal speichern"
                fi
            fi
        else
            err "Rollback durchgeführt, aber Collabora antwortet nicht! Bitte manuell prüfen."
            problems=$(( problems + 1 ))
        fi
    else
        warn "Es gab vorher keinen Collabora-Container – nichts wiederherzustellen."
    fi
    [[ -n "$OLD_IMAGE_ID" ]] && info "Das alte Image bleibt als ${ROLLBACK_TAG} erhalten."
    if (( problems > 0 )); then
        err "Rollback mit ${problems} Problem(en) – bitte 'docker ps -a' prüfen!"
        return 1
    fi
    ok "Rollback erfolgreich."
    return 0
}

on_error() {
    local rc=$? line=$1 cmd=$2
    # Fehler in Subshells ($(...)) nur dort beenden, nicht doppelt behandeln
    [[ "$BASHPID" == "$$" ]] || exit "$rc"
    trap - ERR
    trap '' HUP INT TERM
    err "Unerwarteter Fehler in Zeile ${line} (Exit-Code ${rc}): ${cmd}"
    if needs_rollback; then
        rollback || true
    fi
    err "ABGEBROCHEN. Details siehe ${LOG_FILE}"
    exit "$rc"
}

on_signal() {
    local rc=$1
    trap '' HUP INT TERM
    trap - ERR
    err "Abbruch durch Signal (Exit-Code ${rc})."
    if needs_rollback; then
        rollback || true
    fi
    exit "$rc"
}

on_exit() {
    remove_probe                  # Testcontainer nie stehen lassen
    # Logger sauber schließen, damit keine Zeilen verloren gehen
    exec 1>&- 2>&-
    [[ -n "$TEE_PID" ]] && wait "$TEE_PID" 2>/dev/null
    return 0
}

# ------------------------------- Argumente -----------------------------------
for arg in "$@"; do
    case "$arg" in
        --force) MODE="force" ;;
        --check) MODE="check" ;;
        --yes|-y) ASSUME_YES=true ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unbekannte Option: $arg" >&2; usage; exit 2 ;;
    esac
done

# ------------------------------- Start ---------------------------------------
[[ $EUID -eq 0 ]] || { echo "Bitte mit sudo bzw. als root ausführen." >&2; exit 1; }

mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$LOCK_FILE")"
touch "$LOG_FILE" || { echo "Kann Logdatei ${LOG_FILE} nicht schreiben." >&2; exit 1; }
# Ab hier geht alle Ausgabe zusätzlich ins Log. Der Logger ignoriert Strg+C,
# damit Rollback-Meldungen auch nach einem Abbruch noch protokolliert werden.
exec > >(trap '' INT TERM HUP; exec tee -a "$LOG_FILE") 2>&1
TEE_PID=$!
trap on_exit EXIT

# Nur eine Instanz gleichzeitig
exec 9>"$LOCK_FILE"
flock -n 9 || die "Das Skript läuft bereits (Lock: ${LOCK_FILE})."

trap 'on_error $LINENO "$BASH_COMMAND"' ERR
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

info "=================================================================="
info "${SCRIPT_NAME} gestartet (Modus: ${MODE}) auf $(hostname) – Log: ${LOG_FILE}"
info "=== VORABPRÜFUNG (am laufenden Collabora wird nichts verändert) ==="

# ---- Prüfung 1: Server ------------------------------------------------------
info "Prüfung 1/7: Server und Werkzeuge"
for cmd in docker curl flock ss grep sed tee runuser awk stat realpath sort comm; do
    command -v "$cmd" >/dev/null 2>&1 || die "Benötigtes Programm fehlt: ${cmd}"
done
docker info >/dev/null 2>&1 || die "Docker-Dienst läuft nicht oder ist nicht erreichbar (systemctl status docker)."
ok "Docker erreichbar ($(docker version -f '{{.Server.Version}}' 2>/dev/null || echo '?'))"

if [[ -d "$FONTS_DIR" ]]; then
    ok "Schriften-Verzeichnis vorhanden: ${FONTS_DIR}"
else
    # wird für den Probestart gebraucht; ein leeres Verzeichnis ändert nichts am Dienst
    mkdir -p "$FONTS_DIR"
    warn "Schriften-Verzeichnis ${FONTS_DIR} fehlte – leer angelegt."
fi

DOCKER_ROOT="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)"
AVAIL_MB="$(df -Pm "$DOCKER_ROOT" 2>/dev/null | awk 'NR==2 {print $4}')" || AVAIL_MB=""
if [[ "$AVAIL_MB" =~ ^[0-9]+$ ]]; then
    if (( AVAIL_MB >= MIN_FREE_MB )); then
        ok "Freier Speicher unter ${DOCKER_ROOT}: ${AVAIL_MB} MB"
    else
        fail "Zu wenig Speicher unter ${DOCKER_ROOT}: ${AVAIL_MB} MB frei, mind. ${MIN_FREE_MB} MB nötig."
    fi
else
    warn "Freier Speicher unter ${DOCKER_ROOT} konnte nicht ermittelt werden."
fi

RAM_MB="$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || true)"
if [[ "$RAM_MB" =~ ^[0-9]+$ ]]; then
    if (( RAM_MB >= MIN_RAM_MB )); then
        ok "Freier Arbeitsspeicher: ${RAM_MB} MB"
    else
        fail "Zu wenig freier Arbeitsspeicher für den Probestart: ${RAM_MB} MB (mind. ${MIN_RAM_MB} MB)."
    fi
else
    warn "Freier Arbeitsspeicher konnte nicht ermittelt werden."
fi

# ---- Prüfung 2: Nextcloud ---------------------------------------------------
info "Prüfung 2/7: Nextcloud auf diesem Server ermitteln"

# 2a) Verzeichnis
if [[ -n "$NEXTCLOUD_DIR" ]]; then
    NEXTCLOUD_DIR="${NEXTCLOUD_DIR%/}"
    is_nc_dir "$NEXTCLOUD_DIR" \
        || die "NEXTCLOUD_DIR='${NEXTCLOUD_DIR}' ist keine installierte Nextcloud (occ, version.php, config/config.php mit installed=true)."
    ok "Nextcloud-Verzeichnis (fest eingetragen): ${NEXTCLOUD_DIR}"
else
    declare -A nc_seen=()
    declare -a nc_found=()
    for d in /var/www/nextcloud /var/www/html/nextcloud /var/www/html /srv/www/nextcloud \
             /srv/nextcloud /usr/share/nginx/nextcloud /usr/share/webapps/nextcloud /opt/nextcloud \
             $( { find /var/www /srv /opt /usr/share/nginx /usr/share/webapps \
                    -maxdepth 4 -type f -name occ -not -path '*/updater-*' -printf '%h\n' 2>/dev/null || true; } ); do
        is_nc_dir "$d" || continue
        real="$(realpath -e "$d" 2>/dev/null)" || continue
        [[ -n "${nc_seen[$real]:-}" ]] && continue
        nc_seen[$real]=1
        nc_found+=("$real")
    done
    if [[ "${#nc_found[@]}" -eq 1 ]]; then
        NEXTCLOUD_DIR="${nc_found[0]}"
        ok "Nextcloud-Verzeichnis gefunden: ${NEXTCLOUD_DIR}"
    elif [[ "${#nc_found[@]}" -gt 1 ]]; then
        for d in "${nc_found[@]}"; do info "  gefunden: ${d}"; done
        die "Mehrere Nextcloud-Installationen gefunden – bitte NEXTCLOUD_DIR oben im Skript eintragen."
    else
        warn "Keine Nextcloud-Installation auf diesem Server gefunden (läuft Nextcloud evtl. in Docker?)."
    fi
fi

# 2b) Benutzer, PHP, occ, Wartungsmodus
if [[ -n "$NEXTCLOUD_DIR" ]]; then
    if [[ -z "$WEB_USER" ]]; then
        WEB_USER="$(stat -c %U "${NEXTCLOUD_DIR}/config/config.php")"
        if [[ "$WEB_USER" == "root" || "$WEB_USER" == "UNKNOWN" ]]; then
            warn "config.php gehört '${WEB_USER}' – verwende www-data."
            WEB_USER="www-data"
        fi
    fi
    id "$WEB_USER" >/dev/null 2>&1 || die "Benutzer '${WEB_USER}' existiert nicht – WEB_USER oben im Skript eintragen."

    PHP_BIN="$(command -v php 2>/dev/null || true)"
    if [[ -z "$PHP_BIN" ]]; then
        PHP_BIN="$( { ls -1 /usr/bin/php[0-9]* 2>/dev/null || true; } | sort -V | tail -n1)"
    fi
    [[ -n "$PHP_BIN" ]] || die "PHP (Kommandozeile) nicht gefunden – wird für occ benötigt (apt install php-cli)."

    status_json="$(occ status --output=json 2>/dev/null | tr -d '\r' | grep -o '{.*}' | tail -n1 || true)"
    if grep -q '"installed":true' <<<"$status_json"; then
        OCC_AVAILABLE=true
        nc_version="$(grep -o '"versionstring":"[^"]*"' <<<"$status_json" | cut -d'"' -f4 || true)"
        ok "occ funktioniert (Benutzer ${WEB_USER}, ${PHP_BIN}), Nextcloud ${nc_version:-?}"
        if grep -q '"maintenance":true' <<<"$status_json"; then
            fail "Nextcloud ist im Wartungsmodus – Update erst danach ausführen."
        else
            ok "Nextcloud ist nicht im Wartungsmodus"
        fi
    else
        fail "occ status lieferte kein gültiges Ergebnis (Benutzer ${WEB_USER}, ${PHP_BIN})."
    fi
fi

if $OCC_AVAILABLE; then
    if [[ "$(occ_word config:app:get richdocuments enabled)" == "yes" ]]; then
        RD_ENABLED=true
        ok "Nextcloud-App 'Nextcloud Office' (richdocuments) ist aktiv"
        CALLBACK_URL_CFG="$(occ_url config:app:get richdocuments wopi_callback_url)"
        if [[ -n "$CALLBACK_URL_CFG" ]]; then
            info "  wopi_callback_url ist gesetzt: ${CALLBACK_URL_CFG} (bleibt erhalten)"
        fi
    else
        warn "Nextcloud-App 'Nextcloud Office' (richdocuments) ist nicht aktiv – Tests über Nextcloud entfallen."
    fi
fi

# 2c) Nextcloud-Adresse (wird Collabora als erlaubter WOPI-Host mitgegeben)
#     Reihenfolge: fest eingetragen > wopi_callback_url > overwrite.cli.url > trusted_domains
declare -a nc_alias_hosts=()
proto="https"
if [[ -n "$NEXTCLOUD_URL" ]]; then
    NEXTCLOUD_URL="${NEXTCLOUD_URL%/}"
    url_ok "$NEXTCLOUD_URL" || die "NEXTCLOUD_URL ist ungültig: '${NEXTCLOUD_URL}'"
elif $OCC_AVAILABLE; then
    if [[ -n "$CALLBACK_URL_CFG" ]] && url_ok "$CALLBACK_URL_CFG"; then
        NEXTCLOUD_URL="$CALLBACK_URL_CFG"; NC_URL_SOURCE="richdocuments wopi_callback_url"
    fi
    if [[ -z "$NEXTCLOUD_URL" ]]; then
        cand="$(occ_url config:system:get overwrite.cli.url)"
        if [[ -n "$cand" ]] && url_ok "$cand" && ! is_loopback "$(url_host "$cand")"; then
            NEXTCLOUD_URL="$cand"; NC_URL_SOURCE="overwrite.cli.url"
        elif [[ -n "$cand" ]]; then
            info "  overwrite.cli.url = '${cand}' ist nicht verwendbar (lokal/ungültig)"
        fi
    fi
fi
if $OCC_AVAILABLE; then
    p="$(occ_word config:system:get overwriteprotocol)"
    [[ "$p" == "http" || "$p" == "https" ]] && proto="$p"
    # Weitere Adressen, unter denen Nextcloud erreichbar ist (für die Erlaubnisliste)
    while IFS= read -r td; do
        td="${td//[[:space:]]/}"
        [[ "$td" =~ ^[A-Za-z0-9.-]+$ ]] || continue          # Platzhalter (*), Ports, Müll
        is_loopback "$td" && continue
        is_ip "$td" && continue
        nc_alias_hosts+=("${td,,}")
    done < <( { occ config:system:get trusted_domains 2>/dev/null; occ_word config:system:get overwritehost; } \
              | tr -d '\r' || true)
    if [[ -z "$NEXTCLOUD_URL" && "${#nc_alias_hosts[@]}" -gt 0 ]]; then
        NEXTCLOUD_URL="${proto}://${nc_alias_hosts[0]}"; NC_URL_SOURCE="trusted_domains"
    fi
fi
[[ -n "$NEXTCLOUD_URL" ]] \
    || die "Nextcloud-Adresse konnte nicht ermittelt werden – bitte NEXTCLOUD_URL oben im Skript eintragen."
ok "Nextcloud-Adresse: ${NEXTCLOUD_URL}  (Quelle: ${NC_URL_SOURCE})"

# aliasgroup1 = Hauptadresse + weitere echte Domains als Aliase
primary_origin="$(origin_of "$NEXTCLOUD_URL")"
primary_host="$(url_host "$NEXTCLOUD_URL")"
ALIASGROUP1="$primary_origin"
if [[ "${primary_origin%%://*}" == "$proto" ]]; then
    alias_port="${primary_origin##*:}"
elif [[ "$proto" == "https" ]]; then
    alias_port=443
else
    alias_port=80
fi
for h in "${nc_alias_hosts[@]}"; do
    [[ "$h" == "$primary_host" ]] && continue
    [[ ",${ALIASGROUP1}," == *"://${h}:"* ]] && continue
    ALIASGROUP1+=",${proto}://${h}:${alias_port}"
done
ok "Erlaubte Nextcloud-Adresse(n) für Collabora (aliasgroup1): ${ALIASGROUP1}"

if curl -fsS --max-time 10 "${NEXTCLOUD_URL%/}/status.php" 2>/dev/null | grep -q '"installed":true'; then
    ok "Nextcloud unter ${NEXTCLOUD_URL} erreichbar"
else
    warn "Nextcloud unter ${NEXTCLOUD_URL}/status.php von diesem Server aus nicht erreichbar."
fi

# 2d) Collabora-Adresse aus Sicht der Nextcloud (wopi_url)
if [[ -n "$COLLABORA_PUBLIC_URL" ]]; then
    ok "Collabora-Adresse (fest eingetragen): ${COLLABORA_PUBLIC_URL}"
elif $RD_ENABLED; then
    cand="$(occ_url config:app:get richdocuments wopi_url)"
    if [[ -n "$cand" ]] && url_ok "$cand"; then
        COLLABORA_PUBLIC_URL="$cand"
        ok "Collabora-Adresse aus Nextcloud (wopi_url): ${COLLABORA_PUBLIC_URL}"
        is_loopback "$(url_host "$cand")" \
            && warn "wopi_url ist eine lokale Adresse – Browser von außen erreichen Collabora so evtl. nicht."
    else
        warn "In Nextcloud ist keine gültige wopi_url gesetzt – Test über den Proxy entfällt."
    fi
else
    warn "Collabora-Adresse nicht ermittelbar – Test über den Proxy entfällt."
fi

# ---- Prüfung 3: Container ---------------------------------------------------
info "Prüfung 3/7: Bestehende Collabora-Container und Einstellungen"
all_ids="$(docker ps -aq --no-trunc)" || die "docker ps fehlgeschlagen."

for id in $all_ids; do
    line="$(docker inspect -f '{{.Name}}|{{.Config.Image}}|{{.State.Running}}|{{.HostConfig.RestartPolicy.Name}}|{{json .HostConfig.PortBindings}}' "$id" 2>/dev/null)" \
        || continue                                    # inzwischen verschwunden
    IFS='|' read -r name img running restart ports <<<"$line"
    name="${name#/}"
    binds_port=false
    grep -q "\"HostPort\":\"${PORT}\"" <<<"$ports" && binds_port=true

    if [[ "$name" == "${BACKUP_PREFIX}"* ]]; then
        BACKUP_IDS+=("$id")
        info "  Sicherung eines früheren Laufs: ${name} (wird beim Update aufgeräumt)"
        continue
    fi
    if [[ "$name" == "${CONTAINER_NAME}-probe-"* ]]; then
        warn "  übrig gebliebener Testcontainer: ${name} – wird entfernt"
        [[ "$MODE" == "check" ]] || docker rm -f "$id" >/dev/null 2>&1 || true
        continue
    fi
    if [[ "$name" != "$CONTAINER_NAME" ]] && ! $binds_port; then
        [[ "$img" == *collabora* ]] && info "  ignoriert (anderer Port): ${name} (${img})"
        continue
    fi
    if [[ "$img" != *collabora* ]]; then
        if [[ "$name" == "$CONTAINER_NAME" || "$running" == "true" ]]; then
            fail "Name '${CONTAINER_NAME}' bzw. Port ${PORT} gehört einem fremden Container: ${name} (${img}). Den fasse ich nicht an."
        else
            warn "  gestoppter fremder Container mit Port ${PORT}: ${name} (${img}) – wird nicht angefasst"
        fi
        continue
    fi
    OLD_IDS+=("$id")
    OLD_NAME[$id]="$name"
    OLD_RUNNING[$id]="$running"
    OLD_RESTART[$id]="${restart:-always}"
    info "  gefunden: ${name} (${id:0:12}), Image ${img}, läuft: ${running}, Restart: ${restart}"
    if [[ -z "$PRIMARY_ID" || "$running" == "true" ]]; then
        PRIMARY_ID="$id"
    fi
done

if [[ -z "$PRIMARY_ID" ]]; then
    warn "Kein bestehender Collabora-Container gefunden – es würde neu installiert."
    if port_listening "$PORT"; then
        fail "Port ${PORT} ist von einem anderen Prozess belegt (ss -ltnp 'sport = :${PORT}')."
    fi
else
    # Rollback-Image = das Image, mit dem der alte Container WIRKLICH läuft
    OLD_IMAGE_ID="$(docker inspect -f '{{.Image}}' "$PRIMARY_ID")"
    if docker image inspect "$OLD_IMAGE_ID" >/dev/null 2>&1; then
        ok "Rollback möglich: Image des laufenden Containers ist lokal vorhanden (${OLD_IMAGE_ID:7:12})"
    else
        fail "Image des laufenden Containers ist lokal nicht vorhanden – kein sicherer Rollback möglich."
    fi
fi

# Gewünschte Einstellungen des neuen Containers zusammenstellen
DESIRED_ENV=("aliasgroup1=${ALIASGROUP1}")
if [[ -n "$PRIMARY_ID" ]]; then
    old_domain="$(container_env "$PRIMARY_ID" domain)"
    [[ -n "$old_domain" ]] && info "  bisher: domain=${old_domain} (veraltet, wird durch aliasgroup1 ersetzt)"

    # Weitere aliasgroups (z.B. zusätzliche Nextclouds) erhalten
    next_group=2
    while IFS= read -r g; do
        [[ -n "$g" ]] || continue
        gkey="${g%%=*}"; gval="${g#*=}"
        if group_has_host "$gval" "$primary_host"; then
            info "  bisher: ${gkey}=${gval} (enthält diese Nextcloud – wird durch neue aliasgroup1 ersetzt)"
        else
            DESIRED_ENV+=("aliasgroup${next_group}=${gval}")
            warn "  bisher: ${gkey}=${gval} – andere Adresse, bleibt als aliasgroup${next_group} erlaubt"
            next_group=$(( next_group + 1 ))
        fi
    done < <(container_managed_env "$PRIMARY_ID" | grep -E '^aliasgroup[0-9]+=' | sort -V)

    for key in extra_params server_name username password dictionaries; do
        val="$(container_env "$PRIMARY_ID" "$key")"
        case "$key" in
            extra_params) [[ -n "$EXTRA_PARAMS" ]] && val="$EXTRA_PARAMS" ;;
            server_name)  [[ -n "$SERVER_NAME"  ]] && val="$SERVER_NAME" ;;
        esac
        [[ -n "$val" ]] && DESIRED_ENV+=("${key}=${val}")
    done
else
    [[ -n "$EXTRA_PARAMS" ]] && DESIRED_ENV+=("extra_params=${EXTRA_PARAMS}")
    [[ -n "$SERVER_NAME"  ]] && DESIRED_ENV+=("server_name=${SERVER_NAME}")
fi
info "  Einstellungen für den neuen Container:"
printf '%s\n' "${DESIRED_ENV[@]}" | mask_secrets | sed 's/^/      /'

CONFIG_CHANGED=false
if [[ -n "$PRIMARY_ID" ]]; then
    cur_sorted="$(container_managed_env "$PRIMARY_ID" | sort)"
    want_sorted="$(printf '%s\n' "${DESIRED_ENV[@]}" | sort)"
    if [[ "$cur_sorted" != "$want_sorted" ]]; then
        CONFIG_CHANGED=true
        info "  Einstellungen weichen vom laufenden Container ab:"
        comm -23 <(printf '%s\n' "$cur_sorted") <(printf '%s\n' "$want_sorted") \
            | mask_secrets | sed '/^$/d; s/^/      - /'
        comm -13 <(printf '%s\n' "$cur_sorted") <(printf '%s\n' "$want_sorted") \
            | mask_secrets | sed '/^$/d; s/^/      + /'
    else
        ok "  Einstellungen sind unverändert"
    fi
fi

# ---- Prüfung 4: Ist-Zustand -------------------------------------------------
info "Prüfung 4/7: Ist-Zustand des laufenden Collabora"
if discovery_ok "$PORT"; then
    OLD_SCHEME="$LOCAL_SCHEME"
    ok "Collabora antwortet lokal (${OLD_SCHEME}://${BIND_ADDR}:${PORT}), Version: $(collabora_version "$PORT")"
    if wopi_access_check "${OLD_SCHEME}://127.0.0.1:${PORT}"; then
        ok "Rückruf-Test (jetzt): Collabora darf ${NEXTCLOUD_URL} erreichen (${WOPI_STATUS})"
    else
        info "  Rückruf-Test (jetzt): ${WOPI_STATUS} – nur zur Information"
    fi
elif [[ -n "$PRIMARY_ID" ]]; then
    warn "Collabora antwortet derzeit nicht unter ${BIND_ADDR}:${PORT}."
fi

if proxy_ok; then
    PRE_PROXY_OK=true
    ok "Collabora über ${COLLABORA_PUBLIC_URL} erreichbar (Discovery + Capabilities, wie Nextcloud es abfragt)"
elif [[ -n "$COLLABORA_PUBLIC_URL" ]]; then
    warn "Collabora über ${COLLABORA_PUBLIC_URL} derzeit NICHT erreichbar (${PROXY_STATUS}) – Reverse Proxy prüfen."
    warn "(Nach dem Update wird das dann nicht als Fehler gewertet.)"
fi

# ---- Prüfung 5: Neues Image -------------------------------------------------
info "Prüfung 5/7: Neues Image ${FULL_IMAGE} laden (der laufende Dienst bleibt unberührt)"
attempt=1
until docker pull -q "$FULL_IMAGE" >/dev/null; do
    if (( attempt >= PULL_RETRIES )); then
        die "docker pull ist ${PULL_RETRIES}x fehlgeschlagen (Internet/Registry?). Es wurde nichts verändert."
    fi
    warn "docker pull fehlgeschlagen (Versuch ${attempt}/${PULL_RETRIES}) – neuer Versuch in 15s"
    attempt=$(( attempt + 1 ))
    sleep 15
done
NEW_IMAGE_ID="$(docker image inspect -f '{{.Id}}' "$FULL_IMAGE")"
ok "Image geladen (${NEW_IMAGE_ID:7:12})"

[[ -z "$PRIMARY_ID" ]] && REASONS+=("kein Container vorhanden")
if [[ -n "$PRIMARY_ID" ]]; then
    [[ "$OLD_IMAGE_ID" != "$NEW_IMAGE_ID" ]] && REASONS+=("neue Version verfügbar")
    $CONFIG_CHANGED && REASONS+=("geänderte Einstellungen")
    [[ "${OLD_NAME[$PRIMARY_ID]}" != "$CONTAINER_NAME" ]] && REASONS+=("Container bekommt festen Namen")
    [[ "${OLD_RUNNING[$PRIMARY_ID]}" != "true" ]] && REASONS+=("Container lief nicht")
    [[ "${#OLD_IDS[@]}" -gt 1 ]] && REASONS+=("mehrere Container auf Port ${PORT}")
fi
[[ "$MODE" == "force" ]] && REASONS+=("--force")
if [[ "${#REASONS[@]}" -gt 0 ]]; then
    reason_text="$(printf '%s, ' "${REASONS[@]}")"
    info "  Update nötig: ${reason_text%, }"
else
    ok "  Container ist aktuell (Image und Einstellungen) – kein Update nötig."
fi

# ---- Prüfung 6: Probestart --------------------------------------------------
info "Prüfung 6/7: Probestart der neuen Version mit den neuen Einstellungen"
if [[ "${#REASONS[@]}" -eq 0 ]]; then
    info "  entfällt (kein Update nötig)"
elif (( ERRORS > 0 )); then
    info "  entfällt (es gibt bereits Fehler in der Vorabprüfung)"
else
    probe_port=""
    for (( p=${PROBE_PORTS%-*}; p<=${PROBE_PORTS#*-}; p++ )); do
        port_listening "$p" && continue
        probe_port=$p
        break
    done
    if [[ -z "$probe_port" ]]; then
        fail "Kein freier Port für den Probestart im Bereich ${PROBE_PORTS}."
    else
        build_run_args "$PROBE_NAME" "$probe_port" no
        probe_err="$(mktemp)"
        if PROBE_ID="$(docker run "${RUN_ARGS[@]}" "$FULL_IMAGE" 2>"$probe_err")"; then
            info "  Testcontainer ${PROBE_NAME} läuft auf 127.0.0.1:${probe_port}"
            if wait_healthy "$PROBE_NAME" "$probe_port" "$HEALTH_TIMEOUT"; then
                ok "  neue Version startet und antwortet (${LOCAL_SCHEME}), Version: $(collabora_version "$probe_port")"
                if [[ -n "$OLD_SCHEME" && "$LOCAL_SCHEME" != "$OLD_SCHEME" ]]; then
                    fail "  Protokoll würde sich ändern (${OLD_SCHEME} -> ${LOCAL_SCHEME}) – der Reverse Proxy passt dann nicht mehr."
                fi
                wopi_rc=0
                wopi_access_check "${LOCAL_SCHEME}://127.0.0.1:${probe_port}" || wopi_rc=$?
                case "$wopi_rc" in
                    0) ok "  Rückruf-Test: neue Version darf ${NEXTCLOUD_URL} erreichen (${WOPI_STATUS})" ;;
                    1) fail "  Rückruf-Test: neue Version darf/kann ${NEXTCLOUD_URL} NICHT erreichen (${WOPI_STATUS})" ;;
                    *) warn "  Rückruf-Test nicht möglich: ${WOPI_STATUS}" ;;
                esac
            else
                fail "  neue Version startet nicht oder antwortet nicht."
                show_container_log "$PROBE_NAME"
            fi
        else
            fail "  Testcontainer konnte nicht gestartet werden: $(tr '\n' ' ' <"$probe_err")"
            PROBE_ID="$(docker ps -aq --no-trunc --filter "name=^/${PROBE_NAME}\$" 2>/dev/null || true)"
        fi
        rm -f "$probe_err"
        remove_probe
        ok "  Testcontainer entfernt"
    fi
fi

# ---- Prüfung 7: Sonstiges ---------------------------------------------------
info "Prüfung 7/7: Log und Sicherungen"
ok "Log wird geschrieben nach: ${LOG_FILE}"
if [[ -e /etc/logrotate.d/collabora-update ]]; then
    ok "Logrotate-Regel vorhanden: /etc/logrotate.d/collabora-update"
elif [[ "$SETUP_LOGROTATE" == "yes" ]]; then
    info "  Logrotate-Regel wird beim Update angelegt"
fi
[[ "${#BACKUP_IDS[@]}" -gt 0 ]] && info "  ${#BACKUP_IDS[@]} Sicherung(en) früherer Läufe werden beim Update entfernt"

# ---- Ergebnis der Vorabprüfung ----------------------------------------------
info "=== ERGEBNIS DER VORABPRÜFUNG: ${ERRORS} Fehler, ${WARNINGS} Warnung(en) ==="
if (( ERRORS > 0 )); then
    err "Update ist NICHT sicher möglich – bitte die FEHLER-Zeilen oben beheben."
    err "Am laufenden Collabora wurde nichts verändert."
    exit 1
fi
if [[ "${#REASONS[@]}" -eq 0 ]]; then
    ok "Alles in Ordnung – kein Update nötig."
    STATE="done"
    exit 0
fi
if [[ "$MODE" == "check" ]]; then
    ok "Update kann sicher durchgeführt werden (Grund: ${reason_text%, })."
    ok "Prüfmodus beendet – am laufenden Collabora wurde nichts verändert."
    info "Hinweis: das neue Image wurde bereits heruntergeladen; das spart beim Update Zeit."
    exit 0
fi

# ---- Rückfrage --------------------------------------------------------------
if $ASSUME_YES; then
    info "Update ohne Rückfrage (--yes), gestartet von ${SUDO_USER:-root}"
elif [[ -t 0 ]]; then
    read -r -p "Update jetzt durchführen? Collabora ist dabei kurz nicht erreichbar. [j/N] " answer </dev/tty
    if [[ ! "$answer" =~ ^[jJyY]$ ]]; then
        info "Abgebrochen durch Benutzer – es wurde nichts verändert."
        exit 0
    fi
    info "Update bestätigt durch ${SUDO_USER:-root}"
else
    die "Kein Terminal für die Rückfrage – für automatische Läufe bitte --yes angeben."
fi

# ==================================== UPDATE =================================
info "=== UPDATE ==="

if [[ "$SETUP_LOGROTATE" == "yes" && -d /etc/logrotate.d && ! -e /etc/logrotate.d/collabora-update ]]; then
    if printf '%s {\n    monthly\n    rotate 12\n    compress\n    missingok\n    notifempty\n}\n' "$LOG_FILE" \
            > /etc/logrotate.d/collabora-update && chmod 644 /etc/logrotate.d/collabora-update; then
        ok "Logrotate-Regel angelegt: /etc/logrotate.d/collabora-update"
    else
        warn "Logrotate-Regel konnte nicht angelegt werden"
    fi
fi

if [[ -n "$OLD_IMAGE_ID" ]]; then
    PREV_ROLLBACK_ID="$(docker image inspect -f '{{.Id}}' "$ROLLBACK_TAG" 2>/dev/null || true)"
    docker tag "$OLD_IMAGE_ID" "$ROLLBACK_TAG"
    ok "Bisheriges Image gesichert als ${ROLLBACK_TAG} (${OLD_IMAGE_ID:7:12})"
fi

# ---- Schritt 1: Alte Container stoppen und sichern --------------------------
info "Schritt 1/4: Alte Container stoppen und umbenennen (ab hier kurze Ausfallzeit)"
STATE="stopped"
n=0
for id in "${OLD_IDS[@]}"; do
    n=$(( n + 1 ))
    # Restart-Policy abschalten, damit der alte Container nach einem
    # Server-Neustart nicht mit dem neuen um den Port kämpft
    docker update --restart=no "$id" >/dev/null
    if [[ "${OLD_RUNNING[$id]}" == "true" ]]; then
        docker stop -t 30 "$id" >/dev/null
        ok "  gestoppt: ${OLD_NAME[$id]}"
    fi
    backup="${BACKUP_PREFIX}${TS}-${n}"
    docker rename "$id" "$backup"
    OLD_BACKUP_NAME[$id]="$backup"
    ok "  umbenannt: ${OLD_NAME[$id]} -> ${backup}"
done

for _ in 1 2 3 4 5 6; do
    port_listening "$PORT" || break
    sleep 2
done
port_listening "$PORT" && die "Port ${PORT} ist nach dem Stoppen immer noch belegt (fremder Prozess?)."
ok "Port ${PORT} ist frei"

# ---- Schritt 2: Neuen Container starten -------------------------------------
info "Schritt 2/4: Neuen Container ${CONTAINER_NAME} starten (gleiche Einstellungen wie im Probestart)"
build_run_args "$CONTAINER_NAME" "$PORT" always
STATE="started"
NEW_ID="$(docker run "${RUN_ARGS[@]}" "$FULL_IMAGE")"
ok "Container gestartet (${NEW_ID:0:12})"

# ---- Schritt 3: Funktion prüfen ---------------------------------------------
info "Schritt 3/4: Funktion prüfen (max. ${HEALTH_TIMEOUT}s)"
wait_healthy "$CONTAINER_NAME" "$PORT" "$HEALTH_TIMEOUT" || die "Neuer Container antwortet nicht korrekt."
ok "Collabora antwortet (${LOCAL_SCHEME}), neue Version: $(collabora_version "$PORT")"

if [[ -n "$OLD_SCHEME" && "$LOCAL_SCHEME" != "$OLD_SCHEME" ]]; then
    die "Protokoll hat sich geändert (${OLD_SCHEME} -> ${LOCAL_SCHEME}) – der Reverse Proxy würde nicht mehr passen."
fi

wopi_rc=0
wopi_access_check "${LOCAL_SCHEME}://127.0.0.1:${PORT}" || wopi_rc=$?
case "$wopi_rc" in
    0) ok "Rückruf-Test: Collabora darf ${NEXTCLOUD_URL} erreichen (${WOPI_STATUS})" ;;
    1) die "Rückruf-Test fehlgeschlagen (${WOPI_STATUS}) – Rollback." ;;
    *) warn "Rückruf-Test nicht möglich: ${WOPI_STATUS}" ;;
esac

if $PRE_PROXY_OK; then
    info "  Prüfe Weg über den Reverse Proxy (${COLLABORA_PUBLIC_URL}, max. ${PROXY_TIMEOUT}s)"
    if wait_proxy "$PROXY_TIMEOUT"; then
        ok "Collabora über ${COLLABORA_PUBLIC_URL} erreichbar"
    else
        die "Collabora über ${COLLABORA_PUBLIC_URL} nach ${PROXY_TIMEOUT}s nicht erreichbar (${PROXY_STATUS}), vorher ging es – Rollback."
    fi
elif [[ -n "$COLLABORA_PUBLIC_URL" ]]; then
    if proxy_ok; then
        ok "Collabora über ${COLLABORA_PUBLIC_URL} erreichbar"
    else
        warn "Collabora über ${COLLABORA_PUBLIC_URL} weiterhin nicht erreichbar (${PROXY_STATUS}), wie vor dem Update."
    fi
fi

if $RD_ENABLED; then
    info "  Nextcloud lädt die Collabora-Konfiguration neu (wopi_callback_url bleibt erhalten):"
    occ_ok=false
    for try in 1 2 3; do
        if occ_activate; then occ_ok=true; break; fi
        [[ "$try" -lt 3 ]] && { info "  neuer Versuch in 10s ($try/3)"; sleep 10; }
    done
    if $occ_ok; then
        ok "Nextcloud hat die neue Collabora-Version übernommen"
    elif $PRE_PROXY_OK; then
        die "Nextcloud kann die neue Collabora-Version nicht abfragen (vorher ging es) – Rollback."
    else
        warn "occ richdocuments:activate-config meldet Probleme – bitte unter Verwaltung > Office prüfen."
    fi
fi
STATE="done"

# ---- Schritt 4: Aufräumen ---------------------------------------------------
info "Schritt 4/4: Aufräumen"
for id in "${BACKUP_IDS[@]}"; do
    bname="$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null || echo "$id")"
    if docker rm "$id" >/dev/null 2>&1; then
        ok "  frühere Sicherung entfernt: ${bname#/}"
    else
        warn "  frühere Sicherung ${bname#/} konnte nicht entfernt werden"
    fi
done
for id in "${OLD_IDS[@]}"; do
    if [[ "$KEEP_OLD_CONTAINER" == "yes" ]]; then
        info "  alter Container bleibt (gestoppt) erhalten: ${OLD_BACKUP_NAME[$id]}"
    elif docker rm "$id" >/dev/null 2>&1; then
        ok "  alter Container entfernt: ${OLD_BACKUP_NAME[$id]}"
    else
        warn "  konnte ${OLD_BACKUP_NAME[$id]} nicht entfernen"
    fi
done

# Vorletztes Rollback-Image entfernen (das letzte bleibt als :rollback)
if [[ -n "$PREV_ROLLBACK_ID" && "$PREV_ROLLBACK_ID" != "$OLD_IMAGE_ID" \
      && "$PREV_ROLLBACK_ID" != "$NEW_IMAGE_ID" ]]; then
    if docker rmi "$PREV_ROLLBACK_ID" >/dev/null 2>&1; then
        ok "  älteres Rollback-Image entfernt"
    else
        warn "  älteres Rollback-Image ${PREV_ROLLBACK_ID:7:12} noch in Benutzung – bleibt liegen"
    fi
fi
if [[ -n "$OLD_IMAGE_ID" && "$OLD_IMAGE_ID" == "$NEW_IMAGE_ID" ]]; then
    docker rmi "$ROLLBACK_TAG" >/dev/null 2>&1 || true     # gleiches Image -> Tag überflüssig
fi

ok "Update erfolgreich abgeschlossen (${WARNINGS} Warnung(en))."
if [[ -n "$OLD_IMAGE_ID" && "$OLD_IMAGE_ID" != "$NEW_IMAGE_ID" ]]; then
    info "Die vorherige Version liegt noch als Image ${ROLLBACK_TAG} bereit."
fi
info "=================================================================="
exit 0
