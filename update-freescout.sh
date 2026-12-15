#!/bin/bash
# FreeScout-Update: Pre-Update-Snapshot, git pull, composer, artisan, Worker-Restart.
# Die Update-Kopie wird nach erfolgreichem Lauf mit age verschlüsselt
# (/etc/freescout/backup-recipient.txt) und nach 7 Tagen gelöscht (snapshot-prune.sh).
# --snapshot-only: nur die Kopie anlegen, verschlüsseln und aufräumen, kein Update.

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
log()  { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
info() { echo -e "${BLUE}[i]${NC} $1"; }

[[ $EUID -ne 0 ]] && err "Als root ausführen."
[[ -f /etc/freescout/config ]] || err "/etc/freescout/config fehlt."
# shellcheck source=/dev/null
source /etc/freescout/config

cd "$INSTALL_DIR" || err "INSTALL_DIR nicht gefunden: ${INSTALL_DIR}"

SNAPSHOT_ONLY=false
[[ "${1:-}" == "--snapshot-only" ]] && SNAPSHOT_ONLY=true

if ! $SNAPSHOT_ONLY; then
    echo -e "${BOLD}FreeScout-Update${NC}"
    read -rp "Update jetzt starten? [j/N]: " confirm
    [[ "$confirm" != "j" && "$confirm" != "J" ]] && err "Abgebrochen."
fi

# HTTP-Test: nginx beantwortet nur Anfragen mit dem Host der Instanz (ohne Host-Header 403).
http_check() {
    local ip code
    ip=$(hostname -I | awk '{print $1}')
    code=$(curl -sk -o /dev/null -w "%{http_code}" -H "Host: ${DOMAIN}" "http://${ip}/login" || echo "000")
    case "$code" in
        200|302) log "HTTP ${code} — alles OK." ;;
        *)       warn "HTTP ${code} — bitte manuell prüfen."; return 1 ;;
    esac
}

# Update-Kopie verschlüsseln: Klartext nur so lange, wie er für ein Rollback gebraucht wird.
RECIPIENT_FILE=/etc/freescout/backup-recipient.txt
encrypt_snapshot() {
    if [[ ! -s "$RECIPIENT_FILE" ]] || ! command -v age >/dev/null; then
        warn "Update-Kopie bleibt UNVERSCHLÜSSELT (age oder ${RECIPIENT_FILE} fehlt): ${SNAP_DIR}"
        return 0
    fi
    local f
    for f in "${SNAP_DIR}/db.sql.gz" "${SNAP_DIR}/storage.tar.gz"; do
        [[ -f "$f" ]] || continue
        (umask 077; age -R "$RECIPIENT_FILE" -o "${f}.age" "$f")
        [[ -s "${f}.age" ]] || err "Verschlüsselung fehlgeschlagen: ${f}"
        rm -f "$f"
    done
    log "Update-Kopie verschlüsselt (age). Entschlüsseln nur mit dem privaten Schlüssel aus 1Password."
}

# ── Pre-Update-Snapshot ────────────────────────────────────────────────────
umask 077
SNAP_DIR="/var/snapshots/freescout-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$SNAP_DIR"
chmod 700 /var/snapshots "$SNAP_DIR"

DB_PASS=$(grep '^DB_PASS=' /etc/freescout/db-credentials.txt | cut -d= -f2-)
info "Pre-Update-Snapshot: DB-Dump..."
mariadb-dump --single-transaction --quick --no-tablespaces \
    -u"${DB_USER}" -p"${DB_PASS}" "${DB_NAME}" | gzip > "${SNAP_DIR}/db.sql.gz"
log "DB-Snapshot: $(du -h "${SNAP_DIR}/db.sql.gz" | cut -f1)"

info "Pre-Update-Snapshot: Storage..."
tar -czf "${SNAP_DIR}/storage.tar.gz" -C "$INSTALL_DIR" storage
log "Storage-Snapshot: $(du -h "${SNAP_DIR}/storage.tar.gz" | cut -f1)"

