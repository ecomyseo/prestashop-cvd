<?php
if (!function_exists('cvd_hay_filas')) {
    /**
     * ¿Devuelve filas la consulta? En respuestas cortas las cabeceras salen cuando PrestaShop ya ha cerrado la conexión, y
     * DbPDO la cierra borrando su propiedad: se mira antes de consultar, que leerla sin estar deja un aviso en el registro.
     *
     * @param object $bd       la conexión de PrestaShop
     * @param string $consulta la consulta
     *
     * @return bool
     */
    function cvd_hay_filas($bd, $consulta)
    {
        $propiedades = (array) $bd;
        if (!array_key_exists("\0*\0link", $propiedades) && property_exists($bd, 'link')) {
            $bd->connect();
        }
        try {
            return (bool) $bd->getValue($consulta, false);
        } catch (Throwable $e) {
            $bd->connect();

            return (bool) $bd->getValue($consulta, false);
        }
    }

    /**
     * cvd «@N@»: marca a los visitantes anónimos para que compartan las copias del borde. Generado por optimizar.sh.
     *
     * PrestaShop deja su cookie a cualquiera que haga una petición con PHP (una valoración, un carrito vacío), y sin esto
     * ese visitante no volvería a salir de la caché. Justo antes de enviar las cabeceras se mira quién es y se pone la
     * cookie cvd_p:
     *   - huella de la cookie de PrestaShop + «d» u «o» (idioma de la tienda u otro): anónimo, sin carrito, con la moneda
     *     y el país de la tienda y sin avisos pendientes: el borde le puede dar la copia compartida. Con «p» detrás,
     *     PrestaShop ya no mirará el país de su navegador (cvd_pais_decidido);
     *   - «1»: cualquier otra cosa, o cualquier duda: va directo a PrestaShop.
     * La carga PHP por auto_prepend_file desde el servidor interno del borde: no se toca ningún fichero de la tienda.
     * Solo actúa en peticiones web de @RAIZ@.
     *
     * En las direcciones propias de la tienda (PS_ROUTE_*) el borde pide además con X-Cvd-Copia: solo se guarda la página si
     * aquí se confirma que la pinta una página pública; si no, se contesta 418 y el borde repite la petición directa.
     */
}

