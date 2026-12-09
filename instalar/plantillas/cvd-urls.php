<?php
/**
 * Lista del catálogo para el calentador de la caché cvd: todas las páginas públicas que se pueden guardar, en orden de
 * importancia. Primero las portadas, las categorías, las marcas y las páginas CMS de cada idioma; después las fichas del
 * idioma principal ordenadas por ventas; después las fichas de los demás idiomas.
 *
 * Una dirección por línea, sin dominio (/en/12-camiseta.html). La lista se escribe aparte y se cambia de golpe, así el
 * calentador nunca lee una a medias.
 *
 * Las fichas se escriben con el patrón de la clase Link, comprobado antes en 300 fichas al azar por idioma; si el
 * patrón no coincide (reglas de dirección propias), se saca cada una con Link: tarda más, pero sale igual.
 *
 * Entorno (lo pone cvd-urls-<n>.service):
 *   CVD_RAIZ     carpeta de la tienda
 *   CVD_HOST     dominio público
 *   CVD_PROTO    https o http
 *   CVD_SALIDA   fichero de la lista
 */
$raiz = rtrim((string) getenv('CVD_RAIZ'), '/');
$host = (string) getenv('CVD_HOST');
$https = getenv('CVD_PROTO') !== 'http';
$salida = (string) getenv('CVD_SALIDA');
if ($raiz === '' || !is_file($raiz . '/config/config.inc.php') || $host === '' || $salida === '') {
    fwrite(STDERR, "faltan CVD_RAIZ, CVD_HOST o CVD_SALIDA\n");
    exit(2);
}
$_SERVER['HTTP_HOST'] = $host;
$_SERVER['SERVER_NAME'] = $host;
$_SERVER['HTTPS'] = $https ? 'on' : 'off';
$_SERVER['SERVER_PORT'] = $https ? '443' : '80';
$_SERVER['REQUEST_URI'] = '/';
$_SERVER['REQUEST_METHOD'] = 'GET';
$_SERVER['REMOTE_ADDR'] = '127.0.0.1';
chdir($raiz);
require $raiz . '/config/config.inc.php';

$t0 = microtime(true);
$db = Db::getInstance();
$P = _DB_PREFIX_;
$contexto = Context::getContext();
$link = $contexto->link;
$idShop = (int) $contexto->shop->id;
$principal = (int) Configuration::get('PS_LANG_DEFAULT');
$idiomas = Language::getLanguages(true, $idShop);
usort($idiomas, function ($a, $b) use ($principal) {
    return ((int) $b['id_lang'] === $principal) <=> ((int) $a['id_lang'] === $principal);
});

$temporal = $salida . '.tmp';
$f = fopen($temporal, 'w');
if ($f === false) {
    fwrite(STDERR, "no se puede escribir $temporal\n");
    exit(2);
}
$vistas = [];
$cuenta = [];
$escribir = function ($tipo, $url) use ($f, &$vistas, &$cuenta) {
    $partes = parse_url((string) $url);
    if (!isset($partes['path'])) {
        return;
    }
    $ruta = $partes['path'] . (isset($partes['query']) ? '?' . $partes['query'] : '');
    if (isset($vistas[$ruta])) {
        return;
    }
    $vistas[$ruta] = true;
    fwrite($f, $ruta . "\n");
    $cuenta[$tipo] = ($cuenta[$tipo] ?? 0) + 1;
};

$categorias = array_map('intval', array_column($db->executeS(
    "SELECT c.id_category FROM {$P}category c
       JOIN {$P}category_shop cs ON cs.id_category = c.id_category AND cs.id_shop = $idShop
      WHERE c.level_depth >= 2 AND c.active = 1
      ORDER BY c.level_depth, cs.position, c.id_category"
) ?: [], 'id_category'));
$marcas = array_map('intval', array_column($db->executeS(
    "SELECT m.id_manufacturer FROM {$P}manufacturer m
       JOIN {$P}manufacturer_shop ms ON ms.id_manufacturer = m.id_manufacturer AND ms.id_shop = $idShop
      WHERE m.active = 1 ORDER BY m.id_manufacturer"
) ?: [], 'id_manufacturer'));
$cms = array_map('intval', array_column($db->executeS(
    "SELECT c.id_cms FROM {$P}cms c
       JOIN {$P}cms_shop s ON s.id_cms = c.id_cms AND s.id_shop = $idShop
      WHERE c.active = 1 ORDER BY c.position, c.id_cms"
) ?: [], 'id_cms'));

