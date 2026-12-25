<?php
/**
 * Pruebas de la marca de visitantes de cvd (plantillas/cvd-marca.php) sin PrestaShop: un contexto de pega y la función
 * que decide la cookie cvd_p. La lanza pruebas.sh con la marca ya rellenada: php pruebas-marca.php FICHERO
 */
if ($argc < 2 || !is_file($argv[1])) {
    fwrite(STDERR, "uso: php pruebas-marca.php marca.php\n");
    exit(2);
}
// Fuera de una petición web de la tienda la marca no hace nada: así se carga solo la función.
require $argv[1];

$mal = 0;
function comprobar($nombre, $obtenido, $esperado)
{
    global $mal;
    if ($obtenido === $esperado) {
        echo "ok     marca: $nombre\n";
    } else {
        echo 'FALLA  marca: ' . $nombre . ': esperaba ' . var_export($esperado, true) . ' y sale ' . var_export($obtenido, true) . "\n";
        ++$mal;
    }
}

$nombre = 'PrestaShop-0123456789abcdef0123456789abcdef';
$conf = function ($clave) {
    return ['PS_CURRENCY_DEFAULT' => '1', 'PS_LANG_DEFAULT' => '1', 'PS_COUNTRY_DEFAULT' => '6',
        'PS_GROUP_FEATURE_ACTIVE' => '1', 'PS_UNIDENTIFIED_GROUP' => '1'][$clave] ?? null;
};
$sinLineas = function ($carro) {
    return false;
};
$conLineas = function ($carro) {
    return $carro === 7;
};
$contexto = function (array $cookie = [], $cliente = 0, $moneda = 1, $idioma = 1, $pais = 6) {
    return (object) [
        'cookie' => (object) $cookie,
        'customer' => (object) ['id' => $cliente],
        'country' => (object) ['id' => $pais],
        'currency' => (object) ['id' => $moneda],
        'language' => (object) ['id' => $idioma],
        'cart' => (object) ['id' => 0],
    ];
};
$sale = ['Set-Cookie: ' . $nombre . '=abc; expires=Thu, 01 Jan 2099 00:00:00 GMT; path=/'];
$huella = substr(md5('abc'), 0, 16);
// La cookie de PrestaShop: «_modified» dice si lo que tiene en memoria aún no ha salido hacia el navegador.
class CvdCookieDePega
{
    protected $_modified;
    public $id_currency;
    public $id_cart = 0;

    public function __construct($moneda, $modificada)
    {
        $this->id_currency = $moneda;
        $this->_modified = $modificada;
    }
}

