#!/bin/bash
# Daily deletion run for one mailbox (root cron), see mailbox-retention.php.
# In use only for support@macscreeny.com (mailbox 24), 3 years after the last contact (Lena 2026-12-26):
#   15 4 * * * /usr/local/sbin/mailbox-retention.sh 24 1095
# healthchecks check freescout-mailbox-retention, ping URL as HC_URL_MAILBOX_RETENTION in /etc/freescout/healthchecks.env.
set -euo pipefail
MAILBOX="${1:?Aufruf: mailbox-retention.sh <Postfach-ID> <Tage>}"
DAYS="${2:?Aufruf: mailbox-retention.sh <Postfach-ID> <Tage>}"
if ! source /etc/freescout/notify.sh 2>/dev/null; then notify(){ :;}; hc_start(){ :;}; hc_report(){ :;}; fi
hc_start "${HC_URL_MAILBOX_RETENTION:-}"
trap 'hc_report $?' EXIT
cd /tmp
/usr/sbin/runuser -u www-data -- /usr/bin/php /usr/local/sbin/mailbox-retention.php --mailbox="$MAILBOX" --days="$DAYS" --apply
