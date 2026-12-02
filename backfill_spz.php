<?php
// Jednorázový/příležitostný CLI skript pro zpětné dohledání SPZ u
// starších vážení, která proběhla ještě předtím, než rozpoznávání SPZ
// fungovalo (chybějící výřez, EasyOCR/SIGILL, apod.) - viz
// Administrace > Kamery > "Vybrat oblast". Nízká priorita, žádné
// rozhraní v administraci k tomu záměrně není.
//
// Použití (spouštět jako www-data, ať sedí oprávnění na fotky stejně
// jako běžnému rozpoznávání při vážení):
//   sudo -u www-data php backfill_spz.php --dry-run        # jen ukázat, nic neukládat
//   sudo -u www-data php backfill_spz.php                  # doopravdy uložit
//   sudo -u www-data php backfill_spz.php --limit=20        # jen prvních 20 vážení bez SPZ
//   sudo -u www-data php backfill_spz.php --id=123           # jen jedno konkrétní vážení (test)
//   sudo -u www-data php backfill_spz.php --id=123 --verbose # + syrový výstup OCR/QR skriptu a použitý výřez (diagnostika)

$config = require __DIR__ . '/config.php';
require __DIR__ . '/weighing_lib.php';

$options = getopt('', ['limit::', 'dry-run', 'id::', 'verbose']);
$limit = isset($options['limit']) ? (int)$options['limit'] : 0;
$dryRun = array_key_exists('dry-run', $options);
$onlyId = isset($options['id']) ? (int)$options['id'] : null;
$verbose = array_key_exists('verbose', $options);

// Stejné volání jako runRecognitionScript() ve weighing_lib.php, ale
// vrací i celý syrový výstup skriptu (ne jen první řádek) - jen pro
// --verbose diagnostiku, produkční cesta (readLicensePlate) tohle
// nepotřebuje a nemění se.
function runRecognitionScriptVerbose(string $imagePath, string $scriptPath, ?array $crop): array {
    $cropArgs = '';
    if ($crop !== null && $crop['width'] > 0 && $crop['height'] > 0) {
        $cropArgs = sprintf(' %s %s %s %s',
            escapeshellarg((string)$crop['x']), escapeshellarg((string)$crop['y']),
            escapeshellarg((string)$crop['width']), escapeshellarg((string)$crop['height']));
    }
    $command = sprintf('python3 %s %s%s 2>&1', escapeshellarg($scriptPath), escapeshellarg($imagePath), $cropArgs);
    $output = [];
    exec($command, $output);
    return ['command' => $command, 'output' => $output];
}

try {
    $db = $config['db'];
    $dsn = "pgsql:host={$db['host']};port={$db['port']};dbname={$db['name']}";
    $pdo = new PDO($dsn, $db['user'], $db['pass']);
    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
} catch (PDOException $e) {
    fwrite(STDERR, "DB chyba: " . $e->getMessage() . "\n");
    exit(1);
}

$sql = "SELECT id FROM weighings WHERE (spz IS NULL OR spz = '')";
$params = [];
if ($onlyId !== null) {
    $sql .= " AND id = ?";
    $params[] = $onlyId;
}
$sql .= " ORDER BY id";
if ($limit > 0) {
    $sql .= " LIMIT " . $limit;
}
$stmt = $pdo->prepare($sql);
$stmt->execute($params);
$weighingIds = $stmt->fetchAll(PDO::FETCH_COLUMN);

echo "Nalezeno " . count($weighingIds) . " vážení bez SPZ" . ($dryRun ? " (dry-run - nic se neuloží)" : "") . ".\n";

// Fotky z kamer se zapnutým rozpoznáváním SPZ pro dané vážení - víc
// kamer může mít lpr_mode != 'off', zkusí se postupně, dokud nějaká
// SPZ nenajde.
$photoStmt = $pdo->prepare(
    "SELECT wp.photo_path, c.name AS camera_name, c.lpr_mode,
            c.ocr_crop_x, c.ocr_crop_y, c.ocr_crop_width, c.ocr_crop_height
     FROM weighing_photos wp
     JOIN cameras c ON c.id = wp.camera_id
     WHERE wp.weighing_id = ? AND c.lpr_mode != 'off'
     ORDER BY wp.id"
);
$updateStmt = $pdo->prepare("UPDATE weighings SET spz = ? WHERE id = ?");

$foundCount = 0;
$noPhotoCount = 0;
$notFoundCount = 0;

foreach ($weighingIds as $weighingId) {
    $photoStmt->execute([$weighingId]);
    $candidates = $photoStmt->fetchAll(PDO::FETCH_ASSOC);

    if (empty($candidates)) {
        $noPhotoCount++;
        continue;
    }

    $spz = null;
    foreach ($candidates as $cam) {
        $relative = substr($cam['photo_path'], strlen($config['photo_web_path_prefix']));
        $fsPath = $config['photo_storage_path'] . $relative;
        if (!is_file($fsPath)) {
            echo "  vážení $weighingId: fotka $fsPath už na disku neexistuje, přeskakuji.\n";
            continue;
        }

        $crop = [
            'x' => (float)$cam['ocr_crop_x'],
            'y' => (float)$cam['ocr_crop_y'],
            'width' => (float)$cam['ocr_crop_width'],
            'height' => (float)$cam['ocr_crop_height'],
        ];

        if ($verbose) {
            $cropDesc = ($crop['width'] > 0 && $crop['height'] > 0)
                ? sprintf('x=%.4f y=%.4f w=%.4f h=%.4f', $crop['x'], $crop['y'], $crop['width'], $crop['height'])
                : 'žádný (celý obrázek)';
            echo "  vážení $weighingId, kamera '{$cam['camera_name']}' (lpr_mode={$cam['lpr_mode']}), fotka: $fsPath\n";
            echo "    výřez: $cropDesc\n";
            foreach (['qr', 'both'] as $modeNeedingQr) {
                if ($cam['lpr_mode'] === $modeNeedingQr) {
                    $r = runRecognitionScriptVerbose($fsPath, $config['read_qr_script'], $crop);
                    echo "    read_qr.py výstup:\n";
                    foreach ($r['output'] as $line) { echo "      $line\n"; }
                }
            }
            foreach (['ocr', 'both'] as $modeNeedingOcr) {
                if ($cam['lpr_mode'] === $modeNeedingOcr) {
                    $r = runRecognitionScriptVerbose($fsPath, $config['read_spz_script'], $crop);
                    echo "    read_spz.py výstup:\n";
                    foreach ($r['output'] as $line) { echo "      $line\n"; }
                }
            }
        }

        $spz = readLicensePlate($fsPath, $config, $cam['lpr_mode'], $crop);
        if ($spz !== null) {
            echo "  vážení $weighingId (kamera '{$cam['camera_name']}'): SPZ $spz\n";
            break;
        }
    }

    if ($spz !== null) {
        $foundCount++;
        if (!$dryRun) {
            $updateStmt->execute([$spz, $weighingId]);
        }
    } else {
        $notFoundCount++;
    }
}

echo "\nHotovo: $foundCount nalezeno" . ($dryRun ? " (neuloženo - dry-run)" : " a uloženo") . ", $notFoundCount nenalezeno, $noPhotoCount bez fotky z LPR kamery.\n";
