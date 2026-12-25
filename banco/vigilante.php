<?php
/**
 * Vigilante de la caché versionada por datos (cvd).
 *
 * Cada 50 ms mira si ha cambiado algo que pinta páginas:
 *   - la suma del contador que suben los disparadores de MariaDB (cvd.version: 16 filas, una por resto de
 *     CONNECTION_ID() % 16, para que dos escrituras a la vez no hagan cola en la misma fila);
 *   - las etiquetas de la caché interna de AIFEC (tags.php);
 *   - un centinela propio dentro de la carpeta de esa caché: un cache:clear de AIFEC vacía la carpeta entera y se lo
 *     lleva, así que su falta es un vaciado que no se puede pasar por alto entre dos vueltas (mirar la fecha de la
 *     carpeta no vale: cambia también cuando AIFEC la vuelve a llenar, y ext4 reutiliza los inodos);
 *   - cada segundo, el diccionario de InnoDB (identificador de cada tabla de la tienda): una tabla creada, borrada,
 *     rehecha o vaciada con TRUNCATE cambia de identificador sin pasar por los disparadores.
 * Si algo ha cambiado, la versión pasa a la siguiente y se le da a Nginx (127.0.0.1:8091/v). Una vez por segundo se
 * repite como latido: sin latido en 3 s, Nginx deja de usar copias.
 *
 * Eco: medio segundo después de un cambio de datos se pasa a otra versión más. Lo que la tienda invalida en su caché
 * interna justo después de confirmar la escritura (borrar una entrada, sus etiquetas) llega unos milisegundos tarde, y
 * una página pintada en ese hueco con lo viejo se quedaría guardada con la versión nueva; el eco la deja huérfana.
 *
 * Autocomprobación cada 10 s, y en cuanto cambia el diccionario: todas las tablas no excluidas tienen sus tres
 * disparadores. Si falta alguno (una tabla nueva, una migración que la rehízo), apaga la caché del borde (/apagar), lo
 * apunta y no la vuelve a encender hasta que la vigilancia esté completa.
 *
 * La versión es "<arranque en base 36>.<n>": nunca se repite, ni al reiniciar el vigilante, así que una copia antigua
 * no puede volver a servirse.
 *
 * Condición de apagado (CVD_APAGADA_SI, opcional): una consulta que se mira cada segundo; si devuelve algo distinto de
 * 0, vacío o NULL, la caché del borde se apaga hasta que vuelva a 0. En PrestaShop: la tienda en mantenimiento (las IP
 * de la lista blanca verían la tienda y su página se guardaría para todos) o una geolocalización que no se puede
 * atender. Si devuelve «reparar», además se pide a root (CVD_REPARAR) que ponga al día lo que Nginx lleva de la tienda:
 * los países que puede elegir por el navegador o los idiomas activos ya no son los suyos.
 *
 * Con geolocalización (CVD_GEO_BASE y CVD_GEO_HUELLA, opcionales): Nginx lleva la lista de redes sacada de la base de IP
 * y en CVD_GEO_HUELLA está apuntado de qué base salió («inodo-tamaño-fecha»). Si no es la base que hay ahora, o no se
 * puede comprobar, la caché se apaga igual y se pide a root la lista nueva.
 *
 * Mientras la caché está apagada a propósito se manda /apagar?pausa=<arranque> cada segundo: así quien mira /estado
 * distingue ese caso de un vigilante que no llega.
 *
 * PrestaShop (CVD_PRESTASHOP=1):
 *   - grupos de productos (CVD_CUBOS): una venta que solo cambia unidades sube el contador de su grupo (id_product %
 *     CVD_CUBOS) en vez del general. Se le da a Nginx una versión nueva solo para esos grupos (/c), y medio segundo
 *     después otra (eco). Con más de 256 grupos a la vez, o si Nginx no contesta, se renueva la versión general;
 *   - cambios de hora: los precios especiales empiezan y acaban a una hora sin escribir nada; en ese momento (y un
 *     minuto después, porque PrestaShop redondea la hora al minuto) y a medianoche de la tienda, versión nueva;
 *   - la autocomprobación mira además que las columnas de cada tabla sean las que había al instalar.
 *
 * El esquema de los contadores es CVD_ESQUEMA_CVD (cvd por defecto): así puede haber un vigilante por tienda.
 *
 *   php vigilante.php            bucle (lo arranca systemd)
 *   php vigilante.php --una      una pasada de autocomprobación y sale (0 = vigilancia completa)
 */
declare(strict_types=1);

$cfg = [
    'dsn' => getenv('CVD_DSN') ?: 'mysql:unix_socket=/run/mysqld/mysqld.sock;charset=utf8mb4',
    'usuario' => getenv('CVD_USUARIO') ?: 'root',
    'clave' => getenv('CVD_CLAVE') ?: '',
    'tienda' => getenv('CVD_ESQUEMA_TIENDA') ?: 'aifec',
    'esquema' => getenv('CVD_ESQUEMA_CVD') ?: 'cvd',
    'cache' => getenv('CVD_CACHE') ?: '/var/aifec/sites/main/cache',
    'nginx' => getenv('CVD_NGINX') ?: 'http://127.0.0.1:8091',
    'intervalo_ms' => max(10, (int) (getenv('CVD_INTERVALO_MS') ?: 50)),
    'eco_ms' => max(0, (int) (getenv('CVD_ECO_MS') ?: 500)),
    // Segundos mínimos entre dos versiones que solo vienen de datos (0: cada cambio da la suya al momento).
    'agrupar' => max(0, (int) getenv('CVD_AGRUPAR_S')),
    'apagada_si' => trim((string) getenv('CVD_APAGADA_SI')),
    // PrestaShop: grupos de productos, cambios de hora de los precios especiales y huella de las columnas.
    'prestashop' => getenv('CVD_PRESTASHOP') === '1',
    'cubos' => max(0, (int) getenv('CVD_CUBOS')),
    'prefijo' => (string) getenv('CVD_PREFIJO'),
    // Fichero que deja el vigilante para que un servicio de root rehaga los disparadores (vacío: no se pide).
    'reparar' => (string) getenv('CVD_REPARAR'),
    // Geolocalización: la base de IP y el fichero donde está apuntado de qué base salió la lista que lleva Nginx.
    'geo_base' => (string) getenv('CVD_GEO_BASE'),
    'geo_huella' => (string) getenv('CVD_GEO_HUELLA'),
    // Mirar si cambian los ficheros de módulos y temas (0 para no hacerlo).
    'rastrear' => getenv('CVD_FICHEROS') !== '0',
];
if (!preg_match('/^[A-Za-z0-9_]{1,64}$/', $cfg['esquema']) || !preg_match('/^[A-Za-z0-9_]{0,32}$/', $cfg['prefijo'])) {
    fwrite(STDERR, "CVD_ESQUEMA_CVD o CVD_PREFIJO no válido\n");
    exit(2);
}
const CENTINELA = '.cvd-centinela';
// Límite por petición al control. Los avisos de más de cuatro lotes siguen siendo generales.
const CUBOS_MAX = 64;

