<?php

declare(strict_types=1);

// Pruebas de las reglas del borde de plantillas/cvd-prestashop.conf que deciden quién puede usar la copia compartida.
// Las expresiones se leen de la plantilla y se prueban con la misma biblioteca (PCRE). php pruebas-borde.php [PLANTILLA]
$origen = $argv[1] ?? __DIR__ . '/plantillas/cvd-prestashop.conf';
$conf = str_replace("\r\n", "\n", (string) file_get_contents($origen));
$mal = 0;

function falla(string $que): void
{
    global $mal;
    echo $que . "\n";
    ++$mal;
}

/** El interior del bloque cuya primera línea acaba en « $variable {». */
function bloque(string $conf, string $variable): string
{
    if (preg_match('/^(?:map|geo)[^\n]* ' . preg_quote($variable, '/') . ' \{\n(.*?)^\}/ms', $conf, $m)) {
        return $m[1];
    }
    falla("no encuentro el bloque de $variable");

    return '';
}

// 1. La copia compartida solo con todas las comprobaciones a favor, y solo en GET y HEAD.
if (!preg_match('/^map "([^"]*):\$request_method" \$cvd_@N@_cacheable \{\n(.*?)^\}/ms', $conf, $m)) {
    falla('no encuentro el mapa que decide si se puede cachear');
} else {
    preg_match_all('/\$cvd_@N@_([a-z]+)/', $m[1], $v);
    $esperadas = ['pagina', 'args', 'cookie', 'fuera', 'sinreal', 'xffajena', 'otro', 'sinidioma', 'xhr', 'json', 'robot'];
    if ($v[1] !== $esperadas) {
        falla('el mapa de lo que se cachea no mira lo que tiene que mirar: ' . implode(' ', $v[1]));
    }
    preg_match_all('/^\s*"(\d+):([A-Z]+)"\s+1;/m', $m[2], $k);
    if ($k[2] !== ['GET', 'HEAD'] || array_unique($k[1]) !== ['11' . str_repeat('0', count($esperadas) - 2)]) {
        falla('claves que se cachean: ' . implode(' ', $k[1]) . ' ' . implode(' ', $k[2]));
    }
    if (!preg_match('/^\s*default 0;/m', $m[2])) {
        falla('lo que no casa se tiene que ir a PrestaShop');
    }
}

// 2. Con geolocalización, X-Forwarded-For solo vale si empieza por la dirección que Nginx ha comprobado.
if (!preg_match('/^map "\$remote_addr\|\$http_x_forwarded_for" \$cvd_@N@_xffajena \{\n\s*default @FUERA@;\n(.*?)^\}/ms', $conf, $m)) {
    falla('no encuentro el mapa de X-Forwarded-For o lo que no casa no va fuera');
} else {
    preg_match_all('/^\s*"~(.*)"\s+0;/m', $m[1], $r);
    $casos = [
        ['192.0.2.7|', true],
        ['192.0.2.7|192.0.2.7', true],
        ['192.0.2.7|192.0.2.7, 198.51.100.1', true],
        ['192.0.2.7|192.0.2.7 ,198.51.100.1', true],
        ['2001:db8::1|2001:db8::1', true],
        ['192.0.2.7|198.51.100.9', false],
        ['192.0.2.7|198.51.100.9, 192.0.2.7', false],
        ['10.0.0.1|10.0.0.10', false],
        ['192.0.2.7|192.0.2.7x', false],
        ['192.0.2.7|192.0.2.7 198.51.100.1', false],
    ];
    foreach ($casos as [$valor, $vale]) {
        $casa = false;
        foreach ($r[1] as $regla) {
            $casa = $casa || preg_match('#' . $regla . '#', $valor) === 1;
        }
        if ($casa !== $vale) {
            falla("X-Forwarded-For «{$valor}»: " . ($casa ? 'se admite y no debería' : 'se rechaza y debería valer'));
        }
    }
}
if (!preg_match('/^\s*default 0;\n\s*"" @FUERA@;/m', bloque($conf, '$cvd_@N@_sinreal'))) {
    falla('con geolocalización, sin X-Real-IP no se puede dar la copia');
}

