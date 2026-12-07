<?php
// ---------------------------------------------------------------------------
// Kamerabillede fra en doer til supportsiden.
//
//   POST door_id         bestil et billede (door_commands, action 'snapshot')
//   GET  ?id=N           status som JSON: pending | ok | error
//   GET  ?id=N&raw=1     selve JPEG'et
//
// Panelet skriver kun i DB: lockdin-access sender kommandoen til doeren og
// gemmer svaret i door_snapshots (slettes efter 10 min). Billedet serveres
// herfra og ikke som data:-URL, fordi CSP'en kun tillader img-src 'self'.
// ---------------------------------------------------------------------------
require __DIR__ . '/../lib/bootstrap.php';
$admin = require_login();

const SNAPSHOT_TIMEOUT_SECONDS = 15;   // derefter regnes et ubesvaret billede som tabt
const SNAPSHOT_ERROR_TEXT = [
    'disabled' => 'Kameraet er slået fra på døren.',
    'busy' => 'Kameraet er optaget – prøv igen.',
    'rate_limited' => 'For mange billeder – vent et øjeblik.',
    'no_image' => 'Kameraet gav intet billede.',
    'too_large' => 'Billedet var for stort.',
    'camera_error' => 'Kamerafejl på døren.',
    'bad_image' => 'Døren sendte et ugyldigt billede.',
    'unknown' => 'Ukendt fejl på døren.',
];

function json_out(array $data, int $code = 200): never
{
    http_response_code($code);
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store');
    echo json_encode($data, JSON_UNESCAPED_UNICODE);
    exit;
}

if ($_SERVER['REQUEST_METHOD'] === 'POST') {
    require_post();
    $wantsJson = str_contains($_SERVER['HTTP_ACCEPT'] ?? '', 'application/json');
    $doorId = (int) ($_POST['door_id'] ?? 0);
    $door = q('SELECT id FROM doors WHERE id = ? AND is_active', [$doorId])->fetchColumn();
    if ($door === false) {
        if ($wantsJson) json_out(['status' => 'error', 'message' => 'Ukendt dør.'], 400);
        redirect('support.php');
    }
    // Hoejst eet ubehandlet billede pr. doer: flere klik/faner hober sig ikke op
    $id = q("SELECT id FROM door_commands WHERE door_id = ? AND action = 'snapshot'
             AND processed_at IS NULL ORDER BY id LIMIT 1", [$doorId])->fetchColumn();
    if ($id === false) {
        q('INSERT INTO door_commands (door_id, action, requested_by, reason) VALUES (?, ?, ?, ?)',
          [$doorId, 'snapshot', $admin, 'Kamerabillede (support)']);
        $id = db()->lastInsertId();
    }
    if ($wantsJson) json_out(['id' => (int) $id]);
    redirect('support.php?door=' . $doorId . '&snap=' . (int) $id);
}

$id = (int) ($_GET['id'] ?? 0);

if (isset($_GET['raw'])) {
    $img = q("SELECT s.image FROM door_snapshots s JOIN door_commands c ON c.id = s.command_id
              WHERE s.command_id = ? AND c.action = 'snapshot' AND s.image IS NOT NULL", [$id])->fetchColumn();
    if ($img === false) {
        http_response_code(404);
        exit;
    }
    header('Content-Type: image/jpeg');
    header('Cache-Control: no-store, private');
    echo $img;
    exit;
}

$row = q("SELECT c.created_at, s.id AS snap_id, s.error, s.taken_at, s.received_at,
                 s.image IS NOT NULL AS has_image,
                 TIMESTAMPDIFF(SECOND, c.created_at, NOW()) AS age
          FROM door_commands c LEFT JOIN door_snapshots s ON s.command_id = c.id
          WHERE c.id = ? AND c.action = 'snapshot'", [$id])->fetch();
if (!$row) json_out(['status' => 'error', 'message' => 'Ukendt billede.'], 404);

$taken = fmt_time($row['taken_at'] ?? $row['received_at'], 'H:i:s');
if ($row['has_image']) json_out(['status' => 'ok', 'taken_at' => $taken]);
if ($row['snap_id'] !== null) {
    json_out(['status' => 'error', 'message' => SNAPSHOT_ERROR_TEXT[$row['error']] ?? SNAPSHOT_ERROR_TEXT['unknown']]);
}
if ((int) $row['age'] > SNAPSHOT_TIMEOUT_SECONDS) {
    json_out(['status' => 'error', 'message' => 'Døren svarede ikke – er den offline?']);
}
json_out(['status' => 'pending']);
