<?php

declare(strict_types=1);

// Direcciones propias de la tienda (PS_ROUTE_*): la conversión de las reglas (plantillas/rutas.php) y la red de la marca
// (plantillas/cvd-marca.php), que solo deja guardar lo que pinta una página pública.
//   php pruebas_rutas.php                 conversión y marca
//   php pruebas_rutas.php mapas FICHERO   los mapas de un borde ya rellenado con direcciones propias («si» o «no»)
require __DIR__ . '/plantillas/rutas.php';

$mal = 0;

function falla(string $que): void
{
    global $mal;
    echo $que . "\n";
    ++$mal;
}

/** Lo que da un «map» de Nginx del borde para una entrada: primero los textos exactos y después las expresiones. */
function mapa(string $conf, string $variable, string $entrada): string
{
    if (!preg_match('/^map [^\n]* ' . preg_quote($variable, '/') . ' \{\n(.*?)^\}/ms', $conf, $m)) {
        falla("no encuentro el mapa de {$variable}");

        return '?';
    }
    preg_match_all('/^\s*(default|"[^"]*")\s+("[^"]*"|\S+?);/m', $m[1], $lineas, PREG_SET_ORDER);
    $defecto = '';
    $expresiones = [];
    foreach ($lineas as $l) {
        $valor = trim($l[2], '"');
        if ($l[1] === 'default') {
            $defecto = $valor;
            continue;
        }
        $clave = substr($l[1], 1, -1);
        if (strncmp($clave, '~', 1) === 0) {
            $expresiones[] = [$clave, $valor];
        } elseif ($clave === $entrada) {
            return $valor;
        }
    }
    foreach ($expresiones as [$clave, $valor]) {
        $sinMayusculas = strncmp($clave, '~*', 2) === 0;
        $expresion = "\x01" . substr($clave, $sinMayusculas ? 2 : 1) . "\x01" . ($sinMayusculas ? 'i' : '');
        if (preg_match($expresion, $entrada) === 1) {
            return $valor;
        }
    }

    return $defecto;
}

if (($argv[1] ?? '') === 'mapas') {
    $conf = str_replace("\r\n", "\n", (string) file_get_contents($argv[2]));
    $propias = ($argv[3] ?? 'si') !== 'no';
    // Con las direcciones cambiadas por código no se sabe la forma que tienen: se intenta cualquiera sin puntos.
    $todas = ($argv[3] ?? 'si') === 'todas';
    // Dirección => [se intenta guardar, hace falta que PrestaShop la confirme]
    $casos = [
        '/' => [true, false],
        '/es/' => [true, false],
        '/aguarras-limon-1-l.html' => [$propias, $propias],
        '/en/aguarras-limon-1-l.html' => [$propias, $propias],
        '/es/limpieza/' => [$propias, $propias],
        '/content/envios' => [$propias, $propias],
        '/supplier/3-acme' => [$propias, $propias],
        '/carrito' => [false, false],
        '/es/recuperar-contraseña' => [false, false],
        '/mi-cuenta/' => [false, false],
        '/blog/entrada.html' => [false, false],
        '/themes/panda/' => [false, false],
        '/module/ps_emailsubscription/subscription' => [false, false],
        '/es/module/' => [false, false],
        '/upload/' => [false, false],
        '/index.php' => [false, false],
        '/una/dos/tres' => [$todas, $todas],
    ];
    foreach ($casos as $uri => [$guardar, $confirmar]) {
        $uri = (string) $uri;
        $ruta = mapa($conf, '$cvd_prueba_ruta', $uri);
        $privada = mapa($conf, '$cvd_prueba_privada', $uri);
        $derivada = mapa($conf, '$cvd_prueba_derivada', $ruta . $privada . $uri);
        $pagina = mapa($conf, '$cvd_prueba_pagina', $ruta . $derivada);
        if (($pagina === '1') !== $guardar) {
            falla("{$uri}: " . ($guardar ? 'tenía que intentarse guardar' : 'no se puede intentar guardar'));
        }
        if (($derivada === '1') !== $confirmar) {
            falla("{$uri}: " . ($confirmar ? 'tiene que pedir confirmación' : 'no lleva confirmación'));
        }
    }
    foreach ([['1', '', '1'], ['1', 'otra', '1'], ['1', 'publica', '0'], ['', '', '0']] as [$derivada, $contesta, $es]) {
        $sale = mapa($conf, '$cvd_prueba_sinconfirmar', $derivada . ':' . $contesta);
        if ($sale !== $es) {
            falla("derivada «{$derivada}» y X-Cvd-Pagina «{$contesta}»: sin confirmar sale {$sale} y tenía que salir {$es}");
        }
    }
    exit($mal > 0 ? 1 : 0);
}

