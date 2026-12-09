<?php
/**
 * La marca en una petición de verdad (php-cgi), con otro aviso de cabeceras registrado después, como hace
 * ecom_centinela: PHP solo guarda el último. La lanza pruebas.sh:
 * php pruebas-marca-peticion.php PHP_CGI PLANTILLA CARPETA_VACÍA
 */
if ($argc < 4 || !is_file($argv[2]) || !is_dir($argv[3])) {
    fwrite(STDERR, "uso: php pruebas-marca-peticion.php php-cgi cvd-marca.php carpeta\n");
    exit(2);
}
list(, $cgi, $plantilla, $carpeta) = $argv;
$raiz = str_replace('\\', '/', realpath($carpeta));
$marca = $raiz . '/marca.php';
file_put_contents($marca, strtr(file_get_contents($plantilla), ['@RAIZ@' => $raiz, '@N@' => 'prueba', '@CARRITO@' => 'no']));

$tienda = <<<'PHP'
<?php
class Galleta
{
    public $id_cart = 0;
    public function getName()
    {
        return 'PrestaShop-0123456789abcdef0123456789abcdef';
    }
}
class Context
{
    public static function getContext()
    {
        return (object) ['cookie' => new Galleta(), 'customer' => (object) ['id' => 0], 'controller' => null];
    }
}
class Configuration
{
    public static function get($clave)
    {
        return 0;
    }
}
if (isset($_GET['otro'])) {
    header_register_callback(function () {
        header('X-Otro: 1');
    });
}
header('Set-Cookie: PrestaShop-0123456789abcdef0123456789abcdef=abc', false);
echo str_repeat('x', (int) $_GET['bytes']);
PHP;
file_put_contents($raiz . '/index.php', $tienda);

$mal = 0;
foreach (['sola' => 'bytes=10', 'pisada' => 'otro=1&bytes=10', 'pisada y grande' => 'otro=1&bytes=300000'] as $caso => $consulta) {
    $entorno = getenv() + [];
    $entorno['SCRIPT_FILENAME'] = $raiz . '/index.php';
    $entorno['QUERY_STRING'] = $consulta;
    $entorno['REQUEST_METHOD'] = 'GET';
    $entorno['REDIRECT_STATUS'] = '200';
    $proceso = proc_open([$cgi, '-d', 'auto_prepend_file=' . $marca], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $tubos, $raiz, $entorno);
    fclose($tubos[0]);
    $salida = stream_get_contents($tubos[1]);
    fclose($tubos[1]);
    fclose($tubos[2]);
    proc_close($proceso);
    $partes = preg_split('/\r?\n\r?\n/', $salida, 2);
    $veces = substr_count($partes[0], 'Set-Cookie: cvd_p=');
    $cuerpo = isset($partes[1]) ? strlen($partes[1]) : -1;
    $pedidos = (int) substr(strrchr($consulta, '='), 1);
    if ($veces === 1 && $cuerpo === $pedidos) {
        echo "ok     marca en una petición $caso\n";
    } else {
        echo "FALLA  marca en una petición $caso: cvd_p $veces veces, cuerpo $cuerpo de $pedidos\n";
        ++$mal;
    }
}
// La marca dura 7 días y, si el visitante ha entrado por https, no viaja sin cifrar.
foreach (['http' => '', 'https' => 'https'] as $caso => $esquema) {
    $entorno = getenv() + [];
    unset($entorno['HTTPS']);
    $entorno['SCRIPT_FILENAME'] = $raiz . '/index.php';
    $entorno['QUERY_STRING'] = 'bytes=10';
    $entorno['REQUEST_METHOD'] = 'GET';
    $entorno['REDIRECT_STATUS'] = '200';
    $entorno['HTTP_X_FORWARDED_PROTO'] = $esquema;
    $proceso = proc_open([$cgi, '-d', 'auto_prepend_file=' . $marca], [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $tubos, $raiz, $entorno);
    fclose($tubos[0]);
    $salida = stream_get_contents($tubos[1]);
    fclose($tubos[1]);
    fclose($tubos[2]);
    proc_close($proceso);
    preg_match('/^Set-Cookie: cvd_p=[0-9a-z]+(.*?)\r?$/m', $salida, $m);
    $esperado = '; Path=/; Max-Age=604800; SameSite=Lax; HttpOnly' . ($esquema === 'https' ? '; Secure' : '');
    if (($m[1] ?? '') === $esperado) {
        echo "ok     cvd_p por $caso\n";
    } else {
        echo "FALLA  cvd_p por $caso: «" . ($m[1] ?? '(no está)') . "»\n";
        ++$mal;
    }
}
exit($mal ? 1 : 0);
