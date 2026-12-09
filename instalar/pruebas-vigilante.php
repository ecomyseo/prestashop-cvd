<?php

declare(strict_types=1);

// Pruebas de la condición de apagado de banco/vigilante.php, sin MariaDB (SQLite en memoria). Del fichero se cargan solo
// las dos funciones, para no arrancar el vigilante. php pruebas-vigilante.php [RUTA de vigilante.php]
$origen = $argv[1] ?? __DIR__ . '/../banco/vigilante.php';
$codigo = (string) file_get_contents($origen);
$mal = 0;

$funciones = "<?php\n\ndeclare(strict_types=1);\n\n";
foreach (['condicionDeApagado', 'redesAlDia', 'catalogo', 'claseDeTabla', 'grupoAjeno', 'agrupar'] as $nombre) {
    if (!preg_match('/^function ' . $nombre . '\(.*?^\}\R/ms', $codigo, $m)) {
        fwrite(STDERR, "no encuentro la función $nombre en $origen\n");
        exit(1);
    }
    $funciones .= $m[0] . "\n";
}

$carpeta = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'cvd-vigilante-' . bin2hex(random_bytes(6));
mkdir($carpeta, 0700);
file_put_contents($carpeta . '/funciones.php', $funciones);
require $carpeta . '/funciones.php';

// El aviso de una tabla sin disparadores dice a qué se parece, y revisar() lo pone junto a su nombre.
foreach ([
    'ps_log' => true, 'ps_modulo_logs' => true, 'ps_statssearch' => true, 'ps_connections_source' => true,
    'ps_page_viewed' => true, 'ps_x_visitlog' => true, 'ps_visitor_tracking' => true,
    'ps_product' => false, 'ps_blog_post' => false, 'ps_catalog_rule' => false, 'ps_logo' => false,
    'ps_viewer3d_model' => false, 'ps_status_producto' => false,
] as $tabla => $deRegistro) {
    if ((strpos(claseDeTabla($tabla), 'excluir') !== false) !== $deRegistro) {
        echo "clase de $tabla: " . claseDeTabla($tabla) . "\n";
        ++$mal;
    }
}
if (strpos($codigo, "\$faltan[] = \$tabla . '(' . \$n . ', ' . claseDeTabla(\$tabla) . ')';") === false) {
    echo "revisar() no dice a qué se parece la tabla que falta\n";
    ++$mal;
}

// El monitor de grupos: un apunte de hoy cuenta, uno de hace dos días o ilegible no.
$apunte = $carpeta . '/cvd-grupo.log';
$mira = static function (?string $texto, int $edad) use ($apunte): int {
    if ($texto !== null) {
        file_put_contents($apunte, $texto);
        touch($apunte, time() - $edad);
    }

    return grupoAjeno($apunte, time());
};
if ($mira(null, 0) !== 0 || $mira("2026-12-08 10:00:00 4\n", 60) !== 4 || $mira("2026-12-06 10:00:00 4\n", 90000) !== 0
    || $mira("basura\n", 60) !== 0) {
    echo "grupoAjeno no lee bien el apunte de la marca\n";
    ++$mal;
}
unlink($apunte);
if (strpos($codigo, "nginx(\$cfg, '/aviso?g=' . \$grupo);") === false
    || strpos($codigo, "dirname(\$cfg['cache'], 2) . '/logs/cvd-grupo.log'") === false) {
    echo "el vigilante no lee el apunte de grupos o no avisa\n";
    ++$mal;
}

// Lo que /resumen cuenta lo manda el vigilante: qué falta y por qué dio la versión.
foreach (["nginx(\$cfg, '/aviso?d=' . rawurlencode(", "nginx(\$cfg, '/v?v=' . \$version . '&m=' . \$porQue)",
    "\$porQue = implode(',', \$motivo);"] as $trozo) {
    if (strpos($codigo, $trozo) === false) {
        echo "el vigilante no manda a /resumen: $trozo\n";
        ++$mal;
    }
}

$base = $carpeta . '/pais.mmdb';
$huella = $carpeta . '/geo.huella';
file_put_contents($base, 'base de pega');
clearstatcache();
$s = stat($base);
$buena = $s['ino'] . '-' . $s['size'] . '-' . $s['mtime'] . "\n";

$pdo = new PDO('sqlite::memory:');
$pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);

