#!/bin/bash
# Tägliches Storage-Backup → R2 (storage/ als age-Archiv, Modules/ als rclone-Mirror). flock-protected.

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $1" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[!]${NC} $1" | tee -a "$LOG_FILE"; }
err()  { echo -e "${RED}[✗]${NC} $1" | tee -a "$LOG_FILE"; ERRORS=$((ERRORS+1)); }

LOG_FILE=/var/log/freescout-storage-backup.log
ERRORS=0

[[ $EUID -ne 0 ]] && { echo "Als root ausführen."; exit 1; }
[[ -f /etc/freescout/config ]] || { echo "/etc/freescout/config fehlt."; exit 1; }
# shellcheck source=/dev/null
source /etc/freescout/config

LOCKFILE=/var/lock/freescout-storage-backup.lock
exec 9>"$LOCKFILE"
flock -n 9 || { echo "Backup läuft bereits (flock)."; exit 0; }

# notify() + healthchecks laden (No-Op ohne notify.sh / healthchecks.env)
if ! source /etc/freescout/notify.sh 2>/dev/null; then notify(){ :;}; hc_start(){ :;}; hc_report(){ :;}; fi
hc_start "${HC_URL_STORAGE_BACKUP:-}"
trap 'hc_report $?' EXIT

echo "==[ $(date -Iseconds) ]==" >> "$LOG_FILE"

# storage/ enthält Mail-Anhänge und Postfach-Exporte: seit 2026-12-24 nur als age-verschlüsseltes Archiv
# nach R2, nie mehr als Klartext-Mirror. 7 Tage Aufbewahrung.
REMOTE_STORAGE_AGE="r2:${R2_BUCKET}/${R2_PREFIX}storage-age-${APP_HOSTNAME}/"
REMOTE_MODULES="r2:${R2_BUCKET}/${R2_PREFIX}modules-${APP_HOSTNAME}/"

# ── Storage als verschlüsseltes Archiv ─────────────────────────────────────
if [[ -s /etc/freescout/backup-recipient.txt ]]; then
    ARCHIVE="storage-$(date +%Y%m%d-%H%M%S).tar.gz.age"
    TMPAGE=$(mktemp --suffix=.age)
    log "storage/ → ${REMOTE_STORAGE_AGE}${ARCHIVE}"
    if tar -C "$INSTALL_DIR" --exclude="storage/logs" --exclude="storage/framework/cache" \
           --exclude="storage/framework/sessions" --exclude="storage/framework/views" -czf - storage \
         | age -R /etc/freescout/backup-recipient.txt -o "$TMPAGE" \
       && rclone copyto "$TMPAGE" "${REMOTE_STORAGE_AGE}${ARCHIVE}" --s3-no-check-bucket \
            --bwlimit "08:00,8M 22:00,off" --log-file="$LOG_FILE" --log-level INFO; then
        log "storage/ OK ($(du -h "$TMPAGE" | cut -f1), verschlüsselt)."
        rclone delete "$REMOTE_STORAGE_AGE" --min-age 7d --log-file="$LOG_FILE" --log-level INFO \
            || warn "Aufräumen alter Storage-Archive fehlgeschlagen."
    else
        err "storage/-Archiv fehlgeschlagen."
    fi
    rm -f "$TMPAGE"
else
    err "backup-recipient.txt fehlt, storage/ nicht gesichert (kein Klartext-Upload)."
fi

# ── Modules-Mirror (selten geändert, aber wichtig) ─────────────────────────
if [[ -d "${INSTALL_DIR}/Modules" ]]; then
    log "rclone sync Modules/ → ${REMOTE_MODULES}"
    if rclone sync "${INSTALL_DIR}/Modules" "$REMOTE_MODULES" \
        --bwlimit "08:00,8M 22:00,off" \
        --transfers 4 --checkers 8 \
        --log-file="$LOG_FILE" --log-level INFO; then
        log "Modules/ OK."
    else
        err "Modules/-Sync fehlgeschlagen."
    fi
fi

# ── Slack-Detail bei Fehler (healthchecks meldet Liveness/Fail separat) ────
if [[ "$ERRORS" -gt 0 ]]; then
    notify "FreeScout Storage-Backup" "${ERRORS} Fehler auf ${APP_HOSTNAME} — siehe ${LOG_FILE}"
fi

exit $ERRORS
