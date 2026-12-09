<?php
/**
 * Convierte las rutas propias de PrestaShop (PS_ROUTE_*) en las expresiones que usa el borde de cvd.
 *
 * Uso: php rutas.php "es|en" < datos
 *
 * Entrada, una por línea y con los campos separados por un tabulador:
 *   R  PS_ROUTE_xxx_rule  regla    regla guardada en la configuración de la tienda
 *   M  dirección                   dirección amigable de una página que no se guarda (carrito, cuenta, contacto…)
 *   C  carpeta                     carpeta real en la raíz de la tienda
 *   G  1                           la tienda cambia sus direcciones por código (override de Dispatcher o Link)
 *
 * Salida:
 *   D  expresión                   páginas que se pueden guardar si PrestaShop confirma que las pinta una página pública
 *   P  expresión                   direcciones que no se intentan guardar (solo si hay alguna D)
 *   X  PS_ROUTE_xxx_rule  motivo   regla que no se puede convertir: sus páginas van directas
 */

/**
 * @param string $regla  la ruta tal como la guarda PrestaShop
 * @param string $motivo por qué no se puede convertir
 *
 * @return string|null la expresión, sin la barra inicial ni anclas
 */
function cvd_ruta_expresion($regla, &$motivo)
{
    // Lo que admite cada palabra de una ruta, sin pasar de un segmento salvo «categories». Un nombre de PrestaShop no
    // lleva puntos.
    static $clases = array(
        'id' => '[0-9]+',
        'id_product_attribute' => '[0-9]+',
        'rewrite' => '[^/.]+',
        'category' => '[^/.]+',
        'categories' => '[^.]+',
        'price' => '[0-9.,]+',
        'ean13' => '[^/.-]*',
        'reference' => '[^/.]*',
        'meta_keywords' => '[^/.]*',
        'meta_title' => '[^/.]*',
        'manufacturer' => '[^/.]*',
        'supplier' => '[^/.]*',
        'tags' => '[^/.]*',
    );
    $motivo = '';
    if (preg_match('/["\\\\\s\x00-\x1f\x7f]/', $regla)) {
        $motivo = 'lleva comillas, barras invertidas o espacios';

        return null;
    }
    $regla = ltrim($regla, '/');
    preg_match_all(
        '/\{(?:([^{}]*):)?(' . implode('|', array_keys($clases)) . ')(?::([^{}]*))?\}/',
        $regla,
        $palabras,
        PREG_SET_ORDER | PREG_OFFSET_CAPTURE
    );
    $expresion = '';
    $sueltos = '';
    $pos = 0;
    foreach ($palabras as $p) {
        $texto = (string) substr($regla, $pos, $p[0][1] - $pos);
        $sueltos .= $texto;
        $antes = isset($p[1]) && $p[1][1] >= 0 ? $p[1][0] : '';
        $despues = isset($p[3]) && $p[3][1] >= 0 ? $p[3][0] : '';
        $clase = '(?:' . $clases[$p[2][0]] . ')';
        if ($antes !== '' || $despues !== '') {
            // Como PrestaShop: con texto delante o detrás de la palabra, todo el grupo es optativo.
            $clase = '(?:' . preg_quote($antes) . $clase . preg_quote($despues) . ')?';
        }
        $expresion .= preg_quote($texto) . $clase;
        $pos = $p[0][1] + strlen($p[0][0]);
    }
    $texto = (string) substr($regla, $pos);
    $sueltos .= $texto;
    $expresion .= preg_quote($texto);
    if (strpbrk($sueltos, '{}') !== false) {
        $motivo = 'usa una palabra que no conozco';

        return null;
    }
    $vale = @preg_match("\x01^/" . $expresion . "$\x01u", '/');
    if ($vale === false) {
        $motivo = 'no sale una expresión válida';

        return null;
    }
    if ($vale === 1) {
        $motivo = 'vale también para la portada';

        return null;
    }

    return $expresion;
}

/**
 * @param string[] $lineas  la entrada
 * @param string   $idiomas los códigos de idioma activos, separados por «|»
 *
 * @return string[] la salida
 */
function cvd_rutas_convertir(array $lineas, $idiomas)
{
    $lang = $idiomas === '' ? '' : '(?:(?:' . $idiomas . ')/)?';
    $isos = $idiomas === '' ? array() : explode('|', $idiomas);
    $derivadas = array();
    $privadas = array();
    $fallos = array();
    foreach ($lineas as $linea) {
        $campos = explode("\t", rtrim($linea, "\r\n"));
        if ($campos[0] === 'R' && count($campos) >= 3) {
            if (!preg_match('/^PS_ROUTE_(product|category|supplier|manufacturer|cms|cms_category)_rule$/', $campos[1])) {
                continue;
            }
            $regla = implode("\t", array_slice($campos, 2));
            if ($regla === '') {
                continue;
            }
            $motivo = '';
            $expresion = cvd_ruta_expresion($regla, $motivo);
            if ($expresion === null) {
                $fallos[$campos[1] . "\t" . $motivo] = true;
            } else {
                $derivadas['^/' . $lang . $expresion . '$'] = true;
            }
            continue;
        }
        if ($campos[0] === 'G') {
            // No se sabe la forma que tienen: cualquiera sin puntos, o acabada en .html, y la marca decide cuáles son
            // páginas. Las que no lo son llegan dos veces a PrestaShop.
            $derivadas['^/[^.]+(?:\.html)?$'] = true;
            continue;
        }
        if (count($campos) !== 2 || preg_match('/["\\\\\x00-\x1f\x7f]/', $campos[1])) {
            continue;
        }
        if ($campos[0] === 'M') {
            $direccion = trim($campos[1], '/');
            if ($direccion !== '') {
                $privadas['^/' . $lang . preg_quote($direccion) . '/?$'] = true;
            }
        } elseif ($campos[0] === 'C') {
            $carpeta = $campos[1];
            // Una carpeta llamada como un idioma taparía todas las páginas de ese idioma.
            if ($carpeta !== '' && $carpeta[0] !== '.' && !in_array($carpeta, $isos, true)) {
                $privadas['^/' . preg_quote($carpeta) . '(?:/|$)'] = true;
            }
        }
    }
    $salida = array();
    if ($derivadas) {
        foreach (array_keys($derivadas) as $d) {
            $salida[] = "D\t" . $d;
        }
        // Módulos, descargas y servicio web: nunca son una página de la tienda.
        $salida[] = "P\t^/" . $lang . '(?:module|upload|api|webservice)(?:/|$)';
        foreach (array_keys($privadas) as $p) {
            $salida[] = "P\t" . $p;
        }
    }
    foreach (array_keys($fallos) as $f) {
        $salida[] = "X\t" . $f;
    }

    return $salida;
}

if (PHP_SAPI === 'cli' && isset($argv[0]) && realpath($argv[0]) === __FILE__) {
    $idiomas = isset($argv[1]) ? $argv[1] : '';
    if (!preg_match('/^([a-z]{2,3}(-[a-z]{2,4})?(\|[a-z]{2,3}(-[a-z]{2,4})?)*)?$/', $idiomas)) {
        fwrite(STDERR, "rutas.php: lista de idiomas no válida\n");
        exit(2);
    }
    $lineas = array();
    while (($linea = fgets(STDIN)) !== false) {
        $lineas[] = $linea;
    }
    foreach (cvd_rutas_convertir($lineas, $idiomas) as $linea) {
        echo $linea, "\n";
    }
}