comprobar('sin cookie de PrestaShop no se pone nada', cvd_marca_visitante($contexto(), $nombre, [], 'otra=1', $sinLineas, $conf), null);
comprobar('cookie borrada', cvd_marca_visitante($contexto(), $nombre, ['Set-Cookie: ' . $nombre . '=deleted; path=/'], '', $sinLineas, $conf), null);
comprobar('anónimo en el idioma de la tienda', cvd_marca_visitante($contexto(), $nombre, $sale, '', $sinLineas, $conf), $huella . 'd');
comprobar('anónimo en otro idioma', cvd_marca_visitante($contexto([], 0, 1, 2), $nombre, $sale, '', $sinLineas, $conf), $huella . 'o');
comprobar('la cookie que llega cuenta si no sale otra', cvd_marca_visitante($contexto(), $nombre, [], 'a=1; ' . $nombre . '=abc; b=2', $sinLineas, $conf), $huella . 'd');
comprobar('cliente identificado', cvd_marca_visitante($contexto([], 5), $nombre, $sale, '', $sinLineas, $conf), '1');
comprobar('cliente en la cookie', cvd_marca_visitante($contexto(['id_customer' => 5]), $nombre, $sale, '', $sinLineas, $conf), '1');
comprobar('pedido de invitado', cvd_marca_visitante($contexto(['id_guest_order' => 3]), $nombre, $sale, '', $sinLineas, $conf), '1');
comprobar('otra moneda', cvd_marca_visitante($contexto([], 0, 2), $nombre, $sale, '', $sinLineas, $conf), '1');
comprobar('otra moneda en la cookie', cvd_marca_visitante($contexto(['id_currency' => 2]), $nombre, $sale, '', $sinLineas, $conf), '1');
comprobar('otro país (detectado o elegido)', cvd_marca_visitante($contexto([], 0, 1, 1, 8), $nombre, $sale, '', $sinLineas, $conf), '1');
comprobar('carrito con productos', cvd_marca_visitante($contexto(['id_cart' => 7]), $nombre, $sale, '', $conLineas, $conf), '1');
comprobar('carrito vacío', cvd_marca_visitante($contexto(['id_cart' => 8]), $nombre, $sale, '', $conLineas, $conf), $huella . 'd');
// El país del navegador: PrestaShop deja de mirarlo cuando su cookie lleva moneda.
$conMoneda = function ($moneda, $modificada, $idioma = 1, $pais = 6) use ($contexto, $nombre, $sale, $sinLineas, $conf) {
    $ctx = $contexto([], 0, 1, $idioma, $pais);
    $ctx->cookie = new CvdCookieDePega($moneda, $modificada);

    return cvd_marca_visitante($ctx, $nombre, $sale, '', $sinLineas, $conf);
};
comprobar('con moneda en la cookie enviada, el país está decidido', $conMoneda(1, false), $huella . 'dp');
comprobar('también en otro idioma', $conMoneda(1, false, 2), $huella . 'op');
comprobar('sin moneda aún puede elegirlo el navegador', $conMoneda(null, false), $huella . 'd');
comprobar('la moneda que aún no ha salido hacia el navegador no cuenta', $conMoneda(1, true), $huella . 'd');
comprobar('una cookie sin ese dato no cuenta', cvd_marca_visitante($contexto(['id_currency' => 1]), $nombre, $sale, '', $sinLineas, $conf), $huella . 'd');
comprobar('en la visita en que el navegador pone otro país va directo', $conMoneda(1, false, 1, 8), '1');
// El grupo de precios del visitante: un módulo puede cambiárselo a quien no tiene cuenta.
$conGrupo = function ($grupo) use ($contexto) {
    $ctx = $contexto();
    $ctx->customer->id_default_group = $grupo;

    return $ctx;
};
comprobar('en el grupo Visitante', cvd_marca_visitante($conGrupo(1), $nombre, $sale, '', $sinLineas, $conf), $huella . 'd');
comprobar('en otro grupo de precios', cvd_marca_visitante($conGrupo(4), $nombre, $sale, '', $sinLineas, $conf), '1');
$sinGrupos = function ($clave) use ($conf) {
    return $clave === 'PS_GROUP_FEATURE_ACTIVE' ? '0' : $conf($clave);
};
comprobar('con los grupos desactivados no se mira', cvd_marca_visitante($conGrupo(3), $nombre, $sale, '', $sinLineas, $sinGrupos), $huella . 'd');

// Con --carrito-compartido=si: solo el carrito que la tienda declare compartible sigue en la copia, marcado con «c».
$visto = null;
$vale = function ($carro, $moneda) use (&$visto) {
    $visto = [$carro, $moneda];

    return true;
};
$noVale = function ($carro, $moneda) {
    return false;
};
$conCarro = function ($ctx, $compartible, $lineas) use ($nombre, $sale, $conf) {
    return cvd_marca_visitante($ctx, $nombre, $sale, '', $lineas, $conf, $compartible);
};
comprobar('carrito compartible: marcado con «c»', $conCarro($contexto(['id_cart' => 7]), $vale, $conLineas), $huella . 'dc');
comprobar('se pregunta por ese carrito y esa moneda', $visto, [7, 1]);
comprobar('carrito compartible en otro idioma', $conCarro($contexto(['id_cart' => 7], 0, 1, 2), $vale, $conLineas), $huella . 'oc');
comprobar('carrito que la tienda no deja compartir', $conCarro($contexto(['id_cart' => 7]), $noVale, $conLineas), '1');
comprobar('compartible y sin líneas: sin «c»', $conCarro($contexto(['id_cart' => 8]), $vale, $conLineas), $huella . 'd');
comprobar('compartible pero identificado', $conCarro($contexto(['id_cart' => 7], 5), $vale, $conLineas), '1');
comprobar('compartible pero en otra moneda', $conCarro($contexto(['id_cart' => 7], 0, 2), $vale, $conLineas), '1');
comprobar('compartible pero de otro país', $conCarro($contexto(['id_cart' => 7], 0, 1, 1, 8), $vale, $conLineas), '1');
$ctx = $contexto();
$ctx->cookie = new CvdCookieDePega(1, false);
$ctx->cookie->id_cart = 7;
comprobar('compartible y con el país decidido: «p» y detrás «c»', $conCarro($ctx, $vale, $conLineas), $huella . 'dpc');