if (!function_exists('cvd_servidor_seguro')) {
    /**
     * El borde habla en claro con el origen. Si el origen es un servidor que ya existía (Apache), PHP no recibe HTTPS
     * aunque el visitante entre por https: PrestaShop mira X-Forwarded-Proto, pero los módulos que solo miran
     * $_SERVER['HTTPS'] dejaban sus cookies sin «Secure».
     *
     * @param array $servidor $_SERVER
     *
     * @return array $_SERVER tal como lo vería PHP sin el borde
     */
    function cvd_servidor_seguro(array $servidor)
    {
        if (strtolower((string) ($servidor['HTTP_X_FORWARDED_PROTO'] ?? '')) !== 'https'
            || (!empty($servidor['HTTPS']) && strtolower((string) $servidor['HTTPS']) !== 'off')) {
            return $servidor;
        }
        $servidor['HTTPS'] = 'on';
        $servidor['REQUEST_SCHEME'] = 'https';
        if (strpos((string) ($servidor['HTTP_HOST'] ?? ''), ':') === false) {
            $servidor['SERVER_PORT'] = '443';
        }

        return $servidor;
    }
}
if (!function_exists('cvd_pagina_publica')) {
    /**
     * @param object|null $controlador el controlador de PrestaShop que está contestando
     *
     * @return bool si lo que pinta es igual para todos los visitantes anónimos
     */
    function cvd_pagina_publica($controlador)
    {
        return is_object($controlador) && isset($controlador->php_self)
            && in_array($controlador->php_self, array('index', 'product', 'category', 'cms', 'manufacturer', 'supplier'), true);
    }
}
if (!function_exists('cvd_repetir_compra')) {
    /**
     * PrestaShop 1.7 no toca el carrito si la petición llega sin su cookie, y quien viene de una copia aún no la tiene:
     * su primer «añadir» se perdería sin ningún aviso. La respuesta ya le deja la cookie, así que basta con que el
     * navegador repita el envío (307: mismo método y mismos datos). Solo si no ha quedado nada en el carrito, de modo
     * que nunca se añade dos veces, y una sola vez (cvd_r=1), por si el navegador no admite cookies.
     *
     * @param object|null $controlador el controlador de PrestaShop que está contestando
     * @param string      $nombre      nombre de su cookie
     * @param array       $servidor    $_SERVER
     * @param array       $datos       los parámetros de la petición
     * @param string[]    $cabeceras   las que están a punto de salir (headers_list)
     * @param int         $carro       el carrito de la visita, 0 si no tiene
     * @param callable    $hayLineas   dice si un carrito tiene líneas
     *
     * @return string|null la dirección a la que repetir el envío, o null si no hay que repetirlo
     */
    function cvd_repetir_compra($controlador, $nombre, array $servidor, array $datos, array $cabeceras, $carro, callable $hayLineas)
    {
        if (!($controlador instanceof CartController) || ($servidor['REQUEST_METHOD'] ?? '') !== 'POST'
            || (!isset($datos['add']) && !isset($datos['update']))) {
            return null;
        }
        if (preg_match('/(?:^|;)\s*' . preg_quote($nombre, '/') . '=/', (string) ($servidor['HTTP_COOKIE'] ?? ''))
            || !preg_grep('/^Set-Cookie:\s*' . preg_quote($nombre, '/') . '=(?!deleted)[^;]/i', $cabeceras)) {
            return null;
        }
        $uri = (string) ($servidor['REQUEST_URI'] ?? '');
        // Solo direcciones de la propia tienda: «//otro» y «/\otro» saltarían a otro sitio.
        if (!preg_match('~^/(?![/\\\\])[^\r\n]*$~D', $uri) || preg_match('/[?&]cvd_r=1(?:&|$)/', $uri)) {
            return null;
        }
        if ($carro > 0 && $hayLineas($carro)) {
            return null;
        }

        return $uri . (strpos($uri, '?') === false ? '?' : '&') . 'cvd_r=1';
    }
}
if (!function_exists('cvd_grupo_ajeno')) {
    /**
     * El grupo de precios de quien no tiene cuenta. PrestaShop le pone «Visitante» (config.inc.php); si un módulo le ha
     * puesto otro, sus precios no son los de la copia compartida. A quien ha entrado en su cuenta no se le mira: va
     * siempre directo. Con los grupos desactivados no se usa ninguno.
     *
     * @param object   $ctx  el contexto de PrestaShop
     * @param callable $conf valor de configuración de PrestaShop
     *
     * @return int el grupo que no es «Visitante», o 0
     */
    function cvd_grupo_ajeno($ctx, callable $conf)
    {
        if (!empty($ctx->customer->id) || !empty($ctx->cookie->id_customer) || !$conf('PS_GROUP_FEATURE_ACTIVE')
            || empty($ctx->customer->id_default_group)) {
            return 0;
        }
        $grupo = (int) $ctx->customer->id_default_group;

        return $grupo === (int) $conf('PS_UNIDENTIFIED_GROUP') ? 0 : $grupo;
    }
}
if (!function_exists('cvd_anotar_grupo')) {
    /**
     * Deja el último caso para el vigilante y para «optimizar.sh estado»: solo la fecha y el número del grupo. Como mucho
     * una escritura cada 10 minutos. Solo la petición que rellena la copia (llega con «ecom_no_cache=1» y nada más): en
     * las demás no hay nada que guardar, y hay módulos que cambian el grupo en su propia dirección (un enlace de compra).
     *
     * @param string $fichero var/logs/cvd-grupo.log de la tienda
     * @param int    $grupo   el grupo encontrado
     * @param int    $ahora   la hora, en segundos
     * @param string $cookie  la cabecera Cookie de la petición
     */
    function cvd_anotar_grupo($fichero, $grupo, $ahora, $cookie)
    {
        if ($cookie !== 'ecom_no_cache=1') {
            return;
        }
        clearstatcache(true, $fichero);
        if (is_file($fichero) ? (!is_writable($fichero) || filemtime($fichero) > $ahora - 600)
            : !is_writable(dirname($fichero))) {
            return;
        }
        file_put_contents($fichero, date('Y-m-d H:i:s', $ahora) . ' ' . (int) $grupo . "\n", LOCK_EX);
    }
}
if (!function_exists('cvd_pais_decidido')) {
    /**
     * Con «detectar el país», PrestaShop solo mira el del navegador mientras su cookie no lleva moneda (FrontController::init,
     * igual de 1.7 a 9.2); desde entonces pinta con el de la tienda. Cuenta la moneda que el navegador tiene de verdad: si la
     * cookie ha cambiado y no se ha enviado, la página siguiente aún podría decidirlo.
     *
     * @param object $cookie la cookie de PrestaShop
     *
     * @return bool
     */
    function cvd_pais_decidido($cookie)
    {
        $dentro = (array) $cookie;

        return !empty($cookie->id_currency) && isset($dentro["\0*\0_modified"]) && $dentro["\0*\0_modified"] === false;
    }
}
if (!function_exists('cvd_marca_visitante')) {
    /**
     * @param object   $ctx        el contexto de PrestaShop
     * @param string   $nombre     nombre de su cookie
     * @param string[] $cabeceras  las que están a punto de salir (headers_list)
     * @param string   $recibidas  la cabecera Cookie de la petición, tal cual
     * @param callable $hayLineas  dice si un carrito tiene líneas
     * @param callable $conf       valor de configuración de PrestaShop
     * @param callable|null $compartible con --carrito-compartido=si, dice si un carrito de invitado con líneas deja ver la
     *                                   página compartida; null: todo carrito con líneas va directo
     *
     * @return string|null el valor de cvd_p (con «p» si el país de su navegador ya no cuenta y acabado en «c» si va con
     *                     carrito), o null si no hay que poner nada
     */
    function cvd_marca_visitante($ctx, $nombre, array $cabeceras, $recibidas, callable $hayLineas, callable $conf,
        $compartible = null)
    {
        // El valor que tendrá el navegador después de esta respuesta, tal como lo devolverá.
        $valor = null;
        $inicio = 'Set-Cookie: ' . $nombre . '=';
        foreach ($cabeceras as $cabecera) {
            if (stripos($cabecera, $inicio) === 0) {
                $resto = substr($cabecera, strlen($inicio));
                $fin = strpos($resto, ';');
                $valor = $fin === false ? $resto : substr($resto, 0, $fin);
            }
        }
        if ($valor === null) {
            foreach (explode(';', $recibidas) as $trozo) {
                $trozo = trim($trozo);
                if (strpos($trozo, $nombre . '=') === 0) {
                    $valor = substr($trozo, strlen($nombre) + 1);
                }
            }
        }
        if ($valor === null || $valor === '' || $valor === 'deleted') {
            return null;
        }
        $cookie = $ctx->cookie;
        if (!empty($ctx->customer->id) || !empty($cookie->id_customer) || !empty($cookie->id_guest_order)) {
            return '1';
        }
        if (cvd_grupo_ajeno($ctx, $conf) > 0) {
            return '1';
        }
        $moneda = (int) $conf('PS_CURRENCY_DEFAULT');
        if ((!empty($ctx->currency->id) && (int) $ctx->currency->id !== $moneda)
            || (!empty($cookie->id_currency) && (int) $cookie->id_currency !== $moneda)) {
            return '1';
        }
        // Con «detectar el país» o un selector de países, la visita puede quedar en otro: cambian impuestos y envíos.
        $pais = (int) $conf('PS_COUNTRY_DEFAULT');
        if ($pais > 0 && !empty($ctx->country->id) && (int) $ctx->country->id !== $pais) {
            return '1';
        }
        if (!empty($_SESSION['notifications']) || !empty($_COOKIE['notifications'])) {
            return '1';
        }
        $carro = !empty($cookie->id_cart) ? (int) $cookie->id_cart : (empty($ctx->cart->id) ? 0 : (int) $ctx->cart->id);
        $conCarro = '';
        if ($carro > 0 && $hayLineas($carro)) {
            if ($compartible === null || !$compartible($carro, $moneda)) {
                return '1';
            }
            $conCarro = 'c';
        }
        $idioma = empty($ctx->language->id) ? 0 : (int) $ctx->language->id;

        return substr(md5($valor), 0, 16) . ($idioma === (int) $conf('PS_LANG_DEFAULT') ? 'd' : 'o')
            . (cvd_pais_decidido($cookie) ? 'p' : '') . $conCarro;
    }
}
if (!function_exists('cvd_cookie_carro')) {
    /**
     * La cookie cvd_c le dice al guion de la página compartida que pida el carrito de este visitante. La lee el
     * navegador (no es HttpOnly) y solo vale «1»: no lleva nada del carrito.
     *
     * @param string|null $marca     lo que va en cvd_p
     * @param string      $recibidas la cabecera Cookie de la petición
     * @param bool        $seguro    la petición ha llegado por https
     *
     * @return string|null la cabecera Set-Cookie que hay que añadir, o null
     */
    function cvd_cookie_carro($marca, $recibidas, $seguro)
    {
        if ($marca === null) {
            return null;
        }
        $fin = '; SameSite=Lax' . ($seguro ? '; Secure' : '');
        if (preg_match('/^[0-9a-f]{16}[do]p?c$/D', $marca)) {
            return 'Set-Cookie: cvd_c=1; Path=/; Max-Age=604800' . $fin;
        }
        if (preg_match('/(?:^|;)\s*cvd_c=/', (string) $recibidas)) {
            return 'Set-Cookie: cvd_c=; Path=/; Max-Age=0' . $fin;
        }

        return null;
    }
}
if (!function_exists('cvd_cookie_admin')) {
    /**
     * La cookie cvd_a señala el navegador de quien usa el back-office: la caché no le sirve la copia de la versión
     * anterior. No da acceso a nada: quien se la ponga a mano solo recibe siempre la página nueva.
     *
     * @param bool   $esAdmin   la petición es del back-office
     * @param string $recibidas la cabecera Cookie de la petición (no se mira: la cookie se renueva en cada petición, y
     *                          así caduca 7 días después del último uso del back-office)
     * @param bool   $seguro    la petición ha llegado por https
     *
     * @return string|null la cabecera Set-Cookie que hay que añadir, o null
     */
    function cvd_cookie_admin($esAdmin, $recibidas, $seguro)
    {
        if (!$esAdmin) {
            return null;
        }

        return 'Set-Cookie: cvd_a=1; Path=/; Max-Age=604800; SameSite=Lax; HttpOnly' . ($seguro ? '; Secure' : '');
    }
}