// [qué se prueba, condición, base de IP, huella apuntada (null: no hay fichero), lo que tiene que dar]
$casos = [
    ['sin condición', '', '', null, 0],
    ['da 0', 'SELECT 0', '', null, 0],
    ['da NULL', 'SELECT NULL', '', null, 0],
    ['da vacío', "SELECT ''", '', null, 0],
    ['no da filas', 'SELECT 1 WHERE 0', '', null, 0],
    ['da 1', 'SELECT 1', '', null, 1],
    ["da '1'", "SELECT '1'", '', null, 1],
    ['pide reparar', "SELECT 'reparar'", '', null, 2],
    ['redes al día', 'SELECT 0', $base, $buena, 0],
    ['la base ha cambiado', 'SELECT 0', $base, "1-2-3\n", 2],
    ['sin huella apuntada', 'SELECT 0', $base, null, 2],
    ['sin base', 'SELECT 0', $carpeta . '/no-existe.mmdb', $buena, 2],
    ['sin condición y base cambiada', '', $base, "1-2-3\n", 2],
    ['apagada y base cambiada: manda el apagado', 'SELECT 1', $base, "1-2-3\n", 1],
    ['pide reparar con las redes al día', "SELECT 'reparar'", $base, $buena, 2],
];
foreach ($casos as [$que, $condicion, $mmdb, $apuntada, $esperado]) {
    @unlink($huella);
    if ($apuntada !== null) {
        file_put_contents($huella, $apuntada);
    }
    $sale = condicionDeApagado($pdo, ['apagada_si' => $condicion, 'geo_base' => $mmdb, 'geo_huella' => $huella]);
    if ($sale !== $esperado) {
        echo "$que: da $sale y tocaba $esperado\n";
        ++$mal;
    }
}
// Con las vistas del instalador se lee de ellas; sin ellas (instalación anterior, mismo vigilante.php) de
// information_schema, que se simula con otra base de datos de SQLite con ese nombre.
$pdo->exec("ATTACH DATABASE ':memory:' AS information_schema");
$pdo->exec('CREATE TABLE information_schema.TABLES (TABLE_SCHEMA TEXT, TABLE_NAME TEXT)');
foreach (['ver_tablas', 'ver_disparadores', 'ver_diccionario', 'ver_columnas'] as $vista) {
    $pdo->exec("INSERT INTO information_schema.TABLES VALUES ('cvd_nueva', '$vista')");
}
foreach (catalogo($pdo, 'cvd_nueva') as $que => $de) {
    if ($de !== '`cvd_nueva`.ver_' . $que) {
        echo "con vistas, $que se lee de $de\n";
        ++$mal;
    }
}
foreach (catalogo($pdo, 'cvd_anterior') as $que => $de) {
    if (strpos($de, 'information_schema.') === false) {
        echo "sin vistas, $que se lee de $de\n";
        ++$mal;
    }
}
// Fuera de catalogo() nadie lee del servidor lo que solo se puede con TRIGGER o PROCESS.
$resto = (string) preg_replace('/^function catalogo\(.*?^\}\R/ms', '', $codigo);
if (preg_match('/information_schema\.(TRIGGERS|INNODB)/i', $resto)) {
    echo "el vigilante lee disparadores o diccionario sin pasar por catalogo()\n";
    ++$mal;
}

foreach (['funciones.php', 'pais.mmdb', 'geo.huella'] as $f) {
    @unlink($carpeta . '/' . $f);
}
rmdir($carpeta);

// En el bucle, la pausa se dice a Nginx cada segundo, no solo la primera vez: sin ese latido, la instalación no
// distingue una caché apagada a propósito de un vigilante que no llega.
if (!preg_match('/if \(\$condicion !== 0\) \{(.*?)\} elseif \(\$pausa\)/s', $codigo, $m)) {
    echo "no encuentro en el bucle el apagado por condición\n";
    ++$mal;
} else {
    $cadaVez = (string) preg_replace('/if \(!\$pausa\) \{[^{}]*\}/s', '', $m[1]);
    if (strpos($cadaVez, "nginx(\$cfg, '/apagar?pausa=' . \$arranque);") === false) {
        echo "la pausa no se le dice a Nginx cada segundo\n";
        ++$mal;
    }
}

// Agrupar: instante, lo que ha cambiado y lo que se tiene que publicar, con una espera de 60 s.
$rafaga = [
    [1000.0, ['datos'], ['datos'], 'un cambio suelto sale al momento'],
    [1000.5, ['eco'], ['eco'], 'y su eco también'],
    [1010.0, ['datos'], [], 'otro a los 10 s espera'],
    [1010.5, ['eco'], [], 'con su eco'],
    [1030.0, ['cubos'], ['cubos'], 'los grupos no esperan'],
    [1059.0, [], [], 'antes de la espera no sale nada'],
    [1060.0, [], ['datos', 'eco'], 'cumplida la espera sale lo pendiente sin cambios nuevos'],
    [1061.0, ['eco'], [], 'en ráfaga el eco ya no pasa solo'],
    [1070.0, ['hora'], ['eco', 'hora'], 'un precio que empieza publica en el acto'],
    [1071.0, ['datos'], [], 'y reinicia la espera'],
    [1072.0, ['tablas'], ['datos', 'tablas'], 'un cambio de tablas se lleva lo pendiente'],
];
$estado = ['pendiente' => [], 'ultima' => 0.0, 'suelto' => false];
foreach ($rafaga as [$ahora, $motivo, $esperado, $nombre]) {
    $sale = agrupar($motivo, $estado, $ahora, 60.0);
    if ($sale !== $esperado) {
        echo "agrupar, $nombre: sale " . json_encode($sale) . "\n";
        ++$mal;
    }
}
$estado = ['pendiente' => [], 'ultima' => 5.0, 'suelto' => false];
if (agrupar(['datos'], $estado, 6.0, 0.0) !== ['datos']) {
    echo "agrupar apagado tiene que dejar pasar todo\n";
    ++$mal;
}
if (strpos($codigo, "\$motivo = agrupar(\$motivo, \$agrupado, \$ahora, (float) \$cfg['agrupar']);") === false) {
    echo "el bucle no llama a agrupar\n";
    ++$mal;
}

if ($mal > 0) {
    exit(1);
}
echo 'vigilante: ' . count($casos) . " casos de la condición de apagado, el latido de la pausa y las vistas, todo bien\n";