// 3. El país por el idioma del navegador: la expresión del borde saca lo mismo que la del núcleo de PrestaShop.
if (!preg_match('/^\s*"~(.*)" \$cvd_@N@_na;/m', bloque($conf, '$cvd_@N@_nav'), $m)) {
    falla('no encuentro la expresión del idioma del navegador');
} else {
    $borde = '#' . str_replace('@N@', 'prueba', $m[1]) . '#';
    $muestras = ['', '*', 'es', 'es-ES', 'es-ES,es;q=0.9', 'en-US,en;q=0.5', 'fr-FR,fr;q=0.8', 'zh-Hant-TW', 'ca-ES-valencia',
        'sr-Latn-RS', 'de,en-GB;q=0.7', 'pt-BR', 'es-419', 'x-klingon'];
    mt_srand(1);
    $letras = 'aesESfr-,;q=.0 9*_';
    for ($i = 0; $i < 3000; ++$i) {
        $s = '';
        for ($j = mt_rand(1, 14); $j > 0; --$j) {
            $s .= $letras[mt_rand(0, strlen($letras) - 1)];
        }
        $muestras[] = $s;
    }
    foreach ($muestras as $s) {
        $a = preg_match('/(?<=-)\w\w|\w\w(?!-)/', $s, $nucleo) ? $nucleo[0] : '';
        $b = preg_match($borde, $s, $mio) ? $mio['cvd_prueba_na'] : '';
        if ($a !== $b) {
            falla("idioma del navegador «{$s}»: PrestaShop saca «{$a}» y el borde «{$b}»");
            break;
        }
    }
}

// 4. Lo que el borde pide a PrestaShop para la copia de todos no lleva nada de quien la ha pedido primero, y una página
//    que pide no indexarse no se guarda.
if (!preg_match('/^\s*"~\*noindex" 1;/m', bloque($conf, '$cvd_@N@_noindex'))) {
    falla('falta reconocer noindex en X-Robots-Tag');
}
$desde = strpos($conf, 'listen @BORDE@');
if ($desde === false || !preg_match('/^    location \/ \{\n(.*?)^    \}/ms', substr($conf, $desde), $m)) {
    falla('no encuentro la ubicación de las páginas del borde');
} else {
    $lineas = array_map('trim', explode("\n", $m[1]));
    $tienen = [
        'proxy_set_header X-Real-IP $remote_addr;',
        'proxy_set_header X-Forwarded-For $remote_addr;',
        '@CABECERAS_COPIA@',
        'proxy_pass_request_body off;',
        'proxy_set_header Content-Length "";',
        // Ni las del visitante ni la página que guarde la caché propia de la tienda (ecom_redis la sirve sin esta).
        'proxy_set_header Cookie "ecom_no_cache=1";',
        'proxy_set_header Accept-Language "";',
        'proxy_set_header Referer "";',
        'proxy_set_header If-Modified-Since "";',
        'proxy_set_header If-None-Match "";',
        'proxy_no_cache $cvd_@N@_noindex $cvd_@N@_sinconfirmar $upstream_http_x_cvd_grupo@NO_GUARDAR@@NO_ROBOT@;',
        'proxy_set_header X-Cvd-Copia $cvd_@N@_derivada;',
        'proxy_intercept_errors on;',
        'proxy_hide_header X-Cvd-Pagina;',
    ];
    foreach ($tienen as $linea) {
        if (!in_array($linea, $lineas, true)) {
            falla("las páginas del borde no llevan «{$linea}»");
        }
    }
    if (!preg_match('/proxy_cache_key "[^"]*\$cvd_@N@_ver\|\$cvd_@N@_cubo/', $m[1])) {
        falla('la clave de la copia no lleva la versión de los datos y la del grupo');
    }
}

// 5. Fuera de las páginas, el visitante no puede pedir la confirmación; y lo que cae directo tras no confirmarse
//    tampoco, ni deja que una precarga llegue a PrestaShop.
if (substr_count($conf, 'proxy_set_header X-Cvd-Copia "";') !== 3) {
    falla('las dos ubicaciones de ficheros y la directa tienen que vaciar X-Cvd-Copia');
}
if (!preg_match('/^    location @cvd_@N@_directa \{\n(?:\s*#[^\n]*\n)*\s*if \(\$http_sec_purpose ~\* "prefetch"\) \{\n\s*return 503;/m', $conf)) {
    falla('una precarga que cae en las visitas directas tiene que rechazarse');
}