// 1. Cada regla de PrestaShop vale para sus direcciones y no para las demás.
$reglas = [
    '{rewrite}.html' => [['/aguarras-limon-1-l.html'], ['/aguarras', '/a/b.html', '/']],
    '{rewrite}/' => [['/limpieza/'], ['/limpieza', '/a/b/', '/']],
    'content/{rewrite}' => [['/content/envios'], ['/content/', '/contenido/envios', '/content/a/b']],
    'supplier/{id}-{rewrite}' => [['/supplier/3-acme'], ['/supplier/acme', '/3-acme']],
    '{category:/}{id}{-:id_product_attribute}-{rewrite}{-:ean13}.html' => [
        ['/1-camiseta.html', '/ropa/1-2-camiseta-8400000000000.html'],
        ['/camiseta.html', '/ropa/1-2-camiseta', '/a/b/1-x.html'],
    ],
    '{categories:/}{rewrite}.p' => [['/a/b/c/x.p', '/x.p'], ['/x.html']],
];
foreach ($reglas as $regla => [$valen, $noValen]) {
    $motivo = '';
    $expresion = cvd_ruta_expresion($regla, $motivo);
    if ($expresion === null) {
        falla("la regla «{$regla}» no se convierte: {$motivo}");
        continue;
    }
    foreach ($valen as $uri) {
        if (preg_match("\x01^/" . $expresion . "$\x01", $uri) !== 1) {
            falla("la regla «{$regla}» no reconoce {$uri}");
        }
    }
    foreach ($noValen as $uri) {
        if (preg_match("\x01^/" . $expresion . "$\x01", $uri) === 1) {
            falla("la regla «{$regla}» reconoce {$uri} y no debe");
        }
    }
}
foreach (['{category:/}', '{rewrite}/{loquesea}', 'a "b" {rewrite}', 'a\\{rewrite}'] as $regla) {
    $motivo = '';
    if (cvd_ruta_expresion($regla, $motivo) !== null || $motivo === '') {
        falla("la regla «{$regla}» no se puede convertir y se ha dado por buena");
    }
}
$salida = cvd_rutas_convertir(["M\tcarrito", "C\tblog"], 'es');
if ($salida !== []) {
    falla('sin direcciones propias no hay nada que excluir: ' . implode(' | ', $salida));
}
$salida = cvd_rutas_convertir(["R\tPS_ROUTE_module\tmodule/{module}", "R\tPS_ROUTE_product_rule\t{nada}"], 'es');
if (count($salida) !== 1 || strncmp($salida[0], "X\tPS_ROUTE_product_rule\t", 24) !== 0) {
    falla('solo se avisa de la regla de producto que no se entiende: ' . implode(' | ', $salida));
}
$salida = cvd_rutas_convertir(
    ["R\tPS_ROUTE_product_rule\t{rewrite}", "C\t.well-known", "C\tes", "C\tpt-br", "C\tup.load"],
    'es|pt-br'
);
$texto = implode("\n", $salida);
if (strpos($texto, 'well') !== false || preg_match('#^P\t\^/(es|pt\\\\-br)\(#m', $texto) || strpos($texto, 'up\\.load') === false) {
    falla('carpetas de la raíz: las ocultas y las que se llaman como un idioma no tapan nada, las demás sí: ' . $texto);
}

// Con las direcciones cambiadas por código (override de Dispatcher o Link): cualquier dirección amigable se intenta.
$salida = cvd_rutas_convertir(["G\t1", "M\tcarrito", "C\tblog"], 'es');
$derivadas = [];
$privadas = [];
foreach ($salida as $linea) {
    [$tipo, $expresion] = explode("\t", $linea);
    if ($tipo === 'D') {
        $derivadas[] = $expresion;
    } else {
        $privadas[] = $expresion;
    }
}
$casa = static function (array $expresiones, string $uri): bool {
    foreach ($expresiones as $e) {
        if (preg_match("\x01" . $e . "\x01", $uri) === 1) {
            return true;
        }
    }

    return false;
};
foreach (['/aguarras-limon-1-l.html', '/ácidos-técnicos/', '/content/política-de-cookies', '/es/trabajos/3-pintar'] as $uri) {
    if (!$casa($derivadas, $uri) || $casa($privadas, $uri)) {
        falla("direcciones cambiadas por código: {$uri} no se intenta guardar");
    }
}
foreach (['/', '/llms.txt', '/otro.php', '/.well-known/x', '/img/p/1.jpg'] as $uri) {
    if ($casa($derivadas, $uri)) {
        falla("direcciones cambiadas por código: {$uri} no se puede intentar guardar");
    }
}
foreach (['/carrito', '/es/carrito', '/blog/entrada.html', '/module/x/y'] as $uri) {
    if (!$casa($privadas, $uri)) {
        falla("direcciones cambiadas por código: {$uri} tiene que quedar fuera");
    }
}