// Mantener el límite de cada petición y acotar el trabajo por vuelta. Si falla una sola
// confirmación, el llamante publica una versión general, incluso tras un éxito parcial.
function avisarCubos(array $cfg, array $ids, string $marca): bool
{
    if ($ids === [] || count($ids) > 4 * CUBOS_MAX) {
        return false;
    }
    foreach (array_chunk($ids, CUBOS_MAX) as $lote) {
        $lista = array_map(static function ($id) use ($marca) {
            return $id . ':' . $marca;
        }, $lote);
        if (!nginx($cfg, '/c?v=' . implode(',', $lista))) {
            return false;
        }
    }

    return true;
}

function registro(string $mensaje): void
{
    fwrite(STDERR, date('Y-m-d H:i:s') . ' ' . $mensaje . "\n");
}

/**
 * La sesión de MariaDB del vigilante. La autocomprobación cruza el diccionario entero de la máquina, con las tablas de
 * todas sus webs: con la unión de siempre (por bloques) tardaba 2-4 s en un servidor pequeño, y con más de 3 s sin latido
 * el borde se apaga (22/12/2026: 460 apagones al día en una tienda). Por tabla de dispersión hace lo mismo en 20 veces
 * menos. Si esa base de datos no tiene la opción, se sigue como antes.
 */
function prepararSesion(PDO $pdo): void
{
    // Sin esto GROUP_CONCAT corta en 1024 caracteres y la huella del diccionario no vería las tablas del final.
    $pdo->exec('SET SESSION group_concat_max_len = 16777216');
    try {
        $pdo->exec('SET SESSION join_cache_level = 4');
    } catch (PDOException $e) {
        registro('sin unión por dispersión (' . $e->getMessage() . '): la autocomprobación irá más lenta');
    }
}

/**
 * Lo que se apunta si entre dos latidos han pasado más de 3 s: el borde ha estado apagado ese rato y las visitas han ido
 * directas a la tienda. Vacío si no ha pasado. $previo: cuándo salió el latido anterior (0: no lo había).
 */
function huecoDeLatido(float $previo, float $ahora): string
{
    if ($previo <= 0.0 || $ahora - $previo <= 3.0) {
        return '';
    }

    return sprintf('AVISO: %.1f s sin latido; ese rato el borde ha estado apagado (máquina o MariaDB muy cargadas)', $ahora - $previo);
}