$galleta = 'Set-Cookie: cvd_c=1; Path=/; Max-Age=604800; SameSite=Lax';
$borrada = 'Set-Cookie: cvd_c=; Path=/; Max-Age=0; SameSite=Lax';
comprobar('cvd_c: con carrito se pone', cvd_cookie_carro($huella . 'dc', '', false), $galleta);
comprobar('cvd_c: por https lleva Secure', cvd_cookie_carro($huella . 'oc', '', true), $galleta . '; Secure');
comprobar('cvd_c: con el país decidido y con carrito se pone', cvd_cookie_carro($huella . 'dpc', '', false), $galleta);
comprobar('cvd_c: con el país decidido y sin carrito, no', cvd_cookie_carro($huella . 'dp', 'cvd_c=1', false), $borrada);
comprobar('cvd_c: sin carrito se borra la que llega', cvd_cookie_carro($huella . 'd', 'a=1; cvd_c=1', false), $borrada);
comprobar('cvd_c: al identificarse se borra', cvd_cookie_carro('1', 'cvd_c=1', true), $borrada . '; Secure');
comprobar('cvd_c: sin carrito y sin ella no se manda nada', cvd_cookie_carro($huella . 'd', 'xcvd_c=1', false), null);
comprobar('cvd_c: sin marca no se toca', cvd_cookie_carro(null, 'cvd_c=1', false), null);

$_SESSION['notifications'] = ['error' => ['x']];
comprobar('aviso pendiente', cvd_marca_visitante($contexto(), $nombre, $sale, '', $sinLineas, $conf), '1');
unset($_SESSION['notifications']);

// El primer «añadir» de quien viene de una copia: sin cookie, PrestaShop 1.7 no lo apunta y hay que repetirlo.
if (!class_exists('CartController', false)) {
    class CartController
    {
    }
}
$repetir = function (array $cambios = []) use ($nombre, $sale, $sinLineas) {
    $c = $cambios + [
        'controlador' => new CartController(),
        'servidor' => ['REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/carrito', 'HTTP_COOKIE' => 'otra=1'],
        'datos' => ['add' => '1', 'id_product' => '8'],
        'cabeceras' => $sale,
        'carro' => 0,
        'hayLineas' => $sinLineas,
    ];

    return cvd_repetir_compra($c['controlador'], $nombre, $c['servidor'], $c['datos'], $c['cabeceras'], $c['carro'], $c['hayLineas']);
};
$pide = function ($uri, $galletas = '', $metodo = 'POST') {
    return ['servidor' => ['REQUEST_METHOD' => $metodo, 'REQUEST_URI' => $uri, 'HTTP_COOKIE' => $galletas]];
};
comprobar('primer añadir sin cookie: se repite', $repetir(), '/carrito?cvd_r=1');
comprobar('se conservan los parámetros de la dirección', $repetir($pide('/es/carrito?x=2')), '/es/carrito?x=2&cvd_r=1');
comprobar('actualizar cantidad sin cookie: se repite', $repetir(['datos' => ['update' => '1']]), '/carrito?cvd_r=1');
comprobar('con la cookie ya puesta no se repite', $repetir($pide('/carrito', 'a=1; ' . $nombre . '=abc')), null);
comprobar('solo una vez', $repetir($pide('/carrito?cvd_r=1')), null);
comprobar('solo una vez, con más parámetros', $repetir($pide('/carrito?x=1&cvd_r=1&y=2')), null);
comprobar('sin cookie en la respuesta no se repite', $repetir(['cabeceras' => []]), null);
comprobar('cookie borrada en la respuesta', $repetir(['cabeceras' => ['Set-Cookie: ' . $nombre . '=deleted; path=/']]), null);
comprobar('ya añadido (PrestaShop 8 y 9): nunca dos veces', $repetir(['carro' => 7, 'hayLineas' => $conLineas]), null);
comprobar('carrito sin líneas: se repite', $repetir(['carro' => 8, 'hayLineas' => $conLineas]), '/carrito?cvd_r=1');
comprobar('un GET no se repite', $repetir($pide('/carrito?add=1', '', 'GET')), null);
comprobar('otra acción del carrito', $repetir(['datos' => ['delete' => '1']]), null);
comprobar('otro controlador', $repetir(['controlador' => new stdClass()]), null);
comprobar('nunca a otro sitio', $repetir($pide('//otro.test/carrito')), null);
comprobar('nunca a otro sitio con barra invertida', $repetir($pide('/\\otro.test')), null);

