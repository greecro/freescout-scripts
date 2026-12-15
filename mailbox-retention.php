<?php
// NICHT EINSETZEN ohne Freigabe von Dany (Entscheidung 2026-12-14: Support-Mails werden nicht gelöscht).
// Stand 2026-12-15: auf dem Gast weder vorhanden noch als Cron eingerichtet.
// Löscht abgeschlossene Konversationen eines Postfachs nach Ablauf einer Frist endgültig.
// Standard ist ein Trockenlauf; gelöscht wird nur mit --apply.
// Aufruf (als www-data): php mailbox-retention.php --mailbox=24 --days=90 [--apply]
// Erfasst nur: Status geschlossen, Zustand veröffentlicht, closed_at gesetzt und älter als die Frist.
// Nicht erfasst: offene, wartende, Spam, Entwürfe, gelöschte (Papierkorb) und Fälle ohne closed_at.
// Gelöscht wird über FreeScouts eigene Funktion Conversation::deleteConversationsForever
// (Threads, Anhänge, Follower, Ordnerzuordnung, Zähler). Ausgabe nur Zahlen und IDs, keine Inhalte.

$opts = getopt('', ['mailbox:', 'days:', 'apply', 'root::']);
$mailbox = isset($opts['mailbox']) ? (int)$opts['mailbox'] : 0;
$days = isset($opts['days']) ? (int)$opts['days'] : 0;
$apply = isset($opts['apply']);
$root = $opts['root'] ?? '/var/www/freescout';
if ($mailbox < 1 || $days < 30) {
    fwrite(STDERR, "Aufruf: --mailbox=<id> --days=<mindestens 30> [--apply]\n");
    exit(2);
}

require $root . '/vendor/autoload.php';
$app = require $root . '/bootstrap/app.php';
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();

use App\Conversation;
use App\Mailbox;

if (!Mailbox::find($mailbox)) {
    fwrite(STDERR, "Postfach $mailbox existiert nicht.\n");
    exit(3);
}

$cutoff = \Carbon\Carbon::now()->subDays($days);
$ids = Conversation::where('mailbox_id', $mailbox)
    ->where('status', Conversation::STATUS_CLOSED)
    ->where('state', Conversation::STATE_PUBLISHED)
    ->whereNotNull('closed_at')
    ->where('closed_at', '<', $cutoff)
    ->orderBy('id')
    ->pluck('id')
    ->toArray();

$mode = $apply ? 'apply' : 'dry-run';
$line = sprintf('mailbox-retention mode=%s mailbox=%d days=%d cutoff=%s due=%d ids=%s',
    $mode, $mailbox, $days, $cutoff->toIso8601String(), count($ids), implode(',', $ids));
echo $line, "\n";
syslog(LOG_INFO, $line);

if ($apply && $ids) {
    Conversation::deleteConversationsForever($ids);
    $left = Conversation::whereIn('id', $ids)->count();
    $result = sprintf('mailbox-retention deleted=%d remaining=%d', count($ids) - $left, $left);
    echo $result, "\n";
    syslog($left ? LOG_ERR : LOG_INFO, $result);
    exit($left ? 1 : 0);
}
exit(0);
