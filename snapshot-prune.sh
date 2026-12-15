#!/bin/bash
# Löscht Update-Kopien nach SNAPSHOT_KEEP_DAYS Tagen (Standard 7).
# Fasst nur Verzeichnisse mit dem Namensmuster der Update-Kopien an:
#   /var/snapshots/freescout-JJJJMMTT-HHMMSS
# Aufruf: stündlich per cron und am Anfang von update-freescout.sh.

set -euo pipefail

DIR="${SNAPSHOT_DIR:-/var/snapshots}"
DAYS="${SNAPSHOT_KEEP_DAYS:-7}"
[[ "$DAYS" =~ ^[0-9]+$ ]] || { echo "SNAPSHOT_KEEP_DAYS ist keine Zahl." >&2; exit 1; }
[[ -d "$DIR" ]] || exit 0

find "$DIR" -mindepth 1 -maxdepth 1 -type d \
    -regextype posix-extended -regex '.*/freescout-[0-9]{8}-[0-9]{6}' \
    -mmin "+$((DAYS * 1440))" -print0 \
    | xargs -0r rm -rf --