// Las páginas 2 a 5 de cada categoría: sin ellas, quien pasa de página espera a que la tienda la monte entera. Se
// cuentan solo los productos asignados a la categoría, así que nunca sale una página que no exista.
$porPagina = max(1, (int) Configuration::get('PS_PRODUCTS_PER_PAGE'));
$paginas = [];
foreach ($db->executeS(
    "SELECT cp.id_category, COUNT(*) AS n FROM {$P}category_product cp
       JOIN {$P}product_shop p ON p.id_product = cp.id_product AND p.id_shop = $idShop
      WHERE p.active = 1 AND p.visibility IN ('both', 'catalog')
      GROUP BY cp.id_category"
) ?: [] as $fila) {
    $paginas[(int) $fila['id_category']] = min(5, (int) ceil($fila['n'] / $porPagina));
}

foreach ($idiomas as $l) {
    $id = (int) $l['id_lang'];
    $escribir('portada', $link->getPageLink('index', null, $id, null, false, $idShop));
    $segundas = [];
    foreach ($categorias as $c) {
        $url = $link->getCategoryLink($c, null, $id, null, $idShop);
        $escribir('categoria', $url);
        for ($n = 2; $n <= ($paginas[$c] ?? 1); ++$n) {
            $segundas[$n][] = $url . (strpos($url, '?') === false ? '?' : '&') . 'page=' . $n;
        }
    }
    ksort($segundas);
    foreach ($segundas as $grupo) {
        foreach ($grupo as $url) {
            $escribir('paginacion', $url);
        }
    }
    foreach ($marcas as $m) {
        $escribir('marca', $link->getManufacturerLink($m, null, $id, $idShop));
    }
    foreach ($cms as $c) {
        $escribir('cms', $link->getCMSLink($c, null, null, $id, $idShop));
    }
}

foreach ($idiomas as $l) {
    $id = (int) $l['id_lang'];
    $iso = $l['iso_code'];
    $filas = $db->executeS(
        "SELECT p.id_product, pl.link_rewrite
           FROM {$P}product_shop p
           JOIN {$P}product_lang pl ON pl.id_product = p.id_product AND pl.id_lang = $id AND pl.id_shop = $idShop
           LEFT JOIN {$P}product_sale v ON v.id_product = p.id_product
          WHERE p.id_shop = $idShop AND p.active = 1 AND p.visibility IN ('both', 'catalog', 'search')
            AND p.id_product > 0
          ORDER BY COALESCE(v.quantity, 0) DESC, p.id_product"
    ) ?: [];
    if ($filas === []) {
        continue;
    }
    // Patrón sacado de una ficha con Link y comprobado contra Link en 300 al azar.
    $prefijo = null;
    $modelo = $filas[(int) (count($filas) / 2)];
    $url = $link->getProductLink((int) $modelo['id_product'], null, null, null, $id, $idShop);
    $trozo = $modelo['id_product'] . '-' . $modelo['link_rewrite'] . '.html';
    if (substr_count($url, $trozo) === 1 && substr($url, -strlen($trozo)) === $trozo) {
        $prefijo = substr($url, 0, -strlen($trozo));
        mt_srand(11 + $id);
        for ($i = 0; $i < 300; ++$i) {
            $p = $filas[mt_rand(0, count($filas) - 1)];
            if ($link->getProductLink((int) $p['id_product'], null, null, null, $id, $idShop)
                !== $prefijo . $p['id_product'] . '-' . $p['link_rewrite'] . '.html') {
                $prefijo = null;
                break;
            }
        }
    }
    if ($prefijo === null) {
        fwrite(STDERR, "fichas en $iso: las direcciones no siguen el patrón id-nombre.html, se sacan una a una con Link\n");
    }
    foreach ($filas as $p) {
        // Una ficha rota en la base no puede dejar al calentador sin lista.
        try {
            $escribir('ficha', $prefijo !== null
                ? $prefijo . $p['id_product'] . '-' . $p['link_rewrite'] . '.html'
                : $link->getProductLink((int) $p['id_product'], null, null, null, $id, $idShop));
        } catch (Exception $e) {
            fwrite(STDERR, "ficha {$p['id_product']} en $iso: {$e->getMessage()}\n");
        }
    }
}
fclose($f);
if (!rename($temporal, $salida)) {
    fwrite(STDERR, "no se puede dejar la lista en $salida\n");
    exit(2);
}
@chmod($salida, 0644);
printf("%d direcciones en %.1f s: %s\n", count($vistas), microtime(true) - $t0, json_encode($cuenta));