// 6. Robots, asistentes y quien pide texto o datos no reciben la copia hecha para un navegador.
foreach ([
    '$cvd_@N@_robot' => [
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Safari/537.36' => 0,
        'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1' => 0,
        'Mozilla/5.0 (Android 15; Mobile; rv:140.0) Gecko/140.0 Firefox/140.0' => 0,
        'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)' => 1,
        'Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko); compatible; ChatGPT-User/1.0; +https://openai.com/bot' => 1,
        'Claude-User/1.0' => 1,
        'Mozilla/5.0 (compatible; GPTBot/1.2)' => 1,
        'Mozilla/5.0 (compatible; PerplexityBot/1.0)' => 1,
        'meta-externalagent/1.1' => 1,
    ],
    '$cvd_@N@_json' => [
        'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' => 0,
        '*/*' => 0,
        'application/json, text/javascript, */*; q=0.01' => 1,
        'text/markdown, text/html;q=0.9' => 1,
    ],
] as $variable => $casos) {
    preg_match_all('/^\s*"~\*(.*)" 1;/m', bloque($conf, $variable), $r);
    foreach ($casos as $valor => $es) {
        $casa = 0;
        foreach ($r[1] as $regla) {
            $casa = preg_match('#' . $regla . '#i', (string) $valor) === 1 ? 1 : $casa;
        }
        if ($casa !== $es) {
            falla("{$variable} con «{$valor}»: sale {$casa} y tenía que salir {$es}");
        }
    }
}

// 7. Las cabeceras de depuración, solo para la propia máquina o con la clave interna.
$clave = str_repeat('0123456789abcdef', 4);
foreach ([
    '$cvd_@N@_local' => [
        '127.0.0.1|' => true, '::1|' => true, '127.0.0.1|127.0.0.1' => true, '::1|::1' => true,
        '192.0.2.7|' => false, '192.0.2.7|127.0.0.1' => false, '127.0.0.1|192.0.2.7' => false,
        '127.0.0.1|127.0.0.1, 192.0.2.7' => false, '127.0.0.10|' => false, '127x0.0.1|' => false,
    ],
    '$cvd_@N@_depura' => [
        "{$clave}|{$clave}" => true, "|{$clave}" => false, '|' => false, 'a|a' => false,
        substr($clave, 1) . "x|{$clave}" => false, "{$clave}x|{$clave}" => false,
    ],
] as $variable => $casos) {
    preg_match_all('/^\s*"~(.*)" 1;/m', bloque($conf, $variable), $r);
    foreach ($casos as $valor => $es) {
        $casa = false;
        foreach ($r[1] as $regla) {
            $casa = $casa || preg_match('#' . $regla . '#', (string) $valor) === 1;
        }
        if ($casa !== $es) {
            falla("{$variable} con «{$valor}»: " . ($casa ? 'enseña las cabeceras y no debería' : 'debería enseñarlas'));
        }
    }
}
if (!preg_match('/^\s*default "";/m', bloque($conf, '$cvd_@N@_local'))) {
    falla('quien no es de la máquina no puede ver las cabeceras');
}
foreach (['$cvd_@N@_h_cache', '$cvd_@N@_h_ver', '$cvd_@N@_h_directa'] as $variable) {
    if (!preg_match('/^\s*default "";/m', bloque($conf, $variable))) {
        falla("{$variable} tiene que salir vacía para los de fuera");
    }
}
preg_match_all('/^\s*add_header (X-Nginx-Cache|X-Cvd|X-Ps-Borde) (\S+)/m', $conf, $r, PREG_SET_ORDER);
if (count($r) !== 5) {
    falla('esperaba cinco cabeceras de depuración y hay ' . count($r));
}
foreach ($r as $c) {
    if (strpos($c[2], '$cvd_@N@_h_') !== 0) {
        falla("{$c[1]} se envía a cualquiera: {$c[2]}");
    }
}

if ($mal > 0) {
    exit(1);
}
echo "borde: lo que se cachea, X-Forwarded-For, el idioma del navegador, lo que se pide para la copia, los robots y las cabeceras de depuración, todo bien\n";