// 2. La marca: con X-Cvd-Copia solo pasa como página la que pinta una pública; lo demás vuelve como 418.
$tmp = sys_get_temp_dir() . '/cvd-rutas-' . bin2hex(random_bytes(6));
mkdir($tmp);
$marca = str_replace(
    ["'@RAIZ@/'", '@RAIZ@', '@N@'],
    ["substr((string) \$_SERVER['SCRIPT_FILENAME'], 0, 1)", $tmp, 'prueba'],
    (string) file_get_contents(__DIR__ . '/plantillas/cvd-marca.php')
);
file_put_contents($tmp . '/marca.php', $marca);
file_put_contents($tmp . '/index.php', <<<'PHP'
<?php
if (isset($_GET['admin'])) {
    define('_PS_ADMIN_DIR_', __DIR__);
}
if (isset($_GET['c'])) {
    class Context
    {
        public $controller;
        public $cookie;
        public static function getContext()
        {
            $ctx = new self();
            $ctx->controller = new stdClass();
            if ($_GET['c'] !== '') {
                $ctx->controller->php_self = $_GET['c'];
            }
            return $ctx;
        }
    }
    class Configuration
    {
    }
}
http_response_code(isset($_GET['s']) ? (int) $_GET['s'] : 200);
echo 'cuerpo';
PHP
);
$hueco = stream_socket_server('tcp://127.0.0.1:0');
$puerto = (int) substr((string) strrchr((string) stream_socket_get_name($hueco, false), ':'), 1);
fclose($hueco);
$proceso = proc_open(
    [PHP_BINARY, '-n', '-d', 'auto_prepend_file=' . $tmp . '/marca.php', '-S', '127.0.0.1:' . $puerto, '-t', $tmp],
    [0 => ['pipe', 'r'], 1 => ['file', $tmp . '/log', 'a'], 2 => ['file', $tmp . '/log', 'a']],
    $tubos
);
fclose($tubos[0]);
try {
    $listo = false;
    for ($i = 0; $i < 100 && !$listo; ++$i) {
        $s = @fsockopen('127.0.0.1', $puerto, $n, $e, 0.2);
        if ($s) {
            fclose($s);
            $listo = true;
        } else {
            usleep(100000);
        }
    }
    if (!$listo) {
        falla('el servidor de la prueba de la marca no arranca');
    }
    // [consulta, con X-Cvd-Copia, estado, con X-Cvd-Pagina]
    $casos = [
        ['c=product', true, 200, true],
        ['c=index', true, 200, true],
        ['c=category', true, 200, true],
        ['c=cms', true, 200, true],
        ['c=manufacturer', true, 200, true],
        ['c=supplier', true, 200, true],
        ['c=cart', true, 418, false],
        ['c=my-account', true, 418, false],
        ['c=', true, 418, false],
        ['x=sin-prestashop', true, 418, false],
        ['c=product&admin=1', true, 418, false],
        ['c=cart&s=302', true, 418, false],
        ['c=product&s=301', true, 301, false],
        ['c=product&s=404', true, 404, false],
        ['c=cart&s=500', true, 500, false],
        ['c=cart', false, 200, false],
        ['c=product', false, 200, false],
    ];
    foreach ($listo ? $casos : [] as [$consulta, $copia, $estado, $pagina]) {
        $http_response_header = [];
        @file_get_contents('http://127.0.0.1:' . $puerto . '/index.php?' . $consulta, false, stream_context_create([
            'http' => ['ignore_errors' => true, 'follow_location' => 0, 'timeout' => 5,
                'header' => $copia ? "X-Cvd-Copia: 1\r\n" : ''],
        ]));
        $sale = preg_match('#^HTTP/\S+ (\d+)#', $http_response_header[0] ?? '', $m) ? (int) $m[1] : 0;
        $lleva = (bool) preg_grep('/^X-Cvd-Pagina: publica$/i', $http_response_header);
        if ($sale !== $estado || $lleva !== $pagina) {
            falla("marca con «{$consulta}»" . ($copia ? ' pidiendo copia' : '') . ": estado {$sale} (tenía que ser {$estado})"
                . ($lleva !== $pagina ? ($pagina ? ', sin confirmar la página' : ', confirma lo que no es una página') : ''));
        }
    }
} finally {
    proc_terminate($proceso);
    proc_close($proceso);
    foreach (glob($tmp . '/*') as $f) {
        @unlink($f);
    }
    @rmdir($tmp);
}

if ($mal > 0) {
    exit(1);
}
echo "direcciones propias: las reglas se convierten bien y la marca solo deja guardar las páginas públicas\n";