function conectar(array $cfg): PDO
{
    $pdo = new PDO($cfg['dsn'], $cfg['usuario'], $cfg['clave'], [
        PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_EMULATE_PREPARES => false,
    ]);
    prepararSesion($pdo);
    if ($cfg['prestashop']) {
        // Las fechas de los precios especiales están en la hora de la tienda.
        $consulta = $pdo->prepare('SELECT value FROM `' . $cfg['tienda'] . '`.`' . $cfg['prefijo'] . 'configuration`
                                    WHERE name = ? ORDER BY id_shop IS NULL, id_shop_group IS NULL LIMIT 1');
        $consulta->execute(['PS_TIMEZONE']);
        $zona = (string) $consulta->fetchColumn();
        if ($zona !== '' && in_array($zona, timezone_identifiers_list(), true)) {
            date_default_timezone_set($zona);
        }
    }

    return $pdo;
}

/** Pide algo al control de Nginx. Devuelve true si contestó 2xx. */
function nginx(array $cfg, string $ruta): bool
{
    // La clave de la instancia: sin ella el control contesta 403.
    // 12/12/2026: sin follow_location, una redirección del control no se sigue y no se le reenvía la clave a otro destino;
    // lo que no es un 2xx directo es un fallo.
    $contexto = stream_context_create(['http' => ['timeout' => 0.5, 'ignore_errors' => true, 'follow_location' => 0,
        'max_redirects' => 0, 'header' => 'X-Cvd-Clave: ' . getenv('CVD_SECRETO')]]);
    $respuesta = @file_get_contents($cfg['nginx'] . $ruta, false, $contexto);
    if ($respuesta === false || !isset($http_response_header[0])) {
        return false;
    }

    return (bool) preg_match('#^HTTP/\S+ 2\d\d#', $http_response_header[0]);
}

/**
 * De dónde se leen la lista de tablas, los disparadores y el diccionario de InnoDB: de las vistas que el instalador deja
 * en la base de datos de la caché. Una instalación anterior no las tiene (y su usuario conserva TRIGGER y PROCESS): este
 * mismo fichero vale para todas las del servidor, así que entonces se lee information_schema.
 *
 * @return array{tablas: string, disparadores: string, diccionario: string, columnas: string}
 */
function catalogo(PDO $pdo, string $esquema): array
{
    static $hay = [];
    if (!isset($hay[$esquema])) {
        $consulta = $pdo->prepare("SELECT COUNT(*) FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = ? AND TABLE_NAME IN ('ver_tablas', 'ver_disparadores', 'ver_diccionario', 'ver_columnas')");
        $consulta->execute([$esquema]);
        $hay[$esquema] = (int) $consulta->fetchColumn() === 4;
    }
    if ($hay[$esquema]) {
        return ['tablas' => "`$esquema`.ver_tablas", 'disparadores' => "`$esquema`.ver_disparadores",
            'diccionario' => "`$esquema`.ver_diccionario", 'columnas' => "`$esquema`.ver_columnas"];
    }

    return ['tablas' => 'information_schema.TABLES', 'disparadores' => 'information_schema.TRIGGERS',
        'diccionario' => 'information_schema.INNODB_SYS_TABLES',
        'columnas' => '(SELECT t.TABLE_ID, t.NAME AS tabla, c.NAME AS columna, c.MTYPE
            FROM information_schema.INNODB_SYS_TABLES t
            JOIN information_schema.INNODB_SYS_COLUMNS c ON c.TABLE_ID = t.TABLE_ID) AS todas'];
}

/**
 * A qué se parece, por su nombre, una tabla sin disparadores: ayuda a root a decidir si la excluye (--excluir). Solo
 * orienta: excluir una tabla que la tienda pinta dejaría la copia sin renovar. No se excluye nada solo.
 */
function claseDeTabla(string $tabla): string
{
    $registro = '/(^|_)(logs?|stats?|stats[a-z]+|statistics|visits?|visitors?|views?|viewed|hits?|sessions?|tracking'
        . '|queue|cron|cache|te?mp|connections?)(_|$)|(visit|access|error|search|debug|mail|sync)_?logs?(_|$)/i';

    return preg_match($registro, $tabla) ? 'parece de registro o visitas: candidata a excluir'
        : 'parece de contenido: debe llevar disparadores';
}

/**
 * El grupo de precios que la marca ha visto en las últimas 24 horas en un visitante sin cuenta, o 0.
 */
function grupoAjeno(string $fichero, int $ahora): int
{
    clearstatcache(true, $fichero);
    if (!is_file($fichero) || !is_readable($fichero) || filemtime($fichero) < $ahora - 86400) {
        return 0;
    }

    return preg_match('/ (\d{1,9})\s*$/', (string) file_get_contents($fichero, false, null, 0, 100), $m) ? (int) $m[1] : 0;
}

/**
 * Tablas vigiladas sin sus tres disparadores.
 *
 * @return string[]
 */
function revisar(PDO $pdo, array $cfg): array
{
    $tienda = $cfg['tienda'];
    $esquema = $cfg['esquema'];
    $de = catalogo($pdo, $esquema);
    $sql = "SELECT t.TABLE_NAME, COUNT(g.TRIGGER_NAME) AS n
              FROM " . $de['tablas'] . " t
              LEFT JOIN " . $de['disparadores'] . " g
                ON g.EVENT_OBJECT_SCHEMA = t.TABLE_SCHEMA AND g.EVENT_OBJECT_TABLE = t.TABLE_NAME
               AND g.TRIGGER_NAME LIKE 'cvd\\_%'
             WHERE t.TABLE_SCHEMA = ? AND t.TABLE_TYPE = 'BASE TABLE'
               AND t.TABLE_NAME NOT IN (SELECT tabla FROM `" . $esquema . "`.excluidas)
             GROUP BY t.TABLE_NAME
             ORDER BY t.TABLE_NAME";
    $consulta = $pdo->prepare($sql);
    $consulta->execute([$tienda]);
    $faltan = [];
    $vigiladas = 0;
    foreach ($consulta->fetchAll(PDO::FETCH_NUM) as [$tabla, $n]) {
        $vigiladas++;
        if ((int) $n < 3) {
            $faltan[] = $tabla . '(' . $n . ', ' . claseDeTabla($tabla) . ')';
        }
    }
    $filas = (int) $pdo->query('SELECT COUNT(*) FROM `' . $esquema . '`.version')->fetchColumn();
    if ($filas !== 16) {
        $faltan[] = $esquema . '.version tiene ' . $filas . ' filas';
    }
    if ($vigiladas === 0) {
        $faltan[] = 'ninguna tabla vigilada en ' . $tienda;
    }
    if ($cfg['cubos'] > 0) {
        $filas = (int) $pdo->query('SELECT COUNT(*) FROM `' . $esquema . '`.cubo')->fetchColumn();
        if ($filas !== $cfg['cubos']) {
            $faltan[] = $esquema . '.cubo tiene ' . $filas . ' filas y deberían ser ' . $cfg['cubos'];
        }
    }
    if ($cfg['prestashop']) {
        // Los disparadores de cambio comparan columna a columna las que había al instalar: con una columna nueva, un
        // cambio solo en ella no se vería. Huella igual que la que guarda el instalador (InnoDB: nombre y tipo).
        $consulta = $pdo->prepare("SELECT g.tabla
              FROM `" . $esquema . "`.columnas g
              LEFT JOIN (SELECT SUBSTRING(tabla, LENGTH(?) + 1) AS tabla,
                                MD5(GROUP_CONCAT(columna, ':', MTYPE ORDER BY columna SEPARATOR ',')) AS firma
                           FROM " . $de['columnas'] . "
                          WHERE tabla LIKE ?
                          GROUP BY TABLE_ID) a ON a.tabla = g.tabla
             WHERE a.firma IS NULL OR a.firma <> g.firma");
        $consulta->execute([$tienda . '/', addcslashes($tienda, '%_\\') . '/%']);
        $cambiadas = $consulta->fetchAll(PDO::FETCH_COLUMN);
        if ($cambiadas !== []) {
            $faltan[] = 'columnas cambiadas en ' . implode(', ', array_slice($cambiadas, 0, 8))
                . (count($cambiadas) > 8 ? ' y ' . (count($cambiadas) - 8) . ' más' : '')
                . ' (lo repara root: optimizar.sh reparar cvd)';
        }
    }

    return $faltan;
}

/**
 * Próximo momento (marca de tiempo) en que un precio especial empieza o acaba, o la medianoche de la tienda si llega
 * antes: a esa hora cambian las páginas sin que se escriba nada en la base de datos.
 */
function proximoLimite(PDO $pdo, array $cfg): int
{
    $ahora = date('Y-m-d H:i:s');
    $tabla = '`' . $cfg['tienda'] . '`.`' . $cfg['prefijo'] . 'specific_price`';
    $consulta = $pdo->prepare("SELECT LEAST(COALESCE((SELECT MIN(`from`) FROM $tabla WHERE `from` > ?), '9999-12-31'),
                                            COALESCE((SELECT MIN(`to`) FROM $tabla WHERE `to` > ?), '9999-12-31'))");
    $consulta->execute([$ahora, $ahora]);
    $limite = strtotime((string) $consulta->fetchColumn());
    $medianoche = mktime(0, 0, 0, (int) date('n'), (int) date('j') + 1, (int) date('Y'));

    return $limite === false ? $medianoche : min($limite, $medianoche);
}

/** Versión de cada grupo de productos que ha cambiado alguna vez: [grupo => contador]. */
function cubos(PDO $pdo, array $cfg): array
{
    $filas = [];
    foreach ($pdo->query('SELECT id, v FROM `' . $cfg['esquema'] . '`.cubo WHERE v > 0')->fetchAll(PDO::FETCH_NUM) as [$id, $v]) {
        $filas[(int) $id] = (string) $v;
    }

    return $filas;
}

/** Huella del diccionario de InnoDB para las tablas de la tienda: nombre e identificador de cada una. */
function diccionario(PDO $pdo, array $cfg): string
{
    $tienda = $cfg['tienda'];
    // N_COLS: una columna añadida o quitada al momento (ALGORITHM=INSTANT) no cambia el identificador de la tabla.
    $consulta = $pdo->prepare("SELECT COUNT(*), MD5(GROUP_CONCAT(NAME, ':', TABLE_ID, ':', N_COLS ORDER BY NAME SEPARATOR ';'))
                                 FROM " . catalogo($pdo, $cfg['esquema'])['diccionario'] . ' WHERE NAME LIKE ?');
    $consulta->execute([addcslashes($tienda, '%_\\') . '/%']);
    [$tablas, $huella] = $consulta->fetch(PDO::FETCH_NUM);

    return $tablas . '.' . $huella;
}

/**
 * Lo que dice el centinela de la carpeta de caché de AIFEC. Si falta (la carpeta se ha vaciado), se pone uno nuevo con
 * otro contenido, así que la firma cambia una sola vez por vaciado, aunque AIFEC vuelva a llenar la carpeta enseguida.
 */
function centinela(array $cfg): string
{
    $fichero = $cfg['cache'] . '/' . CENTINELA;
    $dentro = @file_get_contents($fichero);
    if ($dentro !== false && $dentro !== '') {
        return $dentro;
    }
    clearstatcache();
    $carpeta = @stat($cfg['cache']);
    if ($carpeta === false) {
        return '-';
    }
    $nuevo = bin2hex(random_bytes(8));
    if (@file_put_contents($fichero, $nuevo, LOCK_EX) !== strlen($nuevo)) {
        return '!';
    }
    @chown($fichero, $carpeta['uid']);
    @chgrp($fichero, $carpeta['gid']);

    return $nuevo;
}

/**
 * La huella que Nginx pone en las claves de los ficheros de módulos y temas: la de su contenido y la del último «limpiar
 * caché» de la tienda (PrestaShop vacía var/cache/prod y el centinela se repone con otro valor). Así ese botón renueva
 * también las copias br, gzip y sin comprimir. Mientras la carpeta falta o no se puede escribir, vale el centinela
 * anterior.
 */
function selloFicheros(string $huella, string $centinela, string &$limpieza): string
{
    if ($centinela !== '-' && $centinela !== '!') {
        $limpieza = $centinela;
    }

    return $huella === '' ? '' : substr(md5($huella . '|' . $limpieza), 0, 16);
}

/**
 * Pide a root que rehaga los disparadores dejando el fichero CVD_REPARAR (lo vigila cvd-disparadores-<n>.path). El
 * servicio de root no lee lo que lleva dentro: solo pregunta al vigilante y repara si de verdad falta algo.
 */
function pedirReparacion(array $cfg, array $faltan): bool
{
    if ($cfg['reparar'] === '') {
        return false;
    }
    $texto = date('Y-m-d H:i:s') . ' ' . implode(', ', array_slice($faltan, 0, 12)) . "\n";

    return @file_put_contents($cfg['reparar'], $texto) === strlen($texto);
}

/** En una instalación anterior o en reparación pueden faltar los contadores de PrestaShop. */
function contadoresPrestaShop(PDO $pdo, array $cfg): array
{
    if (!$cfg['prestashop']) {
        return [];
    }
    $fila = $pdo->query('SELECT * FROM `' . $cfg['esquema'] . '`.version WHERE id = 0')->fetch(PDO::FETCH_ASSOC);

    return is_array($fila) ? array_intersect(['precios', 'comercial', 'traducciones'], array_keys($fila)) : [];
}

/** Envía solo los contadores de los idiomas existentes. Las rutas sin prefijo usan la suma de todos. */
function versionIdiomas(PDO $pdo, array $cfg): string
{
    $tabla = '`' . $cfg['tienda'] . '`.`' . $cfg['prefijo'] . 'lang`';
    $sql = 'SELECT LOWER(l.iso_code), SUM(i.v) FROM `' . $cfg['esquema'] . '`.idioma i'
        . ' INNER JOIN ' . $tabla . ' l ON l.id_lang = i.id_lang GROUP BY LOWER(l.iso_code) ORDER BY LOWER(l.iso_code)';
    $idiomas = [];
    foreach ($pdo->query($sql)->fetchAll(PDO::FETCH_NUM) as [$iso, $contador]) {
        if (preg_match('/^[a-z]{2,3}(?:-[a-z]{2,5})?$/D', $iso) && preg_match('/^[0-9]{1,20}$/D', (string) $contador)) {
            $idiomas[] = $iso . ':' . $contador;
        }
    }

    return implode(',', $idiomas);
}

function revisarCalendario(?string $actual, ?string $previo, array $motivo, float $transcurrido): bool
{
    return $transcurrido >= 30.0 || $actual !== $previo
        || ($actual === null && in_array('datos', $motivo, true))
        || in_array('inicio', $motivo, true) || in_array('tablas', $motivo, true);
}

/** Partes de la firma: datos confirmados, etiquetas y vaciados de la caché de AIFEC, y tablas de la tienda. */
function firma(PDO $pdo, array $cfg, string $tablas, ?string &$precios = null, ?string &$comercial = null): array
{
    $etiquetas = @md5_file($cfg['cache'] . '/tags.php');
    $grupos = $cfg['cubos'] > 0 ? 'SUM(cubos)' : '0';
    $contadores = $cfg['contadores'] ?? [];
    $contador = in_array('precios', $contadores, true) ? 'SUM(precios)' : 'NULL';
    $contadorComercial = in_array('comercial', $contadores, true) ? 'SUM(comercial)' : 'NULL';
    $contadorTraducciones = in_array('traducciones', $contadores, true) ? 'SUM(traducciones)' : '0';
    [$datos, $cubos, $precios, $comercial, $traducciones] = $pdo->query('SELECT SUM(v), ' . $grupos . ', ' . $contador
        . ', ' . $contadorComercial . ', ' . $contadorTraducciones
        . ' FROM `' . $cfg['esquema'] . '`.version')->fetch(PDO::FETCH_NUM);
    $precios = $precios === null ? null : (string) $precios;
    $comercial = $comercial === null ? null : (string) $comercial;

    return [
        'datos' => (string) $datos,
        // Una venta que solo cambia las unidades de un producto sube «cubos», no «datos»: se renueva su grupo.
        'cubos' => (string) $cubos,
        'idiomas' => (string) $traducciones,
        'etiquetas' => $etiquetas === false ? '-' : $etiquetas,
        'centinela' => centinela($cfg),
        'tablas' => $tablas,
        // Los ficheros de módulos y temas que sirve Nginx (ver rastrear).
        'ficheros' => (string) ($cfg['huella_ficheros'] ?? ''),
    ];
}

/** En ausencia del contador fiable, cualquier cambio general de PrestaShop puede afectar al catálogo. */
function invalidacionComercial(?string $actual, ?string $previo, array $motivo): bool
{
    return $actual !== $previo || ($actual === null && in_array('datos', $motivo, true));
}

/**
 * 18/12/2026: huella de los ficheros que sirven los módulos y el tema. Cambia cuando uno que ya existía cambia de
 * contenido (subir un módulo, editar el tema). Uno nuevo o borrado no la cambia: su dirección no tiene copia vieja que
 * renovar, y así las fotos que suben los clientes no obligan a renovar nada. Trabaja a trozos de «presupuesto» segundos
 * para no dejar a Nginx sin latido. Devuelve '' hasta acabar la primera pasada.
 *
 * Antes solo se miraban la base de datos y la caché de PrestaShop: un módulo actualizado seguía saliendo como estaba.
 */
function rastrear(array &$r, string $raiz, float $ahora, float $presupuesto = 0.02, string $limpieza = ''): string
{
    $r += ['huella' => '', 'pila' => [], 'conocidos' => [], 'cambiados' => [], 'veces' => [], 'siguiente' => 0.0,
        'pasada' => false, 'coste' => 0.0, 'hallados' => 0, 'desde' => 0.0,
        'limpieza' => '', 'fin' => 0.0, 'repetir' => false, 'carpetas' => []];
    $servido = '/\.(css|js|mjs|svg|woff2?|ttf|otf|eot|ico|gif|webp|avif|jpe?g|png)$/i';
    // «Limpiar caché» (también al instalar o actualizar un módulo) no espera a que acabe la pausa: como mucho 30 s
    // desde el repaso anterior y, si hay uno en marcha, otro detrás.
    if ($limpieza !== $r['limpieza']) {
        if ($r['limpieza'] !== '') {
            $r['siguiente'] = min($r['siguiente'], $r['fin'] + 30);
            $r['repetir'] = $r['pasada'];
        }
        $r['limpieza'] = $limpieza;
    }
    if (!$r['pasada']) {
        if ($ahora < $r['siguiente']) {
            return $r['huella'];
        }
        $r['pila'] = ['themes', 'modules', 'js'];
        $r['pasada'] = true;
        $r['coste'] = 0.0;
        $r['hallados'] = 0;
    }
    $inicio = microtime(true);
    clearstatcache();
    while ($r['pila'] !== [] && microtime(true) - $inicio < $presupuesto) {
        $ruta = array_pop($r['pila']);
        $entero = $raiz . '/' . $ruta;
        if (($datos = @stat($entero)) === false) {
            continue;
        }
        if (($datos['mode'] & 0170000) === 0040000) {
            // Ni las cachés ni lo que PrestaShop junta con la huella en el nombre; el tope corta un enlace en bucle.
            if (preg_match('#(^|/)(cache|tmp|logs|node_modules|\.git)$#', $ruta) || substr_count($ruta, '/') > 20) {
                continue;
            }
            // La lista de una carpeta que no se ha tocado no se vuelve a leer, y de ella solo se miran las subcarpetas y
            // los ficheros que se sirven: por los PHP, que son la mayoría, ni se pregunta.
            $marca = $datos['ino'] . '.' . $datos['mtime'] . '.' . $datos['ctime'];
            $lista = $r['carpetas'][$ruta] ?? null;
            if ($lista === null || $lista[0] !== $marca) {
                $hijos = [];
                foreach (@scandir($entero, SCANDIR_SORT_NONE) ?: [] as $nombre) {
                    if ($nombre !== '.' && $nombre !== '..'
                        && (preg_match($servido, $nombre) || is_dir($entero . '/' . $nombre))) {
                        $hijos[] = $nombre;
                    }
                }
                // Una carpeta recién tocada puede volver a cambiar en el mismo segundo: la próxima vez se relee.
                $lista = [$datos['mtime'] < time() - 2 ? $marca : '', $hijos];
                $r['carpetas'][$ruta] = $lista;
            }
            foreach ($lista[1] as $nombre) {
                $r['pila'][] = $ruta . '/' . $nombre;
            }
            continue;
        }
        if (!preg_match($servido, $ruta)) {
            continue;
        }
        // Con «ctime»: un descompresor o un FTP pueden conservar la fecha de modificación.
        $marca = $datos['mtime'] . '.' . $datos['ctime'] . '.' . $datos['size'];
        $antes = $r['conocidos'][$ruta] ?? null;
        if ($antes !== null && $antes[0] === $marca) {
            continue;
        }
        $hash = $datos['size'] <= 5242880 ? @md5_file($entero) : false;
        $hash = $hash === false ? $marca : $hash;
        $r['conocidos'][$ruta] = [$marca, $hash];
        if ($antes === null || $antes[1] === $hash) {
            continue;
        }
        // Un fichero que un módulo reescribe sin parar no puede tener los estáticos renovándose todo el día.
        $veces = array_filter($r['veces'][$ruta] ?? [], static function ($t) use ($ahora) {
            return $ahora - $t < 3600;
        });
        $veces[] = $ahora;
        $r['veces'][$ruta] = $veces;
        if (count($veces) > 30) {
            if (count($veces) === 31) {
                registro('atención: ' . $ruta . ' cambia sin parar; sus cambios ya no renuevan los estáticos');
            }
            continue;
        }
        $r['cambiados'][$ruta] = $hash;
        ++$r['hallados'];
    }
    $r['coste'] += microtime(true) - $inicio;
    if ($r['pila'] !== []) {
        return $r['huella'];
    }
    $r['pasada'] = false;
    $r['fin'] = $ahora;
    // Entre pasadas, al menos treinta veces lo que ha costado la última (un 3 % de un núcleo como mucho). La
    // primera lee además el contenido de todo: su coste no dice nada de las siguientes.
    $r['siguiente'] = $ahora + ($r['huella'] === '' ? 5.0 : max(5.0, 30 * $r['coste']));
    if ($r['huella'] === '') {
        ksort($r['conocidos']);
        $todo = '';
        foreach ($r['conocidos'] as $ruta => $dato) {
            $todo .= $ruta . ':' . $dato[1] . "\n";
        }
        $r['huella'] = substr(md5($todo), 0, 16);
        registro(sprintf('ficheros de módulos y temas: %d en %.0f ms', count($r['conocidos']), $r['coste'] * 1000));
    } elseif ($r['cambiados'] !== []) {
        $r['desde'] = $r['desde'] ?: $ahora;
        if ($r['hallados'] > 0 && $ahora - $r['desde'] < 60) {
            // Una subida a medias: se espera a una pasada sin cambios (un minuto como mucho).
            $r['siguiente'] = $ahora + 2;
        } else {
            registro('ficheros cambiados: ' . count($r['cambiados']) . ' (' . implode(', ', array_slice(array_keys($r['cambiados']), 0, 3)) . ')');
            $r['huella'] = substr(md5($r['huella'] . serialize($r['cambiados'])), 0, 16);
            $r['cambiados'] = [];
            $r['desde'] = 0.0;
        }
    }
    if ($r['repetir']) {
        $r['repetir'] = false;
        $r['siguiente'] = min($r['siguiente'], $ahora + 30);
    }

    return $r['huella'];
}

/**
 * La condición de apagado: 0 si se puede encender; 2 si hay que apagar y además pedir a root que ponga al día lo que
 * Nginx lleva de la tienda (la consulta devuelve «reparar» o la lista de redes no sale de la base de IP actual); 1 si la
 * consulta devuelve cualquier otra cosa distinta de 0, vacío o NULL: apagar y esperar.
 */
function condicionDeApagado(PDO $pdo, array $cfg): int
{
    $valor = $cfg['apagada_si'] === '' ? 0 : $pdo->query($cfg['apagada_si'])->fetchColumn();
    if (!in_array($valor, [false, null, '', '0', 0], true) && $valor !== 'reparar') {
        return 1;
    }

    return $valor === 'reparar' || !redesAlDia($cfg) ? 2 : 0;
}

/**
 * Sin geolocalización, siempre. Con ella, la huella apuntada al poner la lista de redes («inodo-tamaño-fecha», como la
 * da «stat -c %i-%s-%Y») tiene que ser la de la base de IP que hay ahora. Si no se puede comprobar, no.
 */
function redesAlDia(array $cfg): bool
{
    if ($cfg['geo_base'] === '') {
        return true;
    }
    clearstatcache(true, $cfg['geo_base']);
    $s = @stat($cfg['geo_base']);
    $apuntada = @file_get_contents($cfg['geo_huella']);

    return $s !== false && $apuntada !== false && trim($apuntada) === $s['ino'] . '-' . $s['size'] . '-' . $s['mtime'];
}

/**
 * Agrupa las versiones que solo vienen de cambios de datos: con una sincronización que escribe cada pocos segundos, cada
 * versión dura tan poco que casi nada se llega a servir de la caché. Devuelve lo que hay que publicar ya; el resto queda
 * pendiente hasta que pasen $espera segundos desde la última versión general. Los grupos ('cubos') no esperan, cualquier
 * otro motivo (inicio, tablas, hora, centinela...) publica en el acto, y un cambio suelto, sin otro antes en el doble de
 * la espera, sale al momento con su eco. $estado: 'pendiente', 'ultima' y 'suelto'.
 */
function agrupar(array $motivo, array &$estado, float $ahora, float $espera): array
{
    if ($espera <= 0 || $motivo === [] && $estado['pendiente'] === []) {
        return $motivo;
    }
    if (array_diff($motivo, ['datos', 'eco', 'cubos']) !== []) {
        $todo = array_values(array_unique(array_merge($estado['pendiente'], $motivo)));
        $estado = ['pendiente' => [], 'ultima' => $ahora, 'suelto' => false];

        return $todo;
    }
    $grupos = array_values(array_intersect($motivo, ['cubos']));
    if ($motivo === ['eco'] && $estado['suelto'] && $estado['pendiente'] === []) {
        $estado['suelto'] = false;

        return $motivo;
    }
    $estado['pendiente'] = array_values(array_unique(array_merge($estado['pendiente'], array_diff($motivo, ['cubos']))));
    if ($estado['pendiente'] === [] || $ahora - $estado['ultima'] < $espera) {
        return $grupos;
    }
    $todo = array_merge($estado['pendiente'], $grupos);
    if (array_diff($estado['pendiente'], ['eco']) === []) {
        // 12/12/2026: un eco que esperaba la espera reiniciaba el reloj y el cambio siguiente, 70 s después del anterior con
        // una espera de 60, salía 50 s tarde. El reloj es el de los cambios de datos: ni el eco ni los grupos de stock que
        // coincidan con él cuentan como una versión nueva, y la espera sigue desde la última.
        $estado['pendiente'] = [];

        return $todo;
    }
    $estado = ['pendiente' => [], 'ultima' => $ahora, 'suelto' => $ahora - $estado['ultima'] >= 2 * $espera];

    return $todo;
}

if (in_array('--una', $argv, true)) {
    try {
        $pdo = conectar($cfg);
        $faltan = revisar($pdo, $cfg);
        $condicion = condicionDeApagado($pdo, $cfg);
        if ($cfg['prestashop']) {
            echo 'próximo cambio de hora: ' . date('Y-m-d H:i:s', proximoLimite($pdo, $cfg)) . ' (' . date_default_timezone_get() . ")\n";
        }
    } catch (Throwable $e) {
        echo 'fallo: ' . $e->getMessage() . "\n";
        exit(2);
    }
    echo $faltan === [] ? "vigilancia completa\n" : 'sin vigilar: ' . implode(', ', $faltan) . "\n";
    if ($cfg['apagada_si'] !== '' || $cfg['geo_base'] !== '') {
        $dice = ['no', 'SÍ (la caché del borde queda apagada)', 'SÍ (la caché del borde queda apagada hasta que se pongan al día los países, los idiomas o las redes)'];
        echo 'condición de apagado: ' . $dice[$condicion] . "\n";
    }
    exit($faltan === [] ? 0 : 1);
}

// Al pararlo (systemctl stop) apaga la caché del borde en el acto; si muere de golpe, la apaga el latido a los 3 s.
// Hay php.ini (Hestia, entre otros) con pcntl en disable_functions: entonces no se instala el aviso y la apaga el latido.
$prohibidas = array_map('trim', explode(',', (string) ini_get('disable_functions')));
if (function_exists('pcntl_async_signals') && array_intersect(['pcntl_async_signals', 'pcntl_signal'], $prohibidas) === []) {
    pcntl_async_signals(true);
    $alParar = function () use ($cfg): void {
        nginx($cfg, '/apagar');
        registro('parado: caché del borde apagada');
        exit(0);
    };
    pcntl_signal(SIGTERM, $alParar);
    pcntl_signal(SIGINT, $alParar);
}

// En milésimas: un reinicio en el mismo segundo tampoco repite versión.
$arranque = base_convert((string) (int) (microtime(true) * 1000), 10, 36);
$n = 0;
$version = '';
// Por qué se dio la versión de ahora, para /resumen.
$porQue = '';
$anterior = null;
$sano = false;
$apagada = false;
$pdo = null;
$tablas = '';
$eco = null;
$agrupado = ['pendiente' => [], 'ultima' => 0.0, 'suelto' => false];
$ultimoLatido = 0.0;
// Cuándo recibió Nginx de verdad el último latido (0: apagado a propósito o sin empezar).
$latidoDado = 0.0;
$ultimaRevision = 0.0;
$ultimoDiccionario = 0.0;
$medida = false;
$pausa = false;
// Los ficheros de módulos y temas: lo recorrido, su huella y el último «limpiar caché» visto.
$rastro = [];
$limpieza = '';
// Grupos de productos: lo último que se le dio a Nginx, y el eco pendiente.
$visto = [];
$cn = 0;
$ecoCubos = [];
$ecoCubosCuando = null;
// Cambios de hora pendientes: un segundo después del límite y otra vez un minuto más tarde (PrestaShop compara con la
// hora redondeada al minuto).
$saltos = [];
$ultimoLimite = 0.0;
// Lo último que se pidió reparar y cuándo: se vuelve a pedir si cambia lo que falta o cada 5 minutos.
$pedido = null;
$ultimoPedido = 0.0;
// Cuándo se pidió por última vez poner al día los países, los idiomas y las redes (0: ahora no hace falta).
$pedidoListas = 0.0;
// El último grupo de precios ajeno que se ha dicho en el registro.
$grupoVisto = 0;
$selloIdiomas = '';
registro('arranca: tienda ' . $cfg['tienda'] . ', contadores ' . $cfg['esquema'] . ', caché ' . $cfg['cache'] . ', cada '
    . $cfg['intervalo_ms'] . ' ms, eco ' . $cfg['eco_ms'] . ' ms' . ($cfg['apagada_si'] !== '' ? ', con condición de apagado' : '')
    . ($cfg['geo_base'] !== '' ? ', redes de ' . $cfg['geo_base'] : ''));

while (true) {
    $ahora = microtime(true);
    try {
        if ($pdo === null) {
            $pdo = conectar($cfg);
            $cfg['contadores'] = contadoresPrestaShop($pdo, $cfg);
            $precioPrevio = null;
            $comercialPrevio = null;
            $selloIdiomas = '';
            $ultimoLimite = 0.0;
            $ultimaRevision = 0.0;
            $ultimoDiccionario = 0.0;
        }
        if ($ahora - $ultimoDiccionario >= 1.0) {
            $huella = diccionario($pdo, $cfg);
            $ultimoDiccionario = $ahora;
            if ($huella !== $tablas) {
                // Una tabla nueva o rehecha puede haber llegado sin disparadores: se revisa ya, no dentro de 10 s.
                $tablas = $huella;
                $ultimaRevision = 0.0;
            }
            $condicion = condicionDeApagado($pdo, $cfg);
            if ($condicion !== 0) {
                if (!$pausa) {
                    registro('condición de apagado cumplida: caché del borde apagada');
                    $pausa = true;
                }
                // Cada segundo: apaga y dice a Nginx que el vigilante está en marcha y por qué no da versión.
                nginx($cfg, '/apagar?pausa=' . $arranque);
            } elseif ($pausa) {
                registro('condición de apagado ya no se cumple: caché del borde encendida con versión nueva');
                $pausa = false;
                $anterior = null;
            }
            if ($condicion !== 2) {
                $pedidoListas = 0.0;
            } elseif ($cfg['reparar'] !== '' && $ahora - $pedidoListas >= 300.0) {
                registro(pedirReparacion($cfg, ['países, idiomas o redes de la tienda'])
                    ? 'pedida a root la puesta al día de los países, los idiomas y las redes'
                    : 'no se puede dejar el aviso de reparación en ' . $cfg['reparar']);
                $pedidoListas = $ahora;
            }
        }
        if ($ahora - $ultimaRevision >= 10.0) {
            $t0 = microtime(true);
            $faltan = revisar($pdo, $cfg);
            if (!$medida) {
                registro(sprintf('autocomprobación en %.1f ms', (microtime(true) - $t0) * 1000));
                $medida = true;
            }
            $ultimaRevision = $ahora;
            if ($cfg['prestashop']) {
                $grupo = grupoAjeno(dirname($cfg['cache'], 2) . '/logs/cvd-grupo.log', time());
                if ($grupo > 0) {
                    nginx($cfg, '/aviso?g=' . $grupo);
                    if ($grupo !== $grupoVisto) {
                        registro('atención: a visitantes sin cuenta se les pone el grupo de precios ' . $grupo
                            . '; sus páginas no se guardan en la caché');
                    }
                }
                $grupoVisto = $grupo;
            }
            if ($faltan !== []) {
                // Para /resumen del control: qué falta. No apaga nada; eso va debajo.
                nginx($cfg, '/aviso?d=' . rawurlencode(implode('; ', array_slice($faltan, 0, 12))));
                if ($sano || !$apagada) {
                    registro('vigilancia incompleta, caché del borde apagada: ' . implode(', ', array_slice($faltan, 0, 12)));
                    $apagada = nginx($cfg, '/apagar');
                }
                $sano = false;
                if ($cfg['reparar'] !== '' && ($faltan !== $pedido || $ahora - $ultimoPedido >= 300.0)) {
                    if (pedirReparacion($cfg, $faltan)) {
                        registro('pedida a root la reparación de los disparadores');
                    } elseif ($pedido === null) {
                        registro('no se puede dejar el aviso de reparación en ' . $cfg['reparar']);
                    }
                    $pedido = $faltan;
                    $ultimoPedido = $ahora;
                }
            } elseif (!$sano) {
                registro('vigilancia completa: caché del borde encendida');
                $sano = true;
                $apagada = false;
                $anterior = null;
                $pedido = null;
            }
        }
        if ($cfg['rastrear'] && $cfg['prestashop']) {
            // La raíz de la tienda, tres carpetas por encima de var/cache/prod.
            $cfg['huella_ficheros'] = rastrear($rastro, dirname($cfg['cache'], 3), $ahora, 0.02, $limpieza);
        }
        if ($sano && !$pausa) {
            $actual = firma($pdo, $cfg, $tablas, $precioActual, $comercialActual);
            $motivo = [];
            if ($actual !== $anterior) {
                $motivo = $anterior === null ? ['inicio'] : array_keys(array_diff_assoc($actual, $anterior));
                if (in_array('traducciones', $cfg['contadores'], true)
                    && ($anterior === null || $actual['idiomas'] !== $anterior['idiomas'] || in_array('tablas', $motivo, true))) {
                    $selloIdiomas = versionIdiomas($pdo, $cfg);
                    $ultimoLatido = 0.0;
                }
                if (in_array('datos', $motivo, true)) {
                    if ($cfg['eco_ms'] > 0) {
                        $eco = $ahora + $cfg['eco_ms'] / 1000;
                    }
                }
                $anterior = $actual;
                $motivo = array_values(array_diff($motivo, ['idiomas']));
            } elseif ($eco !== null && $ahora >= $eco) {
                $motivo = ['eco'];
                $eco = null;
            }
            if ($cfg['prestashop']) {
                if (invalidacionComercial($comercialActual, $comercialPrevio, $motivo)) {
                    $motivo[] = 'comercial';
                }
                $comercialPrevio = $comercialActual;
                if (revisarCalendario($precioActual, $precioPrevio, $motivo, $ahora - $ultimoLimite)) {
                    $limite = proximoLimite($pdo, $cfg);
                    $precioPrevio = $precioActual;
                    $saltos[$limite + 1] = true;
                    $saltos[$limite + 61] = true;
                    $ultimoLimite = $ahora;
                }
                $pasados = array_filter(array_keys($saltos), function ($s) {
                    return $s <= time();
                });
                if ($pasados !== []) {
                    foreach ($pasados as $s) {
                        unset($saltos[$s]);
                    }
                    $motivo[] = 'hora';
                }
            }
            $motivo = agrupar($motivo, $agrupado, $ahora, (float) $cfg['agrupar']);
            if ($motivo === ['cubos']) {
                // Solo han cambiado unidades: se renuevan los grupos de esos productos y lo demás sigue guardado.
                $nuevos = cubos($pdo, $cfg);
                $cambiados = [];
                foreach ($nuevos as $id => $v) {
                    if (($visto[$id] ?? null) !== $v) {
                        $cambiados[] = $id;
                    }
                }
                if ($cambiados === []) {
                    // Ya se dieron en la vuelta anterior (la escritura llegó entre las dos lecturas).
                    $motivo = [];
                } else {
                    $marca = $arranque . '.' . base_convert((string) ++$cn, 10, 36);
                    if (avisarCubos($cfg, $cambiados, $marca)) {
                        $visto = $nuevos;
                        $motivo = [];
                        if ($cfg['eco_ms'] > 0) {
                            $ecoCubos = array_values(array_unique(array_merge($ecoCubos, $cambiados)));
                            $ecoCubosCuando = $ahora + $cfg['eco_ms'] / 1000;
                        }
                    } else {
                        $motivo[] = 'comercial';
                    }
                }
            }
            if ($ecoCubosCuando !== null && $ahora >= $ecoCubosCuando) {
                $marca = $arranque . '.' . base_convert((string) ++$cn, 10, 36);
                if (!avisarCubos($cfg, $ecoCubos, $marca)) {
                    $motivo[] = 'comercial';
                }
                $ecoCubos = [];
                $ecoCubosCuando = null;
            }
            if ($motivo !== []) {
                $n++;
                $version = $arranque . '.' . $n;
                $porQue = implode(',', $motivo);
                registro('versión ' . $version . ' (' . implode('+', $motivo) . ')');
                $ultimoLatido = 0.0;
                if ($cfg['cubos'] > 0) {
                    // Antes de dar la versión: lo que se escriba después de esta lectura llegará como grupo nuevo.
                    $visto = cubos($pdo, $cfg);
                }
            }
            $sello = selloFicheros($cfg['huella_ficheros'] ?? '', $actual['centinela'], $limpieza);
            $sello = $sello === '' ? '' : '&f=' . $sello;
            if ($ahora - $ultimoLatido >= 1.0 && nginx($cfg, '/v?v=' . $version . '&m=' . $porQue . $sello . '&l=' . $selloIdiomas)) {
                $ultimoLatido = $ahora;
                $momento = microtime(true);
                $hueco = huecoDeLatido($latidoDado, $momento);
                if ($hueco !== '') {
                    registro($hueco);
                }
                $latidoDado = $momento;
            }
        } else {
            $latidoDado = 0.0;
        }
    } catch (Throwable $e) {
        registro('fallo: ' . $e->getMessage());
        $pdo = null;
        $latidoDado = 0.0;
        if ($sano) {
            $apagada = nginx($cfg, '/apagar');
        }
        $sano = false;
        sleep(1);
    }
    usleep($cfg['intervalo_ms'] * 1000);
}