// El borde habla en claro con un origen que ya existía: PHP tiene que ver https cuando el visitante entra por https.
$enClaro = ['HTTP_X_FORWARDED_PROTO' => 'https', 'HTTP_HOST' => 'tienda.test', 'SERVER_PORT' => '80'];
$visto = cvd_servidor_seguro($enClaro);
comprobar('https en el borde: PHP ve https', [$visto['HTTPS'] ?? null, $visto['REQUEST_SCHEME'] ?? null, $visto['SERVER_PORT']], ['on', 'https', '443']);
$visto = cvd_servidor_seguro(['HTTP_X_FORWARDED_PROTO' => 'https', 'HTTP_HOST' => 'tienda.test:8443', 'SERVER_PORT' => '8443', 'HTTPS' => 'off']);
comprobar('un puerto escrito en la dirección se respeta', [$visto['HTTPS'], $visto['SERVER_PORT']], ['on', '8443']);
comprobar('http en el borde: nada cambia', cvd_servidor_seguro(['HTTP_X_FORWARDED_PROTO' => 'http', 'SERVER_PORT' => '80']), ['HTTP_X_FORWARDED_PROTO' => 'http', 'SERVER_PORT' => '80']);
comprobar('sin borde: nada cambia', cvd_servidor_seguro(['SERVER_PORT' => '80']), ['SERVER_PORT' => '80']);
// Y enchufada: en una petición web de la tienda se aplica antes de que PrestaShop lea nada.
comprobar('la marca la aplica al arrancar', preg_match('/\$_SERVER = cvd_servidor_seguro\(\$_SERVER\);.*?header_register_callback\(\$una\);\s*ob_start\(/s', file_get_contents($argv[1])), 1);

// La conexión cerrada como la deja DbPDO (propiedad borrada): se vuelve a abrir antes de consultar, sin ningún aviso.
class CvdBdDePega
{
    protected $link = true;
    public $veces = 0;

    public function disconnect()
    {
        unset($this->link);
    }

    public function connect()
    {
        $this->link = true;
        ++$this->veces;
    }

    public function getValue($consulta, $cache)
    {
        return $this->link ? '7' : false;
    }
}
$avisos = 0;
set_error_handler(function () use (&$avisos) {
    ++$avisos;

    return true;
});
$bd = new CvdBdDePega();
comprobar('conexión abierta: no se reconecta', [cvd_hay_filas($bd, 'x'), $bd->veces], [true, 0]);
$bd->disconnect();
comprobar('conexión cerrada: se abre y contesta', [cvd_hay_filas($bd, 'x'), $bd->veces], [true, 1]);
comprobar('conexión cerrada: ningún aviso de PHP', $avisos, 0);
restore_error_handler();

$deAdmin = 'Set-Cookie: cvd_a=1; Path=/; Max-Age=604800; SameSite=Lax; HttpOnly';
comprobar('cvd_a: en el back-office se pone', cvd_cookie_admin(true, '', false), $deAdmin);
comprobar('cvd_a: por https lleva Secure', cvd_cookie_admin(true, 'xcvd_a=1', true), $deAdmin . '; Secure');
comprobar('cvd_a: si ya la trae se renueva', cvd_cookie_admin(true, 'a=1; cvd_a=1', false), $deAdmin);
comprobar('cvd_a: en la tienda no se pone', cvd_cookie_admin(false, '', false), null);

// El monitor de grupos: solo cuenta quien no tiene cuenta, y apunta como mucho cada 10 minutos.
comprobar('grupo ajeno de un anónimo', cvd_grupo_ajeno($conGrupo(4), $conf), 4);
comprobar('el grupo Visitante no es ajeno', cvd_grupo_ajeno($conGrupo(1), $conf), 0);
$identificado = $conGrupo(4);
$identificado->customer->id = 5;
comprobar('al identificado no se le mira el grupo', cvd_grupo_ajeno($identificado, $conf), 0);
$apunte = tempnam(sys_get_temp_dir(), 'cvdg');
unlink($apunte);
// Un módulo que cambia el grupo en su propia dirección (un enlace de compra) no pinta ninguna copia.
cvd_anotar_grupo($apunte, 3, time(), 'PrestaShop-abc=1');
cvd_anotar_grupo($apunte, 3, time(), '');
comprobar('lo que no rellena la copia no se apunta', is_file($apunte), false);
cvd_anotar_grupo($apunte, 4, time(), 'ecom_no_cache=1');
comprobar('queda fecha y grupo', (bool) preg_match('/^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d 4\n$/D', (string) file_get_contents($apunte)), true);
cvd_anotar_grupo($apunte, 5, time() + 60, 'ecom_no_cache=1');
comprobar('no reescribe antes de 10 minutos', substr((string) file_get_contents($apunte), -3), " 4\n");
cvd_anotar_grupo($apunte, 5, time() + 700, 'ecom_no_cache=1');
comprobar('pasados 10 minutos sí', substr((string) file_get_contents($apunte), -3), " 5\n");
unlink($apunte);
$plantilla = (string) file_get_contents($argv[1]);
comprobar('la marca avisa a Nginx y lo apunta', strpos($plantilla, "header('X-Cvd-Grupo: ' . \$grupo);") !== false
    && strpos($plantilla, "cvd_anotar_grupo('/var/www/tienda/var/logs/cvd-grupo.log', \$grupo, time(), (string) (\$_SERVER['HTTP_COOKIE'] ?? ''));") !== false, true);

exit($mal > 0 ? 1 : 0);
