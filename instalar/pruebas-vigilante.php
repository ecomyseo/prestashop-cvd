<?php

declare(strict_types=1);

// Pruebas de la condición de apagado de banco/vigilante.php, sin MariaDB (SQLite en memoria). Del fichero se cargan solo
// las dos funciones, para no arrancar el vigilante. php pruebas-vigilante.php [RUTA de vigilante.php]
$origen = $argv[1] ?? __DIR__ . '/../banco/vigilante.php';
$codigo = (string) file_get_contents($origen);
$mal = 0;

$funciones = "<?php\n\ndeclare(strict_types=1);\n\n";
foreach (['condicionDeApagado', 'redesAlDia', 'catalogo', 'claseDeTabla', 'grupoAjeno', 'agrupar', 'rastrear', 'selloFicheros'] as $nombre) {
    if (!preg_match('/^function ' . $nombre . '\(.*?^\}\R/ms', $codigo, $m)) {
        fwrite(STDERR, "no encuentro la función $nombre en $origen\n");
        exit(1);
    }
    $funciones .= $m[0] . "\n";
}

$funciones .= "function registro(string \$texto): void\n{\n}\n";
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
foreach (["nginx(\$cfg, '/aviso?d=' . rawurlencode(", "nginx(\$cfg, '/v?v=' . \$version . '&m=' . \$porQue . \$sello)",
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

// 18/12/2026: la huella de los ficheros de módulos y temas. Un módulo actualizado seguía saliendo como estaba.
$tienda = sys_get_temp_dir() . DIRECTORY_SEPARATOR . 'cvd-rastro-' . bin2hex(random_bytes(6));
mkdir($tienda . '/modules/m', 0700, true);
mkdir($tienda . '/themes/t/assets/cache', 0700, true);
file_put_contents($tienda . '/modules/m/a.js', 'var a=1;');
file_put_contents($tienda . '/themes/t/assets/cache/c.css', 'a{}');
$r = [];
$hora = 1000.0;
$pasada = static function () use (&$r, &$hora, $tienda) {
    $hora += 20;
    do {
        $h = rastrear($r, $tienda, $hora, 1.0);
    } while ($r['pasada']);

    return $h;
};
$igual = static function (string $que, bool $bien) use (&$mal) {
    if (!$bien) {
        echo "rastrear: $que\n";
        ++$mal;
    }
};
$trozos = [];
$igual('a medio recorrer no hay huella', rastrear($trozos, $tienda, 1000.0, 0.0) === '');
$base = $pasada();
$igual('la primera pasada da huella', preg_match('/^[0-9a-f]{16}$/', $base) === 1);
file_put_contents($tienda . '/modules/m/b.js', 'var b=1;');
file_put_contents($tienda . '/themes/t/assets/cache/c.css', 'a{color:red}');
$igual('un fichero nuevo o uno de assets/cache no la cambian', $pasada() === $base && $pasada() === $base);
touch($tienda . '/modules/m/a.js', time() + 100);
$igual('la fecha sola no la cambia', $pasada() === $base && $pasada() === $base);
file_put_contents($tienda . '/modules/m/a.js', 'var a=22;');
$igual('con cambios se espera a una pasada tranquila', $pasada() === $base);
$otra = $pasada();
$igual('cambiar el contenido cambia la huella', $otra !== $base && preg_match('/^[0-9a-f]{16}$/', $otra) === 1);
rename($tienda . '/modules/m', $tienda . '/m-vieja');
mkdir($tienda . '/modules/m', 0700);
file_put_contents($tienda . '/modules/m/a.js', 'var a=333;');
$pasada();
$igual('un módulo sustituido entero también', $pasada() !== $otra);
for ($i = 1; $i <= 31; ++$i) {
    file_put_contents($tienda . '/modules/m/a.js', str_repeat('x', 100 + $i));
    $antes = $pasada();
    $despues = $pasada();
}
$igual('lo que cambia sin parar deja de renovar', $antes === $despues);
// Las listas de las carpetas se recuerdan: lo que entra después también se vigila.
$c = [];
$mira = static function (float $cuando) use (&$c, $tienda) {
    do {
        $h = rastrear($c, $tienda, $cuando, 1.0);
    } while ($c['pasada']);

    return $h;
};
mkdir($tienda . '/modules/m/lib.js', 0700);
file_put_contents($tienda . '/modules/m/lib.js/d.js', 'var d=1;');
file_put_contents($tienda . '/modules/m/x.php', '<?php');
foreach (['modules/m/lib.js', 'modules/m', 'modules', 'themes/t', 'themes'] as $d) {
    touch($tienda . '/' . $d, time() - 100);
}
rastrear($c, $tienda, 100.0, 0.0);
$c['coste'] = 100.0;
$a = $mira(100.0);
$igual('la primera pasada no deja una pausa larga', $c['siguiente'] === 105.0);
$igual('de una carpeta solo se recuerda lo que se sirve y sus subcarpetas',
    !in_array('x.php', $c['carpetas']['modules/m'][1], true) && $c['carpetas']['modules/m'][0] !== '');
file_put_contents($tienda . '/modules/m/lib.js/d.js', 'var d=22;');
$mira(200.0);
$b = $mira(300.0);
$igual('una carpeta llamada como un fichero también se recorre', $b !== $a);
file_put_contents($tienda . '/modules/m/nuevo.js', 'var n=1;');
$mira(400.0);
file_put_contents($tienda . '/modules/m/nuevo.js', 'var n=22;');
$mira(500.0);
$igual('lo que entra en una carpeta recordada se vigila', $mira(600.0) !== $b);
foreach (['modules/m/lib.js/d.js', 'modules/m/x.php', 'modules/m/nuevo.js'] as $f) {
    unlink($tienda . '/' . $f);
}
rmdir($tienda . '/modules/m/lib.js');
// En una tienda grande la pausa entre repasos es larga: «Limpiar caché» no la espera.
$s = [];
$repaso = static function (float $cuando, string $limpia) use (&$s, $tienda) {
    do {
        $h = rastrear($s, $tienda, $cuando, 1.0, $limpia);
    } while ($s['pasada']);

    return $h;
};
$antes = $repaso(5000.0, 'uno');
$s['siguiente'] = 9000.0;
file_put_contents($tienda . '/modules/m/a.js', 'var a=4444;');
$igual('sin limpiar se respeta la pausa', $repaso(5040.0, 'uno') === $antes && $s['fin'] === 5000.0);
$repaso(5040.0, 'dos');
$igual('al limpiar la caché se repasa ya', $s['fin'] === 5040.0 && $repaso(5043.0, 'dos') !== $antes);
rastrear($s, $tienda, 8000.0, 0.0, 'dos');
$s['coste'] = 100.0;
$repaso(8001.0, 'tres');
$igual('limpiar a mitad de repaso pide otro', $s['siguiente'] === 8031.0);
foreach (['modules/m/a.js', 'themes/t/assets/cache/c.css', 'm-vieja/a.js', 'm-vieja/b.js'] as $f) {
    @unlink($tienda . '/' . $f);
}
foreach (['modules/m', 'modules', 'm-vieja', 'themes/t/assets/cache', 'themes/t/assets', 'themes/t', 'themes', ''] as $d) {
    @rmdir($tienda . '/' . $d);
}
// «Limpiar caché» en la tienda (otro centinela) renueva las copias aunque ningún fichero haya cambiado.
$limpieza = '';
$sinLimpiar = selloFicheros('aaaa', 'uno', $limpieza);
$igual('sin huella de ficheros no hay sello', selloFicheros('', 'uno', $limpieza) === '');
$igual('el sello no cambia solo', preg_match('/^[0-9a-f]{16}$/', $sinLimpiar) === 1
    && selloFicheros('aaaa', 'uno', $limpieza) === $sinLimpiar);
$igual('con la carpeta vaciándose vale el anterior', selloFicheros('aaaa', '-', $limpieza) === $sinLimpiar
    && selloFicheros('aaaa', '!', $limpieza) === $sinLimpiar);
$igual('limpiar caché cambia el sello', selloFicheros('aaaa', 'dos', $limpieza) !== $sinLimpiar);
foreach (["selloFicheros(\$cfg['huella_ficheros'] ?? '', \$actual['centinela'], \$limpieza);",
    "\$cfg['huella_ficheros'] = rastrear(\$rastro, dirname(\$cfg['cache'], 3), \$ahora, 0.02, \$limpieza);",
    "'ficheros' => (string) (\$cfg['huella_ficheros'] ?? ''),"] as $trozo) {
    if (strpos($codigo, $trozo) === false) {
        echo "el vigilante no usa la huella de los ficheros: $trozo\n";
        ++$mal;
    }
}

if ($mal > 0) {
    exit(1);
}
echo 'vigilante: ' . count($casos) . " casos de la condición de apagado, el latido de la pausa y las vistas, todo bien\n";