(static function () {
    // Con PHP_VALUE el ajuste puede quedarse en el proceso de PHP-FPM: fuera de esta tienda no se hace nada.
    if (PHP_SAPI === 'cli' || strpos((string) ($_SERVER['SCRIPT_FILENAME'] ?? ''), '@RAIZ@/') !== 0 || headers_sent()) {
        return;
    }
    $_SERVER = cvd_servidor_seguro($_SERVER);
    $marcar = static function () {
        // Los errores y las páginas que no existen pasan tal cual: el borde solo guarda las respuestas 200.
        if (!empty($_SERVER['HTTP_X_CVD_COPIA']) && (int) http_response_code() < 400) {
            $publica = false;
            try {
                $publica = !defined('_PS_ADMIN_DIR_') && class_exists('Context', false)
                    && cvd_pagina_publica(Context::getContext()->controller);
            } catch (Throwable $e) {
                error_log('cvd marca: ' . $e->getMessage());
            }
            if (!$publica) {
                $protocolo = isset($_SERVER['SERVER_PROTOCOL']) ? (string) $_SERVER['SERVER_PROTOCOL'] : 'HTTP/1.1';
                header($protocolo . ' 418 Cvd directa', true, 418);

                return;
            }
            if ((int) http_response_code() === 200) {
                header('X-Cvd-Pagina: publica');
            }
        }
        $seguro = !empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off';
        $admin = cvd_cookie_admin(defined('_PS_ADMIN_DIR_'), (string) ($_SERVER['HTTP_COOKIE'] ?? ''), $seguro);
        if ($admin !== null) {
            header($admin, false);
        }
        if (defined('_PS_ADMIN_DIR_') || !class_exists('Context', false) || !class_exists('Configuration', false)) {
            return;
        }
        $marca = '1';
        try {
            $ctx = Context::getContext();
            if (empty($ctx->cookie) || !is_object($ctx->cookie)) {
                return;
            }
            // El monitor de grupos: la cabecera impide que el borde guarde esta página y el apunte lo lee el vigilante.
            $grupo = cvd_grupo_ajeno($ctx, static function ($clave) {
                return Configuration::get($clave);
            });
            if ($grupo > 0) {
                header('X-Cvd-Grupo: ' . $grupo);
                cvd_anotar_grupo('@RAIZ@/var/logs/cvd-grupo.log', $grupo, time(), (string) ($_SERVER['HTTP_COOKIE'] ?? ''));
            }
            if (method_exists($ctx->cookie, 'getName')) {
                $nombre = (string) $ctx->cookie->getName();
            } else {
                $propiedad = new ReflectionProperty($ctx->cookie, '_name');
                $propiedad->setAccessible(true);
                $nombre = (string) $propiedad->getValue($ctx->cookie);
            }
            if (!preg_match('/^PrestaShop-[0-9a-f]{32}$/', $nombre)) {
                return;
            }
            $hayLineas = static function ($carro) {
                $consulta = 'SELECT id_cart FROM `' . _DB_PREFIX_ . 'cart_product` WHERE id_cart = ' . (int) $carro;

                return cvd_hay_filas(Db::getInstance(), $consulta);
            };
            // Con carrito compartido, solo el de un invitado sin dirección, en la moneda de la tienda y sin precios
            // hechos para ese carrito: lo demás cambia lo que PrestaShop pinta y va directo.
            $compartible = '@CARRITO@' !== 'si' ? null : static function ($carro, $moneda) {
                $consulta = 'SELECT c.id_cart FROM `' . _DB_PREFIX_ . 'cart` c WHERE c.id_cart = ' . (int) $carro
                    . ' AND c.id_customer = 0 AND c.id_address_delivery = 0 AND c.id_address_invoice = 0'
                    . ' AND c.id_currency = ' . (int) $moneda
                    . ' AND NOT EXISTS (SELECT 1 FROM `' . _DB_PREFIX_ . 'specific_price` s WHERE s.id_cart = c.id_cart)';

                return cvd_hay_filas(Db::getInstance(), $consulta);
            };
            $marca = cvd_marca_visitante(
                $ctx,
                $nombre,
                headers_list(),
                (string) ($_SERVER['HTTP_COOKIE'] ?? ''),
                $hayLineas,
                static function ($clave) {
                    return Configuration::get($clave);
                },
                $compartible
            );
            $repetir = cvd_repetir_compra(
                isset($ctx->controller) ? $ctx->controller : null,
                $nombre,
                $_SERVER,
                $_POST + $_GET,
                headers_list(),
                !empty($ctx->cookie->id_cart) ? (int) $ctx->cookie->id_cart : (empty($ctx->cart->id) ? 0 : (int) $ctx->cart->id),
                $hayLineas
            );
            if ($repetir !== null) {
                header('Location: ' . $repetir, true, 307);
            }
        } catch (Throwable $e) {
            error_log('cvd marca: ' . $e->getMessage());
        }
        if ($marca === null) {
            return;
        }
        header('Set-Cookie: cvd_p=' . $marca . '; Path=/; Max-Age=604800; SameSite=Lax; HttpOnly'
            . ($seguro ? '; Secure' : ''), false);
        $carrito = cvd_cookie_carro($marca, (string) ($_SERVER['HTTP_COOKIE'] ?? ''), $seguro);
        if ($carrito !== null) {
            header($carrito, false);
        }
    };
    $hecho = false;
    $una = static function () use ($marcar, &$hecho) {
        if (!$hecho) {
            $hecho = true;
            $marcar();
        }
    };
    // PHP solo guarda un aviso de cabeceras: un módulo que registre el suyo (ecom_centinela con las cookies) anula
    // este. Por eso la marca se pone antes, al vaciar este búfer, y el aviso queda por si alguien se lo salta.
    header_register_callback($una);
    ob_start(static function ($salida) use ($una) {
        if (!headers_sent()) {
            try {
                $una();
            } catch (Throwable $e) {
                error_log('cvd marca: ' . $e->getMessage());
            }
        }

        return false;
    }, 65536);
})();