umask 022   # enge Rechte nur für die Kopie, nicht für git pull und composer

# Retention: höchstens 5 Kopien und keine älter als 7 Tage (nur Namensmuster der Update-Kopien)
ls -1dt /var/snapshots/freescout-* 2>/dev/null | tail -n +6 | xargs rm -rf 2>/dev/null || true
/usr/local/sbin/snapshot-prune.sh || warn "snapshot-prune.sh fehlgeschlagen."

if $SNAPSHOT_ONLY; then
    encrypt_snapshot
    echo "Snapshot: ${SNAP_DIR}"
    http_check || true
    exit 0
fi

# ── Maintenance-Mode ───────────────────────────────────────────────────────
info "Maintenance-Mode aktivieren..."
runuser -u www-data -- php artisan down --message="Update läuft" --retry=60 || true
supervisorctl stop freescout-worker:* || true

# Rollback-Trap
ROLLBACK_NEEDED=true
rollback() {
    $ROLLBACK_NEEDED || return
    warn "Rollback einleiten..."
    runuser -u www-data -- php artisan up || true
    warn "Snapshot zum Wiederherstellen: ${SNAP_DIR}"
    warn "Die Kopie bleibt für das Rollback unverschlüsselt und wird nach 7 Tagen gelöscht."
    warn "Manuelles Rollback: bash restore.sh <snapshot-name>"
}
trap rollback ERR

# ── Git Pull ───────────────────────────────────────────────────────────────
info "git pull (Branch: dist)..."
runuser -u www-data -- git fetch --quiet
runuser -u www-data -- git checkout dist --quiet 2>/dev/null || true
runuser -u www-data -- git pull --quiet

# ── Composer ───────────────────────────────────────────────────────────────
info "composer install..."
COMPOSER_ALLOW_SUPERUSER=1 \
    composer install --no-dev --optimize-autoloader --no-interaction --quiet --ignore-platform-reqs

# ── Artisan Update-Hooks ───────────────────────────────────────────────────
info "artisan freescout:after-app-update..."
runuser -u www-data -- php artisan freescout:after-app-update 2>&1 | tail -5 || true

info "artisan migrate --force..."
runuser -u www-data -- php artisan migrate --force 2>&1 | tail -5

# ── Module: composer install pro Modul ─────────────────────────────────────
if [[ -d Modules ]]; then
    info "Module-Composer..."
    for mod_dir in Modules/*/; do
        [[ -f "${mod_dir}composer.json" ]] || continue
        echo "  → ${mod_dir}"
        (cd "$mod_dir" && COMPOSER_ALLOW_SUPERUSER=1 \
            composer install --no-dev --no-interaction --quiet --ignore-platform-reqs 2>/dev/null) || \
            warn "  composer install fehlgeschlagen für ${mod_dir}"
    done
fi

# ── Cache & Permissions ────────────────────────────────────────────────────
info "Cache leeren..."
runuser -u www-data -- php artisan freescout:clear-cache 2>&1 | tail -3 || true
chown -R www-data:www-data "$INSTALL_DIR"
chmod -R 755 "${INSTALL_DIR}/storage" "${INSTALL_DIR}/bootstrap/cache"

# ── PHP-FPM + Worker neu starten ───────────────────────────────────────────
info "PHP-FPM reload..."
systemctl reload php8.3-fpm

info "Queue-Worker starten..."
supervisorctl start freescout-worker:* || warn "Worker konnte nicht gestartet werden."

# ── Maintenance-Mode aus ───────────────────────────────────────────────────
info "Maintenance-Mode aus..."
runuser -u www-data -- php artisan up

ROLLBACK_NEEDED=false
trap - ERR

encrypt_snapshot

# ── HTTP-Test ──────────────────────────────────────────────────────────────
sleep 2
http_check || true

echo ""
log "Update abgeschlossen."
echo "Snapshot: ${SNAP_DIR}"
