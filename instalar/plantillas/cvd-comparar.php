<?php
/**
 * Compara dos páginas sin lo que cambia en cada petición (testigos, nonces, marcas de tiempo).
 * Uso: php cvd-comparar.php BASE BASE_OTRA_VEZ OTRA
 * Escribe «igual», «distinta» o «inestable» (la base ya cambia sola entre dos peticiones y no sirve para comparar).
 */
function cvd_normalizar($h)
{
    $h = preg_replace('/<!--.*?-->/s', '', (string) $h);
    // Los módulos de analítica meten su JSON en atob('…'): se compara por dentro, con las mismas reglas.
    $h = preg_replace_callback('/\batob\(\'([A-Za-z0-9+\/=]{40,})\'\)/', function ($m) {
        $dentro = base64_decode($m[1], true);

        return $dentro === false ? $m[0] : "atob('" . cvd_normalizar($dentro) . "')";
    }, $h);
    // El identificador de cada evento de analítica y el rompecachés numérico de guiones y hojas nacen en cada petición.
    $h = preg_replace('/("event_?id"\s*:\s*")[^"]*"/i', '$1ID"', $h);
    $h = preg_replace('/\.(js|css)\?\d+(?=["\'])/', '.$1?N', $h);
    $h = preg_replace('/\b(nonce|data-nonce)=("|\')[^"\']*\2/i', '$1=""', $h);
    $h = preg_replace('/\bvalue="[A-Za-z0-9+\/=_-]{20,}"/', 'value="V"', $h);
    // El menú (ps_mainmenu) y los filtros (ps_facetedsearch) de PrestaShop se numeran al azar en cada petición.
    $h = preg_replace('/\b(top_sub_menu_|facet_input_|facet_label_|facet_|slider-range_)\d+/', '$1N', $h);
    $h = preg_replace('/\bdata-slider-id="\d+"/', 'data-slider-id="N"', $h);
    $h = preg_replace('/[0-9a-f]{10,}/i', 'H', $h);
    $h = preg_replace('/\d{9,}/', 'N', $h);
    $h = preg_replace('/\b\d{1,2}:\d{2}:\d{2}\b/', 'T', $h);

    return trim(preg_replace('/\s+/', ' ', $h));
}

if ($argc !== 4) {
    fwrite(STDERR, "uso: php cvd-comparar.php BASE BASE_OTRA_VEZ OTRA\n");
    exit(2);
}
$a = cvd_normalizar(file_get_contents($argv[1]));
if ($a === '' || $a !== cvd_normalizar(file_get_contents($argv[2]))) {
    echo "inestable\n";
    exit(0);
}
echo $a === cvd_normalizar(file_get_contents($argv[3])) ? "igual\n" : "distinta\n";
