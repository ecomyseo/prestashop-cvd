# Pieza «cvd»: caché versionada por datos delante de una tienda PrestaShop.
#
# Un borde de Nginx guarda las páginas que no dependen del visitante (portada, categorías, fichas, CMS, marcas y
# búsqueda) con una versión dentro de la clave. Disparadores de MariaDB suben un contador con cada escritura en las
# tablas de la tienda; un vigilante (PHP, servicio de systemd) lo mira cada 50 ms y, si cambia, da a Nginx una versión
# nueva: desde ese instante ninguna copia anterior se vuelve a servir. Si el vigilante deja de latir 3 s, todo va
# directo a PrestaShop, como sin caché.
#
# Puede haber una instancia por tienda (--nombre). Cada una crea, y «quitar» borra:
#   MariaDB   base de datos y usuario cvd_<nombre>; disparadores cvd_* en las tablas de la tienda
#   ficheros  /etc/optimizar/cvd-<nombre>.env,
#             /etc/systemd/system/cvd-{vigilante,webp,optimizador,calentador,urls}-<nombre>.service
#             y cvd-urls-<nombre>.timer, /etc/nginx/conf.d/optimizar-cvd-<nombre>.conf (borde),
#             optimizar-origen-<nombre>.conf (si crea el origen) u optimizar-origen-<nombre>-marca.conf (si ya había uno),
#             /opt/optimizar/cvd/{vigilante.php,webp.py,optimizador.py,calentador.py,cvd-urls.php,cvd-<nombre>.js,
#             marca-<nombre>.php},
#             el registro /var/log/nginx/optimizar-cvd-<nombre>.log y la carpeta de la caché
#             (con geolocalización, además /opt/optimizar/cvd/geo-<nombre>.conf: las redes del país de la tienda)
#   reparación  /etc/systemd/system/cvd-disparadores-<nombre>.{path,service} y una copia de este instalador en
#             /opt/optimizar/instalar: cuando un módulo crea una tabla o una columna, el vigilante lo ve, apaga la caché
#             y deja un aviso; root rehace los disparadores y la caché vuelve sola (el vigilante no puede: solo lee)
#   revisión  /etc/systemd/system/cvd-revisar-<nombre>.{timer,service}: cada 5 minutos mira que PHP siga cargando la
#             marca; si un panel ha rehecho el pool de PHP-FPM y se la ha llevado, la repone
#   paquetes  con --instalar-paquetes: brotli de Nginx, python3 y python3-pil (estos no se quitan)
#
# Las páginas valen hasta que cambia un dato que las pinta, sin plazo corto: todos los visitantes sin sesión, con o sin
# cookies de consentimiento, reciben la misma copia. Un pedido que solo resta unidades renueva únicamente las fichas de
# ese producto. El calentador mantiene guardadas las páginas que más se piden y recorre el resto con la máquina parada.
# El servidor público (el que tiene el certificado) no se toca: al terminar se enseña qué cambiar en él.

CVD_UNIDADES=/etc/systemd/system
CVD_OPT=$OPT_DIR/cvd
CVD_VIG=$CVD_OPT/vigilante.php
# La revisión periódica: que PHP siga cargando la marca y que las páginas salgan de la copia.
# shellcheck source=cvd-revisar.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/cvd-revisar.sh"
# Parámetros que no cambian la página según quién la pida: paginación, orden y búsqueda.
# Cada uno con la forma que puede tener: lo que no la cumpla va directo a PrestaShop y no se guarda, así nadie llena la
# caché inventando valores.
CVD_ARGS='page=[0-9]{1,4}|order=product\.[a-z_]{1,32}\.(asc|desc)|resultsPerPage=[0-9]{1,3}|q=[^&]{0,512}|s=[^&]{0,200}'
# Cuánto sirve el borde un fichero que puede cambiar sin cambiar de nombre antes de volver a preguntar al origen (en
# segundo plano). El navegador ya lo guarda una hora; los que llevan el contenido en el nombre, un mes.
CVD_VALIDEZ_FICHEROS=10m
# Cabeceras que el borde borra a todo visitante antes de preguntar a la tienda.
CVD_AJENAS='X-Forwarded-Host X-Forwarded-Port X-Forwarded-Server X-Original-URL X-Rewrite-URL Forwarded'
# Estas solo llegan a PrestaShop en las visitas directas: al llenar la copia compartida se vacían. Las de la segunda
# línea son las que Mobile_Detect (Context::isMobile) mira además del User-Agent: con una de ellas, un visitante de
# ordenador haría que se guardara la página de móvil en la copia de ordenador.
CVD_SOLO_DIRECTA='CF-Connecting-IP True-Client-IP X-Client-IP Fastly-Client-IP X-Cluster-Client-IP Client-IP CF-IPCountry Authorization X-Forwarded-Ssl SSL'
CVD_SOLO_DIRECTA+=' X-Wap-Profile Profile X-Wap-Clientid Wap-Connection X-OperaMini-Phone-UA X-Device-User-Agent X-Original-User-Agent X-Skyfire-Phone X-Bolt-Phone-UA Device-Stock-UA X-UCBrowser-Device-UA X-Mobile-Gateway X-Nokia-Gateway-Id X-Orange-Id X-Vodafone-3gpdpcontext X-Huawei-Userid UA-OS UA-CPU X-Att-Deviceid CloudFront-Is-Mobile-Viewer CloudFront-Is-Tablet-Viewer CloudFront-Is-Desktop-Viewer CloudFront-Is-SmartTV-Viewer'

# ¿Pasa el dominio público por Cloudflare? Con otro nombre que no sea un dominio, o sin salida, se da que no.
cvd_tras_cdn() {
    [[ "$1" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
    curl -sI --max-time 10 "https://$1/" 2>/dev/null | grep -iE '^(cf-ray:|server:[[:space:]]*cloudflare)' > /dev/null
}

# `esquema`.`prefijo<tabla>` de la tienda (los nombres ya están comprobados: solo letras, cifras y _).
cvd_t() { printf '`%s`.`%s%s`' "$CVD_BD" "$CVD_P" "$1"; }

# Multitienda: --tienda=ID (id_shop) dice de cuál de las tiendas de la base de datos es este borde. CVD_SHOP es ese número
# (vacío con una sola tienda) y CVD_F_TIENDA, el trozo de SQL que deja, en `configuration`, solo los valores de esa tienda,
# los de su grupo y los generales (en una consulta con name='...' y sin alias).
CVD_SHOP=''
CVD_F_TIENDA=''

# Deja las dos como las dejó --tienda al instalar la instancia cuyo fichero de entorno es $1 (vacías con una sola tienda). El
# filtro sale de la condición de apagado del vigilante, que siempre lo lleva. 22/12/2026: «reparar» no lo recordaba y rehacía
# las listas de países e idiomas con los de cualquiera de las tiendas; en cuanto no fueran los mismos, el vigilante no las
# daría por buenas y la caché se quedaría apagada.
cvd_tienda_instalada() {
    local linea re='AND \(id_shop = ([1-9][0-9]*) OR \(id_shop IS NULL AND \(id_shop_group IS NULL OR id_shop_group = [0-9]+\)\)\)'
    CVD_SHOP=''
    CVD_F_TIENDA=''
    linea=$(sed -n '/^CVD_APAGADA_SI=/{p;q}' "$1" 2>/dev/null || true)
    if [[ "$linea" =~ $re ]]; then
        CVD_SHOP=${BASH_REMATCH[1]}
        CVD_F_TIENDA=${BASH_REMATCH[0]}
    fi
}

# Las tablas de plantillas/excluidas-prestashop.txt, una por línea y sin prefijo (el fichero lleva varias por línea).
cvd_excluidas() {
    local linea t partes
    while IFS= read -r linea || [ -n "$linea" ]; do
        read -ra partes <<< "${linea%%#*}"
        for t in "${partes[@]}"; do
            if [[ "$t" =~ ^[A-Za-z0-9_]+$ ]]; then
                printf '%s\n' "$t"
            fi
        done
    done < "$PLANTILLAS/excluidas-prestashop.txt"
}

cvd_instancias() {
    local f
    for f in "$ESTADO_DIR"/cvd-*.estado; do
        [ -f "$f" ] || continue
        f=${f##*/cvd-}
        printf '%s\n' "${f%.estado}"
    done
}

cvd_reponer() {
    if [ -n "$1" ]; then
        reponer "$1"
    fi
}

# El aviso que deja el vigilante para pedir a root que rehaga los disparadores (en su RuntimeDirectory).
cvd_bandera() { printf '/run/cvd-vigilante-%s/reparar' "$1"; }

# SQL que escribe los DROP TRIGGER de los disparadores de cvd de la base $1 que cuentan en $2 (con $3, un filtro más).
# Solo los de nombre cvd_ con letras, cifras y _, que son los que pone cvd_bd: el nombre acaba en SQL que ejecuta root, y
# la tienda puede crear disparadores con el nombre que quiera, comillas invertidas incluidas (auditoría 08/12, S7).
cvd_sql_quitar_disparadores() {
    printf "SELECT CONCAT('DROP TRIGGER IF EXISTS \`%s\`.\`', TRIGGER_NAME, '\`;') FROM information_schema.TRIGGERS
 WHERE TRIGGER_SCHEMA='%s' AND TRIGGER_NAME REGEXP '^cvd_[A-Za-z0-9_]+\$' AND ACTION_STATEMENT LIKE '%%\`%s\`.version%%' %s" \
        "$1" "$1" "$2" "${3:-}"
}

# Tope de la reparación automática: el vigilante corre como el usuario de la tienda, así que su aviso lo puede escribir
# cualquier PHP de la web, y root no repite sin freno. Las 3 primeras de cada 10 minutos van al momento; después, una cada
# 2 minutos (no se pierde ningún aviso: espera). No se usa StartLimitBurst: al agotarse, systemd deja la unidad .path en
# fallo y ya no repara nadie.
cvd_reparar_turno() {
    local f=$ESTADO_DIR/cvd-$1.reparaciones ahora t cuantas=0 ultima=0 recientes='' espera
    mkdir -p "$ESTADO_DIR"
    chmod 700 "$ESTADO_DIR"
    ahora=$(date +%s)
    if [ -f "$f" ]; then
        while read -r t; do
            if [[ "$t" =~ ^[0-9]+$ ]] && [ $((ahora - t)) -lt 600 ]; then
                recientes+=$t$'\n'
                cuantas=$((cuantas + 1))
                ultima=$t
            fi
        done < "$f"
    fi
    espera=$((120 - (ahora - ultima)))
    if [ "$cuantas" -ge 3 ] && [ "$espera" -gt 0 ]; then
        decir "  cvd «$1»: $cuantas reparaciones en 10 minutos: esta espera $espera s"
        sleep "$espera"
        ahora=$(date +%s)
    fi
    printf '%s%s\n' "$recientes" "$ahora" > "$f"
}

# Una sola instalación, reparación o desinstalación de la misma instancia a la vez (hasta el final del proceso).
cvd_cerrojo() {
    mkdir -p "$ESTADO_DIR"
    chmod 700 "$ESTADO_DIR"
    exec 9>"$ESTADO_DIR/cvd-$1.cerrojo"
    if ! flock -w 900 9; then
        fallo "otra instalación o reparación de cvd «$1» lleva 15 minutos sin terminar: inténtalo cuando acabe"
    fi
}

# optimizar.sh reparar cvd --nombre=N: lo lanza, como root, cvd-disparadores-N.service cuando el vigilante deja su aviso
# (un módulo ha creado una tabla o una columna y la caché del borde se ha apagado). Pregunta al vigilante, con su mismo
# usuario y su mismo entorno, qué falta; solo si falta algo rehace los disparadores, la lista de excluidas y la huella de
# columnas (cvd_bd), y vuelve a preguntar. En cuanto el vigilante ve todo vigilado, enciende la caché él solo.
# Con geolocalización la misma unidad salta cuando cambia la base de IP: antes de nada se rehace la lista de redes.
cvd_reparar() {
    local n vig_u vig_g php r i salida mal=0
    n=$(op nombre)
    if [[ ! "$n" =~ ^[a-z][a-z0-9_]{0,15}$ ]]; then
        fallo "--nombre=${n:-} no es válido (optimizar.sh reparar cvd --nombre=NOMBRE)"
    fi
    # Solo con la que lanza systemd (la unidad lo dice): a mano no se espera.
    if [ -n "${CVD_REPARA_AUTO:-}" ]; then
        cvd_reparar_turno "$n"
    fi
    # El aviso se borra antes de nada: si mientras se repara aparece otra tabla, el vigilante deja otro y se repite.
    rm -f "$(cvd_bandera "$n")"
    cvd_cerrojo "$n"
    if ! estado_leer "cvd-$n" || [ -z "${E_INSTALADA:-}" ]; then
        decir "  cvd «$n» no está instalado del todo: no hay nada que reparar"
        return 0
    fi
    # Del fichero de la unidad y del de entorno, solo con sed: el de entorno no se carga en bash (CVD_APAGADA_SI lleva
    # comillas invertidas, que bash ejecutaría).
    vig_u=$(sed -n '/^User=/{s/^User=//p;q}' "${E_UNIDAD:-/nada}" 2>/dev/null || true)
    vig_g=$(sed -n '/^Group=/{s/^Group=//p;q}' "${E_UNIDAD:-/nada}" 2>/dev/null || true)
    php=$(sed -n '/^ExecStart=/{s/^ExecStart=\([^ ]*\).*/\1/p;q}' "${E_UNIDAD:-/nada}" 2>/dev/null || true)
    CVD_NCUBOS=$(sed -n 's/^CVD_CUBOS="\([0-9][0-9]*\)"$/\1/p' "${E_ENV:-/nada}" 2>/dev/null || true)
    if [ -z "$vig_u" ] || [ -z "$vig_g" ] || [ ! -x "$php" ] || [ -z "$CVD_NCUBOS" ] || [ -z "${E_ESQ:-}" ] ||
        [ ! -f "$CVD_VIG" ]; then
        fallo "no se puede leer el vigilante de «$n» (${E_UNIDAD:-?}, ${E_ENV:-?}): repite «optimizar.sh instalar cvd» con las mismas opciones"
    fi
    CVD_N=$n
    CVD_C=cvd_$n
    CVD_BD=$E_ESQ
    CVD_P=${E_P:-}
    cvd_tienda_instalada "$E_ENV"
    CVD_EXCLUIR=${E_EXCLUIR:-}
    CVD_CONFIG_IGNORAR=${E_CONFIG_IGNORAR:-}
    CVD_IGNORAR_COLUMNAS=${E_IGNORAR_COLUMNAS:-}
    # Con geolocalización, el mismo aviso llega cuando cambia la base de IP: la lista de redes se vuelve a sacar.
    if [ "${E_GEO:-0}" = 1 ]; then
        CVD_USUARIO=$vig_u
        cvd_geo_renovar || mal=1
    fi
    # Y cuando cambian los países o los idiomas de la tienda: sus dos listas.
    if [ -n "${E_PAIS_CONF:-}" ] && [ -n "${E_IDIOMA_CONF:-}" ]; then
        CVD_PAIS_NAV=${E_PAIS_NAV:-directo}
        CVD_SIN_IDIOMA=${E_SIN_IDIOMA:-directo}
        preparar_sql
        CVD_LEER_ENV=$E_ENV
        cvd_listas_renovar "$E_PAIS_CONF" "$E_IDIOMA_CONF" || mal=1
        CVD_LEER_ENV=''
    else
        aviso "cvd «$n» se instaló con una versión que no mira los países ni los idiomas del navegador: repite «optimizar.sh instalar cvd» con las mismas opciones"
    fi
    preparar_sql
    if ! cvd_listas_al_dia; then
        aviso "cvd «$n»: no se han podido poner al día las listas de tablas y claves que no renuevan la caché (se queda con las que tenía); repite la reparación en un rato"
        mal=1
    fi
    for ((i = 1; i <= 3; i++)); do
        r=0
        salida=$(systemd-run --quiet --wait --pipe --collect -p "User=$vig_u" -p "Group=$vig_g" \
            -p "EnvironmentFile=$E_ENV" -p "EnvironmentFile=-$ETC_DIR/cvd-$CVD_N.clave" "$php" -d opcache.enable_cli=0 "$CVD_VIG" --una 2>&1) || r=$?
        case $r in
        0)
            if [ "$i" -gt 1 ]; then
                bien "cvd «$n»: disparadores rehechos, todas las tablas vigiladas (la caché del borde vuelve sola)"
            else
                decir "  cvd «$n»: ya estaba todo vigilado"
            fi
            return "$mal"
            ;;
        1)
            decir "  cvd «$n», intento $i: ${salida:0:600}"
            preparar_sql
            if ! cvd_bd; then
                aviso "cvd «$n»: no se han podido rehacer los disparadores (arriba); la caché del borde sigue apagada"
                return 1
            fi
            sleep 2
            ;;
        *)
            aviso "cvd «$n»: el vigilante no ha podido mirar MariaDB (código $r): ${salida:0:600}"
            return 1
            ;;
        esac
    done
    aviso "cvd «$n»: tras 3 intentos sigue habiendo tablas sin vigilar (se cambian mientras tanto); se volverá a intentar con el próximo aviso"
    return 1
}

# Valor de configuración de PrestaShop (el de la tienda si lo tiene; si no, el general).
cvd_conf() {
    cvd_leer_tienda "SELECT value FROM $(cvd_t configuration) WHERE name='$1' $CVD_F_TIENDA
            ORDER BY id_shop IS NULL, id_shop_group IS NULL LIMIT 1" 2>/dev/null || true
}

# Cookies con las que la tienda pinta distinto la misma dirección: las dichas con --cookie-directa y las que se
# reconocen solas. Quien trae una va siempre directo a PrestaShop. Un módulo que pinte distinto según una cookie que
# cvd-marca.php no mire se añade con --cookie-directa; las que se puedan reconocer solas, debajo, junto a la de Panda.
CVD_COOKIES=()
cvd_cookies_directas() {
    local c lista=()
    CVD_COOKIES=()
    IFS=, read -ra lista <<< "$(op cookie-directa)"
    for c in "${lista[@]}"; do
        if [[ ! "$c" =~ ^[A-Za-z0-9_-]+$ ]]; then
            falta "--cookie-directa=$c: nombres de cookie (letras, números, - y _) separados por comas"
            continue
        fi
        CVD_COOKIES+=("$c")
    done
    # Temas de SunnyToo (Panda, Transformer): con el selector de lista o cuadrícula, PHP lee la cookie st_list_grid.
    if [ "$(cvd_conf STSN_PRODUCT_VIEW_SWITHER)" = 1 ] && [[ " ${CVD_COOKIES[*]} " != *' st_list_grid '* ]]; then
        CVD_COOKIES+=(st_list_grid)
    fi
}

# Las rutas propias de las páginas que se guardan, tal como las lee plantillas/rutas.php.
cvd_reglas_propias() {
    local vale="c.name REGEXP '^PS_ROUTE_(product|category|supplier|manufacturer|cms|cms_category)_rule\$'"
    cvd_leer_tienda "SELECT 'R', c.name, c.value FROM $(cvd_t configuration) c WHERE $vale AND c.value <> ''
            UNION SELECT 'R', c.name, l.value FROM $(cvd_t configuration) c
            JOIN $(cvd_t configuration_lang) l ON l.id_configuration = c.id_configuration WHERE $vale AND l.value <> ''" 2>/dev/null
}

# Un override de Dispatcher o de Link puede cambiar las direcciones sin dejar rastro en PS_ROUTE_* (05/12/2026: fichas sin
# número, «/producto.html», con la configuración de fábrica: no se guardaba ni una).
cvd_direcciones_cambiadas() {   # CARPETA DE LA TIENDA
    [ -f "$1/override/classes/Dispatcher.php" ] || [ -f "$1/override/classes/Link.php" ] || return 1
    [ "$(cvd_conf PS_REWRITING_SETTINGS)" = 1 ]
}

# Con direcciones propias (PS_ROUTE_* o un override) el borde no puede saber por la dirección qué es cada página: las que
# casan con ellas se intentan guardar y la marca confirma cuáles son públicas. Deja CVD_DERIVADAS y CVD_PRIVADAS.
cvd_rutas_propias() {   # CARPETA DE LA TIENDA, IDIOMAS
    local reglas paginas carpetas='' cambiadas='' salida tipo valor motivo d
    CVD_DERIVADAS=()
    CVD_PRIVADAS=()
    if ! reglas=$(cvd_reglas_propias); then
        aviso "no se han podido leer las rutas propias de la tienda (PS_ROUTE_*): si las tiene, esas páginas irán directas"
        return 0
    fi
    if cvd_direcciones_cambiadas "$1"; then
        cambiadas=$'G\t1'
    fi
    [ -n "$reglas$cambiadas" ] || return 0
    if [ "$CVD_MARCA" != 1 ] || { [ "$CVD_CREA_ORIGEN" != 1 ] && [ "$CVD_MARCA_MODO" != pool ]; }; then
        aviso "la tienda tiene direcciones propias (PS_ROUTE_* o un override de Dispatcher o Link) y para guardarlas PrestaShop tiene que confirmar cada página: hace falta la marca donde pide la caché (--marca=pool) o decirlas con --ruta-extra; así como está, van directas"
        return 0
    fi
    if ! paginas=$(cvd_leer_tienda "SELECT DISTINCT 'M', ml.url_rewrite FROM $(cvd_t meta) m
            JOIN $(cvd_t meta_lang) ml ON ml.id_meta = m.id_meta
            JOIN $(cvd_t lang) l ON l.id_lang = ml.id_lang AND l.active = 1
            WHERE ml.url_rewrite <> ''
            AND m.page NOT IN ('index','search','manufacturer','supplier','category','product','cms')" 2>/dev/null); then
        aviso "no se han podido leer las direcciones de las páginas de la tienda: las de sus rutas propias van directas"
        return 0
    fi
    for d in "$1"/*/; do
        [ -d "$d" ] || continue
        d=${d%/}
        carpetas+=$'C\t'${d##*/}$'\n'
    done
    if ! salida=$(printf '%s\n%s\n%s\n%s' "$reglas" "$cambiadas" "$paginas" "$carpetas" | "$PHP_CLI" -n "$PLANTILLAS/rutas.php" "$2"); then
        aviso "plantillas/rutas.php no ha podido convertir las rutas propias: esas páginas van directas"
        return 0
    fi
    while IFS=$'\t' read -r tipo valor motivo; do
        case "$tipo" in
        D) CVD_DERIVADAS+=("$valor") ;;
        P) CVD_PRIVADAS+=("$valor") ;;
        X) aviso "la ruta $valor no se puede guardar ($motivo): sus páginas van directas" ;;
        esac
    done <<<"$salida"
}

# Las líneas de los mapas del borde: añade a «rutas», «privadas» y «derivadas» de quien llama.
cvd_lineas_rutas() {
    local r
    for r in "${CVD_RUTAS[@]}" "${CVD_EXTRA[@]}"; do
        rutas+=${rutas:+$'\n'}"    \"~$r\" 1;"
    done
    for r in "${CVD_PRIVADAS[@]}"; do
        privadas+=${privadas:+$'\n'}"    \"~$r\" 1;"
    done
    # La clave es «ruta de fábrica, privada y dirección»: solo se deriva lo que no es ninguna de las dos (00).
    for r in "${CVD_DERIVADAS[@]}"; do
        derivadas+=${derivadas:+$'\n'}"    \"~^00${r#^}\" 1;"
    done
}

# Usuario con el que corre lo que dice la tienda: el dueño de parameters.php; si es root y otros pueden escribirlo, el de
# var/cache (nobody si también es root).
cvd_dueno_tienda() {
    local f=$CVD_RAIZ/app/config/parameters.php dueno
    dueno=$(stat -c %U "$f")
    if [ "$dueno" = root ] && [ -n "$(find "$f" -maxdepth 0 -perm /022)" ]; then
        dueno=$(stat -c %U "$CVD_RAIZ/var/cache")
        [ "$dueno" != root ] || dueno=nobody
    fi
    printf '%s\n' "$dueno"
}

# Base de datos de la tienda, leída de parameters.php con PHP y como su dueño: es código de la tienda y no se ejecuta
# como root. Da también el usuario y la clave con los que se leen sus tablas (cvd_leer_tienda); no se imprimen nunca.
cvd_parametros() {
    local f=$CVD_RAIZ/app/config/parameters.php dueno
    dueno=$(cvd_dueno_tienda)
    # shellcheck disable=SC2016
    (cd / && runuser -u "$dueno" -- "$PHP_CLI" -n -r '
        $p = include $argv[1];
        $p = is_array($p) && isset($p["parameters"]) ? $p["parameters"] : [];
        foreach (["database_name", "database_prefix", "database_host", "database_port", "database_user", "database_password"] as $k) {
            echo $k, "=", str_replace(["\n", "\r"], "", (string) ($p[$k] ?? "")), "\n";
        }' -- "$f")
}

# ¿Escucha en esa dirección uno de los ficheros de Nginx de esta misma instancia? (reinstalar encima no es un choque)
cvd_propio() {
    local f
    for f in "$NGINX_CONFD/optimizar-cvd-$CVD_N.conf" "$NGINX_CONFD/optimizar-origen-$CVD_N.conf" \
        "$NGINX_CONFD/optimizar-origen-$CVD_N-marca.conf"; do
        if [ -f "$f" ] && awk -v d="$1" '$1 == "listen" { x = $2; sub(/;$/, "", x); if (x == d) e = 1 } END { exit !e }' "$f"; then
            return 0
        fi
    done
    return 1
}

# ¿Puede el optimizador dar las páginas en brotli? Con la biblioteca del sistema (la de curl y Apache), sin tocar Nginx.
cvd_brotli_optimizador() {
    [ "$CVD_OPTIMIZADOR" != no ] && "$CVD_PYTHON_OPT" -I -c '
import ctypes
b = ctypes.CDLL("libbrotlienc.so.1")
b.BrotliEncoderCompress, b.BrotliEncoderMaxCompressedSize' > /dev/null 2>&1
}

# Memoria máxima de la unidad del optimizador: los procesos que va a usar (la misma cuenta que hace optimizador.py:
# auto = la mitad de los núcleos hasta 8, y nunca más de los que caben en un cuarto de la memoria libre a 200 MB) por
# 350 MB cada uno y 150 MB del padre.
cvd_opt_memoria() {
    local p=$1 nuc libre
    nuc=$(nproc 2>/dev/null || echo 1)
    libre=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)
    if [ "$p" = auto ]; then
        p=$((nuc / 2)); [ "$p" -gt 8 ] && p=8
    fi
    [ "$p" -ge 1 ] || p=1
    if [ -n "$libre" ] && [ $((libre / 4 / 200)) -ge 1 ] && [ "$p" -gt $((libre / 4 / 200)) ]; then
        p=$((libre / 4 / 200))
    fi
    echo "$((p * 350 + 150))M"
}

# cvd_libre DIRECCIÓN ANTERIOR OPCIÓN: cuenta un problema si otro programa ya escucha en ese puerto.
cvd_libre() {
    if [ "$1" = "$2" ] || ! escuchando "$1"; then
        return 0
    fi
    if [ "$CVD_PREVIO" = 1 ] && cvd_propio "$1"; then
        return 0
    fi
    falta "el puerto de $1 ya lo usa otro programa (--$3)"
}

# El fastcgi_pass del servidor de Nginx que escucha en ese puerto (el origen que ya había), leído de «nginx -T».
cvd_fastcgi_del_origen() {
    printf '%s\n' "$NGINX_T" | awk -v p="$1" '
        function cerrar() { if (escucha && pase != "" && fuera == "") fuera = pase; en = 0 }
        /^# configuration file / { if (en) cerrar(); prof = 0; next }
        {
            l = $0
            sub(/#.*/, "", l)
            if (!en && l ~ /(^|[ \t;{}])server[ \t]*\{/) { en = 1; sprof = prof; escucha = 0; pase = "" }
            if (en && l ~ /^[ \t]*listen[ \t]/ && l ~ ("[ \t:]" p "([ \t;]|$)")) escucha = 1
            if (en && pase == "" && l ~ /^[ \t]*fastcgi_pass[ \t]/) {
                x = l
                sub(/^[ \t]*fastcgi_pass[ \t]+/, "", x)
                sub(/[ \t]*;.*$/, "", x)
                pase = x
            }
            prof += gsub(/\{/, "{", l) - gsub(/\}/, "}", l)
            if (en && prof <= sprof) cerrar()
        }
        END { if (en) cerrar(); print fuera }'
}

# ¿Se puede poner brotli con apt sin tocar Nginx? Con un Nginx de otra procedencia, apt querría cambiarlo por el suyo.
cvd_apt_nginx() {
    local sim
    command -v apt-get >/dev/null 2>&1 || return 1
    sim=$(LC_ALL=C apt-get -s -o Debug::NoLocking=1 install --no-install-recommends libnginx-mod-http-brotli-filter 2>/dev/null) || return 1
    ! printf '%s\n' "$sim" | grep -E '^(Inst|Remv) ' | grep -Ev '^Inst libnginx-mod-http-brotli-filter ' | grep . >/dev/null
}

# Los ficheros de pool que afectan a la tienda: el suyo y los trozos sin cabecera [nombre] de la misma carpeta (siguen
# el pool anterior). El pool de otra web no la toca. Sin saber cuál es el suyo, se miran todos.
cvd_pools_de_la_tienda() {
    local f
    if [ ! -f "${PHP_POOL:-}" ]; then
        printf '%s\n' "$(dirname "${PHP_POOL:-/dev/null}")"/*.conf
        return 0
    fi
    printf '%s\n' "$PHP_POOL"
    for f in "$(dirname "$PHP_POOL")"/*.conf; do
        if [ -f "$f" ] && [ "$f" != "$PHP_POOL" ] && ! grep -qs '^[[:space:]]*\[' "$f"; then
            printf '%s\n' "$f"
        fi
    done
}

# El fichero que PHP-FPM ya carga delante de cada página con auto_prepend_file (php.ini, conf.d, el pool de la tienda,
# su .user.ini y el php.ini de la pieza php-compilado), o nada. Las líneas comentadas y los valores vacíos o «none» no
# cuentan, y la marca de esta misma instancia (la que deja --marca=pool en el pool) tampoco.
cvd_prepend_previo() {
    local pools
    mapfile -t pools < <(cvd_pools_de_la_tienda)
    grep -hsE '^[[:space:]]*(php_(admin_)?value\[auto_prepend_file\]|auto_prepend_file)[[:space:]]*=' \
        "${PHP_INI_FPM:-/dev/null}" "${PHP_CONFD:-/dev/null}"/*.ini "${pools[@]}" \
        "$1/.user.ini" "${ETC_DIR:-/etc/optimizar}/php-compilado.ini" 2>/dev/null | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$//; s/^"(.*)"$/\1/' |
        grep -Evx '|none' | grep -Fvx "${CVD_OPT:-/nada}/marca-${CVD_N:-nada}.php" |
        grep -Fvx "$(dirname "$1")/.optimizar-cvd/marca-${CVD_N:-nada}.php" | head -n 1 || true
}

# La marca puesta en el pool de PHP-FPM (--marca=pool) es un bloque de tres líneas, entre dos comentarios con el nombre
# de la instancia. cvd_pool_quitar POOL NOMBRE lo quita (no tenerlo no es un fallo; a medias, sí, y no toca nada). El
# fichero se reescribe con cat: conserva su dueño y sus permisos.
cvd_pool_quitar() {
    local pool=$1 n=$2 abre cierra a c tmp r=1
    abre="^[;#] >>> optimizar\\.sh cvd $n: "
    cierra="^[;#] <<< optimizar\\.sh cvd $n\$"
    [ -f "$pool" ] || return 1
    a=$(grep -cE "$abre" "$pool" || true)
    c=$(grep -cE "$cierra" "$pool" || true)
    if [ "$a" = 0 ] && [ "$c" = 0 ]; then
        return 0
    fi
    if [ "$a" != 1 ] || [ "$c" != 1 ]; then
        return 1
    fi
    a=$(grep -nE "$abre" "$pool" | cut -d: -f1)
    c=$(grep -nE "$cierra" "$pool" | cut -d: -f1)
    [ "$c" = $((a + 2)) ] || return 1
    tmp=$(mktemp) || return 1
    if sed "${a},${c}d" "$pool" > "$tmp" && cat "$tmp" > "$pool"; then
        r=0
    fi
    rm -f "$tmp"
    return $r
}

cvd_es_apache() { [[ "$1" == /var/www/vhosts/system/*/conf/vhost_ssl.conf ]]; }

cvd_apache_aplicar() {
    local dom=${1#/var/www/vhosts/system/}
    plesk sbin httpdmng --reconfigure-domain "${dom%%/*}" && sleep 8
}

# cvd_pool_poner POOL NOMBRE MARCA: pone el bloque al final del pool (o lo rehace).
cvd_pool_poner() {
    local pool=$1 n=$2 marca=$3 tmp r=1 c=';' linea="php_admin_value[auto_prepend_file] = $3"
    # En Plesk no vale ni el pool (Plesk lo rehace) ni un .user.ini en la tienda (alcanza a los demás dominios que
    # compartan la carpeta): va en las directivas de Apache del dominio.
    if cvd_es_apache "$pool"; then
        c='#'
        linea="ProxyFCGISetEnvIf \"true\" PHP_VALUE \"auto_prepend_file=$marca\""
        [ -f "$pool" ] || { : > "$pool" && chmod 644 "$pool"; } || return 1
    fi
    cvd_pool_quitar "$pool" "$n" || return 1
    tmp=$(mktemp) || return 1
    if cat "$pool" > "$tmp" && { [ -z "$(tail -c 1 "$tmp")" ] || echo >> "$tmp"; } &&
        printf '%s >>> optimizar.sh cvd %s: marca de visitantes\n%s\n%s <<< optimizar.sh cvd %s\n' \
            "$c" "$n" "$linea" "$c" "$n" >> "$tmp" && cat "$tmp" > "$pool"; then
        r=0
    fi
    rm -f "$tmp"
    return $r
}

# cvd_fpm_acepta BINARIO SERVICIO: si PHP-FPM acepta su configuración tal como está ahora.
cvd_fpm_acepta() {
    local salida conf
    conf=$(systemctl show -p ExecStart --value "$2" 2>/dev/null |
        sed -n 's/.*[[:space:]]--fpm-config[[:space:]]\+\([^ ;]*\).*/\1/p' | head -n 1 || true)
    if ! salida=$("$1" ${conf:+--fpm-config "$conf"} -t 2>&1); then
        aviso "PHP-FPM no acepta su configuración: $(printf '%s\n' "$salida" | tail -n 3)"
        return 1
    fi
}

# cvd_fpm_recargar BINARIO SERVICIO: recarga PHP-FPM solo si acepta su configuración.
cvd_fpm_recargar() {
    if [ -n "${3:-}" ] && cvd_es_apache "$3"; then
        cvd_apache_aplicar "$3" || return 1
    fi
    cvd_fpm_acepta "$1" "$2" || return 1
    systemctl reload "$2"
}

# cvd_marca_activar DESTINO PREVIO BINARIO SERVICIO: hace efectiva la marca recién apuntada (PREVIO: cómo estaba el
# fichero). En Plesk va en las directivas de Apache y PHP-FPM no cambia: recargarlo cortaba las peticiones en curso (503)
# de los dominios de ese PHP. Con el fichero igual que antes, tampoco se rehace Apache.
cvd_marca_activar() {
    if cvd_es_apache "$1"; then
        [ "$2" = "$(cat "$1")" ] || cvd_apache_aplicar "$1"
    else
        cvd_fpm_recargar "$3" "$4"
    fi
}

# cvd_marca_fuera NOMBRE POOL BINARIO SERVICIO MARCA: quita la marca del pool y recarga PHP-FPM. Falla si no puede, o si
# algún pool la sigue nombrando: entonces el fichero de la marca no se debe borrar, o ninguna página PHP funcionaría.
cvd_marca_fuera() {
    local servicio=$4 f
    if php_compilado_sirve "$servicio"; then
        servicio=optimizar-php-fpm
    fi
    [ -n "$5" ] && [ -n "$servicio" ] || return 1
    # El pool apuntado y, por si se ha renombrado o ya no está (la tienda pasó a otra versión de PHP), cualquier otro de
    # su carpeta que nombre la marca.
    for f in "$2" "$(dirname "$2")"/*.conf; do
        grep -qsF "$5" "$f" || continue
        cvd_pool_quitar "$f" "$1" || return 1
        if grep -qsF "$5" "$f"; then
            return 1
        fi
    done
    # Un PHP-FPM que no está en marcha (esa versión se quitó) no tiene procesos con la marca cargada.
    if ! systemctl is-active --quiet "$servicio" 2>/dev/null; then
        return 0
    fi
    cvd_fpm_recargar "$3" "$servicio" "$2" || return 1
    # La recarga es ordenada: se deja acabar a los procesos de antes, que todavía la cargan.
    sleep 2
}

# La versión y la pausa (el arranque del vigilante que la dice) en lo que contesta /estado ($1).
cvd_version_de() { printf '%s' "$1" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'; }
cvd_pausa_de() { printf '%s' "$1" | sed -n 's/.*"pausa":"\([^"]*\)".*/\1/p'; }

# La clave con la que se reconocen entre sí las piezas de la instancia: el control, los compresores y el origen que
# crea cvd contestan 403 sin ella. Está en $ETC_DIR/cvd-N.clave (solo root) y, para Nginx, en
# $NGINX_CONFD/optimizar-clave-N.conf, que va aparte para que siga puesta si la guardia njs sustituye el borde.
cvd_clave() {
    sed -n 's/^CVD_SECRETO=//p' "$ETC_DIR/cvd-${CVD_N:-}.clave" 2>/dev/null || true
}

# curl con la clave: va por la entrada, no en la orden, para que no salga en la lista de procesos.
cvd_curl() {
    printf 'header = "X-Cvd-Clave: %s"\n' "$(cvd_clave)" | curl -K - "$@"
}

# Al origen, solo si es el nuestro: la tienda que ya había no tiene por qué ver la clave.
cvd_curl_origen() {
    if [ "${CVD_CREA_ORIGEN:-0}" = 1 ]; then
        cvd_curl "$@"
    else
        curl "$@"
    fi
}

# Crea la clave si no la hay (también al actualizar una instalación anterior) y la deja puesta para Nginx.
cvd_clave_crear() {
    local f=$ETC_DIR/cvd-$CVD_N.clave conf=$NGINX_CONFD/optimizar-clave-$CVD_N.conf s
    # En un servidor limpio /etc/optimizar aún no existe (lo creaba más tarde el .env): sin esto la clave no se escribe.
    install -d -m 755 "$ETC_DIR" || return 1
    s=$(cvd_clave)
    if [[ ! "$s" =~ ^[0-9a-f]{64}$ ]]; then
        s=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
        [[ "$s" =~ ^[0-9a-f]{64}$ ]] || return 1
    fi
    (
        umask 077
        printf 'CVD_SECRETO=%s\n' "$s" > "$f.tmp" && mv -f "$f.tmp" "$f" &&
            printf 'map "" $cvd_%s_clave { default "%s"; }\n' "$CVD_N" "$s" > "$conf.tmp" && mv -f "$conf.tmp" "$conf"
    )
}

# Los ficheros de configuración del servidor web, fuera de los de cvd, que mandan peticiones al puerto $1: con la clave
# puesta recibirían 403. Las demás carpetas ($2...) son las de la distribución y las de los paneles.
cvd_otros_al_origen() {
    local puerto=$1
    shift
    grep -rlsE --exclude-dir=logs --exclude='*.log*' --exclude='*.bak' --exclude='*.antes' --exclude='*.orig' \
        --exclude='*~' --exclude='*.dpkg-*' "^[^#]*(127\.0\.0\.1|localhost|\[::1\]):${puerto}([^0-9]|\$)" "$@" 2>/dev/null |
        grep -v '/optimizar-' || true
}

# El control y, si es nuestro, el origen: 403 sin la clave; el control, 200 con ella.
cvd_puertas() {
    local r
    r="$(cvd_sin_clave "http://$CVD_CONTROL/estado") $(cvd_curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$CVD_CONTROL/estado")"
    [ "$r" = '403 200' ] || { printf 'el control contesta «%s» sin y con la clave, no «403 200»' "$r"; return 1; }
    [ "$CVD_CREA_ORIGEN" = 1 ] || return 0
    r=$(cvd_sin_clave -H "Host: $CVD_HOST" "http://$CVD_ORIGEN/")
    [ "$r" = 403 ] || { printf 'el origen contesta %s sin la clave, no 403' "$r"; return 1; }
}
cvd_sin_clave() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" || true; }

# La guardia njs instalada es una copia: la de antes preguntaría al control sin la clave, daría la caché por rota y
# dejaría un modo directo sin ella (la tienda contestaría 403). Se renueva antes de recargar Nginx.
cvd_guardia_actualizar() {
    local g=${GUARDIA_LIB:-/usr/local/lib/optimizar-njs}/guardia.sh
    [ -f "$g" ] || return 0
    sed 's/\r$//' "$PLANTILLAS/../guardia-njs.sh" > "$g.tmp" && chmod 755 "$g.tmp" && mv -f "$g.tmp" "$g"
}

# Espera a que el vigilante recién arrancado se haga ver en Nginx ($1: lo que contestaba /estado antes de arrancarlo):
# con una versión nueva o, si la condición de apagado se cumple (entonces no habrá versión por mucho que se espere),
# diciendo que está en pausa, y entonces deja CVD_EN_PAUSA=1. Devuelve 1 si en 30 s no pasa ninguna de las dos cosas.
cvd_vigilante_esperar() {
    local i version pausa
    CVD_EN_PAUSA=0 CVD_ESTADO=''
    for ((i = 0; i < 30; i++)); do
        CVD_ESTADO=$(cvd_curl -s --max-time 2 "http://$CVD_CONTROL/estado" 2>/dev/null || true)
        version=$(cvd_version_de "$CVD_ESTADO")
        if [ -n "$version" ]; then
            if [ "$version" != "$(cvd_version_de "$1")" ]; then
                return 0
            fi
        else
            pausa=$(cvd_pausa_de "$CVD_ESTADO")
            if [ -n "$pausa" ] && [ "$pausa" != "$(cvd_pausa_de "$1")" ]; then
                CVD_EN_PAUSA=1
                return 0
            fi
        fi
        sleep 1
    done
    return 1
}

# Por qué está la caché apagada, para contarlo.
cvd_motivo_apagada() {
    if [ "${CVD_GEO_APAGADA:-0}" = 1 ]; then
        printf 'la geolocalización activada no se puede atender (arriba)'
    elif [ "$(cvd_conf PS_SHOP_ENABLE)" = 0 ]; then
        printf 'la tienda está en mantenimiento'
    elif [ "${CVD_GEO:-0}" = 1 ] && [ "$(cvd_geo_firma "$CVD_MMDB")" != "$CVD_GEO_FIRMA" ]; then
        printf 'la base de IP ha cambiado mientras se instalaba y hay que volver a sacar las redes'
    else
        printf 'se cumple la condición de apagado: «journalctl -u cvd-vigilante-%s»' "$CVD_N"
    fi
}

# En mantenimiento PrestaShop contesta 503 a quien no esté en su lista de direcciones. Sin 127.0.0.1 en ella no se puede
# comprobar nada de lo que se instala: sale con 0 en ese caso.
cvd_mantenimiento_cerrado() {
    local ips
    [ "$(cvd_conf PS_SHOP_ENABLE)" = 0 ] || return 1
    ips=",$(cvd_conf PS_MAINTENANCE_IP | tr -d '[:space:]'),"
    [[ "$ips" != *,127.0.0.1,* ]]
}

# La portada pedida al borde con la caché apagada tiene que contestar como el origen: si no, pasar la tienda al borde la
# rompería.
cvd_borde_como_origen() {
    local borde origen
    origen=$(cvd_codigo_origen)
    borde=$(cvd_portada | sed -n 's#^HTTP/[0-9.]* \([0-9]*\).*#\1#p' | tail -n 1 || true)
    if [ -n "$borde" ] && [ "$borde" = "$origen" ] && [[ ! "$borde" =~ ^5 ]]; then
        bien "con la caché apagada, el borde contesta la portada como el origen (HTTP $borde)"
    else
        cvd_deshacer "con la caché apagada, el borde contesta la portada con HTTP ${borde:-nada} y el origen con ${origen:-nada}"
    fi
}

# El código HTTP de la portada ($1: otra ruta) pedida al origen, sin cookies y con la misma X-Real-IP que le pasa el
# borde en las comprobaciones.
cvd_codigo_origen() {
    cvd_curl_origen -s -o /dev/null -w '%{http_code}' --max-time 60 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
        -H 'X-Real-IP: 127.0.0.1' "http://$CVD_ORIGEN${1:-${CVD_PORTADA:-/}}" 2>/dev/null || true
}

# El origen que ya había en CVD_ORIGEN tiene que dar la portada de la tienda. Con dos o más idiomas mira también si «/»,
# sin prefijo, sirve páginas (algún módulo quita el del idioma por defecto): entonces las direcciones sin idioma no pueden
# ir directas. Deja en CVD_COD_ORIGEN el código de la portada y, si la buena es «/», la pone en CVD_PORTADA.
cvd_origen_existente() {
    local raiz200=0
    CVD_COD_ORIGEN=$(cvd_codigo_origen)
    if [ "$CVD_PORTADA" != / ] && [ "$(cvd_codigo_origen /)" = 200 ]; then
        raiz200=1
        if [ "$CVD_COD_ORIGEN" != 200 ]; then
            CVD_PORTADA=/ CVD_COD_ORIGEN=200
        fi
    fi
    if [ "$CVD_COD_ORIGEN" = 503 ] && [ "$(cvd_conf PS_SHOP_ENABLE)" = 0 ]; then
        falta "la tienda está en mantenimiento y en $CVD_ORIGEN contesta 503 aun con 127.0.0.1 permitida: ábrela, o añade a las direcciones de mantenimiento la dirección con la que el servidor llega a ese origen, y repite"
    elif [ "$CVD_COD_ORIGEN" != 200 ]; then
        falta "en $CVD_ORIGEN$CVD_PORTADA responde algo que no da la portada de la tienda (HTTP ${CVD_COD_ORIGEN:-nada}; si es 301, no pasa X-Forwarded-Proto a PHP como HTTPS): elige un --origen libre y se crea uno"
    elif [ "$raiz200" = 1 ] && [ "$CVD_SIN_IDIOMA" = directo ]; then
        falta "la tienda tiene varios idiomas y sirve páginas en «/», sin prefijo de idioma: con --sin-idioma=directo irían siempre a PrestaShop. Usa --sin-idioma=compartido (se cachean y se contestan igual a todos los navegadores)"
    else
        bien "la tienda ya responde sin caché en $CVD_ORIGEN: se usa como origen y no se toca"
    fi
}

# --marca=pool: la marca entra en el PHP-FPM que sirve la tienda ($1: instancia, $2: la marca). Se activa al final, con
# todo lo demás ya puesto, y si la portada del origen deja de responder como antes, se quita y CVD_MARCA queda en 0.
cvd_marca_en_pool() {
    local antes despues previo destino=${CVD_MARCA_EN:-$PHP_POOL}
    antes=$(cvd_codigo_origen)
    previo=$(cat "$destino" 2>/dev/null || true)
    if ! cvd_pool_poner "$destino" "$1" "$2"; then
        cvd_deshacer "no he podido apuntar la marca en $destino (¿un bloque de optimizar.sh a medias?)"
    fi
    if ! cvd_marca_activar "$destino" "$previo" "$PHP_FPM_BIN" "$PHP_SERVICIO"; then
        cvd_marca_fuera "$1" "$destino" "$PHP_FPM_BIN" "$PHP_SERVICIO" "$2" || true
        cvd_deshacer "PHP-FPM no se recarga con la marca en $destino (arriba)"
    fi
    sleep 2
    despues=$(cvd_codigo_origen)
    if [ "$despues" = "$antes" ] && [[ "$despues" =~ ^[1-4][0-9][0-9]$ ]]; then
        bien "marca en $destino: el origen sigue respondiendo $despues"
        return 0
    fi
    cvd_marca_fuera "$1" "$destino" "$PHP_FPM_BIN" "$PHP_SERVICIO" "$2" ||
        cvd_deshacer "con la marca el origen responde ${despues:-nada} (antes ${antes:-nada}) y no he podido quitarla del pool"
    CVD_MARCA=0
    # Apuntado como «pool», la revisión de cada 5 minutos la volvería a poner.
    estado_poner "cvd-$1" MARCA_MODO no
    aviso "con la marca en el pool, el origen responde ${despues:-nada} (antes ${antes:-nada}): se ha quitado y los visitantes con cookie de PrestaShop irán siempre directos"
}

# La tienda falla con la marca ya puesta ($1: instancia; $2: la marca; $3: lo que ha contestado): se quita de donde esté y se
# apunta, para que la revisión de cada 5 minutos no la vuelva a poner. Repetir la instalación la prueba otra vez.
cvd_marca_retirar() {
    if [ "$CVD_MARCA_MODO" = pool ]; then
        cvd_marca_fuera "$1" "${CVD_MARCA_EN:-$PHP_POOL}" "$PHP_FPM_BIN" "$PHP_SERVICIO" "$2" ||
            cvd_deshacer "con la marca, PrestaShop responde HTTP ${3:-nada} y no he podido quitarla del pool"
    else
        cvd_origenes ''
        nginx_probar_y_recargar || cvd_deshacer "Nginx no acepta el servidor de visitas directas sin la marca (arriba)"
    fi
    estado_poner "cvd-$1" MARCA_MODO no
}

# --marca=pool: el pool de la tienda es un fichero de una sola sección y PHP puede leer la marca.
cvd_pool_comprobar() {
    local secciones
    if [ ! -f "${PHP_POOL:-}" ]; then
        falta "--marca=pool: no encuentro el pool de PHP-FPM ${PHP_POOL:-} (--php-pool)"
        return 0
    fi
    secciones=$(grep -cE '^[[:space:]]*\[[^]]+\][[:space:]]*$' "$PHP_POOL" || true)
    if [ -z "${PANEL:-}" ] && [ "$secciones" != 1 ]; then
        falta "--marca=pool: $PHP_POOL tiene $secciones secciones y tiene que tener una sola, la de la tienda"
    fi
    if php_compilado_sirve "${PHP_SERVICIO:-}"; then
        falta "--marca=pool: PHP-FPM es el de la pieza php-compilado; con él usa --marca=origen"
    elif [ ! -x "${PHP_FPM_BIN:-}" ]; then
        falta "--marca=pool: no encuentro ${PHP_FPM_BIN:-el binario de PHP-FPM} para comprobar el pool antes de recargar"
    fi
    if ! cvd_marca_carpeta "${1:-}"; then
        falta "--marca=pool: open_basedir ($CVD_BASEDIR) no deja a PHP leer $CVD_OPT: añade esa carpeta o usa --marca=no"
    fi
}

# Dónde puede leer PHP la marca ($1: raíz de la tienda): en /opt o, con un open_basedir que no lo deja (Plesk y cPanel
# lo ponen siempre), en una carpeta junto a la raíz, fuera de la web. Lo deja en CVD_MARCA_DIR; falla si no hay ninguna.
cvd_marca_carpeta() {
    local mdir
    CVD_MARCA_DIR=$CVD_OPT
    if cvd_basedir_deja "$CVD_OPT"; then
        return 0
    fi
    [ -n "${1:-}" ] || return 1
    mdir=$(dirname "$1")/.optimizar-cvd
    cvd_basedir_deja "$mdir" || return 1
    CVD_MARCA_DIR=$mdir
}

# La carpeta de la marca fuera de /opt está donde el usuario de la tienda puede escribir: si ya hay algo con ese nombre y
# no es una carpeta de root (un enlace a /etc, por ejemplo), no se escribe nada en ella.
cvd_marca_dir_libre() {
    [ ! -L "$1" ] || return 1
    [ ! -e "$1" ] || { [ -d "$1" ] && [ "$(stat -c %u "$1")" = 0 ]; }
}

# El open_basedir que PHP aplica a la tienda (pool, php.ini y conf.d) o nada. Lo deja en CVD_BASEDIR.
cvd_basedir_del_pool() {
    CVD_BASEDIR=$(grep -hsE '^[[:space:]]*(php_(admin_)?value\[open_basedir\]|open_basedir)[[:space:]]*=' \
        "${PHP_POOL:-/dev/null}" "${PHP_INI_FPM:-/dev/null}" "${PHP_CONFD:-/dev/null}"/*.ini 2>/dev/null |
        sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]+$//; s/^"(.*)"$/\1/' | grep -Evx '|none' | head -n 1 || true)
}

# cvd_basedir_deja CARPETA: ¿puede leerla PHP con el open_basedir de la tienda? (sin open_basedir, sí).
cvd_basedir_deja() {
    local e entradas
    cvd_basedir_del_pool
    if [ -z "$CVD_BASEDIR" ]; then
        return 0
    fi
    IFS=: read -ra entradas <<< "$CVD_BASEDIR"
    for e in "${entradas[@]}"; do
        if [ -n "$e" ] && [[ "$1/" == "$e"* ]]; then
            return 0
        fi
    done
    return 1
}

# ¿Llevan las fichas de la portada el número del producto en la dirección? El borde lo saca de ahí para renovar solo las
# fichas del producto que se vende. Cada enlace .html de la tienda en la portada tiene que ser /NÚMERO-nombre.html (con
# o sin atributo y código de barras) y el nombre, el de ese producto en la base de datos: en una tienda sin número en la
# dirección, «/100-pipas.html» no es el producto 100.
cvd_fichas_con_id() {   # DIRECCIÓN DEL ORIGEN
    local pagina h ruta ids='' i resto corto id nombre vale filas
    local -a numeros=() restos=() sueltos=()
    pagina=$(cvd_curl_origen -s --compressed --max-time 60 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
        -A 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36' \
        "$1${CVD_PORTADA:-/}" 2>/dev/null) || return 1
    while IFS= read -r h; do
        h=${h#href=\"}
        h=${h%\"}
        h=${h%%\?*}
        h=${h%%#*}
        h=${h#https:}
        h=${h#http:}
        case "$h" in
        "//$CVD_HOST/"*) h=${h#"//$CVD_HOST"} ;;
        //*) continue ;;
        /*) ;;
        *) continue ;;
        esac
        printf -v ruta '%b' "${h//%/\\x}"
        if [[ ! "$ruta" =~ /([0-9]{1,9})-([^/]*)\.html$ ]]; then
            # Sin número puede no ser una ficha (la categoría de ejemplo de un blog, 18/12/2026): se mira abajo en la
            # base si algún producto se llama así. Un nombre que no se pueda entrecomillar sin riesgo, no se da por bueno.
            [[ "$ruta" =~ /([A-Za-z0-9_-]{1,128})\.html$ ]] || return 1
            sueltos+=("${BASH_REMATCH[1]}")
            continue
        fi
        numeros+=("$((10#${BASH_REMATCH[1]}))")
        restos+=("${BASH_REMATCH[2]}")
        ids+=${ids:+,}$((10#${BASH_REMATCH[1]}))
    done < <(printf '%s' "$pagina" | grep -oE 'href="[^"]*\.html([?#][^"]*)?"' | sort -u | head -n 60)
    [ -n "$ids" ] || return 1
    if [ "${#sueltos[@]}" -gt 0 ]; then
        local s lista=''
        for s in "${sueltos[@]}"; do
            lista+=${lista:+,}\'$s\'
            if [[ "$s" =~ ^(.+)-[0-9]+$ ]]; then lista+=,\'${BASH_REMATCH[1]}\'; fi
        done
        filas=$(cvd_leer_tienda "SELECT COUNT(*) FROM $(cvd_t product_lang) WHERE link_rewrite IN ($lista)") || return 1
        [ "$filas" = 0 ] || return 1
    fi
    filas=$(cvd_leer_tienda "SELECT id_product, link_rewrite FROM $(cvd_t product_lang)
            WHERE id_product IN ($ids)" 2>/dev/null) || return 1
    for i in "${!numeros[@]}"; do
        resto=${restos[i]}
        corto=$resto
        if [[ "$resto" =~ ^[0-9]+-(.+)$ ]]; then corto=${BASH_REMATCH[1]}; fi
        vale=0
        while IFS=$'\t' read -r id nombre; do
            if [ "$id" != "${numeros[i]}" ] || [ -z "$nombre" ]; then continue; fi
            if [ "$resto" = "$nombre" ] || [ "$corto" = "$nombre" ] || [[ "$resto" =~ ^"$nombre"-[0-9]+$ ]] ||
                [[ "$corto" =~ ^"$nombre"-[0-9]+$ ]]; then
                vale=1
                break
            fi
        done <<<"$filas"
        [ "$vale" = 1 ] || return 1
    done
    return 0
}

cvd_mirar_cubos() {   # DIRECCIÓN DEL ORIGEN
    CVD_CUBOS_MIRAR=0
    if cvd_fichas_con_id "$1"; then
        bien "las fichas llevan el número del producto en la dirección: cada venta renovará solo las fichas de su grupo"
    else
        CVD_NCUBOS=0
        aviso "las fichas de la portada no llevan (o no todas) el número del producto en la dirección: cada venta renovará toda la caché (si sabes que lo llevan, --cubos=si)"
    fi
}

# La expresión de --config-ignorar va entre comillas dentro de un disparador: solo estos signos, y que MariaDB la entienda.
cvd_regex_valida() {
    local signos='^[][A-Za-z0-9_|()^$.*+?-]+$'
    [[ "$1" =~ $signos ]] || return 1
    sql -e "SELECT '' REGEXP '$1'" >/dev/null 2>&1
}

# Nombres de configuración que pintan páginas. Una expresión de --config-ignorar que case con alguno, o con la nada
# («PS_FOO|», «X*»), dejaría a la tienda sin renovar la caché cuando cambian, y no se notaría.
CVD_TESTIGOS='PS_TAX PS_SHOP_ENABLE PS_CATALOG_MODE PS_CURRENCY_DEFAULT PS_COUNTRY_DEFAULT PS_LANG_DEFAULT PS_SHOP_NAME PS_PRICE_DISPLAY_PRECISION PS_STOCK_MANAGEMENT PS_ORDER_OUT_OF_STOCK PS_REWRITING_SETTINGS PS_SSL_ENABLED'

# cvd_regex_amplia EXPRESIÓN: escribe los testigos con los que casa (nada si no casa con ninguno). Falla si MariaDB no
# contesta.
cvd_regex_amplia() {
    local t consulta="SELECT 'una cadena vacía' FROM DUAL WHERE '' REGEXP '$1'"
    for t in $CVD_TESTIGOS; do
        consulta="$consulta UNION ALL SELECT '$t' FROM DUAL WHERE '$t' REGEXP '$1'"
    done
    sql -e "$consulta"
}

# --- Geolocalización -----------------------------------------------------------------------------------------------------
# Con la geolocalización activada PrestaShop decide el país, la moneda y los impuestos por la IP del visitante, así que
# una misma página no vale para todos. La caché sigue puesta para las IP que la propia base de PrestaShop sitúa en el país
# por defecto de la tienda (Nginx lleva esa lista de redes) y para la propia máquina, que PrestaShop no geolocaliza. Todo
# lo demás va directo a PrestaShop, que hace exactamente lo de siempre. Si no se puede comprobar, caché apagada.

# Huella de la base de IP, para saber si ha cambiado desde que se sacó la lista de redes.
cvd_geo_firma() { stat -L -c '%i-%s-%Y' "$1" 2>/dev/null || true; }

# Deja en CVD_GEO_REDES las redes del país por defecto («red 0;», una por línea), en CVD_GEO_CUANTAS cuántas son y en
# CVD_GEO_FIRMA la huella que tenía la base al empezar (si cambia mientras se lee, se notará). La base se descodifica como
# el usuario del vigilante, no como root: en algunas tiendas la puede cambiar cualquiera.
cvd_geo_generar() {
    local redes
    CVD_GEO_FIRMA=$(cvd_geo_firma "$CVD_MMDB")
    redes=$(cd / && runuser -u "$CVD_USUARIO" -- "$CVD_GEO_PYTHON" -I - "$CVD_MMDB" "$CVD_PAIS_ISO" \
        < "$PLANTILLAS/geo.py") || return 1
    printf '%s\n' "$redes" | awk '!/^[0-9a-f:.]+\/[0-9]+ 0;$/ { m = 1 } END { exit (m || NR == 0) }' || return 1
    CVD_GEO_REDES=$redes
    CVD_GEO_CUANTAS=$(printf '%s\n' "$redes" | wc -l)
}

# Escribe en $1 la lista que incluye Nginx: la propia máquina y las redes de CVD_GEO_REDES.
cvd_geo_escribir() {
    local destino=$1
    {
        printf '# cvd «%s»: redes de %s según %s, más la propia máquina (PrestaShop no la geolocaliza).\n' \
            "$CVD_N" "$CVD_PAIS_ISO" "$CVD_MMDB"
        printf '# Generado por optimizar.sh el %s; se regenera solo cuando cambia la base. No editar.\n' "$(hoy)"
        printf '127.0.0.0/8 0;\n::1/128 0;\n'
        if [ -n "$CVD_GEO_REDES" ]; then
            printf '%s\n' "$CVD_GEO_REDES"
        fi
    } > "$destino.tmp" && chmod 644 "$destino.tmp" && mv -f "$destino.tmp" "$destino"
}

# CVD_APAGADA_SI con geolocalización: da 0 (caché encendida) con la tienda abierta y, mientras siga activada la
# geolocalización, solo si se cumple todo lo que se comprobó al instalar: mismo país por defecto, ese país permitido y con
# la moneda por defecto. Sin comillas dobles ni barras invertidas: va entre comillas en el fichero de entorno. Usa CVD_BD,
# CVD_P, CVD_PAIS y CVD_PAIS_ISO.
cvd_geo_apagada() {
    local c="\`$CVD_BD\`.\`${CVD_P}configuration\`" orden="$CVD_F_TIENDA ORDER BY id_shop IS NULL, id_shop_group IS NULL LIMIT 1"
    printf 'SELECT IF('
    printf "COALESCE((SELECT value FROM %s WHERE name='PS_SHOP_ENABLE' %s),'1') <> '0'" "$c" "$orden"
    printf " AND (COALESCE((SELECT value FROM %s WHERE name='PS_GEOLOCATION_ENABLED' %s),'0') <> '1'" "$c" "$orden"
    printf " OR ((SELECT value FROM %s WHERE name='PS_COUNTRY_DEFAULT' %s)='%s'" "$c" "$orden" "$CVD_PAIS"
    printf " AND CONCAT(';', (SELECT value FROM %s WHERE name='PS_ALLOWED_COUNTRIES' %s), ';') LIKE '%%;%s;%%'" \
        "$c" "$orden" "$CVD_PAIS_ISO"
    printf ' AND (SELECT id_currency FROM `%s`.`%scountry` WHERE id_country=%s)' "$CVD_BD" "$CVD_P" "$CVD_PAIS"
    printf " IN (0, (SELECT value FROM %s WHERE name='PS_CURRENCY_DEFAULT' %s))" "$c" "$orden"
    printf ')), 0, 1)'
}

# CVD_APAGADA_SI de una tienda de un multitienda (sin geolocalización de por medio): 1 si EN ESA tienda está en
# mantenimiento o con geolocalización; vale el valor de la tienda, si no el de su grupo y si no el general. Mirar todas las
# filas apagaría la caché de una tienda abierta por una hermana cerrada o por el valor general que la suya ya sustituye.
cvd_apagada_tienda() {
    local c="\`$CVD_BD\`.\`${CVD_P}configuration\`" orden="$CVD_F_TIENDA ORDER BY id_shop IS NULL, id_shop_group IS NULL LIMIT 1"
    printf "SELECT IF(COALESCE((SELECT value FROM %s WHERE name='PS_SHOP_ENABLE' %s),'1') = '0'" "$c" "$orden"
    printf " OR COALESCE((SELECT value FROM %s WHERE name='PS_GEOLOCATION_ENABLED' %s),'0') = '1', 1, 0)" "$c" "$orden"
}

# Pone al día un fichero que Nginx incluye, y recarga Nginx, solo si cambia algo más que los comentarios. $1: el destino;
# el resto: la orden que escribe el contenido en el fichero que se le añade al final. Si Nginx no lo acepta, vuelve el de
# antes (o se quita, si no lo había: dejarlo puesto haría que la pasada siguiente lo diera por cargado) y falla.
cvd_incluido_poner() {
    local destino=$1 d r=0
    shift
    d=$(mktemp -d) || return 1
    if ! "$@" "$d/nueva"; then
        r=1
    elif [ ! -f "$destino" ] || ! cmp -s <(grep -v '^#' "$destino") <(grep -v '^#' "$d/nueva"); then
        if [ -f "$destino" ]; then
            cp -p "$destino" "$d/antes" || r=1
        fi
        if [ "$r" = 0 ] && { ! "$@" "$destino" || ! nginx_probar_y_recargar; }; then
            r=1
            if [ -f "$d/antes" ]; then
                cp -p "$d/antes" "$destino.tmp" && mv -f "$destino.tmp" "$destino"
            else
                rm -f "$destino"
            fi
        fi
    fi
    rm -rf "$d"
    return "$r"
}

# Pone en $1 la lista de CVD_GEO_REDES.
cvd_geo_poner() { cvd_incluido_poner "$1" cvd_geo_escribir; }

# Apunta en $1 la huella de la base de la que salió la lista que Nginx tiene puesta. El vigilante la compara cada segundo
# con la base: si no coinciden apaga la caché y pide a root la lista nueva. Así una base cambiada nunca se atiende con las
# redes de antes, aunque nadie más avise. La escribe root en una carpeta donde solo escribe root.
cvd_geo_apuntar() { printf '%s\n' "$2" > "$1.tmp" && chmod 644 "$1.tmp" && mv -f "$1.tmp" "$1"; }

# Si la base de IP ha cambiado desde que se sacó la lista, la saca otra vez. Usa el estado ya leído de la instancia (E_*),
# CVD_N y CVD_USUARIO. Si la base nueva no se puede leer, la lista se queda solo con la propia máquina: todos los
# visitantes van a PrestaShop hasta que se pueda.
cvd_geo_renovar() {
    local i nueva huella=${E_GEO_HUELLA:-$CVD_OPT/geo-$CVD_N.huella}
    CVD_MMDB=$E_MMDB
    CVD_PAIS_ISO=$E_PAIS_ISO
    CVD_GEO_PYTHON=$E_GEO_PYTHON
    if [ -f "$E_GEO_CONF" ] && [ -n "${E_GEO_FIRMA:-}" ] && [ "$(cvd_geo_firma "$CVD_MMDB")" = "$E_GEO_FIRMA" ]; then
        if ! cvd_geo_apuntar "$huella" "$E_GEO_FIRMA"; then
            aviso "cvd «$CVD_N»: no se puede escribir $huella: la caché seguirá apagada"
            return 1
        fi
        return 0
    fi
    for ((i = 1; i <= 3; i++)); do
        CVD_GEO_REDES='' CVD_GEO_CUANTAS=0 nueva=''
        if cvd_geo_generar; then
            nueva=$CVD_GEO_FIRMA
        fi
        if ! cvd_geo_poner "$E_GEO_CONF"; then
            aviso "cvd «$CVD_N»: no se ha podido poner la lista de redes nueva en Nginx (arriba): se queda la anterior"
            return 1
        fi
        # Sin huella guardada, el próximo aviso lo vuelve a intentar.
        estado_poner "cvd-$CVD_N" GEO_FIRMA "$nueva"
        if ! cvd_geo_apuntar "$huella" "$nueva"; then
            aviso "cvd «$CVD_N»: no se puede escribir $huella: la caché seguirá apagada"
            return 1
        fi
        if [ -z "$nueva" ]; then
            aviso "cvd «$CVD_N»: no se han podido sacar las redes de $CVD_PAIS_ISO de $CVD_MMDB (arriba): todos los visitantes van directos a PrestaShop"
            return 1
        fi
        if [ "$(cvd_geo_firma "$CVD_MMDB")" = "$nueva" ]; then
            bien "cvd «$CVD_N»: lista de redes de $CVD_PAIS_ISO al día ($CVD_GEO_CUANTAS redes)"
            return 0
        fi
    done
    aviso "cvd «$CVD_N»: $CVD_MMDB no para de cambiar: se volverá a mirar con el próximo cambio"
    return 1
}

# Mira si la tienda geolocaliza y, si se puede cachear con ello, prepara la lista de redes (CVD_GEO=1). Va después de
# saber el usuario del vigilante.
cvd_mirar_geo() {
    local modo motivo='' moneda_pais moneda
    CVD_GEO=0 CVD_GEO_PENDIENTE=0 CVD_GEO_APAGADA=0
    CVD_MMDB='' CVD_PAIS='' CVD_PAIS_ISO='' CVD_GEO_PYTHON='' CVD_GEO_REDES='' CVD_GEO_CUANTAS=0 CVD_GEO_FIRMA=''
    modo=$(op geo auto)
    case "$modo" in
        auto|no) ;;
        *)
            falta "--geo=$modo: auto (con la geolocalización activada, cachear para las IP del país por defecto) o no (caché apagada mientras esté activada)"
            return 0
            ;;
    esac
    if [ "$(cvd_conf PS_GEOLOCATION_ENABLED)" != 1 ]; then
        return 0
    fi
    CVD_MMDB=$CVD_RAIZ/app/Resources/geoip/GeoLite2-City.mmdb
    CVD_PAIS=$(cvd_conf PS_COUNTRY_DEFAULT)
    if [ "$modo" = no ]; then
        motivo='--geo=no'
    elif [ ! -f "$CVD_MMDB" ]; then
        motivo="no está $CVD_MMDB"
    elif [ -z "${CVD_USUARIO:-}" ] || ! runuser -u "$CVD_USUARIO" -- test -r "$CVD_MMDB" 2>/dev/null; then
        motivo="el usuario ${CVD_USUARIO:-del vigilante} no puede leer $CVD_MMDB"
    elif [[ ! "$CVD_PAIS" =~ ^[0-9]{1,6}$ ]]; then
        motivo="la tienda no tiene país por defecto"
    else
        CVD_PAIS_ISO=$(cvd_leer_tienda "SELECT iso_code FROM $(cvd_t country) WHERE id_country=$CVD_PAIS" 2>/dev/null)
        moneda_pais=$(cvd_leer_tienda "SELECT id_currency FROM $(cvd_t country) WHERE id_country=$CVD_PAIS" 2>/dev/null)
        moneda=$(cvd_conf PS_CURRENCY_DEFAULT)
        if [[ ! "$CVD_PAIS_ISO" =~ ^[A-Z]{2}$ ]]; then
            motivo="el país por defecto ($CVD_PAIS) no tiene código ISO"
        elif [[ ";$(cvd_conf PS_ALLOWED_COUNTRIES);" != *";$CVD_PAIS_ISO;"* ]]; then
            motivo="el país por defecto ($CVD_PAIS_ISO) no está entre los permitidos"
        elif [ "$moneda_pais" != 0 ] && [ "$moneda_pais" != "$moneda" ]; then
            motivo="el país por defecto ($CVD_PAIS_ISO) no usa la moneda por defecto"
        fi
    fi
    if [ -z "$motivo" ]; then
        CVD_GEO_PYTHON=${CVD_PYTHON:-$(command -v python3 2>/dev/null || true)}
        if [ -n "$CVD_GEO_PYTHON" ] && "$CVD_GEO_PYTHON" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 6) else 1)' >/dev/null 2>&1; then
            decir "  sacando de la base de PrestaShop las redes de $CVD_PAIS_ISO (puede tardar un minuto)"
            if ! cvd_geo_generar; then
                motivo="no se han podido sacar las redes de $CVD_PAIS_ISO de $CVD_MMDB (arriba)"
            fi
        elif tiene instalar-paquetes && command -v apt-get >/dev/null 2>&1; then
            if [[ " ${CVD_PAQUETES[*]} " != *" python3 "* ]]; then
                CVD_PAQUETES+=(python3)
            fi
            CVD_GEO_PYTHON=/usr/bin/python3
            CVD_GEO_PENDIENTE=1
        else
            motivo="no hay Python 3.6 o posterior (--instalar-paquetes lo instala)"
        fi
    fi
    if [ -z "$motivo" ] && [[ ! "$CVD_GEO_PYTHON" =~ ^/[A-Za-z0-9/_.-]+$ ]]; then
        motivo="Python 3 en una ruta rara («$CVD_GEO_PYTHON»)"
    fi
    if [ -n "$motivo" ]; then
        CVD_GEO_APAGADA=1
        aviso "geolocalización activada: la caché de páginas queda apagada mientras lo esté ($motivo)"
        return 0
    fi
    CVD_GEO=1
    if [ "$CVD_GEO_PENDIENTE" = 1 ]; then
        bien "geolocalización activada: caché para las IP de $CVD_PAIS_ISO (la lista se saca al instalar Python)"
    else
        bien "geolocalización activada: caché para las IP de $CVD_PAIS_ISO ($CVD_GEO_CUANTAS redes); las demás van directas a PrestaShop"
    fi
}

# --- País por el navegador y direcciones sin idioma ---------------------------------------------------------------------
# Dos cosas que PrestaShop decide por el idioma del navegador y que una página compartida no puede decidir:
# - Sin geolocalización y con «detectar el país» (PS_DETECT_COUNTRY), a una visita nueva le pone el país de la región de
#   su navegador, si ese país está activo, y con él la moneda y los impuestos.
# - Con dos o más idiomas activos, a una dirección sin idioma contesta mandando al idioma del navegador.
# Esas visitas van directas a PrestaShop. Nginx lleva la lista de países y la de idiomas en dos ficheros que el reparador
# rehace cuando cambian en la tienda; mientras no coincidan con ella, la caché queda apagada.

# Valor de configuración de la tienda dentro de una consulta, con $2 si no está.
cvd_sql_conf() {
    printf "COALESCE((SELECT value FROM \`%s\`.\`%sconfiguration\` WHERE name='%s' %s ORDER BY id_shop IS NULL, id_shop_group IS NULL LIMIT 1),'%s')" \
        "$CVD_BD" "$CVD_P" "$1" "$CVD_F_TIENDA" "$2"
}

# Países activos distintos del de por defecto que PrestaShop puede dar a una visita por su navegador: ninguno si no lo
# detecta o si geolocaliza.
cvd_sql_paises() {
    printf "SELECT DISTINCT LOWER(c.iso_code) AS iso FROM \`%s\`.\`%scountry\` c WHERE c.active=1" "$CVD_BD" "$CVD_P"
    printf " AND CHAR_LENGTH(c.iso_code)=2 AND LOWER(c.iso_code) NOT REGEXP '[^a-z]'"
    printf " AND %s='1' AND %s<>'1' AND c.id_country<>%s" \
        "$(cvd_sql_conf PS_DETECT_COUNTRY 0)" "$(cvd_sql_conf PS_GEOLOCATION_ENABLED 0)" "$(cvd_sql_conf PS_COUNTRY_DEFAULT 0)"
}

# Idiomas activos en la tienda.
cvd_sql_idiomas() {
    printf "SELECT DISTINCT LOWER(l.iso_code) AS iso FROM \`%s\`.\`%slang\` l WHERE l.active=1" "$CVD_BD" "$CVD_P"
    printf " AND CHAR_LENGTH(l.iso_code)>=2 AND LOWER(l.iso_code) NOT REGEXP '[^a-z-]'"
    printf " AND EXISTS (SELECT 1 FROM \`%s\`.\`%slang_shop\` ls JOIN \`%s\`.\`%sshop\` s ON s.id_shop=ls.id_shop" \
        "$CVD_BD" "$CVD_P" "$CVD_BD" "$CVD_P"
    printf " WHERE ls.id_lang=l.id_lang AND s.active=1 AND s.deleted=0%s)" "${CVD_SHOP:+ AND s.id_shop=$CVD_SHOP}"
}

# Verdadero si lo que da la consulta $1 ya no es lo apuntado en la tabla $2 de la base de cvd.
cvd_sql_distinto() {
    printf "BINARY COALESCE((SELECT GROUP_CONCAT(iso ORDER BY BINARY iso) FROM (%s) x),'')" "$1"
    printf " <> BINARY COALESCE((SELECT GROUP_CONCAT(iso ORDER BY BINARY iso) FROM \`%s\`.\`%s\`),'')" "$CVD_C" "$2"
}

# CVD_APAGADA_SI completo: la condición $1 y, además, «reparar» si la lista de países o la de idiomas de Nginx ya no es la
# de la tienda. Sin comillas dobles, barras invertidas ni «$»: va entre comillas en el fichero de entorno.
cvd_sql_apagada() {
    local base=$1 distinto=''
    if [ "$CVD_SIN_IDIOMA" = directo ]; then
        distinto=$(cvd_sql_distinto "$(cvd_sql_idiomas)" idiomas)
    fi
    if [ "$CVD_PAIS_NAV" = directo ]; then
        distinto=${distinto:+$distinto OR }$(cvd_sql_distinto "$(cvd_sql_paises)" paises)
    fi
    if [ -z "$distinto" ]; then
        printf '%s' "$base"
    else
        printf "SELECT IF((%s) <> 0, 1, IF(%s, 'reparar', 0))" "$base" "$distinto"
    fi
}

# Consulta $1 sobre tablas de la tienda, NUNCA como root: una tabla cambiada por una vista que llame a una función se
# ejecutaría con los permisos de quien la lee. En «reparar» (CVD_LEER_ENV), que el usuario de la tienda puede disparar
# cuando quiera, la hace la cuenta de solo lectura del vigilante. En «comprobar» e «instalar», el usuario de la tienda
# de parameters.php, y el cliente corre como el dueño de la tienda porque el socket o el servidor los dice ella. Sin
# ninguna de las dos no se lee. La clave va por el entorno, no en la lista de procesos.
cvd_leer_tienda() {
    local usuario clave socket
    if [ -n "${CVD_LEER_ENV:-}" ]; then
        usuario=$(sed -n 's/^CVD_USUARIO="\(.*\)"$/\1/p' "$CVD_LEER_ENV")
        clave=$(sed -n 's/^CVD_CLAVE="\(.*\)"$/\1/p' "$CVD_LEER_ENV")
        socket=$(sed -n 's/^CVD_DSN="mysql:unix_socket=\([^;"]*\).*/\1/p' "$CVD_LEER_ENV")
        if [ -z "$usuario" ] || [ -z "$clave" ]; then
            return 1
        fi
        MYSQL_PWD=$clave "$SQL_BIN" --no-defaults --local-infile=0 --default-character-set=utf8mb4 \
            ${socket:+"--socket=$socket"} "--user=$usuario" --batch --skip-column-names -e "$1"
        return
    fi
    if [ -z "${CVD_BDUSUARIO:-}" ] || [ -z "${CVD_BDDUENO:-}" ] || [ -z "${CVD_BDCONEXION[*]:-}" ]; then
        return 1
    fi
    MYSQL_PWD=${CVD_BDCLAVE:-} runuser -u "$CVD_BDDUENO" -- "$SQL_BIN" --no-defaults --local-infile=0 \
        --default-character-set=utf8mb4 "${CVD_BDCONEXION[@]}" "--user=$CVD_BDUSUARIO" --batch --skip-column-names -e "$1"
}

# Cómo entra PrestaShop en MariaDB según database_host: por el socket que diga, por TCP a 127.0.0.1 o ::1, o por el
# socket del servidor (localhost o vacío).
cvd_conexion_tienda() {
    if [[ "$CVD_BDHOST" =~ ^[^:]*:(/.+)$ ]]; then
        CVD_BDCONEXION=("--socket=${BASH_REMATCH[1]}")
    elif [[ "$CVD_BDHOST" =~ ^(127\.0\.0\.1|::1)(:3306)?$ ]]; then
        CVD_BDCONEXION=(--protocol=TCP "--host=${BASH_REMATCH[1]}" --port=3306)
    else
        CVD_BDCONEXION=("--socket=$CVD_SOCKET")
    fi
}

# Deja en CVD_LISTA los códigos de la lista $1 (paises o idiomas), uno por línea; vacía si no se manda nada directo por ella.
cvd_lista_leer() {
    local salida=''
    CVD_LISTA=''
    case "$1" in
    paises)
        [ "$CVD_PAIS_NAV" = directo ] || return 0
        salida=$(cvd_leer_tienda "$(cvd_sql_paises)") || return 1
        ;;
    idiomas)
        [ "$CVD_SIN_IDIOMA" = directo ] || return 0
        salida=$(cvd_leer_tienda "$(cvd_sql_idiomas)") || return 1
        ;;
    esac
    CVD_LISTA=$(printf '%s\n' "$salida" | awk '/^[a-z-][a-z-]+$/' | LC_ALL=C sort -u)
}

# Escribe en $3 lo que incluye Nginx para la lista $1 (paises o idiomas) con los códigos $2.
cvd_lista_escribir() {
    local tipo=$1 codigos=$2 destino=$3 que c
    local -a lista=()
    if [ "$tipo" = paises ]; then
        que='países que PrestaShop puede elegir por el navegador (van directos)'
    else
        que='idiomas activos: con dos o más, las direcciones sin idioma van directas'
    fi
    for c in $codigos; do
        lista+=("$c")
    done
    {
        printf '# cvd «%s»: %s.\n' "$CVD_N" "$que"
        printf '# Generado por optimizar.sh el %s; se rehace solo cuando cambian en la tienda. No editar.\n' "$(hoy)"
        if [ "$tipo" = paises ]; then
            for c in "${lista[@]}"; do
                printf '%s 1;\n' "$c"
            done
        elif [ "${#lista[@]}" -ge 2 ]; then
            printf 'default 1;\n"~^/(%s)(/|$)" 0;\n' "$(IFS='|'; printf '%s' "${lista[*]}")"
        else
            printf 'default 0;\n'
        fi
    } > "$destino.tmp" && chmod 644 "$destino.tmp" && mv -f "$destino.tmp" "$destino"
}

# Apunta en la base de cvd los códigos $2 de la lista $1: con ellos compara el vigilante.
cvd_lista_apuntar() {
    local tipo=$1 c
    {
        printf 'START TRANSACTION;\nDELETE FROM `%s`.`%s`;\n' "$CVD_C" "$tipo"
        for c in $2; do
            printf "INSERT INTO \`%s\`.\`%s\` (iso) VALUES ('%s');\n" "$CVD_C" "$tipo" "$c"
        done
        printf 'COMMIT;\n'
    } | sql
}

# Rehace las dos listas ($1: el fichero de países; $2: el de idiomas). Los códigos solo se apuntan cuando Nginx ya los
# tiene: hasta entonces la caché sigue apagada y el vigilante vuelve a pedirlo.
cvd_listas_renovar() {
    local tipo destino r=0
    for tipo in paises idiomas; do
        destino=$1
        if [ "$tipo" = idiomas ]; then
            destino=$2
        fi
        if cvd_lista_leer "$tipo" &&
            cvd_incluido_poner "$destino" cvd_lista_escribir "$tipo" "$CVD_LISTA" &&
            cvd_lista_apuntar "$tipo" "$CVD_LISTA"; then
            continue
        fi
        aviso "cvd «$CVD_N»: no se ha podido poner al día la lista de $tipo (arriba): la caché sigue apagada hasta que se pueda"
        r=1
    done
    return "$r"
}

# Las tablas de la tienda ya no se leen como administrador (cvd_leer_tienda), pero una vista donde PrestaShop tiene una
# tabla no la ha puesto PrestaShop: se para la instalación para que alguien mire quién la ha hecho.
cvd_sin_vistas() {
    local vistas lista
    lista=$(printf "'$CVD_P%s'," configuration configuration_lang country lang lang_shop meta meta_lang product_lang shop shop_url)
    vistas=$(sql -e "SELECT TABLE_NAME FROM information_schema.VIEWS WHERE TABLE_SCHEMA='$CVD_BD' AND TABLE_NAME IN (${lista%,})" 2>/dev/null) || {
        falta "no se ha podido mirar si las tablas de $CVD_BD son vistas"
        return 1
    }
    if [ -n "$vistas" ]; then
        falta "en $CVD_BD son vistas y no tablas: ${vistas//$'\n'/ }. Revisa quién lo ha hecho antes de seguir"
        return 1
    fi
}

cvd_comprobar() {
    local nos0=$NOS pl raiz n linea k v ver uri cuantas ajenos l s ssl dom d fcgi adm c r f sd previo
    local langs='' slugs='' puertos ajenas principal ancha
    local -a extra=()
    CVD_PAQUETES=()
    CVD_DERIVADAS=() CVD_PRIVADAS=()
    CVD_LISTO=0
    CVD_GEO=0 CVD_GEO_PENDIENTE=0 CVD_GEO_APAGADA=0 CVD_GEO_FIRMA='' CVD_GEO_PYTHON='' CVD_MMDB='' CVD_PAIS_ISO=''
    pl=$(op plataforma)
    case "$pl" in
    '')
        sin_opcion "di de qué tienda es con --plataforma=prestashop"
        return 0
        ;;
    prestashop) ;;
    aifec)
        falta "esta pieza es para PrestaShop"
        return 0
        ;;
    *)
        falta "--plataforma=$pl: no la conozco (prestashop)"
        return 0
        ;;
    esac
    if ! tiene raiz; then
        sin_opcion "di dónde está la tienda con --raiz=DIR"
        return 0
    fi
    raiz=$(readlink -f "$(op raiz)" 2>/dev/null || true)
    if [[ ! "$raiz" =~ ^/[A-Za-z0-9/_.-]+$ ]] || [ ! -f "$raiz/app/config/parameters.php" ]; then
        falta "--raiz=$(op raiz): no es una tienda PrestaShop 1.7 o posterior (falta app/config/parameters.php), o la ruta lleva espacios u otros signos"
        return 0
    fi
    CVD_RAIZ=$raiz
    n=$(op nombre tienda)
    if [[ ! "$n" =~ ^[a-z][a-z0-9_]{0,15}$ ]]; then
        falta "--nombre=$n: minúsculas, cifras y _, empezando por una letra, hasta 16"
        return 0
    fi
    CVD_N=$n
    CVD_C=cvd_$n

    # ¿Reinstalación encima de la misma instancia?
    CVD_PREVIO=0
    CVD_E_BORDE='' CVD_E_CONTROL='' CVD_E_ORIGEN='' CVD_E_ORIGEN_CREADO=0 CVD_E_CACHE='' CVD_E_CACHE_CREADA=0
    CVD_E_COMPRESOR='' CVD_E_COMPRESOR_HTML='' CVD_E_WEBP='' CVD_E_OPTIMIZADOR='' CVD_E_ORIGEN_MARCA=''
    CVD_E_MARCA_MODO='' CVD_E_POOL='' CVD_E_FPM_BIN='' CVD_E_PHP_SERVICIO=''
    if estado_leer "cvd-$n"; then
        CVD_PREVIO=1
        CVD_E_MARCA_MODO=${E_MARCA_MODO:-}
        CVD_E_POOL=${E_POOL:-}
        CVD_E_FPM_BIN=${E_FPM_BIN:-}
        CVD_E_PHP_SERVICIO=${E_PHP_SERVICIO:-}
        CVD_E_BORDE=${E_BORDE:-}
        CVD_E_CONTROL=${E_CONTROL:-}
        CVD_E_COMPRESOR=${E_COMPRESOR:-}
        CVD_E_COMPRESOR_HTML=${E_COMPRESOR_HTML:-}
        CVD_E_WEBP=${E_WEBP:-}
        CVD_E_OPTIMIZADOR=${E_OPTIMIZADOR:-}
        CVD_E_ORIGEN_MARCA=${E_ORIGEN_MARCA:-}
        CVD_E_ORIGEN=${E_ORIGEN:-}
        CVD_E_ORIGEN_CREADO=${E_ORIGEN_CREADO:-0}
        CVD_E_CACHE=${E_CACHE:-}
        CVD_E_CACHE_CREADA=${E_CACHE_CREADA:-0}
        if [ "${E_RAIZ:-}" != "$raiz" ]; then
            falta "la instancia «$n» ya existe para otra tienda (${E_RAIZ:-?}): elige otro --nombre"
            return 0
        fi
        aviso "la instancia «$n» ya está puesta: se vuelve a instalar encima (misma base de datos, usuario nuevo de clave)"
        php_anterior
        opciones_que_faltan
    fi

    for c in systemctl systemd-run runuser curl ss stat md5sum seq flock; do
        command -v "$c" >/dev/null 2>&1 || falta "falta el programa $c"
    done
    sd=$(systemctl --version 2>/dev/null | awk 'NR == 1 {print $2 + 0}')
    if [ "${sd:-0}" -lt 235 ]; then
        falta "systemd ${sd:-?} es demasiado antiguo (hace falta 235 o posterior para la autocomprobación)"
    fi
    detectar_php
    if [[ ! "$PHP_CLI" =~ ^/[A-Za-z0-9/_.-]+$ ]] || [ ! -x "$PHP_CLI" ]; then
        falta "no encuentro PHP de línea de órdenes en $PHP_CLI (--php-cli=RUTA)"
        return 0
    fi
    # grep sin -q: con pipefail, un grep -q que acaba antes que PHP le corta la tubería y el if falla al azar.
    if ! "$PHP_CLI" -m 2>/dev/null | grep -x pdo_mysql >/dev/null; then
        falta "$PHP_CLI no tiene pdo_mysql, que usa el vigilante"
    fi
    if [ ! -f "$REPO/banco/vigilante.php" ]; then
        falta "falta $REPO/banco/vigilante.php: copia el repositorio entero, no solo la carpeta instalar"
    fi

    # Base de datos de la tienda.
    CVD_BD='' CVD_P='' CVD_BDHOST='' CVD_BDPUERTO='' CVD_BDUSUARIO='' CVD_BDCLAVE='' CVD_BDCONEXION=()
    CVD_BDDUENO=$(cvd_dueno_tienda 2>/dev/null || true)
    while IFS= read -r linea; do
        k=${linea%%=*}
        v=${linea#*=}
        case "$k" in
        database_name) CVD_BD=$v ;;
        database_prefix) CVD_P=$v ;;
        database_host) CVD_BDHOST=$v ;;
        database_port) CVD_BDPUERTO=$v ;;
        database_user) CVD_BDUSUARIO=$v ;;
        database_password) CVD_BDCLAVE=$v ;;
        esac
    done < <(cvd_parametros 2>/dev/null)
    if [[ ! "$CVD_BD" =~ ^[A-Za-z0-9_]{1,64}$ ]] || [[ ! "$CVD_P" =~ ^[A-Za-z0-9_]{0,20}$ ]]; then
        falta "no entiendo database_name o database_prefix de $raiz/app/config/parameters.php"
        return 0
    fi
    if [[ ! "$CVD_BDHOST" =~ ^(localhost|127\.0\.0\.1|::1)?(:(3306|/.*))?$ ]] || [[ ! "$CVD_BDPUERTO" =~ ^(3306)?$ ]]; then
        falta "la base de datos de la tienda está en $CVD_BDHOST${CVD_BDPUERTO:+:$CVD_BDPUERTO}: el vigilante y los disparadores tienen que instalarse en el servidor de MariaDB de la tienda"
        return 0
    fi
    preparar_sql
    ver=$(sql -e 'SELECT VERSION()' 2>/dev/null || true)
    if [ -z "$ver" ]; then
        falta "no puedo entrar en MariaDB como administrador (root por el socket): dale credenciales con --mariadb-defaults=FICHERO"
        return 0
    fi
    case "$ver" in
    *MariaDB*) bien "MariaDB $ver" ;;
    *)
        falta "la base de datos es $ver: el vigilante usa el diccionario de InnoDB de MariaDB (10.3 o posterior)"
        return 0
        ;;
    esac
    if [ "$(sql -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$CVD_BD'" 2>/dev/null)" != 1 ]; then
        falta "no existe la base de datos $CVD_BD de parameters.php"
        return 0
    fi
    cvd_sin_vistas || return 0
    CVD_SOCKET=$(sql -e 'SELECT @@socket' 2>/dev/null || true)
    cvd_conexion_tienda
    if ! cvd_leer_tienda 'SELECT 1' > /dev/null 2>&1; then
        falta "no puedo entrar en MariaDB con el usuario de la tienda (database_user de parameters.php, como ${CVD_BDDUENO:-?}): sus tablas se leen con él y no como administrador"
        return 0
    fi
    cuantas=$(cvd_leer_tienda "SELECT COUNT(*) FROM $(cvd_t shop) WHERE active=1 AND deleted=0" 2>/dev/null || echo '?')
    CVD_SHOP=$(op tienda)
    CVD_F_TIENDA=''
    if [ -n "$CVD_SHOP" ]; then
        # Multitienda: el borde sirve UNA de las tiendas (la del dominio de --host); las demás siguen yendo directas.
        if [[ ! "$CVD_SHOP" =~ ^[1-9][0-9]{0,8}$ ]]; then
            falta "--tienda=$CVD_SHOP: el número de la tienda (id_shop de la tabla shop)"
            CVD_SHOP=''
        elif [ "$(cvd_leer_tienda "SELECT COUNT(*) FROM $(cvd_t shop) WHERE id_shop=$CVD_SHOP AND active=1 AND deleted=0" 2>/dev/null || echo 0)" != 1 ]; then
            falta "--tienda=$CVD_SHOP: no es una tienda activa de esta base de datos"
            CVD_SHOP=''
        else
            grupo=$(cvd_leer_tienda "SELECT id_shop_group FROM $(cvd_t shop) WHERE id_shop=$CVD_SHOP" 2>/dev/null || echo 0)
            [[ "$grupo" =~ ^[0-9]+$ ]] || grupo=0
            CVD_F_TIENDA="AND (id_shop = $CVD_SHOP OR (id_shop IS NULL AND (id_shop_group IS NULL OR id_shop_group = $grupo)))"
            if [ "$cuantas" != 1 ]; then
                aviso "multitienda ($cuantas tiendas activas): el borde sirve solo la tienda $CVD_SHOP; las otras siguen sin caché. Un cambio de datos en cualquiera de ellas renueva también esta caché (más renovaciones, nunca páginas viejas)"
            fi
        fi
    elif [ "$cuantas" != 1 ]; then
        falta "la tienda tiene $cuantas tiendas activas (multitienda): esta pieza sirve una; di cuál con --tienda=ID y su dominio con --host=DOMINIO"
    fi
    uri=$(cvd_leer_tienda "SELECT CONCAT(physical_uri, virtual_uri) FROM $(cvd_t shop_url) WHERE main=1 AND active=1 ${CVD_SHOP:+AND id_shop=$CVD_SHOP} LIMIT 1" 2>/dev/null || true)
    if [ "$uri" != / ]; then
        falta "la tienda está en «${uri:-?}»: el borde solo sabe de una tienda en la raíz del dominio"
    fi
    if [ "$(cvd_conf PS_REWRITING_SETTINGS)" != 1 ]; then
        falta "la tienda no tiene URL amigables (Preferencias > Tráfico y SEO): el borde reconoce las páginas por su dirección"
    fi
    # Grupos de productos: el borde saca el número de producto de la dirección de la ficha. Si la dirección no lo lleva
    # (una ruta propia, o un módulo que cambia las de fábrica), cada venta tiene que renovar toda la tienda: con grupos,
    # las fichas se quedarían con las existencias de antes.
    CVD_NCUBOS=16384
    CVD_CUBOS_MIRAR=0
    CVD_CUBOS_MODO=$(op cubos auto)
    case "$CVD_CUBOS_MODO" in
    no) CVD_NCUBOS=0 ;;
    si)
        if [ -n "$(cvd_conf PS_ROUTE_product_rule)" ]; then
            aviso "--cubos=si con una ruta de ficha propia (PS_ROUTE_product_rule): solo vale si la dirección sigue siendo /NÚMERO-nombre.html; si no, las fichas se quedarán con las existencias de antes"
        fi
        ;;
    auto)
        if [ -n "$(cvd_conf PS_ROUTE_product_rule)" ]; then
            CVD_NCUBOS=0
            aviso "la ficha de producto tiene una ruta propia (PS_ROUTE_product_rule): cada venta renovará toda la caché, no solo las fichas de su grupo"
        else
            CVD_CUBOS_MIRAR=1
        fi
        ;;
    *)
        falta "--cubos=$CVD_CUBOS_MODO: si, no o auto"
        CVD_NCUBOS=0
        ;;
    esac
    # Tablas que además de las de fábrica no deben subir la versión (las que un módulo escribe con cada visita), y
    # nombres de configuración que se reescriben solos (marcas de tiempo, candados, tokens).
    CVD_EXCLUIR=$(op excluir)
    if [ -n "$CVD_EXCLUIR" ]; then
        if [[ ! "$CVD_EXCLUIR" =~ ^[A-Za-z0-9_]+(,[A-Za-z0-9_]+)*$ ]]; then
            falta "--excluir=$CVD_EXCLUIR: nombres de tabla sin el prefijo, separados por comas"
            CVD_EXCLUIR=''
        else
            IFS=, read -ra extra <<<"$CVD_EXCLUIR"
            ajenas=''
            for v in "${extra[@]}"; do
                if [ "$(sql -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$CVD_BD' AND TABLE_NAME='$CVD_P$v'" 2>/dev/null)" != 1 ]; then
                    ajenas+=" $CVD_P$v"
                fi
            done
            if [ -n "$ajenas" ]; then
                aviso "--excluir: estas tablas no existen (todavía) y quedan apuntadas:$ajenas"
            fi
        fi
    fi
    CVD_IGNORAR_COLUMNAS=$(op ignorar-columnas)
    if [ -n "$CVD_IGNORAR_COLUMNAS" ] && ! cvd_columnas_validas "$CVD_IGNORAR_COLUMNAS"; then
        falta "--ignorar-columnas=$CVD_IGNORAR_COLUMNAS: tabla.columna sin el prefijo, separadas por comas (ni configuration ni stock_available)"
        CVD_IGNORAR_COLUMNAS=''
    fi
    CVD_CAMPANAS=$(op campanas)
    CVD_CAMPANAS_PHP=''
    case "$CVD_CAMPANAS" in
    compartidas | directas) ;;
    '') cvd_decide_campanas "$(op raiz)" ;;
    *) falta "--campanas=$CVD_CAMPANAS: compartidas o directas" ;;
    esac
    CVD_CONFIG_IGNORAR=$(op config-ignorar)
    if [ -n "$CVD_CONFIG_IGNORAR" ]; then
        if ! cvd_regex_valida "$CVD_CONFIG_IGNORAR"; then
            falta "--config-ignorar: no es una expresión que MariaDB entienda (letras, cifras, _ y los signos | ( ) [ ] ^ \$ . * + ? -)"
            CVD_CONFIG_IGNORAR=''
        elif ! ancha=$(cvd_regex_amplia "$CVD_CONFIG_IGNORAR"); then
            falta "--config-ignorar: MariaDB no ha dejado comprobar con qué nombres casa"
            CVD_CONFIG_IGNORAR=''
        elif [ -n "$ancha" ]; then
            falta "--config-ignorar casa con $(printf '%s' "$ancha" | paste -sd, -): la caché no se renovaría al cambiar esa configuración. Pon cada nombre entero y anclado, como ^(NOMBRE_A\$|PREFIJO_B_)"
            CVD_CONFIG_IGNORAR=''
        fi
    fi
    ajenos=$(sql -e "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA='$CVD_BD'
                     AND TRIGGER_NAME LIKE 'cvd\\_%' AND ACTION_STATEMENT NOT LIKE '%\`$CVD_C\`.version%'" 2>/dev/null || echo '?')
    if [ "$ajenos" != 0 ]; then
        falta "la tienda ya tiene $ajenos disparador(es) cvd_* de otra instalación (otro --nombre o un montaje a mano): quítalos antes"
    fi
    if [ "$CVD_PREVIO" = 0 ]; then
        if [ "$(sql -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$CVD_C'" 2>/dev/null)" != 0 ]; then
            falta "ya existe una base de datos $CVD_C que no ha creado este instalador: elige otro --nombre"
        fi
        if [ "$(sql -e "SELECT COUNT(*) FROM mysql.user WHERE User='$CVD_C'" 2>/dev/null)" != 0 ]; then
            falta "ya existe un usuario de MariaDB $CVD_C que no ha creado este instalador: elige otro --nombre"
        fi
    fi
    CVD_PAIS_NAV=$(op pais-navegador directo)
    if [ "$CVD_PAIS_NAV" != directo ] && [ "$CVD_PAIS_NAV" != compartido ]; then
        falta "--pais-navegador=$CVD_PAIS_NAV: directo (la visita cuyo navegador pide otro país activo va a PrestaShop) o compartido (recibe la copia común)"
        CVD_PAIS_NAV=directo
    fi
    CVD_SIN_IDIOMA=$(op sin-idioma directo)
    if [ "$CVD_SIN_IDIOMA" != directo ] && [ "$CVD_SIN_IDIOMA" != compartido ]; then
        falta "--sin-idioma=$CVD_SIN_IDIOMA: directo (con dos o más idiomas, las direcciones sin idioma van a PrestaShop) o compartido (se cachean)"
        CVD_SIN_IDIOMA=directo
    fi
    while IFS= read -r l; do
        if [[ "$l" =~ ^[a-z]{2,3}(-[a-z]{2,4})?$ ]] && [[ "|$langs|" != *"|$l|"* ]]; then
            langs+=${langs:+|}$l
        fi
    done < <(cvd_leer_tienda "$(cvd_sql_idiomas)" 2>/dev/null)
    if [ -z "$langs" ]; then
        falta "no encuentro los idiomas activos de la tienda"
        return 0
    fi
    # CVD_PORTADA, la página con la que se prueba todo: con dos o más idiomas PrestaShop contesta a «/» mandando a la
    # portada de un idioma, así que se usa la del idioma por defecto.
    CVD_PORTADA=/
    if [[ "$langs" == *'|'* ]]; then
        if [ "$CVD_SIN_IDIOMA" = directo ]; then
            bien "idiomas ${langs//|/, }: las direcciones sin idioma (la raíz incluida) van a PrestaShop, que manda cada visita a la de su navegador; las que lo llevan salen de la caché"
        else
            aviso "--sin-idioma=compartido con idiomas ${langs//|/, }: las direcciones sin idioma se contestan igual a todos, sin mirar el idioma del navegador"
        fi
        principal=$(cvd_leer_tienda "SELECT LOWER(iso_code) FROM $(cvd_t lang) WHERE active=1
                            AND id_lang = $(cvd_sql_conf PS_LANG_DEFAULT 0)" 2>/dev/null || true)
        if [[ "|$langs|" != *"|$principal|"* ]]; then
            principal=${langs%%|*}
        fi
        CVD_PORTADA=/$principal/
    fi
    # Sin geolocalización, PrestaShop puede dar a una visita el país de la región de su navegador.
    cuantas=$(cvd_leer_tienda "SELECT COUNT(*) FROM ($(cvd_sql_paises)) x" 2>/dev/null || echo '?')
    if [ "$cuantas" = '?' ]; then
        falta "no puedo leer los países de la tienda"
    elif [ "$cuantas" != 0 ]; then
        if [ "$CVD_PAIS_NAV" = directo ]; then
            bien "PrestaShop elige el país por el navegador: las visitas cuyo navegador pide uno de los otros $cuantas países activos van directas a PrestaShop"
        else
            aviso "--pais-navegador=compartido: las visitas de los otros $cuantas países activos reciben la copia común, con el país, la moneda y los impuestos por defecto"
        fi
    fi
    while IFS= read -r s; do
        if [[ "$s" =~ ^[a-z0-9-]+$ ]] && [[ "|$slugs|" != *"|$s|"* ]]; then
            slugs+=${slugs:+|}$s
        fi
    done < <(cvd_leer_tienda "SELECT ml.url_rewrite FROM $(cvd_t meta_lang) ml JOIN $(cvd_t meta) m ON m.id_meta = ml.id_meta
                     WHERE m.page IN ('search', 'manufacturer', 'supplier') ${CVD_SHOP:+AND ml.id_shop=$CVD_SHOP}" 2>/dev/null)
    # Búsqueda y listados de marcas y proveedores: solo dependen de tablas vigiladas (no de la hora ni de los pedidos).
    if [ -z "$slugs" ]; then
        aviso "la búsqueda y los listados de marcas no tienen dirección amigable: irán directos"
    fi
    ssl=$(cvd_conf PS_SSL_ENABLED)
    if tiene host; then
        dom=$(op host)
    elif [ "$ssl" = 1 ]; then
        dom=$(cvd_leer_tienda "SELECT domain_ssl FROM $(cvd_t shop_url) WHERE main=1 AND active=1 ${CVD_SHOP:+AND id_shop=$CVD_SHOP} LIMIT 1" 2>/dev/null || true)
    else
        dom=$(cvd_leer_tienda "SELECT domain FROM $(cvd_t shop_url) WHERE main=1 AND active=1 ${CVD_SHOP:+AND id_shop=$CVD_SHOP} LIMIT 1" 2>/dev/null || true)
    fi
    if [[ ! "$dom" =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
        falta "dominio de la tienda no válido: «$dom» (--host=DOMINIO)"
        return 0
    fi
    CVD_HOST=$dom
    if [ "$ssl" = 1 ]; then CVD_PROTO=https; else CVD_PROTO=http; fi
    if [[ ! "$CVD_SOCKET" =~ ^/[A-Za-z0-9/_.-]+$ ]] || [ ! -S "$CVD_SOCKET" ]; then
        falta "no encuentro el socket de MariaDB («$CVD_SOCKET»): el vigilante entra por él"
    fi

    # Nginx: njs 0.8 o posterior (diccionario compartido), y realip.
    detectar_nginx
    if [ "$NGINX_CONFD_OK" != 1 ]; then
        falta "Nginx no incluye /etc/nginx/conf.d/*.conf dentro de http {}: añade «include /etc/nginx/conf.d/*.conf;»"
    fi
    if ! nginx_acepta 'js_shared_dict_zone zone=prueba_cvd:1m;'; then
        falta "Nginx no tiene njs 0.8 o posterior cargado (js_shared_dict_zone): instala el módulo njs (libnginx-mod-http-js o nginx-module-njs) y cárgalo con load_module en nginx.conf"
    fi
    if ! nginx_acepta 'set_real_ip_from 127.0.0.1;'; then
        falta "Nginx no tiene el módulo realip (--with-http_realip_module)"
    fi
    # Brotli: CSS, JS y páginas pesan un 15-30 % menos que con gzip. CVD_BR: 0, no hay; 1, lo pone Nginx; 2, falta
    # instalar su módulo; 3, Nginx no lo tiene y las páginas las comprime el optimizador (más abajo).
    CVD_BR=0
    if nginx_acepta 'brotli on;'; then
        CVD_BR=1
    elif tiene instalar-paquetes && cvd_apt_nginx; then
        CVD_BR=2
        CVD_PAQUETES+=(libnginx-mod-http-brotli-filter)
    fi

    # WebP: las fotos JPG y PNG, convertidas una vez y guardadas en el borde, para los navegadores que lo admiten.
    CVD_WEBP=$(op webp 127.0.0.1:8097)
    CVD_WEBP_CALIDAD=$(op webp-calidad 82)
    CVD_PYTHON=''
    if [ "$CVD_WEBP" != no ]; then
        if [[ ! "$CVD_WEBP_CALIDAD" =~ ^[0-9]{1,3}$ ]] || [ "$CVD_WEBP_CALIDAD" -lt 1 ] || [ "$CVD_WEBP_CALIDAD" -gt 100 ]; then
            falta "--webp-calidad=$CVD_WEBP_CALIDAD: un número de 1 a 100"
        fi
        CVD_PYTHON=$(command -v python3 2>/dev/null || true)
        if [ -n "$CVD_PYTHON" ] && "$CVD_PYTHON" -I -c 'from PIL import features; import sys; sys.exit(0 if features.check("webp") else 1)' >/dev/null 2>&1; then
            :
        elif tiene instalar-paquetes && command -v apt-get >/dev/null 2>&1; then
            CVD_PAQUETES+=(python3 python3-pil)
            CVD_PYTHON=/usr/bin/python3
        else
            aviso "no hay Python 3 con Pillow y WebP: las imágenes saldrán como están (--instalar-paquetes pone python3-pil, o --webp=no para no intentarlo)"
            CVD_WEBP=no
        fi
    fi

    # Invitados con carrito: con «si» siguen recibiendo la copia compartida y un guion les repinta la cabecera.
    # Sin la opción («auto») queda en «si» donde se puede.
    CVD_CARRITO=$(op carrito-compartido auto)
    case "$CVD_CARRITO" in
    si | auto)
        if ! nginx_acepta 'sub_filter_once on;'; then
            if [ "$CVD_CARRITO" = si ]; then
                falta "--carrito-compartido=si: Nginx no tiene el módulo sub (--with-http_sub_module)"
            else
                aviso "Nginx no tiene el módulo sub: el invitado con carrito irá directo a la tienda"
                CVD_CARRITO=no
            fi
        fi
        ;;
    no) ;;
    *) falta "--carrito-compartido=$CVD_CARRITO: si o no" ;;
    esac

    # Precarga: el navegador pide de antemano la página a la que el visitante va a ir (al pasar por encima del enlace).
    CVD_PRECARGA=$(op precarga prerender)
    case "$CVD_PRECARGA" in
    prefetch | prerender | no) ;;
    *) falta "--precarga=$CVD_PRECARGA: prefetch, prerender o no" ;;
    esac

    # Calentador: aprende del registro del borde qué páginas se piden y las mantiene guardadas; con la máquina parada,
    # recorre poco a poco el catálogo entero.
    CVD_CALIENTES=$(op calentador 5000)
    CVD_CONEXIONES=$(op calentador-conexiones 2)
    CVD_MAXIMO=$(op calentador-maximo auto)
    CVD_PYTHON3=''
    if [ "$CVD_CALIENTES" != no ]; then
        if [[ ! "$CVD_CALIENTES" =~ ^[0-9]{1,6}$ ]] || [ "$CVD_CALIENTES" -lt 1 ]; then
            falta "--calentador=$CVD_CALIENTES: cuántas páginas mantener calientes (5000) o no"
        fi
        if [[ ! "$CVD_CONEXIONES" =~ ^[1-8]$ ]]; then
            falta "--calentador-conexiones=$CVD_CONEXIONES: de 1 a 8"
        fi
        if [[ ! "$CVD_MAXIMO" =~ ^(auto|[1-9]|[12][0-9]|3[0-2])$ ]]; then
            falta "--calentador-maximo=$CVD_MAXIMO: de 1 a 32, o auto"
        fi
        CVD_PYTHON3=${CVD_PYTHON:-$(command -v python3 2>/dev/null || true)}
        if [ -n "$CVD_PYTHON3" ] && "$CVD_PYTHON3" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 6) else 1)' >/dev/null 2>&1; then
            :
        elif tiene instalar-paquetes && command -v apt-get >/dev/null 2>&1; then
            CVD_PAQUETES+=(python3)
            CVD_PYTHON3=/usr/bin/python3
        else
            aviso "no hay Python 3.6 o posterior: no se pone el calentador (--instalar-paquetes lo instala)"
            CVD_CALIENTES=no
        fi
        if [ "$CVD_CALIENTES" != no ] && [[ ! "$CVD_PYTHON3" =~ ^/[A-Za-z0-9/_.-]+$ ]]; then
            falta "Python 3 en una ruta rara («$CVD_PYTHON3»)"
        fi
    fi

    # Optimizador: las páginas que el borde va a guardar llevan dentro los estilos que las pintan y los guiones pequeños
    # de <head>, sin preload de fuentes, y con la foto principal dentro si pesa poco. Solo trabaja cuando el borde no
    # tiene la página; si se cae, el compresor pide al origen y las páginas salen como antes.
    CVD_OPTIMIZADOR=$(op optimizador 127.0.0.1:8098)
    CVD_OPT_IMAGEN=$(op optimizador-imagen 10240)
    CVD_OPT_TRAS=$(op optimizador-tras-pintado si)
    CVD_OPT_PROCESOS=$(op optimizador-procesos auto)
    CVD_PYTHON_OPT=''
    if [ "$CVD_OPTIMIZADOR" != no ]; then
        if [ "$CVD_OPT_PROCESOS" != auto ] && [[ ! "$CVD_OPT_PROCESOS" =~ ^[0-9]{1,2}$ || "$CVD_OPT_PROCESOS" = 0 ]]; then
            falta "--optimizador-procesos=$CVD_OPT_PROCESOS: auto o un número de 1 a 99"
        fi
        if [[ ! "$CVD_OPT_IMAGEN" =~ ^[0-9]{1,7}$ ]]; then
            falta "--optimizador-imagen=$CVD_OPT_IMAGEN: bytes como máximo de la foto que va dentro de la página (0, ninguna)"
        fi
        case "$CVD_OPT_TRAS" in
            si|no) ;;
            *) falta "--optimizador-tras-pintado=$CVD_OPT_TRAS: si (el JavaScript del pie, la hoja completa y lo de debajo de la primera pantalla, después del primer pintado) o no" ;;
        esac
        CVD_PYTHON_OPT=${CVD_PYTHON3:-${CVD_PYTHON:-$(command -v python3 2>/dev/null || true)}}
        if [ -n "$CVD_PYTHON_OPT" ] && "$CVD_PYTHON_OPT" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' >/dev/null 2>&1; then
            :
        elif tiene instalar-paquetes && command -v apt-get >/dev/null 2>&1; then
            if [[ " ${CVD_PAQUETES[*]} " != *" python3 "* ]]; then
                CVD_PAQUETES+=(python3)
            fi
            CVD_PYTHON_OPT=/usr/bin/python3
        else
            aviso "no hay Python 3.7 o posterior: no se pone el optimizador de páginas (--instalar-paquetes lo instala)"
            CVD_OPTIMIZADOR=no
        fi
        if [ "$CVD_OPTIMIZADOR" != no ] && [[ ! "$CVD_PYTHON_OPT" =~ ^/[A-Za-z0-9/_.-]+$ ]]; then
            falta "Python 3 en una ruta rara («$CVD_PYTHON_OPT»)"
        fi
    fi
    if [ "$CVD_BR" = 0 ]; then
        if cvd_brotli_optimizador; then
            CVD_BR=3
            bien "Nginx no tiene brotli: las páginas las comprime con brotli el optimizador; CSS y JS saldrán con gzip"
        else
            aviso "Nginx no tiene brotli: CSS, JS y páginas saldrán con gzip (--instalar-paquetes lo pone si Nginx es el de la distribución)"
        fi
    fi
    # Pintar por adelantado sin el optimizador cargaría la analítica de otros sitios antes de que el visitante entre.
    if [ "$CVD_PRECARGA" = prerender ] && [ "$CVD_OPTIMIZADOR" = no ]; then
        aviso "--precarga=prerender necesita el optimizador de páginas (su guardia no deja cargar la analítica ni los píxeles hasta que el visitante entra): se queda en prefetch"
        CVD_PRECARGA=prefetch
    fi

    # Puertos.
    CVD_BORDE=$(op borde 127.0.0.1:8093)
    CVD_CONTROL=$(op control 127.0.0.1:8094)
    CVD_ORIGEN=$(op origen 127.0.0.1:8092)
    CVD_COMPRESOR=$(op compresor 127.0.0.1:8095)
    CVD_COMPRESOR_HTML=$(op compresor-html 127.0.0.1:8096)
    CVD_ORIGEN_MARCA=$(op origen-marca 127.0.0.1:8099)
    puertos=("$CVD_BORDE" "$CVD_CONTROL" "$CVD_ORIGEN" "$CVD_COMPRESOR" "$CVD_COMPRESOR_HTML" "$CVD_ORIGEN_MARCA")
    if [ "$CVD_WEBP" != no ]; then
        puertos+=("$CVD_WEBP")
    fi
    if [ "$CVD_OPTIMIZADOR" != no ]; then
        puertos+=("$CVD_OPTIMIZADOR")
    fi
    for d in "${puertos[@]}"; do
        if ! direccion_valida "$d"; then
            falta "dirección no válida: $d (IP:puerto)"
            return 0
        fi
    done
    if [ "$(for d in "${puertos[@]}"; do puerto_de "$d"; echo; done | sort -u | wc -l)" != "${#puertos[@]}" ]; then
        falta "borde, control, origen, compresores, WebP, optimizador y origen con marca tienen que ir en puertos distintos"
    fi
    cvd_libre "$CVD_BORDE" "$CVD_E_BORDE" borde
    cvd_libre "$CVD_CONTROL" "$CVD_E_CONTROL" control
    cvd_libre "$CVD_COMPRESOR" "$CVD_E_COMPRESOR" compresor
    cvd_libre "$CVD_COMPRESOR_HTML" "$CVD_E_COMPRESOR_HTML" compresor-html
    if [ "$CVD_WEBP" != no ]; then
        cvd_libre "$CVD_WEBP" "$CVD_E_WEBP" webp
    fi
    if [ "$CVD_OPTIMIZADOR" != no ]; then
        cvd_libre "$CVD_OPTIMIZADOR" "$CVD_E_OPTIMIZADOR" optimizador
    fi

    # PHP-FPM y carpeta de administración: los usa el origen con marca (o el origen, si se crea).
    if tiene fastcgi; then
        fcgi=$(op fastcgi)
    else
        fcgi=''
        if escuchando "$CVD_ORIGEN"; then
            fcgi=$(cvd_fastcgi_del_origen "$(puerto_de "$CVD_ORIGEN")")
            if [[ ! "$fcgi" =~ ^unix:/[A-Za-z0-9/_.-]+$ ]] && ! direccion_valida "$fcgi"; then
                fcgi=''
            fi
        fi
        if [ -z "$fcgi" ]; then
            fcgi=$(pool_escucha "$PHP_POOL" 2>/dev/null || true)
            case "$fcgi" in
            '') ;;
            *'$'*) fcgi='' ;;
            /*) fcgi=unix:$fcgi ;;
            *.sock)
                local dom
                dom=$(sed -n 's/^[[:space:]]*\[\([^]]*\)\][[:space:]]*$/\1/p' "$PHP_POOL" | grep -vx global | head -n 1 || true)
                if [ -n "$dom" ] && [ -S "/var/www/vhosts/system/$dom/$fcgi" ]; then
                    fcgi=unix:/var/www/vhosts/system/$dom/$fcgi
                fi
                ;;
            *[!0-9]*) ;;
            *) fcgi=127.0.0.1:$fcgi ;;
            esac
        fi
    fi
    if [[ "$fcgi" =~ ^unix:(/[A-Za-z0-9/_.-]+)$ ]]; then
        if [ ! -S "${BASH_REMATCH[1]}" ]; then
            falta "no existe el socket de PHP-FPM ${BASH_REMATCH[1]} (--fastcgi)"
        fi
    elif ! direccion_valida "$fcgi"; then
        falta "no sé dónde escucha PHP-FPM («$fcgi», de $PHP_POOL): dilo con --fastcgi=unix:/run/php/...sock o --fastcgi=127.0.0.1:9000"
    fi
    # En un panel el socket de la tienda es del usuario de la web, con un grupo (psaserv, nobody...) al que tiene que
    # pertenecer el usuario de Nginx: si no, el origen con marca contestaría 502.
    if [ -n "${PANEL:-}" ] && [[ "$fcgi" =~ ^unix:(/[A-Za-z0-9/_.-]+)$ ]] && [ -S "${BASH_REMATCH[1]}" ] &&
        [ -n "${NGINX_USUARIO:-}" ] && ! runuser -u "$NGINX_USUARIO" -- test -w "${BASH_REMATCH[1]}" 2>/dev/null; then
        falta "el usuario de Nginx («$NGINX_USUARIO») no puede escribir en el socket de PHP-FPM ${BASH_REMATCH[1]}: añádelo al grupo del socket ($(stat -c %G "${BASH_REMATCH[1]}" 2>/dev/null || echo '?')) y reinicia Nginx"
    fi
    CVD_FASTCGI=$fcgi
    if tiene admin; then
        adm=$(op admin)
    else
        adm='' cuantas=0
        for f in "$raiz"/*/index.php; do
            if [ -f "$f" ] && grep -q '_PS_ADMIN_DIR_' "$f" 2>/dev/null; then
                cuantas=$((cuantas + 1))
                adm=$(basename "$(dirname "$f")")
            fi
        done
        if [ "$cuantas" -gt 1 ]; then
            adm='?'
            falta "hay $cuantas carpetas de administración en $raiz: elige una con --admin=CARPETA"
        fi
    fi
    if [ "$adm" != '?' ]; then
        if [[ ! "$adm" =~ ^[A-Za-z0-9_-]+$ ]] || [ ! -f "$raiz/$adm/index.php" ]; then
            falta "no encuentro la carpeta de administración de PrestaShop («$adm»): dila con --admin=CARPETA"
        fi
    fi
    CVD_ADMIN=$adm

    # Origen: si ya responde la tienda sin caché, se usa tal cual; si no hay nadie, se crea.
    # La marca (marca.php delante de PrestaShop, con auto_prepend_file) puede ir de tres formas (--marca):
    #   origen  en un segundo servidor interno de Nginx (el origen con marca), por donde pasan las visitas directas; si
    #           el origen lo crea este instalador, la lleva él mismo.
    #   pool    en el pool de PHP-FPM de la tienda: sirve para un origen que no es Nginx (Apache, por ejemplo) y no hace
    #           falta el segundo servidor: las visitas directas van al origen de siempre.
    #   no      sin marca: los visitantes con cookie de PrestaShop van siempre directos a PrestaShop.
    CVD_MARCA_MODO=$(op marca origen)
    case "$CVD_MARCA_MODO" in
    origen | pool | no) ;;
    *)
        falta "--marca=$CVD_MARCA_MODO: origen, pool o no"
        CVD_MARCA_MODO=origen
        ;;
    esac
    if [ -n "${PANEL:-}" ] && ! tiene marca && escuchando "$CVD_ORIGEN" &&
        ! { [ "$CVD_E_ORIGEN_CREADO" = 1 ] && [ "$CVD_ORIGEN" = "$CVD_E_ORIGEN" ]; }; then
        CVD_MARCA_MODO=pool
    fi
    CVD_MARCA_EN=$PHP_POOL
    if [ -n "${PANEL:-}" ] && [ "$CVD_MARCA_MODO" = pool ]; then
        local dom
        dom=$(sed -n 's/^[[:space:]]*\[\([^]]*\)\][[:space:]]*$/\1/p' "$PHP_POOL" 2>/dev/null | grep -vx global | head -n 1 || true)
        if [ -n "$dom" ] && grep -qs 'proxy:unix:' "/var/www/vhosts/system/$dom/conf/httpd.conf"; then
            CVD_MARCA_EN=/var/www/vhosts/system/$dom/conf/vhost_ssl.conf
        else
            falta "--marca=pool: en este panel solo sé poner la marca con Plesk y Apache delante de PHP-FPM; usa --marca=no"
        fi
    fi
    # Con direcciones propias la marca tiene que estar donde pide la caché para confirmar cada página: con un origen que
    # ya existe y sin --marca, va en el pool de PHP-FPM si ese pool la admite.
    if ! tiene marca && [ -z "${PANEL:-}" ] && { [ -n "$(cvd_reglas_propias || true)" ] || cvd_direcciones_cambiadas "$raiz"; } &&
        escuchando "$CVD_ORIGEN" &&
        ! { [ "$CVD_E_ORIGEN_CREADO" = 1 ] && [ "$CVD_ORIGEN" = "$CVD_E_ORIGEN" ]; } &&
        (antes=$NOS && cvd_pool_comprobar "$raiz" >/dev/null 2>&1 && [ "$NOS" = "$antes" ]); then
        CVD_MARCA_MODO=pool
    fi
    CVD_CREA_ORIGEN=0
    local cerrada=0
    if cvd_mantenimiento_cerrado; then
        cerrada=1
        falta "la tienda está en mantenimiento y no deja pasar a 127.0.0.1: ábrela, o añade 127.0.0.1 a las direcciones de mantenimiento de PrestaShop (la caché se quedará apagada hasta que la abras), y repite"
    fi
    if escuchando "$CVD_ORIGEN" && ! { [ "$CVD_E_ORIGEN_CREADO" = 1 ] && [ "$CVD_ORIGEN" = "$CVD_E_ORIGEN" ]; }; then
        if [ "$cerrada" = 0 ]; then
            cvd_origen_existente
        else
            CVD_COD_ORIGEN=503
        fi
        if [ "$CVD_MARCA_MODO" = origen ]; then
            CVD_DIRECTO=$CVD_ORIGEN_MARCA
            cvd_libre "$CVD_ORIGEN_MARCA" "$CVD_E_ORIGEN_MARCA" origen-marca
        else
            CVD_DIRECTO=$CVD_ORIGEN
        fi
    else
        CVD_CREA_ORIGEN=1
        CVD_DIRECTO=$CVD_ORIGEN
        local otros
        otros=$(cvd_otros_al_origen "${CVD_ORIGEN##*:}" /etc/nginx /etc/apache2 /etc/httpd /var/www/vhosts/system /home/*/conf/web)
        if [ -n "$otros" ]; then
            falta "hay configuraciones que mandan visitas al origen interno $CVD_ORIGEN y recibirían un 403 (apúntalas al borde y repite): $(printf '%s' "$otros" | tr '\n' ' ')"
        fi
    fi
    # Con el origen que ya había, las fichas se miran ahora; si lo crea este instalador, al instalar.
    if [ "$CVD_CUBOS_MIRAR" = 1 ] && [ "$CVD_CREA_ORIGEN" = 0 ] && [ "$CVD_COD_ORIGEN" = 200 ]; then
        cvd_mirar_cubos "http://$CVD_ORIGEN"
    fi
    # La marca se carga con auto_prepend_file. Si PHP ya carga otro (un cortafuegos de PHP, por ejemplo), la marca lo
    # taparía: entonces no se pone, y los visitantes con cookie de PrestaShop van siempre directos, como en la v1.
    CVD_MARCA=1
    if [ "$CVD_MARCA_MODO" = no ]; then
        CVD_MARCA=0
    else
        previo=$(cvd_prepend_previo "$raiz")
        if [ -n "$previo" ]; then
            CVD_MARCA=0
            aviso "PHP ya carga «$previo» con auto_prepend_file: no se pone la marca y los visitantes con cookie de PrestaShop irán siempre directos a PrestaShop"
        elif [ "$CVD_MARCA_MODO" = pool ]; then
            cvd_pool_comprobar "$raiz"
        fi
    fi
    # Con open_basedir en el pool, PHP no puede cargar la marca desde /opt, vaya por el origen o por el pool: se busca
    # una carpeta que el open_basedir deje leer, fuera de la web, al lado de la raíz de la tienda.
    CVD_MARCA_DIR=$CVD_OPT
    if [ "$CVD_MARCA" = 1 ]; then
        if ! cvd_marca_carpeta "$raiz"; then
            # Con --marca=pool ya lo ha dicho cvd_pool_comprobar.
            if [ "$CVD_MARCA_MODO" = origen ]; then
                falta "open_basedir ($CVD_BASEDIR) no deja a PHP leer la marca, ni en $CVD_OPT ni en $(dirname "$raiz")/.optimizar-cvd: añade $CVD_OPT a open_basedir de la tienda o usa --marca=no"
            fi
        elif [ "$CVD_MARCA_DIR" != "$CVD_OPT" ]; then
            aviso "open_basedir ($CVD_BASEDIR) no deja a PHP leer $CVD_OPT: la marca irá en $CVD_MARCA_DIR"
        fi
    fi
    if [ "$CVD_CARRITO" = auto ]; then
        CVD_CARRITO=si
        if [ "$CVD_MARCA" = 0 ]; then
            CVD_CARRITO=no
            aviso "sin la marca de visitantes, el invitado con carrito irá directo a la tienda"
        fi
    fi
    if [ "$CVD_CARRITO" = si ] && [ "$CVD_MARCA" = 0 ]; then
        falta "--carrito-compartido=si necesita la marca de visitantes (arriba, por qué no se pone)"
    fi
    # Sin la marca, las visitas directas entran por el origen que ya había tal cual, y PHP solo sabe que el visitante
    # venía por https si ese servidor lo traduce.
    if [ "$CVD_MARCA" = 0 ] && [ "$CVD_CREA_ORIGEN" = 0 ] && [ "$CVD_DIRECTO" = "$CVD_ORIGEN" ]; then
        aviso "sin la marca, el origen $CVD_ORIGEN tiene que poner HTTPS=on cuando le llegue «X-Forwarded-Proto: https» (en Apache: SetEnvIf X-Forwarded-Proto https HTTPS=on); si no, las cookies de algunos módulos saldrán sin «Secure»"
    fi

    # Caché, tamaños y rutas.
    CVD_CACHE=$(op cache-dir "/var/cache/nginx/cvd-$n")
    CVD_CACHE=${CVD_CACHE%/}
    if [[ ! "$CVD_CACHE" =~ ^/[A-Za-z0-9/_.-]+$ ]] || [[ "$CVD_CACHE" =~ (^|/)\.\.?(/|$) ]]; then
        falta "--cache-dir no válido: $CVD_CACHE"
    elif [ "$CVD_CACHE" != "$CVD_E_CACHE" ] && [ -e "$CVD_CACHE" ] && [ -n "$(ls -A "$CVD_CACHE" 2>/dev/null)" ]; then
        falta "$CVD_CACHE ya existe y no está vacía: la caché necesita una carpeta para ella sola (--cache-dir)"
    fi
    CVD_TAMANO=$(op cache-tamano 2g)
    CVD_CUERPO=$(op cuerpo 64m)
    # Los cambios de datos renuevan la copia al momento (la versión va en la clave). El tope es para lo que caduca sin
    # escribir nada: testigos de formulario con fecha, cuentas atrás, bloques al azar.
    CVD_TOPE=$(op tope 1h)
    # Lo que aguanta en disco una copia que nadie pide (las fotos y los ficheros valen días, no el tope).
    CVD_SIN_USO=$(op sin-uso 1d)
    # Segundos mínimos entre versiones por cambios de datos, para tiendas con sincronizaciones continuas.
    CVD_AGRUPAR=$(op agrupar 0)
    # 12/12/2026: sin tope, Nginx rechazaba «999999999999999999999d» al cargar la configuración, con la instalación ya a medias.
    cvd_tiempo_valido "$CVD_SIN_USO" || falta "--sin-uso=$CVD_SIN_USO: un tiempo como 1h, 1d o 30d, de 10 años como mucho"
    [[ "$CVD_AGRUPAR" =~ ^[0-9]{1,3}$ ]] || falta "--agrupar=$CVD_AGRUPAR: segundos, de 0 a 999"
    [[ "$CVD_TAMANO" =~ ^[0-9]+[kmgKMG]?$ ]] || falta "--cache-tamano=$CVD_TAMANO: un número con k, m o g"
    [[ "$CVD_CUERPO" =~ ^[0-9]+[kmgKMG]?$ ]] || falta "--cuerpo=$CVD_CUERPO: un número con k, m o g"
    [[ "$CVD_TOPE" =~ ^[0-9]+[smhd]?$ ]] || falta "--tope=$CVD_TOPE: un tiempo como 60s, 5m, 1h o 30d"
    # Respaldo: tras un cambio de datos, una página sin copia nueva puede salir de la anterior durante estos segundos como
    # mucho, en vez de esperar a que PrestaShop la pinte (2-4 s). 180 s por defecto; durante la ventana se puede ver un
    # precio o un texto de hasta ese tiempo atrás, y con --respaldo=0 se apaga.
    CVD_RESPALDO=$(op respaldo 180)
    if [[ ! "$CVD_RESPALDO" =~ ^[0-9]{1,4}$ ]] || [ "$((10#$CVD_RESPALDO))" -gt 3600 ]; then
        falta "--respaldo=$CVD_RESPALDO: los segundos que puede salir la copia anterior, de 0 (apagado) a 3600"
        CVD_RESPALDO=0
    fi
    CVD_RESPALDO=$((10#$CVD_RESPALDO))
    # Límite de fallos de caché por dirección IP: lo que ya está guardado se sirve sin contar. Con una CDN delante sin
    # «realip» en el servidor público todos los visitantes tendrían la misma dirección: apagado salvo que se pida.
    CVD_LIMITE=$(op limite-fallos)
    if [ -z "$CVD_LIMITE" ]; then
        CVD_LIMITE=20
        if cvd_tras_cdn "$CVD_HOST"; then
            CVD_LIMITE=0
            aviso "delante de la tienda hay una CDN (Cloudflare): el límite de fallos de caché por IP queda apagado. Si el servidor público ya recibe la IP del visitante (realip), actívalo con --limite-fallos=20"
        fi
    fi
    if [[ ! "$CVD_LIMITE" =~ ^[0-9]{1,5}$ ]] || [ "$((10#$CVD_LIMITE))" -gt 10000 ]; then
        falta "--limite-fallos=$CVD_LIMITE: fallos de caché por segundo y dirección IP, de 0 (apagado) a 10000"
        CVD_LIMITE=0
    fi
    CVD_LIMITE=$((10#$CVD_LIMITE))
    cvd_opciones_robots
    CVD_EXTRA=()
    for r in "${RUTAS_EXTRA[@]}"; do
        r=${r#\~}
        if [[ "$r" != ^* ]] || [[ "$r" == *'"'* ]] || [[ "$r" == *$'\n'* ]] || [[ "$r" == *'\'* && "$r" == *'\' ]]; then
            falta "--ruta-extra=$r: una expresión que empiece por ^, sin comillas dobles"
            continue
        fi
        CVD_EXTRA+=("$r")
    done
    cvd_cookies_directas
    l="(($langs)/)?"
    CVD_RUTAS=(
        "^/${l}\$"
        "^/${l}[0-9]+-[a-z0-9-]+\$"
        "^/${l}([a-z0-9-]+/)?[0-9]+(-[0-9]+)?-[a-z0-9-]+\\.html\$"
        "^/${l}content/[0-9]+-[a-z0-9-]+\$"
        "^/${l}brand/[0-9]+-[a-z0-9-]+\$"
        "^/${l}supplier/[0-9]+-[a-z0-9-]+\$"
    )
    if [ -n "$slugs" ]; then
        CVD_RUTAS+=("^/${l}($slugs)\$")
    fi
    cvd_rutas_propias "$raiz" "$langs"

    # El vigilante corre como el dueño de la caché de la tienda (escribe en ella su centinela).
    if [ ! -d "$raiz/var/cache" ]; then
        falta "falta $raiz/var/cache"
    else
        CVD_USUARIO=$(stat -c %U "$raiz/var/cache")
        CVD_GRUPO=$(stat -c %G "$raiz/var/cache")
        if [[ ! "$CVD_USUARIO" =~ ^[A-Za-z0-9_.-]+$ ]] || [[ ! "$CVD_GRUPO" =~ ^[A-Za-z0-9_.-]+$ ]]; then
            falta "el dueño de $raiz/var/cache no tiene nombre de usuario ($CVD_USUARIO:$CVD_GRUPO)"
        elif [ "$CVD_USUARIO" = root ]; then
            aviso "la caché de la tienda es de root: el vigilante correrá como root"
        fi
        cvd_mirar_geo
    fi
    if [ "$CVD_PREVIO" = 0 ]; then
        for f in "$CVD_UNIDADES/cvd-vigilante-$n.service" "$NGINX_CONFD/optimizar-cvd-$n.conf" \
            "$NGINX_CONFD/optimizar-origen-$n.conf" "$NGINX_CONFD/optimizar-origen-$n-marca.conf" "$ETC_DIR/cvd-$n.env" \
            "$CVD_UNIDADES/cvd-webp-$n.service" "$CVD_UNIDADES/cvd-optimizador-$n.service" \
            "$CVD_UNIDADES/cvd-calentador-$n.service" \
            "$CVD_UNIDADES/cvd-urls-$n.service" "$CVD_UNIDADES/cvd-urls-$n.timer" \
            "$CVD_UNIDADES/cvd-disparadores-$n.path" "$CVD_UNIDADES/cvd-disparadores-$n.service" \
            "$CVD_UNIDADES/cvd-revisar-$n.timer" "$CVD_UNIDADES/cvd-revisar-$n.service"; do
            if [ -e "$f" ]; then
                falta "ya existe $f y no lo ha puesto este instalador"
            fi
        done
    fi
    CVD_IDIOMAS=$langs
    if [ "$NOS" = "$nos0" ]; then
        CVD_LISTO=1
        bien "PrestaShop en $raiz: base de datos $CVD_BD (prefijo ${CVD_P:-ninguno}), $CVD_PROTO://$CVD_HOST, idiomas $langs"
    fi
}

cvd_plan() {
    if [ "${CVD_LISTO:-0}" != 1 ]; then
        decir "  (sin plan: faltan las opciones de arriba)"
        return 0
    fi
    decir "  MariaDB: base de datos $CVD_C (un contador de 16 filas, la lista de tablas excluidas y los países e idiomas que van directos)"
    decir "  MariaDB: usuario $CVD_C@localhost con clave nueva, que solo lee (SELECT en $CVD_C y en las tablas ${CVD_P}configuration,"
    decir "      ${CVD_P}specific_price, ${CVD_P}country, ${CVD_P}lang, ${CVD_P}lang_shop y ${CVD_P}shop), sin TRIGGER ni PROCESS"
    decir "  MariaDB: 3 disparadores (alta, cambio y baja) en cada tabla de $CVD_BD menos las de plantillas/excluidas-prestashop.txt"
    decir "  $ETC_DIR/cvd-$CVD_N.env (solo root: lleva la clave de $CVD_C)"
    decir "  $CVD_VIG y $CVD_OPT/cvd-$CVD_N.js"
    decir "  $CVD_OPT/pais-$CVD_N.conf e idioma-$CVD_N.conf: lo que va directo a PrestaShop por el idioma del navegador (país o"
    decir "      idioma); se rehacen solas cuando cambian en la tienda, con la caché apagada mientras tanto"
    if [ "$CVD_GEO" = 1 ]; then
        decir "  $CVD_OPT/geo-$CVD_N.conf: redes de $CVD_PAIS_ISO según la base de IP de PrestaShop; solo ellas comparten copia, el"
        decir "      resto va directo a PrestaShop. Si la base cambia, la lista se rehace sola"
    elif [ "$CVD_GEO_APAGADA" = 1 ]; then
        decir "  geolocalización: la caché de páginas se instala APAGADA y se enciende sola cuando se desactive la geolocalización"
    fi
    if [ "${#CVD_PAQUETES[@]}" -gt 0 ]; then
        decir "  apt: instalar ${CVD_PAQUETES[*]} (no se quitan con «quitar»)"
    fi
    if [ "$CVD_CREA_ORIGEN" = 1 ]; then
        decir "  $NGINX_CONFD/optimizar-origen-$CVD_N.conf: PrestaShop sin caché en $CVD_ORIGEN (PHP-FPM en $CVD_FASTCGI, administración /$CVD_ADMIN/)"
    else
        decir "  origen: el que ya responde en $CVD_ORIGEN (no se toca)"
        if [ "$CVD_DIRECTO" != "$CVD_ORIGEN" ]; then
            decir "  $NGINX_CONFD/optimizar-origen-$CVD_N-marca.conf: otro igual en $CVD_ORIGEN_MARCA para las visitas que no comparten copia"
        fi
    fi
    if [ "$CVD_MARCA" != 1 ]; then
        decir "  sin marca: los visitantes con cookie de PrestaShop irán siempre directos a PrestaShop"
    elif [ "$CVD_MARCA_MODO" = pool ]; then
        decir "  ${CVD_MARCA_DIR:-$CVD_OPT}/marca-$CVD_N.php delante de PrestaShop, con tres líneas en ${CVD_MARCA_EN:-$PHP_POOL} (se recarga $PHP_SERVICIO): marca a los visitantes sin sesión ni carrito para que compartan la copia"
    else
        decir "  ${CVD_MARCA_DIR:-$CVD_OPT}/marca-$CVD_N.php delante de PrestaShop (solo en ese origen): marca a los visitantes sin sesión ni carrito para que compartan la copia"
    fi
    decir "  $NGINX_CONFD/optimizar-cvd-$CVD_N.conf: borde en $CVD_BORDE, control en $CVD_CONTROL, compresores en $CVD_COMPRESOR y $CVD_COMPRESOR_HTML"
    decir "      caché en $CVD_CACHE (hasta $CVD_TAMANO): cada copia vale hasta que cambie un dato que la pinta (como mucho $CVD_TOPE)"
    if [ "${#CVD_DERIVADAS[@]}" -gt 0 ]; then
        decir "      direcciones propias de la tienda: se guardan solo si PrestaShop confirma que las pinta una página pública:"
        printf '          %s\n' "${CVD_DERIVADAS[@]}"
    fi
    if [ "${#CVD_COOKIES[@]}" -gt 0 ]; then
        decir "      quien trae la cookie ${CVD_COOKIES[*]} va directo a PrestaShop: con ella la tienda pinta distinto"
    fi
    if [ "$CVD_CARRITO" = si ] && [ "$CVD_MARCA" = 1 ]; then
        decir "      el invitado con carrito (sin dirección) sigue en la copia compartida: $CVD_OPT/carrito-$CVD_N.js le repinta la cabecera con la cookie cvd_c"
    fi
    if [ "$CVD_BR" = 3 ]; then
        decir "      brotli en las páginas, que las comprime el optimizador (Nginx no tiene el módulo); gzip en CSS, JS y fuentes"
    elif [ "$CVD_BR" != 0 ]; then
        decir "      brotli en páginas, CSS, JS y fuentes (gzip para quien no lo admite)"
    fi
    if [ "$CVD_WEBP" != no ]; then
        decir "      fotos JPG y PNG en WebP (calidad $CVD_WEBP_CALIDAD) para los navegadores que lo piden: $CVD_UNIDADES/cvd-webp-$CVD_N.service en $CVD_WEBP"
    fi
    if [ "$CVD_OPTIMIZADOR" != no ]; then
        decir "      páginas con sus estilos críticos y los guiones pequeños de <head> dentro: $CVD_UNIDADES/cvd-optimizador-$CVD_N.service en $CVD_OPTIMIZADOR"
    fi
    if [ "$CVD_PRECARGA" != no ]; then
        decir "      precarga ($CVD_PRECARGA) de la página a la que va el visitante, con Speculation-Rules"
    fi
    if [ "${CVD_RESPALDO:-0}" != 0 ]; then
        decir "      respaldo: tras un cambio de datos, durante $CVD_RESPALDO s una página sin copia nueva sale de la anterior (puede enseñar un precio o un texto de hasta ese tiempo atrás)"
    fi
    decir "  recargar Nginx (sin cortar conexiones)"
    decir "  $CVD_UNIDADES/cvd-vigilante-$CVD_N.service como $CVD_USUARIO, arrancado y activado al inicio"
    decir "  $CVD_UNIDADES/cvd-revisar-$CVD_N.{timer,service}: cada 5 minutos, que PHP siga cargando la marca (si un panel"
    decir "      rehace el pool de PHP-FPM y la quita, se repone) y que las páginas salgan de la copia"
    decir "  $CVD_UNIDADES/cvd-disparadores-$CVD_N.{path,service} y una copia del instalador en $OPT_DIR/instalar: si un"
    decir "      módulo crea una tabla o una columna, root rehace los disparadores solo y la caché vuelve a encenderse"
    if [ "$CVD_CALIENTES" != no ]; then
        decir "  $CVD_UNIDADES/cvd-urls-$CVD_N.{service,timer}: lista del catálogo cada noche"
        decir "  $CVD_UNIDADES/cvd-calentador-$CVD_N.service: mantiene guardadas las $CVD_CALIENTES páginas más pedidas y recorre el catálogo mientras sobran recursos ($CVD_CONEXIONES a la vez al recalentar; máximo con la máquina libre: $CVD_MAXIMO)"
    fi
    decir "  comprobar: latido del vigilante, su autocomprobación, una portada guardada en el borde y un visitante con cookie servido de la copia"
    decir "  el servidor público NO se toca: al final se dice qué cambiar en él"
}

# cvd_igual "col:tipo col:tipo ...": la condición «todas estas columnas siguen igual» de un disparador de cambio. Los
# textos se comparan en binario: un cambio solo de mayúsculas o de acentos también cuenta.
cvd_igual() {
    local par c ty g=''
    local -a pares
    read -ra pares <<< "$1"
    for par in "${pares[@]}"; do
        c=${par%%:*}
        ty=${par#*:}
        case "$ty" in
        char | varchar | tinytext | text | mediumtext | longtext | enum | set | json)
            g+=${g:+ AND }"BINARY NEW.\`$c\` <=> BINARY OLD.\`$c\`"
            ;;
        *) g+=${g:+ AND }"NEW.\`$c\` <=> OLD.\`$c\`" ;;
        esac
    done
    printf '%s' "$g"
}

# --ignorar-columnas: «tabla.columna,…», sin el prefijo. La configuración y el stock tienen su propio disparador.
cvd_columnas_validas() {
    [[ "$1" =~ ^[A-Za-z0-9_]+\.[A-Za-z0-9_]+(,[A-Za-z0-9_]+\.[A-Za-z0-9_]+)*$ ]] &&
        [[ ! ",$1" =~ ,(configuration|stock_available)\. ]]
}

# cvd_sin_ignoradas TABLA "col:tipo ...": esas columnas sin las de --ignorar-columnas. Cambiar solo una de ellas (el
# contador de lecturas de una entrada del blog) no renueva la caché; dar de alta o borrar la fila, sí.
CVD_COLUMNAS_SIEMPRE='ybc_blog_post.click_number,ybc_blog_post.likes,ecom_magnificus_custom_qa.clicks,ecom_magnificus_custom_qa.date_upd'
cvd_sin_ignoradas() {
    local t=$1 par sal=''
    local -a pares
    read -ra pares <<< "$2"
    for par in "${pares[@]}"; do
        [[ ",$CVD_COLUMNAS_SIEMPRE,${CVD_IGNORAR_COLUMNAS:-}," == *",${t#"${CVD_P:-}"}.${par%%:*},"* ]] || sal+=${sal:+ }$par
    done
    printf '%s' "$sal"
}

# Cuerpo del disparador de cambio de una tabla: solo sube la versión si de verdad ha cambiado alguna columna (PrestaShop
# reescribe muchas filas tal como estaban). Si la tabla pierde una columna (1054), sube la versión, como en duda.
# $2: condición añadida (la de --config-ignorar), o nada.
cvd_cuerpo_cambio() {
    local igual=$1 guarda=${2:-}
    printf 'BEGIN DECLARE cvd_g BOOL DEFAULT NULL; DECLARE CONTINUE HANDLER FOR 1146, 1054 BEGIN END; '
    printf 'SET cvd_g = NOT (%s); ' "$igual"
    printf 'IF cvd_g IS NOT FALSE%s THEN UPDATE `%s`.version SET v = v + 1 WHERE id = CONNECTION_ID() %% 16; END IF; END' \
        "${guarda:+ AND ($guarda)}" "$CVD_C"
}

# Solo se aísla una edición del mismo registro en el mismo idioma, con la misma URL. Cambiar el enlace o mover una
# traducción a otro registro o tienda también puede afectar a las referencias de los demás idiomas.
cvd_cuerpo_idioma() {
    local igual=$1 par identidad='' columnas=$2
    local -a pares
    read -ra pares <<< "$columnas"
    for par in "${pares[@]}"; do
        case "${par%%:*}" in
            id_* | link_rewrite) identidad+=${identidad:+ }$par ;;
        esac
    done
    printf 'BEGIN DECLARE cvd_local BOOL DEFAULT NULL; DECLARE cvd_g BOOL DEFAULT NULL; '
    printf 'DECLARE CONTINUE HANDLER FOR 1146, 1054 BEGIN END; '
    printf 'SET cvd_g = NOT (%s), cvd_local = (%s); ' "$igual" "$(cvd_igual "$identidad")"
    printf 'IF cvd_g IS NOT FALSE THEN IF cvd_local IS TRUE THEN BEGIN '
    printf 'DECLARE EXIT HANDLER FOR 1146, 1054 UPDATE `%s`.version SET v = v + 1 WHERE id = CONNECTION_ID() %% 16; ' "$CVD_C"
    printf 'INSERT INTO `%s`.idioma (id_lang, v) VALUES (NEW.id_lang, 1) ON DUPLICATE KEY UPDATE v = v + 1; ' "$CVD_C"
    printf 'UPDATE `%s`.version SET traducciones = traducciones + 1 WHERE id = CONNECTION_ID() %% 16; ' "$CVD_C"
    printf 'END; ELSE UPDATE `%s`.version SET v = v + 1 WHERE id = CONNECTION_ID() %% 16; END IF; END IF; END' "$CVD_C"
}

# Cuerpo del disparador que sube la versión siempre que se escribe una fila. $1: condición (la de --config-ignorar), o nada.
cvd_cuerpo_siempre() {
    local guarda=${1:-} sube
    sube="UPDATE \`$CVD_C\`.version SET v = v + 1 WHERE id = CONNECTION_ID() % 16;"
    if [ -n "$guarda" ]; then
        sube="IF $guarda THEN $sube END IF;"
    fi
    printf 'BEGIN DECLARE CONTINUE HANDLER FOR 1146 BEGIN END; %s END' "$sube"
}

# Claves que módulos conocidos reescriben solos y no pintan nada: nunca renuevan la caché, se pidan o no con
# --config-ignorar (la caché de países por IP de ecom_checkmd5 daba ráfagas de cientos de versiones por minuto).
CVD_CONFIG_SIEMPRE='^(ECOMCHECKMD5_(RT_|WAF_GEO_|WAF_BOTLIST$|FTP_BURST$|MAIL_HOUR_COUNT$|LAST_ALERT_MAIL$|PENDING_MAIL$|URGENT_MAIL$)|ECOMCENTINELA_FOTO(_AT)?$|ECOMWEBP_(ULTIMO|PROBADO)$|ECOM_CLEANIMAGES_LAST_ID$|PS_ACCOUNTS_[A-Z0-9_]*(TOKEN|LAST_FAILURE_TIME|SHOP_STATUS)$)'
CVD_CONFIG_SIEMPRE+='|^(ANV_ULTIMA_PASADA|ABC_LAST_DISPATCH|ECDH_INDEX_DATE|ECOMFF_LAST|ELT_(LAST_STATS|LOCK|OPTIMIZE_PENDING_SINCE|SITEMAP_ERROR))$'
CVD_CONFIG_SIEMPRE+='|^(GLS_DATE_UPDATE|EXPORTMIRAKLOFFERS_LASTACTIVE|SEUR2_(NEXT_TICK|TOKEN_API(_EXPIRES_AT)?)|ECOMOFUSCAR_LOG_PRUNED_AT)$'
CVD_CONFIG_SIEMPRE+='|^(ECOMSEC_LAST_PURGE|ECOMSPS_(LAST_PURGE|ALERT_(COUNT|WINDOW))|ECOM_CARTADDRSYNC_(FIXES|LAST)|ECOM_NOINDEX_SITEMAP_(LAST|HUELLA))$'
CVD_CONFIG_SIEMPRE+='|^(ESF_SM_LAST_[A-Z0-9_]*|ECOM_AIFEC_(DIRECTORIO_ULTIMO|INDEXNOW_(ULTIMO|DESDE)|DISCOVERY_STATE|PUERTAS_PENDIENTE))$'
CVD_CONFIG_SIEMPRE+='|^(ECOM_ASISTENTE_(APRENDIZAJE_CURSOR[A-Z0-9_]*|MANTENIMIENTO|ULTIMO_ERROR|PERFIL_FECHA|CONOCIMIENTO_FECHA))$'
CVD_CONFIG_SIEMPRE+='|^(ECOM_SEARCH_(ENGINE_DOWN_UNTIL|ENGINE_LAST_FAIL|SEM_DOWN_UNTIL|SEM_CURSOR|SEM_LAST_ERROR|SEM_HINTS_ERROR|IA_LAST_ERROR|LAST_PURGE|COBUY_LAST_BUILD))$'
CVD_CONFIG_SIEMPRE+='|^(ECOM_OMNIMIND_(CRON_LAST_RUN|REOPT_LAST_RUN|THINCONTENT_LAST_ID|THINCONTENT_LAST_RUN|ESTIMATED_COST|TOKENS_IN|TOKENS_OUT|AIMAX_LAST_SYNC))$'
CVD_CONFIG_SIEMPRE+='|^(ECOM_OMNIBUS_(CRON_LOCK|NC_TIME|DASH_T_[A-Z0-9_]*)|ECOMSEOCONNECT_(ULTIMO_PING|ULTIMO_TIRON|ULTIMA_COMPLETA|SYNC))$'
CVD_CONFIG_SIEMPRE+='|^(ECOM_DL_CANNIBAL_(COUNT|LAST)|ECOMIAT_AI_HEALTH|ECOM_MAGNIFICUS_CRON_LAST_ID|ECOM_EUDI_TRUST_LIST_LAST_REFRESH)$'
CVD_CONFIG_SIEMPRE+='|^(ECOMDESPIECE_AVISO_ENVIADO|ECOMHC_REDSYS_SEQ|ECGADS_OAUTH_AT_(CACHE|EXP)|DATALAYERTAGMANAGER_LAST_REFUND_[A-Z0-9_]*)$'
CVD_CONFIG_SIEMPRE+='|^(MIELE_(LOCK|XLSX_LAST_BATCH|XLSX_LAST_FILE)|LENGOW_(IMPORT_IN_PROGRESS|LAST_[A-Z_]+|AUTH_TOKEN|ACCOUNT_STATUS(_UPDATE)?))$'
CVD_CONFIG_SIEMPRE+='|^(GMARTOS_(LAST_PING|LATEST_VERSION|UPDATE_AVAILABLE)[A-Za-z0-9_]*)$'
CVD_CONFIG_SIEMPRE+='|^(ECOM_MAG_POOL_LOCK_[0-9]+|ECOM_REDIS_LAST_STATS_T|ECOM_DICTADO_MIC_CHECK|OPC_JSON_PAYMENT_LIST_ORIGIN)$'
CVD_CONFIG_SIEMPRE+='|^(ECOMCHECKMD5_(LOCK|CRITLIST(_TS)?|LAST_SCAN|LAST_DEEP|SCAN_(ID|BEAT|START)|STATE|SQLAUDIT_LAST|EXFIL_LAST|HP_LAST_PURGE|WAF_BLOCKED))$'
CVD_CONFIG_SIEMPRE+='|^(ECOMSEOCONNECT_(CANDADO|ULTIMA_PASADA|VENTAS|SITEMAPS|TEMA)|ECOM_ASISTENTE_(WEB_CURSOR|EQUIPO_VISTO|INFORME_SEMANA)|ECOM_AIFEC_(CRON_ULTIMO|CURSOR))$'
CVD_CONFIG_SIEMPRE+='|^(PAYPAL_ACCESS_TOKEN[A-Z_]*|ETS_OPC_GUEST_ADDRESS_CLEANUP_AT|GSITEMAP_LAST_EXPORT|PS_AUTOUPGRADE_LAST_CHECK|SEQURA_(AUTOCRON_(LAST|NEXT)|REPORT_ERROR))$'
CVD_CONFIG_SIEMPRE+='|^(CEDCONNECTOR_(ACTIVE_PLAN|AUTHORISE_TOKEN)|op_zohocrm_(api_token|time))$'
CVD_CONFIG_SIEMPRE+='|^update_(adminmenu|dboptimization|masscarrier)$'
CVD_CONFIG_SIEMPRE+='|^(RRSSFEED_(PASS_UNTIL|LAST_PASS|SWEEP|LAST_DELCHK|LAST_PRUNE)|ECOMCHECKMD5_OVERRIDE_PASS_TS)$'

# Las etiquetas de campaña que cvd.js quita de la dirección (CAMPANA). Las generales sirven para apuntar de dónde llega
# cualquier visita: si un PHP las lee, todas las de anuncios van directas. Las de una sola plataforma (TikTok, X,
# Pinterest…) las lee su módulo: van directas las visitas que traen esa, y las demás salen de la copia.
CVD_CAMPANAS_GENERALES='gclid|gbraid|wbraid|fbclid|msclkid|utm_[a-z_]+'
CVD_CAMPANAS_DE_UNA='gclsrc|gad_source|gad_campaignid|dclid|ttclid|twclid|srsltid|epik|_gl'

# cvd_lee_campanas CARPETA: «etiqueta fichero» por cada etiqueta de campaña que lee el PHP de la tienda, menos los ya
# atendidos (mailchimppro va directo; datalayertagmanager las lee al subir un pedido y las guarda su JavaScript). Con un «-»
# delante, las de un módulo que no está activo: al quitarlo puede quedar su carpeta, pero ese código ya no corre.
# 22/12/2026: dos tiendas mandaban a PrestaShop cada visita de Google Shopping por uno así. Si no se pueden leer los
# módulos, cuentan todos.
cvd_lee_campanas() {
    local activos etiquetas="($CVD_CAMPANAS_GENERALES|$CVD_CAMPANAS_DE_UNA)"
    activos=$(cvd_leer_tienda "SELECT name FROM $(cvd_t module) WHERE active=1" 2>/dev/null) || activos=''
    grep -raoE "(getValue|getIsset|\\\$_GET|\\\$_REQUEST|INPUT_GET|query->get)[^;]{0,12}['\"]${etiquetas}['\"]" \
        "$1/override" "$1/classes" "$1/controllers" "$1/themes" "$1/modules" --include='*.php' 2>/dev/null |
        grep -vE '/vendor/|/modules/(mailchimppro|datalayertagmanager)/' |
        awk -v carpeta="$1/modules/" -v activos="${activos//$'\n'/ }" -v etiqueta="['\"]${etiquetas}['\"]" '
            BEGIN { n = split(activos, a, " "); for (i = 1; i <= n; i++) si[a[i]] = 1 }
            {
                f = $0; sub(/\.php:.*/, ".php", f); lee = substr($0, length(f) + 2); parado = ""
                if (n && index(f, carpeta) == 1) {
                    m = substr(f, length(carpeta) + 1); sub(/\/.*/, "", m)
                    if (!(m in si)) parado = "-"
                }
                while (match(lee, etiqueta)) {
                    print parado substr(lee, RSTART + 1, RLENGTH - 2), f
                    lee = substr(lee, RSTART + RLENGTH)
                }
            }' | sort -u || true
}

# cvd_decide_campanas CARPETA: sin --campanas, si las visitas de anuncios salen de la copia (CVD_CAMPANAS) y cuáles, aun
# así, van directas porque un PHP lee su etiqueta (CVD_CAMPANAS_PHP: lo que se añade a CAMPANA_DE_PHP en cvd.js).
cvd_decide_campanas() {
    local todo leen parados
    CVD_CAMPANAS=compartidas CVD_CAMPANAS_PHP=''
    todo=$(cvd_lee_campanas "$1")
    parados=$(sed -n "s#^-[^ ]* $1/modules/\([^/]*\)/.*#\1#p" <<< "$todo" | sort -u | paste -sd' ' -)
    [ -z "$parados" ] || aviso "hay módulos sin activar que leen en PHP etiquetas de campaña: $parados. Ahora no cuentan; si se activa alguno, hay que volver a instalar cvd"
    leen=$(grep -E "^($CVD_CAMPANAS_GENERALES) " <<< "$todo" || true)
    if [ -n "$leen" ]; then
        CVD_CAMPANAS=directas
        aviso "estos ficheros leen en PHP etiquetas de campaña: $(cut -d' ' -f2- <<< "$leen" | sort -u | sed -n '1,5p' | paste -sd' ' -). Las visitas con gclid, fbclid o utm_ van directas; si se puede prescindir de ellas, --campanas=compartidas"
        return 0
    fi
    leen=$(grep -E "^($CVD_CAMPANAS_DE_UNA) " <<< "$todo" || true)
    [ -n "$leen" ] || return 0
    CVD_CAMPANAS_PHP=$(cut -d' ' -f1 <<< "$leen" | sort -u | sed 's/.*/|&=/' | tr -d '\n')
    aviso "estos ficheros leen en PHP la etiqueta de su plataforma: $(cut -d' ' -f2- <<< "$leen" | sort -u | sed -n '1,5p' | paste -sd' ' -). Las visitas que traen $(cut -d' ' -f1 <<< "$leen" | sort -u | paste -sd' ' -) van directas; las demás de anuncios salen de la copia"
}

# --config-ignorar: la condición del disparador de configuración para el suceso $1, de modo que escribir esos nombres
# (marcas de tiempo, candados, tokens que un módulo reescribe solo) no renueve la caché.
cvd_guarda_config() {
    local re="$CVD_CONFIG_SIEMPRE${CVD_CONFIG_IGNORAR:+|$CVD_CONFIG_IGNORAR}"
    case "$1" in
    INSERT) printf "NEW.\`name\` NOT REGEXP '%s'" "$re" ;;
    DELETE) printf "OLD.\`name\` NOT REGEXP '%s'" "$re" ;;
    *) printf "NOT (NEW.\`name\` REGEXP '%s' AND OLD.\`name\` REGEXP '%s')" "$re" "$re" ;;
    esac
}

# El constructor de páginas de Panda (steasybuilder, un Elementor) rehace al pintar el CSS que él mismo deriva
# (meta_key «_elementor_css»): en una tienda real renovaba toda la caché cada 75 s. Lo que se edita está en las
# demás metas. Borrar un CSS que tenía fichero sí renueva: las páginas guardadas lo enlazan.
cvd_guarda_constructor() {
    case "$1" in
    INSERT) printf "NEW.\`meta_key\` <> '_elementor_css'" ;;
    DELETE) printf "OLD.\`meta_key\` <> '_elementor_css' OR OLD.\`meta_value\` LIKE '%%\"file\"%%'" ;;
    *) printf "NOT (NEW.\`meta_key\` <=> '_elementor_css' AND OLD.\`meta_key\` <=> '_elementor_css')" ;;
    esac
}

# Cuerpo del disparador de cambio de stock_available: si solo cambian las unidades, sin cruzar el umbral de «últimas
# unidades» o de agotado (el mayor de PS_LAST_QTIES y las cantidades mínimas de compra) y sin ser parte de un pack, sube
# solo el contador del grupo del producto: se renuevan sus fichas y nada más. Cualquier otra cosa, o una duda, sube la
# versión de toda la tienda.
cvd_cuerpo_stock() {
    local igual=$1 otras=$2
    printf 'BEGIN DECLARE cvd_g BOOL DEFAULT NULL; DECLARE cvd_u BOOL DEFAULT NULL; DECLARE cvd_t BIGINT DEFAULT NULL; '
    printf 'DECLARE CONTINUE HANDLER FOR 1146, 1054 BEGIN END; '
    printf 'SET cvd_g = NOT (%s); ' "$igual"
    printf 'IF cvd_g IS NOT FALSE THEN '
    printf 'SET cvd_u = (%s); ' "$otras"
    printf 'IF cvd_u IS TRUE THEN SET cvd_u = NULL; '
    printf "SELECT GREATEST(COALESCE((SELECT CAST(value AS SIGNED) FROM %s WHERE name = 'PS_LAST_QTIES' %s ORDER BY id_shop IS NULL, id_shop_group IS NULL LIMIT 1), 3), " "$(cvd_t configuration)" "$CVD_F_TIENDA"
    printf 'COALESCE((SELECT MAX(minimal_quantity) FROM %s WHERE id_product = NEW.id_product), 1), ' "$(cvd_t product_shop)"
    printf 'COALESCE((SELECT MAX(minimal_quantity) FROM %s WHERE id_product_attribute = NEW.id_product_attribute AND NEW.id_product_attribute > 0), 0)) INTO cvd_t; ' "$(cvd_t product_attribute_shop)"
    printf 'SET cvd_u = cvd_t IS NOT NULL AND OLD.quantity > cvd_t AND NEW.quantity > cvd_t AND NOT EXISTS (SELECT 1 FROM %s WHERE id_product_item = NEW.id_product); ' "$(cvd_t pack)"
    printf 'END IF; '
    printf 'IF cvd_u IS TRUE THEN UPDATE `%s`.cubo SET v = v + 1 WHERE id = NEW.id_product %% %s; ' "$CVD_C" "$CVD_NCUBOS"
    printf 'UPDATE `%s`.version SET cubos = cubos + 1 WHERE id = CONNECTION_ID() %% 16; ' "$CVD_C"
    printf 'ELSE UPDATE `%s`.version SET v = v + 1 WHERE id = CONNECTION_ID() %% 16; END IF; ' "$CVD_C"
    printf 'END IF; END'
}

# Clave de MariaDB al azar, con mayúsculas, minúsculas, cifras y un signo (simple_password_check lo pide si está activo).
cvd_clave_azar() {
    local clave
    while :; do
        clave=$(tr -dc A-Za-z0-9 < /dev/urandom 2>/dev/null | head -c 32 || true)
        if [ ${#clave} = 32 ] && [[ "$clave" =~ [A-Z] ]] && [[ "$clave" =~ [a-z] ]] && [[ "$clave" =~ [0-9] ]]; then
            break
        fi
    done
    printf '%s.%s' "${clave:0:16}" "${clave:16}"
}

# La cuenta con cuyos permisos se ejecutan los disparadores («cvd_<nombre>.def»; el punto no cabe en un nombre de
# instancia, así que no choca con otra). Nunca root: un disparador lee tablas de la tienda, y quien controle la base de
# datos de la tienda puede cambiar una por una vista que llame a una función suya, que se ejecutaría con esos permisos.
# Solo da (repetir un GRANT no cambia nada) y nunca quita: sin permisos ni un instante, las escrituras de la tienda
# fallarían. Nadie entra con ella: la clave no se guarda y la cuenta queda bloqueada.
cvd_definidor() {
    local u="'$CVD_C.def'@'localhost'" bd_like c_like
    bd_like=${CVD_BD//_/\\_}
    c_like=${CVD_C//_/\\_}
    {
        printf "CREATE USER IF NOT EXISTS %s IDENTIFIED BY '%s';\n" "$u" "$(cvd_clave_azar)"
        printf 'GRANT SELECT, TRIGGER ON `%s`.* TO %s;\n' "$bd_like" "$u"
        printf 'GRANT SELECT, UPDATE ON `%s`.* TO %s;\n' "$c_like" "$u"
    } | sql || return 1
    # MariaDB anterior a 10.4.2 no sabe bloquear cuentas: se queda con su clave al azar, que no tiene nadie.
    sql -e "ALTER USER $u ACCOUNT LOCK" 2>/dev/null || true
}

# Cada tabla de la tienda que cumple la condición $1, con cuántas columnas tienen un nombre raro y sus columnas
# («nombre:tipo», en orden).
cvd_tablas_columnas() {
    sql -e "SET SESSION group_concat_max_len = 16777216;
            SELECT c.TABLE_NAME, SUM(c.COLUMN_NAME NOT REGEXP '^[A-Za-z0-9_]+\$'),
                   GROUP_CONCAT(CONCAT(c.COLUMN_NAME, ':', c.DATA_TYPE) ORDER BY c.ORDINAL_POSITION SEPARATOR ' ')
              FROM information_schema.COLUMNS c
              JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
             WHERE c.TABLE_SCHEMA = '$CVD_BD' AND t.TABLE_TYPE = 'BASE TABLE'
               AND $1
             GROUP BY c.TABLE_NAME ORDER BY c.TABLE_NAME"
}

# Lee las líneas de cvd_tablas_columnas y escribe los tres disparadores de cada tabla, uno por línea. Las tablas con
# columnas de nombre raro llevan el de cambio simple, que sube la versión siempre. Deja en las variables de quien la
# llama «listos» (1: las ventas renuevan solo su grupo) y «calendario» (3: los precios especiales cuentan aparte).
# $1: 0 en una instalación anterior, sin las columnas de los cambios comerciales y de las traducciones: ahí ningún disparador
# las nombra, porque no subirían la versión y el cambio no se vería.
cvd_sql_disparadores() {
    local t raros cols q igual otras par ev e nombre guarda cuerpo aparte=${1:-1} comercial=', comercial = comercial + 1'
    local -a pares
    [ "$aparte" = 1 ] || comercial=''
    while IFS=$'\t' read -r t raros cols; do
        [ -n "$t" ] || continue
        q=${t//\`/\`\`}
        igual='' otras=''
        if [ "$raros" = 0 ] && [ -n "$cols" ]; then
            igual=$(cvd_igual "$(cvd_sin_ignoradas "$t" "$cols")")
            if [ "$t" = "${CVD_P}stock_available" ] && [ "$CVD_NCUBOS" != 0 ]; then
                read -ra pares <<< "$cols"
                for par in "${pares[@]}"; do
                    case "${par%%:*}" in
                    quantity | physical_quantity | reserved_quantity) ;;
                    *) otras+=${otras:+ }$par ;;
                    esac
                done
                if [ "${#pares[@]}" -gt 0 ] && [[ " $cols " == *" quantity:"* ]] && [[ " $cols " == *" id_product:"* ]] &&
                    [[ " $cols " == *" id_product_attribute:"* ]] && [ -n "$otras" ]; then
                    otras=$(cvd_igual "$otras")
                else
                    otras=''
                fi
            fi
        fi
        for ev in INSERT UPDATE DELETE; do
            e=${ev:0:1}
            e=${e,,}
            nombre=cvd_${t}_$e
            if [ ${#nombre} -gt 64 ] || [[ ! "$t" =~ ^[A-Za-z0-9_]+$ ]]; then
                nombre=cvd_$(printf '%s' "$t" | md5sum | cut -c1-16)_$e
            fi
            guarda=''
            if [ "$t" = "${CVD_P}configuration" ]; then
                guarda=$(cvd_guarda_config "$ev")
            elif [ "$t" = "${CVD_P}st_easy_builder_postmeta" ] && [[ " $cols " == *" meta_key:"* ]] &&
                [[ " $cols " == *" meta_value:"* ]]; then
                guarda=$(cvd_guarda_constructor "$ev")
            fi
            if [ "$ev" = UPDATE ] && [ -n "$otras" ]; then
                cuerpo=$(cvd_cuerpo_stock "$igual" "$otras")
            elif [ "$ev" = UPDATE ] && [ -n "$igual" ]; then
                cuerpo=$(cvd_cuerpo_cambio "$igual" "$guarda")
            else
                cuerpo=$(cvd_cuerpo_siempre "$guarda")
            fi
            if [ "$ev" = UPDATE ] && [ -n "$igual" ] && [ "$aparte" = 1 ] && [[ " $cols " == *" id_lang:"* ]]; then
                case "${t#"$CVD_P"}" in
                product_lang | category_lang | manufacturer_lang | supplier_lang | cms_lang | cms_category_lang)
                    cuerpo=$(cvd_cuerpo_idioma "$igual" "$cols")
                    ;;
                esac
            fi
            if [ "$t" = "${CVD_P}specific_price" ]; then
                # La misma escritura bloquea una sola fila y conserva el aviso general de siempre.
                if [[ "$cuerpo" == *'SET v = v + 1 WHERE'* ]]; then
                    cuerpo=${cuerpo/SET v = v + 1 WHERE/SET v = v + 1, precios = precios + 1$comercial WHERE}
                    calendario=$((calendario + 1))
                fi
            else
                case "${t#"$CVD_P"}" in
                product | product_shop | product_attribute | product_attribute_shop | stock_available | \
                    specific_price_rule* | specific_price_priority | cart_rule*)
                    # El stock que conserva disponibilidad sigue limitado a su grupo. Solo el cambio general que ya emite
                    # el disparador abre una versión comercial para fichas y listados.
                    cuerpo=${cuerpo/SET v = v + 1 WHERE/SET v = v + 1$comercial WHERE}
                    ;;
                esac
            fi
            printf 'CREATE OR REPLACE DEFINER=`%s.def`@`localhost` TRIGGER `%s`.`%s` AFTER %s ON `%s`.`%s` FOR EACH ROW %s;;\n' \
                "$CVD_C" "$CVD_BD" "$nombre" "$ev" "$CVD_BD" "$q" "$cuerpo"
        done
        if [ -n "$otras" ]; then
            listos=1
        fi
    done
}

# Las tablas excluidas no llevan disparador (por si lo tenían de antes, con otra lista). $1: segundos que se espera a que
# una tabla quede libre.
cvd_excluidas_sin_disparador() {
    local ordenes
    ordenes=$(sql -e "$(cvd_sql_quitar_disparadores "$CVD_BD" "$CVD_C" "AND EVENT_OBJECT_TABLE IN (SELECT tabla FROM \`$CVD_C\`.excluidas)")") ||
        return 1
    if [ -n "$ordenes" ]; then
        printf 'SET SESSION lock_wait_timeout=%s;\n%s\n' "$1" "$ordenes" | sql
    fi
}

# Las listas del núcleo (tablas excluidas, claves de configuración y columnas que no renuevan) crecen con cada versión
# del instalador. En una tienda ya instalada las pone al día «reparar»: entran las tablas nuevas y se cambian solo los
# disparadores que llevan dentro una lista distinta, sin rehacer los demás ni vaciar la caché. 22/12/2026: una tienda
# real seguía con las listas del día en que se instaló, y dos módulos nuevos le tiraban toda la caché 2.300 veces al día.
cvd_listas_al_dia() {
    local quiere tiene nuevas='' tmp t linea nombre cuerpo especiales puestos filas aparte cambian=0 listos=0 calendario=0
    local -a lista=()
    quiere=$({ cvd_excluidas; tr ',' '\n' <<< "${CVD_EXCLUIR:-}"; } | sed "/^\$/d; s/^/$CVD_P/" | LC_ALL=C sort -u)
    tiene=$(sql -e "SELECT tabla FROM \`$CVD_C\`.excluidas") || return 1
    tiene=$(LC_ALL=C sort -u <<< "$tiene")
    # Una tabla que sale de la lista vuelve a vigilarse: necesita sus disparadores y la caché vacía. Eso es rehacerlo todo.
    if [ -n "$(LC_ALL=C comm -13 <(printf '%s\n' "$quiere") <(printf '%s\n' "$tiene") | sed '/^$/d')" ]; then
        cvd_bd
        return
    fi
    nuevas=$(LC_ALL=C comm -23 <(printf '%s\n' "$quiere") <(printf '%s\n' "$tiene") | sed '/^$/d')
    tmp=$(mktemp)
    # Primero entran en la lista y después pierden sus disparadores: al revés, el vigilante apagaría la caché.
    if [ -n "$nuevas" ]; then
        {
            while IFS= read -r t; do
                printf "INSERT IGNORE INTO \`%s\`.excluidas VALUES ('%s');\n" "$CVD_C" "$t"
            done <<< "$nuevas"
            printf 'DELETE FROM `%s`.columnas WHERE tabla IN (SELECT tabla FROM `%s`.excluidas);\n' "$CVD_C" "$CVD_C"
        } > "$tmp"
        if ! sql < "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if ! cvd_excluidas_sin_disparador 5; then
        rm -f "$tmp"
        return 1
    fi
    especiales="'${CVD_P}configuration'"
    IFS=, read -ra lista <<< "$CVD_COLUMNAS_SIEMPRE,${CVD_IGNORAR_COLUMNAS:-}"
    for t in "${lista[@]}"; do
        if [ -n "$t" ]; then
            especiales+=",'$CVD_P${t%%.*}'"
        fi
    done
    if ! aparte=$(sql -e "SELECT COUNT(*) = 2 FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='$CVD_C' AND TABLE_NAME='version'
                           AND COLUMN_NAME IN ('comercial', 'traducciones')") ||
        ! puestos=$(sql --raw -e "SELECT CONCAT(TRIGGER_NAME, ' ', ACTION_STATEMENT) FROM information_schema.TRIGGERS
                                  WHERE TRIGGER_SCHEMA='$CVD_BD' AND EVENT_OBJECT_TABLE IN ($especiales)") ||
        ! filas=$(cvd_tablas_columnas "c.TABLE_NAME IN ($especiales) AND c.TABLE_NAME NOT IN (SELECT tabla FROM \`$CVD_C\`.excluidas)"); then
        rm -f "$tmp"
        return 1
    fi
    {
        printf 'SET SESSION lock_wait_timeout=5;\nDELIMITER ;;\n'
        while IFS= read -r linea; do
            nombre=${linea#* TRIGGER \`"$CVD_BD"\`.\`}
            nombre=${nombre%%\`*}
            cuerpo=${linea#* FOR EACH ROW }
            if [[ $'\n'$puestos$'\n' != *$'\n'"$nombre ${cuerpo%;;}"$'\n'* ]]; then
                printf '%s\n' "$linea"
                cambian=$((cambian + 1))
            fi
        done < <(cvd_sql_disparadores "$aparte" <<< "$filas")
        printf 'DELIMITER ;\n'
    } > "$tmp"
    # Sin la cuenta que los firma, un disparador nuevo haría fallar cada escritura de la tienda (1449): se asegura antes.
    if [ "$cambian" != 0 ] && ! { cvd_definidor && sql < "$tmp"; }; then
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    if [ -n "$nuevas" ] || [ "$cambian" != 0 ]; then
        bien "cvd «$CVD_N»: listas al día: $(grep -c . <<< "$nuevas" || true) nombres de tabla más que no renuevan la caché y $cambian disparadores cambiados"
    fi
}

# Contador, grupos de productos, huella de columnas, lista de excluidas y disparadores. CREATE OR REPLACE: con la tienda
# en marcha no hay ni un instante en que una tabla se quede sin disparador.
cvd_bd() {
    local tmp t filas tablas disp mal excl listos=0 calendario=0
    local -a extra=()
    tmp=$(mktemp)
    {
        printf 'CREATE DATABASE IF NOT EXISTS `%s` CHARACTER SET utf8mb4;\n' "$CVD_C"
        printf 'CREATE TABLE IF NOT EXISTS `%s`.version (id TINYINT UNSIGNED NOT NULL PRIMARY KEY, v BIGINT UNSIGNED NOT NULL DEFAULT 0) ENGINE=InnoDB;\n' "$CVD_C"
        printf 'ALTER TABLE `%s`.version ADD COLUMN IF NOT EXISTS cubos BIGINT UNSIGNED NOT NULL DEFAULT 0;\n' "$CVD_C"
        # NULL mantiene el modo compatible hasta completar los tres disparadores de precios.
        printf 'ALTER TABLE `%s`.version ADD COLUMN IF NOT EXISTS precios BIGINT UNSIGNED DEFAULT NULL;\n' "$CVD_C"
        printf 'ALTER TABLE `%s`.version ADD COLUMN IF NOT EXISTS comercial BIGINT UNSIGNED DEFAULT NULL;\n' "$CVD_C"
        printf 'ALTER TABLE `%s`.version ADD COLUMN IF NOT EXISTS traducciones BIGINT UNSIGNED NOT NULL DEFAULT 0;\n' "$CVD_C"
        printf 'CREATE TABLE IF NOT EXISTS `%s`.idioma (id_lang INT UNSIGNED NOT NULL PRIMARY KEY, v BIGINT UNSIGNED NOT NULL DEFAULT 0) ENGINE=InnoDB;\n' "$CVD_C"
        printf 'UPDATE `%s`.version SET precios = NULL;\n' "$CVD_C"
        printf 'UPDATE `%s`.version SET comercial = NULL;\n' "$CVD_C"
        printf 'INSERT IGNORE INTO `%s`.version (id, v) VALUES %s;\n' "$CVD_C" "$(seq -s, -f '(%g,0)' 0 15)"
        if [ "$CVD_NCUBOS" != 0 ]; then
            printf 'CREATE TABLE IF NOT EXISTS `%s`.cubo (id SMALLINT UNSIGNED NOT NULL PRIMARY KEY, v BIGINT UNSIGNED NOT NULL DEFAULT 0) ENGINE=InnoDB;\n' "$CVD_C"
            printf 'DELETE FROM `%s`.cubo WHERE id >= %s;\n' "$CVD_C" "$CVD_NCUBOS"
            printf 'INSERT IGNORE INTO `%s`.cubo (id, v) VALUES %s;\n' "$CVD_C" "$(seq -s, -f '(%g,0)' 0 $((CVD_NCUBOS - 1)))"
        else
            printf 'DROP TABLE IF EXISTS `%s`.cubo;\n' "$CVD_C"
        fi
        # Los países y los idiomas que Nginx manda directos (cvd_lista_apuntar): con ellos compara el vigilante.
        for t in paises idiomas; do
            printf 'CREATE TABLE IF NOT EXISTS `%s`.%s (iso VARCHAR(10) NOT NULL PRIMARY KEY) ENGINE=InnoDB;\n' "$CVD_C" "$t"
        done
        printf 'CREATE TABLE IF NOT EXISTS `%s`.excluidas (tabla VARCHAR(64) NOT NULL PRIMARY KEY) ENGINE=InnoDB;\n' "$CVD_C"
        printf 'DELETE FROM `%s`.excluidas;\n' "$CVD_C"
        # Varias tablas por línea, separadas por espacios; lo que va tras «#» es comentario.
        cvd_excluidas | while IFS= read -r t; do
            printf "INSERT IGNORE INTO \`%s\`.excluidas VALUES ('%s');\n" "$CVD_C" "$CVD_P$t"
        done
        # Las de --excluir (cvd_comprobar solo deja pasar letras, cifras y _).
        IFS=, read -ra extra <<<"${CVD_EXCLUIR:-}"
        for t in "${extra[@]}"; do
            printf "INSERT IGNORE INTO \`%s\`.excluidas VALUES ('%s');\n" "$CVD_C" "$CVD_P$t"
        done
        # Huella de las columnas de cada tabla vigilada, la misma que calcula el vigilante: si alguien añade una
        # columna, su autocomprobación avisa de que los disparadores de cambio ya no la miran.
        printf 'CREATE TABLE IF NOT EXISTS `%s`.columnas (tabla VARCHAR(64) NOT NULL PRIMARY KEY, firma CHAR(32) NOT NULL) ENGINE=InnoDB;\n' "$CVD_C"
        printf 'DELETE FROM `%s`.columnas;\n' "$CVD_C"
        printf 'SET SESSION group_concat_max_len = 16777216;\n'
        printf "INSERT INTO \`%s\`.columnas (tabla, firma)
SELECT SUBSTRING(t.NAME, LENGTH('%s/') + 1) AS tabla, MD5(GROUP_CONCAT(c.NAME, ':', c.MTYPE ORDER BY c.NAME SEPARATOR ',')) AS firma
  FROM information_schema.INNODB_SYS_TABLES t JOIN information_schema.INNODB_SYS_COLUMNS c ON c.TABLE_ID = t.TABLE_ID
 WHERE t.NAME LIKE '%s/%%' GROUP BY t.TABLE_ID
HAVING tabla IN (SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '%s' AND TABLE_TYPE = 'BASE TABLE')
   AND tabla NOT IN (SELECT tabla FROM \`%s\`.excluidas);\n" "$CVD_C" "$CVD_BD" "${CVD_BD//_/\\_}" "$CVD_BD" "$CVD_C"
    } > "$tmp"
    if ! sql < "$tmp" || ! cvd_definidor; then
        rm -f "$tmp"
        return 1
    fi
    # Las columnas, a una variable y no por una tubería: una consulta fallida pasaría por una tienda sin tablas, los
    # disparadores viejos seguirían puestos y la cuenta de abajo saldría bien.
    if ! cvd_excluidas_sin_disparador 30 ||
        ! filas=$(cvd_tablas_columnas "c.TABLE_NAME NOT IN (SELECT tabla FROM \`$CVD_C\`.excluidas)"); then
        rm -f "$tmp"
        return 1
    fi
    {
        printf 'SET SESSION lock_wait_timeout=30;\nDELIMITER ;;\n'
        cvd_sql_disparadores <<< "$filas"
        printf 'DELIMITER ;\n'
        if [ "$calendario" = 3 ]; then
            printf 'UPDATE `%s`.version SET precios = 0;\n' "$CVD_C"
        fi
        printf 'UPDATE `%s`.version SET comercial = 0;\n' "$CVD_C"
        printf 'UPDATE `%s`.version SET v = v + 1 WHERE id = 0;\n' "$CVD_C"
    } > "$tmp"
    if ! sql < "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    if [ "$CVD_NCUBOS" != 0 ] && [ "$listos" != 1 ]; then
        aviso "${CVD_P}stock_available no tiene las columnas de siempre: cada venta renovará toda la caché"
    fi
    tablas=$(sql -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$CVD_BD' AND TABLE_TYPE='BASE TABLE'
                     AND TABLE_NAME NOT IN (SELECT tabla FROM \`$CVD_C\`.excluidas)")
    # Solo cuentan los suyos: uno ajeno que nombre la tabla de versiones no hace fallar la reparación.
    disp=$(sql -e "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA='$CVD_BD' AND TRIGGER_NAME LIKE 'cvd\\_%'
                   AND ACTION_STATEMENT LIKE '%\`$CVD_C\`.version%'")
    if [ -z "$tablas" ] || [ "$tablas" = 0 ] || [ "$disp" != $((tablas * 3)) ]; then
        aviso "disparadores: $disp para $tablas tablas (tendrían que ser $((${tablas:-0} * 3)))"
        return 1
    fi
    # Las tablas que escribe cada visita no pueden llevar disparador: la versión cambiaría con cada página servida y la
    # caché no guardaría nada (04/12/2026: la lista se leía mal y quedaban todas vigiladas).
    mal=$(sql -e "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA='$CVD_BD' AND TRIGGER_NAME LIKE 'cvd\\_%'
                  AND EVENT_OBJECT_TABLE IN ('${CVD_P}guest', '${CVD_P}connections', '${CVD_P}cart')
                  AND ACTION_STATEMENT LIKE '%\`$CVD_C\`.version%'")
    if [ "$mal" != 0 ]; then
        aviso "las tablas de visitas (${CVD_P}guest, ${CVD_P}connections, ${CVD_P}cart) llevan disparador: falla la lista de excluidas"
        return 1
    fi
    excl=$(sql -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$CVD_BD'
                   AND TABLE_NAME IN (SELECT tabla FROM \`$CVD_C\`.excluidas)")
    bien "MariaDB: $disp disparadores en $tablas tablas de $CVD_BD ($excl excluidas)$([ "$listos" = 1 ] && printf '; las ventas renuevan solo el grupo de su producto')"
}

# Usuario del vigilante y lo único que puede hacer: leer. La lista de tablas, sus disparadores y el diccionario de InnoDB
# le llegan por vistas de su base de datos, limitadas a la tienda, que se ejecutan con los permisos de quien instala. Así
# no necesita TRIGGER (con el que podría crear o borrar disparadores en la tienda) ni PROCESS (con el que vería las
# consultas de todo el servidor). Las instalaciones anteriores los tenían: se le quita todo antes de dar lo que necesita.
# La clave ($1) va de printf (orden interna de bash, no sale en la lista de procesos) a MariaDB por la entrada estándar.
cvd_permisos() {
    local clave=$1 bd_like c_like t u="'$CVD_C'@'localhost'"
    # En GRANT ... ON `bd`.* y en LIKE el _ es comodín: se escapa.
    bd_like=${CVD_BD//_/\\_}
    c_like=${CVD_C//_/\\_}
    {
        printf "CREATE USER IF NOT EXISTS %s IDENTIFIED BY '%s';\nALTER USER %s IDENTIFIED BY '%s';\n" \
            "$u" "$clave" "$u" "$clave"
        printf 'REVOKE ALL PRIVILEGES, GRANT OPTION FROM %s;\n' "$u"
        printf 'CREATE OR REPLACE SQL SECURITY DEFINER VIEW `%s`.ver_tablas AS SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE' "$CVD_C"
        printf " FROM information_schema.TABLES WHERE TABLE_SCHEMA = '%s';\n" "$CVD_BD"
        printf 'CREATE OR REPLACE SQL SECURITY DEFINER VIEW `%s`.ver_disparadores AS SELECT TRIGGER_NAME,' "$CVD_C"
        printf " EVENT_OBJECT_SCHEMA, EVENT_OBJECT_TABLE FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA = '%s';\n" "$CVD_BD"
        printf 'CREATE OR REPLACE SQL SECURITY DEFINER VIEW `%s`.ver_diccionario AS SELECT NAME, TABLE_ID, N_COLS' "$CVD_C"
        printf " FROM information_schema.INNODB_SYS_TABLES WHERE NAME LIKE '%s/%%';\n" "$bd_like"
        printf 'CREATE OR REPLACE SQL SECURITY DEFINER VIEW `%s`.ver_columnas AS SELECT t.TABLE_ID, t.NAME AS tabla,' "$CVD_C"
        printf ' c.NAME AS columna, c.MTYPE FROM information_schema.INNODB_SYS_TABLES t'
        printf ' JOIN information_schema.INNODB_SYS_COLUMNS c ON c.TABLE_ID = t.TABLE_ID'
        printf " WHERE t.NAME LIKE '%s/%%';\n" "$bd_like"
        printf 'GRANT SELECT ON `%s`.* TO %s;\n' "$c_like" "$u"
        # Los precios con fecha, la configuración y los países (y la moneda, con geolocalización) y los idiomas activos
        # que mira la condición de apagado.
        for t in configuration specific_price country lang lang_shop shop; do
            printf 'GRANT SELECT ON `%s`.`%s%s` TO %s;\n' "$CVD_BD" "$CVD_P" "$t" "$u"
        done
    } | sql
}

# Usuario de MariaDB del vigilante y su fichero de entorno. La clave no se imprime nunca.
cvd_usuario() {
    local env=$1 clave apagada motivo
    clave=$(cvd_clave_azar)
    cvd_permisos "$clave" || return 1
    if [ "$CVD_GEO" = 1 ]; then
        apagada=$(cvd_geo_apagada)
        motivo='Caché apagada con la tienda en mantenimiento o si cambia lo comprobado de la geolocalización.'
    elif [ -n "$CVD_F_TIENDA" ]; then
        # Multitienda: cuenta el valor que vale para ESTA tienda (la suya, la de su grupo o la general), no el de las demás.
        apagada=$(cvd_apagada_tienda)
        motivo='Caché apagada con la tienda en mantenimiento o con geolocalización (cada país vería lo suyo).'
    else
        apagada="SELECT COUNT(*) FROM \`$CVD_BD\`.\`${CVD_P}configuration\` WHERE (name='PS_SHOP_ENABLE' AND value='0') OR (name='PS_GEOLOCATION_ENABLED' AND value='1')"
        motivo='Caché apagada con la tienda en mantenimiento o con geolocalización (cada país vería lo suyo).'
    fi
    if [ "$CVD_PAIS_NAV" = directo ] || [ "$CVD_SIN_IDIOMA" = directo ]; then
        motivo+=' También mientras Nginx no tenga los países o los idiomas de la tienda (el vigilante pide ponerlos al día).'
    fi
    apagada=$(cvd_sql_apagada "$apagada")
    install -d -m 755 "$ETC_DIR"
    (
        umask 077
        {
            printf '# cvd «%s»: generado por optimizar.sh el %s. Lleva la clave de MariaDB del vigilante: solo root.\n' "$CVD_N" "$(hoy)"
            printf 'CVD_DSN="mysql:unix_socket=%s;charset=utf8mb4"\n' "$CVD_SOCKET"
            printf 'CVD_USUARIO="%s"\n' "$CVD_C"
            printf 'CVD_CLAVE="%s"\n' "$clave"
            printf 'CVD_ESQUEMA_TIENDA="%s"\n' "$CVD_BD"
            printf 'CVD_ESQUEMA_CVD="%s"\n' "$CVD_C"
            printf 'CVD_CACHE="%s"\n' "$CVD_RAIZ/var/cache/prod"
            printf 'CVD_NGINX="http://%s"\n' "$CVD_CONTROL"
            printf '# %s\n' "$motivo"
            printf 'CVD_APAGADA_SI="%s"\n' "$apagada"
            printf '# Tienda PrestaShop: grupos de productos (0, sin grupos) y prefijo de sus tablas.\n'
            printf 'CVD_PRESTASHOP="1"\n'
            printf 'CVD_CUBOS="%s"\n' "$CVD_NCUBOS"
            printf 'CVD_PREFIJO="%s"\n' "$CVD_P"
            printf '# Segundos mínimos entre versiones por cambios de datos (0, cada cambio al momento).\n'
            printf 'CVD_AGRUPAR_S="%s"\n' "${CVD_AGRUPAR:-0}"
            if [ "$CVD_GEO" = 1 ]; then
                printf '# La base de IP y la huella de la que salió la lista de redes: si no coinciden, caché apagada.\n'
                printf 'CVD_GEO_BASE="%s"\n' "$CVD_MMDB"
                printf 'CVD_GEO_HUELLA="%s"\n' "$CVD_OPT/geo-$CVD_N.huella"
            fi
            printf '# Aviso para que root rehaga los disparadores (lo vigila cvd-disparadores-%s.path).\n' "$CVD_N"
            printf 'CVD_REPARAR="%s"\n' "$(cvd_bandera "$CVD_N")"
        } > "$env.tmp"
    )
    mv -f "$env.tmp" "$env"
    chmod 600 "$env"
}

# Con --instalar-paquetes: instala los paquetes de la distribución que faltan y vuelve a comprobar lo que dependía de
# ellos. Lo que no haya quedado bien se deja sin poner y el resto sigue. Los paquetes no se quitan con «quitar».
cvd_paquetes() {
    if [ "${#CVD_PAQUETES[@]}" = 0 ]; then
        return 0
    fi
    paso "apt: ${CVD_PAQUETES[*]}"
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${CVD_PAQUETES[@]}" >/dev/null; then
        DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "${CVD_PAQUETES[@]}" >/dev/null ||
            fallo "apt no ha podido instalar ${CVD_PAQUETES[*]} (arriba); no se ha tocado nada más"
    fi
    if [ "$CVD_BR" = 2 ]; then
        unset NGINX_LISTO
        detectar_nginx
        if nginx_acepta 'brotli on;'; then
            CVD_BR=1
        else
            CVD_BR=0
            aviso "brotli instalado, pero Nginx no lo carga: CSS, JS y páginas saldrán con gzip"
        fi
    fi
    if [ "$CVD_WEBP" != no ] && ! "$CVD_PYTHON" -I -c 'from PIL import features; import sys; sys.exit(0 if features.check("webp") else 1)' >/dev/null 2>&1; then
        CVD_WEBP=no
        aviso "Pillow instalado, pero sin WebP: las imágenes saldrán como están"
    fi
    if [ "$CVD_CALIENTES" != no ] && ! "$CVD_PYTHON3" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 6) else 1)' >/dev/null 2>&1; then
        CVD_CALIENTES=no
        aviso "Python 3.6 o posterior no responde en $CVD_PYTHON3: no se pone el calentador"
    fi
    if [ "$CVD_OPTIMIZADOR" != no ] && ! "$CVD_PYTHON_OPT" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' >/dev/null 2>&1; then
        CVD_OPTIMIZADOR=no
        aviso "Python 3.7 o posterior no responde en $CVD_PYTHON_OPT: no se pone el optimizador de páginas"
    fi
    # Si Nginx no ha cargado su brotli o al final no hay optimizador, cambia quién comprime las páginas.
    if [ "$CVD_BR" = 0 ] && cvd_brotli_optimizador; then
        CVD_BR=3
    elif [ "$CVD_BR" = 3 ] && ! cvd_brotli_optimizador; then
        CVD_BR=0
    fi
    if [ "$CVD_GEO" = 1 ] && [ "$CVD_GEO_PENDIENTE" = 1 ]; then
        if cvd_geo_generar; then
            CVD_GEO_PENDIENTE=0
            bien "geolocalización: $CVD_GEO_CUANTAS redes de $CVD_PAIS_ISO"
        else
            CVD_GEO=0
            CVD_GEO_APAGADA=1
            aviso "geolocalización activada: no se han podido sacar las redes de $CVD_PAIS_ISO (arriba): la caché de páginas queda apagada mientras lo esté"
        fi
    fi
    bien "paquetes instalados: ${CVD_PAQUETES[*]}"
}

# Espera hasta $2 segundos a que algo escuche en $1.
cvd_esperar() {
    local i
    for ((i = 0; i < $2 * 2; i++)); do
        if escuchando "$1"; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

# Para el vigilante. Al pararse apaga la caché en Nginx; si no llegara a hacerlo, la apaga la falta de latido, y por eso
# se espera algo más de lo que dura (LATIDO_MAX_MS en cvd.js).
cvd_vigilante_parar() {
    systemctl stop "cvd-vigilante-$1.service" 2>/dev/null || true
    if systemctl is-active --quiet "cvd-vigilante-$1.service"; then
        return 1
    fi
    sleep 4
}

# Para y quita una unidad de systemd que puso una instalación anterior y esta ya no usa.
cvd_parar_unidad() {
    systemctl disable --now --quiet "$1" 2>/dev/null || true
    if tiene_copia "$2"; then
        reponer "$2"
    fi
    systemctl reset-failed "$1" 2>/dev/null || true
}

# Escribe el servidor interno que atiende las visitas directas (las que no pueden compartir copia), con la marca de
# visitantes delante de PrestaShop ($1: la línea que la carga, o nada para dejarla fuera). Si el origen lo crea cvd, es
# ese mismo; si ya había uno y la marca va por origen (--marca=origen), se crea otro igual al lado, en CVD_ORIGEN_MARCA,
# y el que había no se toca. Con --marca=pool o --marca=no las visitas directas van al origen que ya había.
cvd_origenes() {
    SUST=([N]="$CVD_N" [FECHA]="$(hoy)" [RAIZ]="$CVD_RAIZ" [CUERPO]="$CVD_CUERPO" [FASTCGI]="$CVD_FASTCGI")
    # shellcheck disable=SC2016
    BLOQUE=([ADMIN]="    location /$CVD_ADMIN/ { try_files \$uri \$uri/ /$CVD_ADMIN/index.php\$is_args\$args; }" [MARCA]="$1")
    if [ "$CVD_CREA_ORIGEN" = 1 ]; then
        SUST[ORIGEN]=$CVD_ORIGEN
        rellenar "$PLANTILLAS/origen-prestashop.conf" "$CVD_F_ORIGEN"
        if tiene_copia "$CVD_F_MARCA"; then
            reponer "$CVD_F_MARCA"
        fi
    else
        if [ "$CVD_DIRECTO" != "$CVD_ORIGEN" ]; then
            SUST[ORIGEN]=$CVD_ORIGEN_MARCA
            rellenar "$PLANTILLAS/origen-prestashop.conf" "$CVD_F_MARCA"
        elif tiene_copia "$CVD_F_MARCA"; then
            reponer "$CVD_F_MARCA"
        fi
        if tiene_copia "$CVD_F_ORIGEN"; then
            reponer "$CVD_F_ORIGEN"
        fi
    fi
}

# Lo que el optimizador cambia en el borde ($1: optimizador.py ya instalado). Con él, las páginas le llegan a él y, si
# no responde, al origen; la clave de la caché lleva su versión, para que con otro optimizador u otro tope de imagen las
# copias guardadas dejen de servirse y se rehagan. Sin él, el compresor pide al origen, como antes.
cvd_paginas() {
    if [ "$CVD_OPTIMIZADOR" != no ]; then
        CVD_PAGINAS=$(printf '    server %s max_fails=1 fail_timeout=10s;\n    server %s backup;' "$CVD_OPTIMIZADOR" "$CVD_ORIGEN")
        CVD_OPT_CLAVE="|o$(printf '%s %s %s %s' "$(sha256sum <"$1")" "$CVD_OPT_IMAGEN" "$CVD_OPT_TRAS" "$CVD_PRECARGA" \
            | sha256sum | cut -c1-8)"
        CVD_OPT_TXT="$CVD_OPTIMIZADOR (cvd-optimizador-$CVD_N.service; si no responde, el compresor pide al origen)"
    else
        CVD_PAGINAS="    server $CVD_ORIGEN;"
        CVD_OPT_CLAVE=''
        CVD_OPT_TXT='no: el compresor pide las páginas al origen'
    fi
}

# Cabeceras de la portada pedida al borde ($1: la cabecera Cookie, o nada; $2: la dirección del visitante, o nada: la de
# la propia máquina). El borde la admite porque la petición sale de la propia máquina, y con geolocalización no cachea
# si no se la dicen. Lleva la clave porque con la dirección de otro país el borde no enseña sus cabeceras sin ella.
cvd_portada() {
    cvd_curl -s -o /dev/null -D - --max-time 60 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
        ${1:+-H "Cookie: $1"} -H "X-Real-IP: ${2:-127.0.0.1}" "http://$CVD_BORDE${CVD_PORTADA:-/}" 2>/dev/null | tr -d '\r'
}

# Cabecera X-Nginx-Cache de esa portada (vacía si no ha pasado por la caché).
# ¿Llevan estas cookies la marca de un visitante nuevo? Anónimo, sin carrito y en el idioma de la tienda; con «p» detrás si
# PrestaShop ya ha decidido su país (cvd-marca.php).
cvd_marcado() { [[ "$1" =~ (^|\ )cvd_p=[0-9a-f]{16}dp?(;|$) ]]; }
cvd_cache_de() { cvd_portada "${1:-}" "${2:-}" | sed -n 's/^X-Nginx-Cache: *//Ip' | head -n 1; }

# La portada de la copia compartida no puede llevar cookies: repartiría las de quien la llenó a todos los demás. Si las
# lleva, se apaga la caché antes que nada y la instalación falla.
cvd_copia_sin_cookies() {
    local cabeceras nombres
    cabeceras=$(cvd_portada || true)
    printf '%s\n' "$cabeceras" | grep -i '^X-Nginx-Cache:' >/dev/null || return 0
    nombres=$(printf '%s\n' "$cabeceras" | sed -n 's/^set-cookie: *\([^=;]*\).*/\1/Ip' | sort -u | tr '\n' ' ')
    if [ -z "$nombres" ]; then
        bien "la copia compartida sale sin cookies"
        return 0
    fi
    systemctl disable --now --quiet "cvd-vigilante-$CVD_N.service" 2>/dev/null || true
    cvd_curl -s -o /dev/null --max-time 10 "http://$CVD_CONTROL/apagar" || true
    cvd_deshacer "la copia compartida sale con cookies (${nombres% }) y repartiría las de un visitante a todos: busca «proxy_pass_header Set-Cookie» en /etc/nginx"
}

# Por https la marca tiene que salir con «Secure»; sin él viajaría sin cifrar en la primera petición por http. $1: las
# cabeceras de una visita directa.
cvd_marca_segura() {
    local marcas
    [ "$CVD_PROTO" = https ] || return 0
    marcas=$(printf '%s\n' "$1" | grep -i '^set-cookie: *cvd_p=' || true)
    if [ -n "$marcas" ] && printf '%s\n' "$marcas" | grep -viE ';[[:space:]]*secure([[:space:]]*(;|$))' >/dev/null; then
        cvd_deshacer "la cookie cvd_p sale sin «Secure» en una visita por https: algo entre PrestaShop y el borde la cambia"
    fi
}

# Con --carrito-compartido=si, la portada guardada tiene que llevar el guion: sin él, quien tiene carrito vería la
# cabecera vacía.
cvd_carrito_probar() {
    local cuerpo
    cuerpo=$(curl -s --max-time 60 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" -H 'X-Real-IP: 127.0.0.1' \
        "http://$CVD_BORDE${CVD_PORTADA:-/}" 2>/dev/null | tr -d '\000')
    case "$cuerpo" in
    *'data-cvd="carrito"'*) bien "la copia compartida lleva el guion del carrito" ;;
    *) cvd_deshacer "la copia compartida sale sin el guion del carrito: quien tenga carrito vería la cabecera vacía" ;;
    esac
}

# Prueba la geolocalización ya montada con la lista $1: la primera red del país tiene que salir de la caché y una dirección
# de documentación (192.0.2.1, de ningún país) tiene que ir a PrestaShop. Si la de fuera recibiera la copia, se deshace.
cvd_geo_probar() {
    local dentro hit fuera
    fuera=$(cvd_portada '' 192.0.2.1 || true)
    if printf '%s\n' "$fuera" | grep -i '^X-Nginx-Cache:' >/dev/null; then
        cvd_deshacer "una dirección de fuera de $CVD_PAIS_ISO recibe la copia compartida: la lista de redes no se está aplicando"
    fi
    if ! printf '%s\n' "$fuera" | grep -i '^X-Ps-Borde: *directa' >/dev/null; then
        aviso "una visita de fuera de $CVD_PAIS_ISO no llega a PrestaShop por el borde ($(printf '%s\n' "$fuera" | head -n 1))"
    else
        bien "geolocalización: una dirección de fuera de $CVD_PAIS_ISO va directa a PrestaShop"
    fi
    dentro=$(awk '/^[0-9]+\./ && !/^127\./ { sub(/\/.*/, ""); print; exit }' "$1")
    if [ -z "$dentro" ]; then
        aviso "la lista de $CVD_PAIS_ISO no tiene redes IPv4: no se ha probado una visita del país"
        return 0
    fi
    cvd_cache_de '' "$dentro" >/dev/null || true
    sleep 2
    hit=$(cvd_cache_de '' "$dentro" || true)
    if [ "$hit" = HIT ]; then
        bien "geolocalización: una dirección de $CVD_PAIS_ISO ($dentro) recibe la copia compartida (HIT)"
    else
        aviso "una dirección de $CVD_PAIS_ISO ($dentro) no sale de la caché del borde (X-Nginx-Cache: ${hit:-ninguna})"
    fi
}

# cvd.js y la configuración del borde. Aparte porque con el origen recién creado puede haber que pintarlos otra vez:
# hasta que Nginx no lo sirve no se ven las direcciones de las fichas (--cubos=auto). Usa las variables de cvd_instalar.
# Nombres de agentes separados por comas -> alternativas de una expresión regular (solo letras, números, _ . -).
cvd_agentes_validos() { [[ "$1" =~ ^[A-Za-z0-9_.-]+(,[A-Za-z0-9_.-]+)*$ ]]; }
cvd_alternativas() { printf '%s' "$1" | sed 's/\./\\./g; s/,/|/g'; }

# Opciones de robots y dispositivos: --buscadores, --limite-ia y --un-dispositivo.
cvd_opciones_robots() {
    CVD_BUSCADORES=$(op buscadores)
    CVD_BUSCADORES=${CVD_BUSCADORES:-no}
    case "$CVD_BUSCADORES" in
    no | si | forzar) ;;
    *)
        falta "--buscadores=$CVD_BUSCADORES: no, si (se activa si reciben la misma página) o forzar"
        CVD_BUSCADORES=no
        ;;
    esac
    CVD_BUSCADORES_LISTA=$(op buscadores-lista)
    CVD_BUSCADORES_LISTA=${CVD_BUSCADORES_LISTA:-Googlebot,bingbot,Applebot,DuckDuckBot}
    if ! cvd_agentes_validos "$CVD_BUSCADORES_LISTA"; then
        falta "--buscadores-lista: nombres de agente separados por comas, sin espacios"
        CVD_BUSCADORES=no
        CVD_BUSCADORES_LISTA=Googlebot
    fi
    CVD_LIMITE_IA=$(op limite-ia)
    CVD_LIMITE_IA=${CVD_LIMITE_IA:-1}
    if [[ ! "$CVD_LIMITE_IA" =~ ^[0-9]{1,4}$ ]]; then
        falta "--limite-ia=$CVD_LIMITE_IA: páginas por segundo para cada familia de agentes de IA, de 0 (apagado) a 9999"
        CVD_LIMITE_IA=0
    fi
    CVD_LIMITE_IA=$((10#$CVD_LIMITE_IA))
    CVD_LIMITE_IA_LISTA=$(op limite-ia-agentes)
    CVD_LIMITE_IA_LISTA=${CVD_LIMITE_IA_LISTA:-meta-external,meta-webindexer,GPTBot,OAI-SearchBot,ClaudeBot,PerplexityBot,Bytespider,Amazonbot,CCBot,cohere-ai,MistralAI}
    if ! cvd_agentes_validos "$CVD_LIMITE_IA_LISTA"; then
        falta "--limite-ia-agentes: nombres de agente separados por comas, sin espacios"
        CVD_LIMITE_IA=0
    fi
    CVD_UN_DISP=0
    if tiene un-dispositivo; then
        CVD_UN_DISP=1
    fi
}

CVD_UA_ORDENADOR='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
CVD_UA_MOVIL='Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1'
CVD_UA_TABLETA='Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1'

# Tiendas sin número en la dirección: la primera de las enlazadas en la portada cuyo <body> es el de una categoría.
cvd_categoria_sin_id() {
    local ruta n=0
    while IFS= read -r ruta; do
        [ "$n" -lt 12 ] || break
        n=$((n + 1))
        if cvd_curl_origen -s --compressed --max-time 60 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
            -A "$CVD_UA_ORDENADOR" "http://$CVD_ORIGEN$ruta" 2>/dev/null | grep -E '<body[^>]*id="category"' >/dev/null; then
            printf '%s\n' "$ruta"
            return 0
        fi
    done < <(printf '%s\n' "$1" | grep -E '^/([a-z]{2}/)?[a-z0-9][a-z0-9-]+/?$' | awk '!v[$0]++')
}

# La portada, una categoría y una ficha, sacadas de la portada.
cvd_muestras() {
    local html categoria portada=${CVD_PORTADA:-/}
    printf '%s\n' "$portada"
    html=$(cvd_curl_origen -s --compressed --max-time 60 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
        -A "$CVD_UA_ORDENADOR" "http://$CVD_ORIGEN$portada" 2>/dev/null | grep -oE "href=\"https?://$CVD_HOST/[^\"?#]*\"" |
        sed "s#^href=\"https\{0,1\}://$CVD_HOST##; s#\"\$##") || true
    categoria=$(printf '%s\n' "$html" | grep -E '^/([a-z]{2}/)?[0-9]+-[^/]+$' | head -n 1) || true
    [ -n "$categoria" ] || categoria=$(cvd_categoria_sin_id "$html") || true
    [ -z "$categoria" ] || printf '%s\n' "$categoria"
    printf '%s\n' "$html" | grep -E '\.html$' | grep -vE '^/([a-z]{2}/)?content/' | head -n 1 || true
}

# cvd_pedir_muestra DIRECCIÓN RUTA AGENTE DESTINO: la página como la pediría ese agente, sin cachés de la tienda.
cvd_pedir_muestra() {
    local con=cvd_curl_origen
    [ "$1" = "$CVD_ORIGEN" ] || con=cvd_curl
    "$con" -s --compressed --max-time 60 -o "$4" -w '%{http_code}' -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
        -H 'Cookie: ecom_no_cache=1' -H 'Accept: text/html,application/xhtml+xml,*/*;q=0.8' -A "$3" "http://$1$2" || true
}

# cvd_comparar_agentes DIRECCIÓN AGENTE...: «igual» si todos reciben la misma página que un navegador de ordenador en
# las muestras que no cambian solas; «distinta RUTA» o «nosesabe». Se comparan sin testigos ni marcas de tiempo.
cvd_comparar_agentes() {
    local donde=$1 t ruta agente cod r comparadas=0
    shift
    t=$(mktemp -d)
    while IFS= read -r ruta; do
        [ -n "$ruta" ] || continue
        [ "$(cvd_pedir_muestra "$donde" "$ruta" "$CVD_UA_ORDENADOR" "$t/a")" = 200 ] || continue
        [ "$(cvd_pedir_muestra "$donde" "$ruta" "$CVD_UA_ORDENADOR" "$t/b")" = 200 ] || continue
        for agente in "$@"; do
            cod=$(cvd_pedir_muestra "$donde" "$ruta" "$agente" "$t/c")
            if [ "$cod" != 200 ]; then
                rm -rf "$t"
                echo "distinta $ruta (HTTP $cod)"
                return 0
            fi
            r=$("$PHP_CLI" -n "$PLANTILLAS/cvd-comparar.php" "$t/a" "$t/b" "$t/c") || r=inestable
            case "$r" in
            igual) comparadas=$((comparadas + 1)) ;;
            distinta*)
                rm -rf "$t"
                echo "distinta $ruta"
                return 0
                ;;
            esac
        done
    done < <(cvd_muestras)
    rm -rf "$t"
    if [ "$comparadas" -gt 0 ]; then echo igual; else echo nosesabe; fi
}

# El agente con el que se presenta cada buscador de la lista.
cvd_agente_de() {
    case "$1" in
    Googlebot) echo 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)' ;;
    bingbot) echo 'Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)' ;;
    Applebot) echo 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15 (Applebot/0.1; +http://www.apple.com/go/applebot)' ;;
    DuckDuckBot) echo 'DuckDuckBot/1.1; (+http://duckduckgo.com/duckduckbot.html)' ;;
    *) echo "Mozilla/5.0 (compatible; $1/1.0)" ;;
    esac
}

# Tras la instalación: cada buscador se queda con la copia solo si la tienda le pinta lo mismo, y se propone una sola
# copia para todos los dispositivos si sale igual en los tres.
cvd_mirar_robots() {
    local r nombre iguales='' distintos='' sinsaber=''
    if [ "$CVD_BUSCADORES" = si ]; then
        # La lista ya viene validada: nombres sin espacios ni comodines.
        for nombre in ${CVD_BUSCADORES_LISTA//,/ }; do
            r=$(cvd_comparar_agentes "$CVD_ORIGEN" "$(cvd_agente_de "$nombre")")
            case "$r" in
            igual) iguales=${iguales:+$iguales,}$nombre ;;
            nosesabe) sinsaber=${sinsaber:+$sinsaber, }$nombre ;;
            *) distintos="${distintos:+$distintos, }$nombre en ${r#distinta }" ;;
            esac
        done
        [ -z "$distintos" ] || aviso "la tienda no pinta igual para estos buscadores ($distintos): siguen yendo a PrestaShop"
        [ -z "$sinsaber" ] || aviso "no he podido comparar lo que reciben $sinsaber (las páginas cambian solas entre peticiones): siguen yendo a PrestaShop. Si lo has comprobado a mano, --buscadores=forzar"
        [ -z "$iguales" ] || bien "reciben la misma página que una persona y salen de la copia compartida: ${iguales//,/, }"
        if [ "$iguales" != "$CVD_BUSCADORES_LISTA" ]; then
            if [ -n "$iguales" ]; then CVD_BUSCADORES_LISTA=$iguales; else CVD_BUSCADORES=no; fi
            cvd_pintar_borde
            nginx_probar_y_recargar || cvd_deshacer "Nginx no acepta el borde sin esos buscadores (arriba)"
        fi
    fi
    if [ "$CVD_UN_DISP" != 1 ]; then
        r=$(cvd_comparar_agentes "$CVD_COMPRESOR_HTML" "$CVD_UA_MOVIL" "$CVD_UA_TABLETA")
        if [ "$r" = igual ]; then
            decir "  La tienda pinta lo mismo en ordenador, móvil y tableta (portada, categoría y ficha). Con --un-dispositivo se"
            decir "  guarda una sola copia de cada página para los tres; compruébalo antes en las páginas con módulos propios."
        fi
    fi
}

# Las reglas de precarga según --precarga ($1). La plantilla trae las dos: descargar la página en cuanto se apunta al
# enlace («prefetch», eager) y dejarla pintada si el visitante se detiene en él («prerender», moderate). Con «prefetch»
# se corta la segunda.
cvd_reglas_precarga() {
    local spec
    spec=$(tr -d '\n' <"$PLANTILLAS/cvd-especulacion.json")
    if [ "$1" = prefetch ]; then
        spec="${spec%%, \"prerender\": *}}"
    fi
    printf '%s' "$spec"
}

cvd_pintar_borde() {
    local directas='(?!)'
    if [ "${#CVD_COOKIES[@]}" -gt 0 ]; then
        directas=$(IFS='|'; printf '%s' "${CVD_COOKIES[*]}")
    fi
    # El guion del carrito lo mete el compresor en la página que va a la caché; su huella va en la clave, para que con
    # otro guion las copias guardadas se rehagan.
    local carrito=${CVD_CARRITO:-no} carrito_clave='' carrito_guion=''
    if [ "$carrito" = si ]; then
        carrito_clave="|c$(sha256sum <"$PLANTILLAS/cvd-carrito.js" | cut -c1-8)"
        carrito_guion=$(printf '        sub_filter_once on;\n        sub_filter '\''</head>'\'' $cvd_%s_guion;' "$n")
    fi
    # «Atrás»: con «no-store», que es lo que manda PrestaShop, el navegador no guarda la página y la vuelve a pedir. La
    # copia de todos se sirve con «no-cache»: normal navegando, se revalida; al volver atrás, sale al instante. Solo con
    # el guion del carrito, que es quien repinta la cabecera; sin él se vería el carrito de antes.
    local atras_mapa='' atras_cab=''
    if [ "$carrito" = si ]; then
        atras_mapa=$(printf 'map "$cvd_%s_noindex$cvd_%s_sinconfirmar" $cvd_%s_atras {
    default $upstream_http_cache_control;
    "00" "no-cache";
}' "$n" "$n" "$n")
        atras_cab=$(printf '        proxy_hide_header Cache-Control;
        proxy_hide_header Pragma;
        proxy_hide_header Expires;
        add_header Cache-Control $cvd_%s_atras always;' "$n")
    fi
    # PrestaShop elige tienda y dominio por X-Forwarded-Host, y otras de estas cambian la dirección pedida: ninguna
    # entra en la clave de la copia, así que lo que mande el visitante no pasa de Nginx.
    local ajenas
    ajenas=$(printf '        proxy_set_header %s "";\n' $CVD_AJENAS)
    # Solo los fallos de caché llegan a los compresores, así que el límite va en ellos. Páginas: ráfaga del triple;
    # ficheros: del triple por diez, que una portada recién vaciada pide de golpe cientos de fotos.
    local lim=${CVD_LIMITE:-0} lim_zonas='' lim_paginas='' lim_ficheros=''
    if [ "$lim" != 0 ]; then
        lim_zonas=$(printf 'limit_req_zone $http_x_cvd_ip zone=cvdlp_%s:10m rate=%sr/s;\nlimit_req_zone $http_x_cvd_ip zone=cvdlf_%s:10m rate=%sr/s;' "$n" "$lim" "$n" "$lim")
        lim_paginas=$(printf '    limit_req zone=cvdlp_%s burst=%s nodelay;\n    limit_req_status 429;\n    limit_req_log_level warn;' "$n" $((lim * 3)))
        lim_ficheros=$(printf '    limit_req zone=cvdlf_%s burst=%s nodelay;\n    limit_req_status 429;\n    limit_req_log_level warn;' "$n" $((lim * 30)))
    fi
    # Ordenador, tableta y móvil: cada uno su copia, salvo --un-dispositivo (la tienda pinta lo mismo en los tres).
    local dispositivos=''
    if [ "${CVD_UN_DISP:-0}" != 1 ]; then
        dispositivos='    "~*(ipad|tablet|kindle|silk|playbook|android(?!.*mobile))" t;'$'\n'
        dispositivos+='    "~*(mobile|iphone|ipod|android|blackberry|opera mini|iemobile)" m;'
    fi
    # Buscadores con la copia compartida (--buscadores). Con ellos casa antes que con la regla general de robots.
    # Solo leen: si no hay copia, la página se pinta sin el optimizador y no se guarda. Fabricar una copia optimizada
    # cuesta más del doble que atenderlos directos (08/12/2026: 190 ms contra 72), y un rastreo pide cada página una vez.
    local buscadores='' busca_mapa='' busca_cab='' no_robot='' destino="cvd_${n}_paginas"
    if [ "${CVD_BUSCADORES:-no}" != no ]; then
        buscadores="    \"~*($(cvd_alternativas "$CVD_BUSCADORES_LISTA"))\" 0;"
        busca_mapa=$(printf 'map $http_user_agent $cvd_%s_busca {\n    default "";\n    "~*(%s)" 1;\n}\nupstream cvd_%s_sinopt {\n    server %s;\n    keepalive 8;\n}\nmap $http_x_cvd_sin_optimizar $cvd_%s_pag {\n    default cvd_%s_paginas;\n    1 cvd_%s_sinopt;\n}' \
            "$n" "$(cvd_alternativas "$CVD_BUSCADORES_LISTA")" "$n" "$CVD_ORIGEN" "$n" "$n" "$n")
        busca_cab="        proxy_set_header X-Cvd-Sin-Optimizar \$cvd_${n}_busca;"
        no_robot=" \$cvd_${n}_busca"
        destino="\$cvd_${n}_pag"
    fi
    # Agentes de IA: un tope por familia, no por dirección IP (rastrean desde miles). Cuenta toda página que piden,
    # guardada o no; los ficheros no. Nginx lo aplica una sola vez por petición aunque esté en los dos «location».
    local ia=${CVD_LIMITE_IA:-0} ia_zona='' ia_limite='' agente
    if [ "$ia" != 0 ]; then
        ia_zona=$(printf 'map $http_user_agent $cvd_%s_ia {\n    default "";' "$n")
        for agente in ${CVD_LIMITE_IA_LISTA//,/ }; do
            ia_zona+=$'\n'$(printf '    "~*%s" "%s";' "$(cvd_alternativas "$agente")" "${agente,,}")
        done
        ia_zona+=$'\n}\n'$(printf 'limit_req_zone $cvd_%s_ia zone=cvdia_%s:1m rate=%sr/s;' "$n" "$n" "$ia")
        ia_limite=$(printf '        limit_req zone=cvdia_%s burst=%s nodelay;\n        limit_req_status 429;\n        limit_req_log_level warn;' "$n" $((ia * 5)))
    fi
    # Respaldo: apagado, la página sigue yendo al compresor de siempre y la configuración no cambia.
    local resp=${CVD_RESPALDO:-0} resp_mapas='' resp_servidor='' resp_no_guardar='' pasar="        proxy_pass http://cvd_${n}_comph\$cvd_${n}_uri;"
    if [ "$resp" != 0 ]; then
        local t_resp
        t_resp=$(mktemp -d)
        SUST=([N]="$n" [RESPALDO]="$resp" [CONTROL]="$CVD_CONTROL" [HOST]="$CVD_HOST" [CARRITO_CLAVE]="$carrito_clave"
            [OPT_CLAVE]="$CVD_OPT_CLAVE" [TOPE]="$CVD_TOPE")
        BLOQUE=([CABECERAS_AJENAS]="$ajenas")
        rellenar "$PLANTILLAS/cvd-respaldo-mapas.conf" "$t_resp/mapas"
        rellenar "$PLANTILLAS/cvd-respaldo-servidor.conf" "$t_resp/servidor"
        rellenar "$PLANTILLAS/cvd-respaldo-pasar.conf" "$t_resp/pasar"
        resp_mapas=$(<"$t_resp/mapas")
        resp_servidor=$(<"$t_resp/servidor")
        pasar=$(<"$t_resp/pasar")
        resp_no_guardar=" \$upstream_http_x_cvd_respaldo"
        rm -rf "$t_resp"
    fi
    SUST=([N]="$n" [FECHA]="$(hoy)" [CUBOS]="$CVD_NCUBOS" [IDIOMAS]="$CVD_IDIOMAS" [COOKIES]="$directas"
        [CARRITO]="$carrito" [CARRITO_JS]="$CVD_OPT/carrito-$n.js" [RESPALDO]="$resp" [CAMPANAS]="${CVD_CAMPANAS:-compartidas}"
        [CAMPANAS_PHP]="${CVD_CAMPANAS_PHP:-}")
    BLOQUE=()
    rellenar "$PLANTILLAS/cvd.js" "$js"
    # Con geolocalización solo comparten copia las redes del país de la tienda (la lista, en su fichero), y a PrestaShop
    # le llega para esa copia la dirección que Nginx ha comprobado, no las cabeceras que invente el visitante.
    local fuera=0 redes='' copia_sin
    if [ "$CVD_GEO" = 1 ]; then
        fuera=1
        redes="    include $CVD_OPT/geo-$n.conf;"
    fi
    copia_sin=$(printf '        proxy_set_header %s "";\n' $CVD_SOLO_DIRECTA)
    SUST=([N]="$n" [FECHA]="$(hoy)" [ORIGEN]="$CVD_ORIGEN" [BORDE]="$CVD_BORDE" [CONTROL]="$CVD_CONTROL" [JS]="$js"
        [COMPRESOR]="$CVD_COMPRESOR" [COMPRESOR_HTML]="$CVD_COMPRESOR_HTML" [CUBOS]="$CVD_NCUBOS"
        [DIRECTO]="$CVD_DIRECTO" [CACHE]="$CVD_CACHE" [TAMANO]="$CVD_TAMANO" [SIN_USO]="${CVD_SIN_USO:-1d}" [ARGS]="$CVD_ARGS" [CUERPO]="$CVD_CUERPO"
        [HOST]="$CVD_HOST" [TOPE]="$CVD_TOPE" [LOG_APRENDE]="$log" [OPT_CLAVE]="$CVD_OPT_CLAVE"
        [VALIDEZ_FICHEROS]="$CVD_VALIDEZ_FICHEROS"
        [OPTIMIZADOR_TXT]="$CVD_OPT_TXT" [FUERA]="$fuera"
        [PAIS_NAV]="${CVD_PAIS_NAV:-directo}" [PAIS_CONF]="$CVD_OPT/pais-$n.conf" [IDIOMA_CONF]="$CVD_OPT/idioma-$n.conf" [CARRITO_CLAVE]="$carrito_clave"
        [NO_GUARDAR]="$resp_no_guardar" [CLAVE_ORIGEN]='""' [CLAVE_DIRECTO]='""')
    if [ "${CVD_CREA_ORIGEN:-0}" = 1 ]; then
        SUST[CLAVE_ORIGEN]="\$cvd_${n}_clave"
        SUST[CLAVE_DIRECTO]="\$cvd_${n}_clave"
    elif [ "$CVD_DIRECTO" != "$CVD_ORIGEN" ]; then
        SUST[CLAVE_DIRECTO]="\$cvd_${n}_clave"
    fi
    BLOQUE=([RESPALDO_MAPAS]="$resp_mapas" [RESPALDO_SERVIDOR]="$resp_servidor" [PASAR_PAGINAS]="$pasar"
        [CARRITO_GUION]="$carrito_guion" [RUTAS]="$rutas" [PRIVADAS]="${privadas:-}" [DERIVADAS]="${derivadas:-}"
        [COD_BR]="$cod_br" [COD_BR_FICHEROS]="${cod_br_f:-}" [BR_FICHEROS]="$br_f" [BR_PAGINAS]="$br_p" [WEBP_UPSTREAM]="$webp_up"
        [WEBP_MAPA]="$webp_mapa" [PRECARGA_REGLAS]="$regla" [PRECARGA_CABECERA]="$cab" [PRECARGA_LIMPIA]="$limpia"
        [PAGINAS]="$CVD_PAGINAS" [GEO_REDES]="$redes" [CABECERAS_COPIA]="$copia_sin" [CABECERAS_AJENAS]="$ajenas"
        [LIMITE_ZONAS]="$lim_zonas" [LIMITE_PAGINAS]="$lim_paginas" [LIMITE_FICHEROS]="$lim_ficheros"
        [DISPOSITIVOS]="$dispositivos" [BUSCADORES]="$buscadores" [LIMITE_IA_ZONA]="$ia_zona" [LIMITE_IA]="$ia_limite"
        [BUSCADOR_MAPA]="$busca_mapa" [BUSCADOR_CABECERA]="$busca_cab"
        [ATRAS_MAPA]="$atras_mapa" [ATRAS_CABECERAS]="$atras_cab")
    SUST[DESTINO_PAGINAS]=$destino
    # Quién comprime las páginas en brotli: con 1, el optimizador.
    SUST[BR_OPT]=$([ "${CVD_BR:-0}" != 3 ] || printf 1)
    SUST[NO_ROBOT]=$no_robot
    rellenar "$PLANTILLAS/cvd-prestashop.conf" "$conf"
}

cvd_instalar() {
    local n=$CVD_N pieza env unidad conf conf_o conf_m marca js u_webp u_opt u_cal u_urls t_urls log grupo_log cache_creada r
    local rutas='' privadas='' derivadas=''
    local estado hit tipos spec cuerpo cod_br='' cod_br_f='' br_f='' br_p='' webp_up='' webp_mapa='' regla='' cab='' limpia='' marca_linea=''
    local optimizada modo_marca antes geo_conf geo_huella geo_path='' pais_conf idioma_conf paises idiomas
    local origen_marca='' python3='' cabeceras cod_http cookies lineas u_rep p_rep def='' raros='[%$"\\]'
    cvd_cerrojo "$n"
    cvd_paquetes
    pieza=cvd-$n
    u_rep=$CVD_UNIDADES/cvd-disparadores-$n.service
    p_rep=$CVD_UNIDADES/cvd-disparadores-$n.path
    env=$ETC_DIR/cvd-$n.env
    unidad=$CVD_UNIDADES/cvd-vigilante-$n.service
    u_webp=$CVD_UNIDADES/cvd-webp-$n.service
    u_opt=$CVD_UNIDADES/cvd-optimizador-$n.service
    u_cal=$CVD_UNIDADES/cvd-calentador-$n.service
    u_urls=$CVD_UNIDADES/cvd-urls-$n.service
    t_urls=$CVD_UNIDADES/cvd-urls-$n.timer
    conf=$NGINX_CONFD/optimizar-cvd-$n.conf
    conf_o=$NGINX_CONFD/optimizar-origen-$n.conf
    conf_m=$NGINX_CONFD/optimizar-origen-$n-marca.conf
    CVD_F_ORIGEN=$conf_o
    CVD_F_MARCA=$conf_m
    marca=${CVD_MARCA_DIR:-$CVD_OPT}/marca-$n.php
    js=$CVD_OPT/cvd-$n.js
    geo_conf=$CVD_OPT/geo-$n.conf
    geo_huella=$CVD_OPT/geo-$n.huella
    pais_conf=$CVD_OPT/pais-$n.conf
    idioma_conf=$CVD_OPT/idioma-$n.conf
    # El registro de lo que piden las visitas, del que aprende el calentador: en la carpeta de Nginx, que logrotate ya
    # renueva cada día.
    if [ -d /var/log/nginx ]; then
        log=/var/log/nginx/optimizar-cvd-$n.log
    else
        log=/var/log/optimizar-cvd-$n.log
    fi
    if [ "$CVD_DIRECTO" != "$CVD_ORIGEN" ]; then
        origen_marca=$CVD_ORIGEN_MARCA
    fi
    if [ "$CVD_CALIENTES" != no ]; then
        python3=$CVD_PYTHON3
    fi
    modo_marca=$CVD_MARCA_MODO
    if [ "$CVD_MARCA" != 1 ]; then
        modo_marca=no
    fi
    # La instancia dejaba la marca en un pool y ya no (o la deja en otro): se quita antes de apuntar nada nuevo.
    if [ "$CVD_E_MARCA_MODO" = pool ] && { [ "$modo_marca" != pool ] || [ "$CVD_E_POOL" != "${CVD_MARCA_EN:-$PHP_POOL}" ]; }; then
        cvd_marca_fuera "$n" "$CVD_E_POOL" "$CVD_E_FPM_BIN" "$CVD_E_PHP_SERVICIO" "$marca" ||
            fallo "no he podido quitar la marca del pool $CVD_E_POOL (arriba): no se cambia nada"
    fi
    # Al reinstalar, la caché se apaga antes de tocar Nginx: el vigilante de antes no sabe de las reglas nuevas y daría
    # por buenas copias hechas con las de antes (al quitar --geo, la de un país para visitantes de otro). La vuelve a
    # encender el vigilante nuevo.
    if [ "$CVD_PREVIO" = 1 ]; then
        cvd_vigilante_parar "$n" || fallo "no he podido parar el vigilante anterior (cvd-vigilante-$n): repite la instalación"
    fi
    if [ "$CVD_PREVIO" = 1 ] && [ "$CVD_CACHE" = "$CVD_E_CACHE" ]; then
        cache_creada=$CVD_E_CACHE_CREADA
    elif [ -e "$CVD_CACHE" ]; then
        cache_creada=0
    else
        cache_creada=1
    fi
    # Todo apuntado antes de tocar nada: si algo falla a medias, «quitar» sabe qué borrar.
    estado_poner "$pieza" N "$n"
    estado_poner "$pieza" RAIZ "$CVD_RAIZ"
    estado_poner "$pieza" ESQ "$CVD_BD"
    estado_poner "$pieza" P "$CVD_P"
    estado_poner "$pieza" EXCLUIR "$CVD_EXCLUIR"
    estado_poner "$pieza" CONFIG_IGNORAR "$CVD_CONFIG_IGNORAR"
    estado_poner "$pieza" IGNORAR_COLUMNAS "$CVD_IGNORAR_COLUMNAS"
    estado_poner "$pieza" HOST "$CVD_HOST"
    estado_poner "$pieza" PROTO "$CVD_PROTO"
    estado_poner "$pieza" BORDE "$CVD_BORDE"
    estado_poner "$pieza" CONTROL "$CVD_CONTROL"
    estado_poner "$pieza" ORIGEN "$CVD_ORIGEN"
    estado_poner "$pieza" ORIGEN_CREADO "$CVD_CREA_ORIGEN"
    estado_poner "$pieza" CACHE "$CVD_CACHE"
    estado_poner "$pieza" CACHE_CREADA "$cache_creada"
    estado_poner "$pieza" ENV "$env"
    estado_poner "$pieza" UNIDAD "$unidad"
    estado_poner "$pieza" CONF "$conf"
    estado_poner "$pieza" CONF_ORIGEN "$conf_o"
    estado_poner "$pieza" JS "$js"
    estado_poner "$pieza" COMPRESOR "$CVD_COMPRESOR"
    estado_poner "$pieza" COMPRESOR_HTML "$CVD_COMPRESOR_HTML"
    estado_poner "$pieza" WEBP "$CVD_WEBP"
    estado_poner "$pieza" OPTIMIZADOR "$CVD_OPTIMIZADOR"
    estado_poner "$pieza" ORIGEN_MARCA "$origen_marca"
    estado_poner "$pieza" CONF_MARCA "$conf_m"
    estado_poner "$pieza" MARCA_PHP "$marca"
    estado_poner "$pieza" MARCA_MODO "$modo_marca"
    estado_poner "$pieza" POOL "${CVD_MARCA_EN:-$PHP_POOL}"
    estado_poner "$pieza" FPM_BIN "$PHP_FPM_BIN"
    estado_poner "$pieza" UNIDAD_WEBP "$u_webp"
    estado_poner "$pieza" UNIDAD_OPTIMIZADOR "$u_opt"
    estado_poner "$pieza" UNIDAD_CALENTADOR "$u_cal"
    estado_poner "$pieza" UNIDAD_URLS "$u_urls"
    estado_poner "$pieza" TIMER_URLS "$t_urls"
    estado_poner "$pieza" LOG "$log"
    estado_poner "$pieza" PYTHON3 "$python3"
    estado_poner "$pieza" PHP_SERVICIO "$PHP_SERVICIO"
    estado_poner "$pieza" PHP_V "$PHP_V"
    estado_poner "$pieza" OPCIONES "$(opciones_usadas)"
    estado_poner "$pieza" UNIDAD_REPARAR "$u_rep"
    estado_poner "$pieza" PATH_REPARAR "$p_rep"
    estado_poner "$pieza" GEO "$CVD_GEO"
    estado_poner "$pieza" GEO_CONF "$geo_conf"
    estado_poner "$pieza" GEO_HUELLA "$geo_huella"
    estado_poner "$pieza" GEO_PYTHON "$CVD_GEO_PYTHON"
    estado_poner "$pieza" MMDB "$CVD_MMDB"
    estado_poner "$pieza" PAIS_ISO "$CVD_PAIS_ISO"
    estado_poner "$pieza" GEO_FIRMA "$CVD_GEO_FIRMA"
    estado_poner "$pieza" PAIS_NAV "$CVD_PAIS_NAV"
    estado_poner "$pieza" SIN_IDIOMA "$CVD_SIN_IDIOMA"
    estado_poner "$pieza" PAIS_CONF "$pais_conf"
    estado_poner "$pieza" IDIOMA_CONF "$idioma_conf"
    estado_poner "$pieza" CARRITO_JS "$CVD_OPT/carrito-$n.js"
    for r in "$env" "$unidad" "$conf" "$conf_o" "$conf_m" "$marca" "$js" "$u_webp" "$u_opt" "$u_cal" "$u_urls" "$t_urls" \
        "$log" "$u_rep" "$p_rep" "$geo_conf" "$geo_huella" "$pais_conf" "$idioma_conf" "$CVD_OPT/carrito-$n.js" \
        "$CVD_VIG" "$CVD_OPT/webp.py" "$CVD_OPT/optimizador.py" "$CVD_OPT/calentador.py" "$CVD_OPT/cvd-urls.php" \
        "$ETC_DIR/cvd-$n.clave" "$NGINX_CONFD/optimizar-clave-$n.conf"; do
        copia "$r"
    done
    cvd_clave_crear || cvd_deshacer "no se puede crear la clave interna de la instancia"

    # Ficheros.
    install -d -m 755 "$OPT_DIR" "$CVD_OPT"
    if [ "$CVD_GEO" = 1 ]; then
        cvd_geo_escribir "$geo_conf" || cvd_deshacer "no se puede escribir $geo_conf"
    fi
    # Los países y los idiomas que van directos por el navegador: sus ficheros, antes de probar la configuración de Nginx.
    cvd_lista_leer paises || cvd_deshacer "no se pueden leer los países de la tienda (arriba)"
    paises=$CVD_LISTA
    cvd_lista_escribir paises "$paises" "$pais_conf" || cvd_deshacer "no se puede escribir $pais_conf"
    cvd_lista_leer idiomas || cvd_deshacer "no se pueden leer los idiomas de la tienda (arriba)"
    idiomas=$CVD_LISTA
    cvd_lista_escribir idiomas "$idiomas" "$idioma_conf" || cvd_deshacer "no se puede escribir $idioma_conf"
    install -m 644 "$REPO/banco/vigilante.php" "$CVD_VIG"
    # Siempre sin opcache de consola: con él y el cargador de ionCube (PHP de Plesk), «php -l» se cae con violación de
    # segmento. Para un guion de consola no sirve de nada.
    "$PHP_CLI" -d opcache.enable_cli=0 -l "$CVD_VIG" >/dev/null || cvd_deshacer "vigilante.php no pasa php -l con $PHP_CLI"
    install -m 644 "$PLANTILLAS/webp.py" "$PLANTILLAS/optimizador.py" "$PLANTILLAS/calentador.py" "$PLANTILLAS/cvd-urls.php" \
        "$CVD_OPT/"
    "$PHP_CLI" -d opcache.enable_cli=0 -l "$CVD_OPT/cvd-urls.php" >/dev/null || cvd_deshacer "cvd-urls.php no pasa php -l con $PHP_CLI"
    if [ "$CVD_CARRITO" = si ]; then
        install -m 644 "$PLANTILLAS/cvd-carrito.js" "$CVD_OPT/carrito-$n.js"
    fi
    if [ "$CVD_MARCA" = 1 ]; then
        SUST=([N]="$n" [RAIZ]="$CVD_RAIZ" [CARRITO]="$CVD_CARRITO")
        BLOQUE=()
        if [ "${CVD_MARCA_DIR:-$CVD_OPT}" != "$CVD_OPT" ]; then
            # Una carpeta de root que el usuario de la tienda puede leer y no escribir.
            cvd_marca_dir_libre "$CVD_MARCA_DIR" ||
                cvd_deshacer "$CVD_MARCA_DIR ya existe y no es una carpeta de root: míralo, bórralo o usa --marca=no"
            install -d -m 755 "$CVD_MARCA_DIR"
        fi
        # A un fichero aparte y de ahí con «mv»: con --marca=pool PHP puede estar cargándola ahora mismo.
        rellenar "$PLANTILLAS/cvd-marca.php" "$marca.nuevo"
        if ! "$PHP_CLI" -d opcache.enable_cli=0 -l "$marca.nuevo" >/dev/null; then
            rm -f "$marca.nuevo"
            cvd_deshacer "marca-$n.php no pasa php -l con $PHP_CLI"
        fi
        mv -f "$marca.nuevo" "$marca"
        if [ "$CVD_MARCA_MODO" = origen ]; then
            marca_linea="        fastcgi_param PHP_VALUE \"auto_prepend_file=$marca\";"
        fi
    fi
    # Nginx: el borde con sus compresores, el conversor de imágenes y la precarga, y el servidor de las visitas directas.
    cvd_lineas_rutas
    # Brotli, al que lo pide; quien manda «br;q=0» lo está rechazando.
    if [ "$CVD_BR" != 0 ]; then
        cod_br='    "~*(^|[ ,])br(?! *; *q=0([.]0*)?($|[ ,]))($|[ ,;])" br;'
    fi
    if [ "$CVD_BR" = 1 ]; then
        cod_br_f=$cod_br
        tipos='text/css text/plain text/xml text/javascript application/javascript application/x-javascript'
        tipos+=' application/json application/xml image/svg+xml image/x-icon font/ttf font/otf application/vnd.ms-fontobject'
        br_f=$(printf '    %s\n' 'brotli on;' 'brotli_comp_level 11;' 'brotli_min_length 256;' "brotli_types $tipos;")
        br_p=$(printf '    %s\n' 'brotli on;' 'brotli_comp_level 5;' 'brotli_min_length 256;' \
            'brotli_types text/plain application/json application/xml text/xml;')
    fi
    if [ "$CVD_WEBP" != no ]; then
        webp_up=$(printf 'upstream cvd_%s_webp {\n    server %s;\n    keepalive 16;\n}' "$n" "$CVD_WEBP")
        webp_mapa='    "~*image/webp.*:/.*\.(jpe?g|png)$" cvd_'"$n"'_webp;'
    fi
    # Sin manejadores de «unload» en las páginas que sirve el borde: Chrome puede guardarlas para el botón de volver
    # (bfcache) y los está retirando de todos modos. Ninguna de las tiendas medidas los necesitaba (11/12/2026).
    cab="        add_header Permissions-Policy \"unload=()\" always;"
    if [ "$CVD_PRECARGA" != no ]; then
        spec=$(cvd_reglas_precarga "$CVD_PRECARGA")
        # El JSON va entre comillas simples de nginx: una «'» lo cortaría y un «$» sería una variable. Y nginx quita una
        # barra de cada «\\», así que se doblan todas para que llegue tal cual («\\?» de las exclusiones).
        case $spec in *"'"* | *'$'*) fallo "cvd-especulacion.json no puede llevar comillas simples ni el signo del dólar" ;; esac
        # «types { }» vacía la tabla de extensiones: con ella el .json salía como application/json, Chrome descarta las
        # reglas que no llegan como application/speculationrules+json y no precargaba nada (medido el 05/12/2026).
        regla="    location = /cvd-especulacion-$n.json { types { } default_type application/speculationrules+json;"
        regla+=" add_header Cache-Control \"public, max-age=3600\"; return 200 '$(printf '%s' "$spec" | sed 's/\\/\\\\/g')'; }"
        cab+=$'\n'"        add_header Speculation-Rules '\"/cvd-especulacion-$n.json\"' always;"
        limpia="        add_header Clear-Site-Data \$cvd_${n}_limpia always;"
    fi
    cvd_paginas "$CVD_OPT/optimizador.py"
    cvd_pintar_borde
    cvd_origenes "$marca_linea"
    install -d -m 700 -o "$NGINX_USUARIO" "$CVD_CACHE"
    if getent group adm >/dev/null 2>&1; then
        grupo_log=adm
    else
        grupo_log=$(id -gn "$NGINX_USUARIO")
    fi
    if [ ! -e "$log" ]; then
        install -m 640 -o "$NGINX_USUARIO" -g "$grupo_log" /dev/null "$log"
    fi

    # El conversor WebP, antes de que el borde le mande nada.
    if [ "$CVD_WEBP" != no ]; then
        SUST=([N]="$n" [DOC]="$AQUI/LEEME.md" [CONVERSOR]="$CVD_OPT/webp.py" [PYTHON]="$CVD_PYTHON" [ORIGEN]="$CVD_ORIGEN"
            [HOST]="$CVD_HOST" [WEBP]="$CVD_WEBP" [CALIDAD]="$CVD_WEBP_CALIDAD")
        BLOQUE=()
        rellenar "$PLANTILLAS/cvd-webp.service" "$u_webp"
        systemctl daemon-reload
        systemctl enable --quiet "cvd-webp-$n.service"
        systemctl restart "cvd-webp-$n.service"
        if ! cvd_esperar "$CVD_WEBP" 15; then
            journalctl -u "cvd-webp-$n.service" -n 15 --no-pager >&2 || true
            cvd_deshacer "el conversor WebP no escucha en $CVD_WEBP a los 15 s (su registro, arriba)"
        fi
        bien "conversor WebP en $CVD_WEBP (calidad $CVD_WEBP_CALIDAD)"
    else
        cvd_parar_unidad "cvd-webp-$n.service" "$u_webp"
        systemctl daemon-reload
    fi

    # El optimizador, también antes de que el compresor le pida nada.
    if [ "$CVD_OPTIMIZADOR" != no ]; then
        "$CVD_PYTHON_OPT" -I -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' \
            "$CVD_OPT/optimizador.py" || cvd_deshacer "optimizador.py no se puede leer con $CVD_PYTHON_OPT (arriba)"
        SUST=([N]="$n" [DOC]="$AQUI/LEEME.md" [PROGRAMA]="$CVD_OPT/optimizador.py" [PYTHON]="$CVD_PYTHON_OPT"
            [ORIGEN]="$CVD_ORIGEN" [BORDE]="$CVD_BORDE" [HOST]="$CVD_HOST" [OPTIMIZADOR]="$CVD_OPTIMIZADOR"
            [OPT_IMAGEN]="$CVD_OPT_IMAGEN" [OPT_TRAS]="$([ "$CVD_OPT_TRAS" = si ] && echo 1 || echo 0)"
            [OPT_PROCESOS]="$CVD_OPT_PROCESOS" [OPT_MEMORIA]="$(cvd_opt_memoria "$CVD_OPT_PROCESOS")"
            [OPT_PRERENDER]="$([ "$CVD_PRECARGA" = prerender ] && echo 1 || echo 0)"
            [OPT_GUION]="$([ "$CVD_CARRITO" != si ] || printf '%s' "$CVD_OPT/carrito-$n.js")")
        BLOQUE=([CLAVE_ENV]='')
        if [ "$CVD_CREA_ORIGEN" = 1 ]; then
            BLOQUE[CLAVE_ENV]="EnvironmentFile=$ETC_DIR/cvd-$n.clave"
        fi
        rellenar "$PLANTILLAS/cvd-optimizador.service" "$u_opt"
        systemctl daemon-reload
        systemctl enable --quiet "cvd-optimizador-$n.service"
        systemctl restart "cvd-optimizador-$n.service"
        if ! cvd_esperar "$CVD_OPTIMIZADOR" 15; then
            journalctl -u "cvd-optimizador-$n.service" -n 15 --no-pager >&2 || true
            cvd_deshacer "el optimizador de páginas no escucha en $CVD_OPTIMIZADOR a los 15 s (su registro, arriba)"
        fi
        bien "optimizador de páginas en $CVD_OPTIMIZADOR (foto principal dentro hasta $CVD_OPT_IMAGEN bytes; JavaScript del pie tras el primer pintado: $CVD_OPT_TRAS)"
    else
        cvd_parar_unidad "cvd-optimizador-$n.service" "$u_opt"
        systemctl daemon-reload
    fi

    cvd_guardia_actualizar || cvd_deshacer "no se puede renovar la guardia njs instalada"
    if ! nginx_probar_y_recargar; then
        cvd_deshacer "Nginx no acepta la configuración nueva (arriba)"
    fi
    bien "Nginx: borde en $CVD_BORDE, control en $CVD_CONTROL, origen en $CVD_ORIGEN, visitas directas por $CVD_DIRECTO"
    # Con geolocalización, la huella de la base de la lista recién puesta. Sin ella, lo de una instalación anterior sobra.
    if [ "$CVD_GEO" = 1 ]; then
        cvd_geo_apuntar "$geo_huella" "$CVD_GEO_FIRMA" || cvd_deshacer "no se puede escribir $geo_huella"
    else
        cvd_reponer "$geo_conf"
        cvd_reponer "$geo_huella"
    fi
    if [ "$CVD_BR" != 0 ]; then
        bien "brotli en $([ "$CVD_BR" = 3 ] && printf 'las páginas, desde el optimizador; CSS y JS, con gzip' || printf 'páginas, CSS y JS') (gzip para los navegadores que no lo admiten)"
    fi
    if [ "$CVD_PREVIO" = 1 ] && [ "$CVD_E_CACHE" != "$CVD_CACHE" ] && [ "$CVD_E_CACHE_CREADA" = 1 ] && [ -d "$CVD_E_CACHE" ]; then
        rm -rf --one-file-system "$CVD_E_CACHE"
    fi

    # MariaDB.
    preparar_sql
    # Con el origen recién creado las fichas se miran ahora que Nginx lo sirve; si no llevan el número del producto, el
    # borde se pinta otra vez sin grupos.
    if [ "$CVD_CUBOS_MIRAR" = 1 ]; then
        antes=$CVD_NCUBOS
        cvd_esperar "$CVD_ORIGEN" 15 || true
        cvd_mirar_cubos "http://$CVD_ORIGEN"
        if [ "$CVD_NCUBOS" != "$antes" ]; then
            cvd_pintar_borde
            nginx_probar_y_recargar || cvd_deshacer "Nginx no acepta el borde sin grupos de productos (arriba)"
        fi
    fi
    cvd_bd || cvd_deshacer "no se han podido crear los disparadores (arriba)"
    cvd_usuario "$env" || cvd_deshacer "no se ha podido crear el usuario $CVD_C de MariaDB (arriba)"
    # Lo que Nginx ya tiene incluido se apunta en la base: con ello compara el vigilante.
    cvd_lista_apuntar paises "$paises" || cvd_deshacer "no se pueden apuntar los países en $CVD_C (arriba)"
    cvd_lista_apuntar idiomas "$idiomas" || cvd_deshacer "no se pueden apuntar los idiomas en $CVD_C (arriba)"

    # Vigilante.
    SUST=([N]="$n" [DOC]="$AQUI/LEEME.md" [USUARIO]="$CVD_USUARIO" [GRUPO]="$CVD_GRUPO" [ENV]="$env" [PHP]="$PHP_CLI"
        [VIGILANTE]="$CVD_VIG" [ESCRIBE]="$CVD_RAIZ/var/cache" [CLAVE]="$ETC_DIR/cvd-$n.clave")
    BLOQUE=()
    rellenar "$PLANTILLAS/cvd-vigilante.service" "$unidad"
    systemctl daemon-reload
    systemctl enable --quiet "cvd-vigilante-$n.service"
    estado=$(cvd_curl -s --max-time 2 "http://$CVD_CONTROL/estado" 2>/dev/null || true)
    systemctl restart "cvd-vigilante-$n.service"
    if ! cvd_vigilante_esperar "$estado"; then
        journalctl -u "cvd-vigilante-$n.service" -n 15 --no-pager >&2 || true
        cvd_deshacer "el vigilante no da versión a Nginx en 30 s (su registro, arriba)"
    fi
    if [ "$CVD_EN_PAUSA" = 1 ]; then
        aviso "la caché de páginas queda instalada y APAGADA porque $(cvd_motivo_apagada): la tienda va como antes, sin guardar páginas, y el vigilante la enciende solo en cuanto deje de pasar. Que sirva copias NO se ha podido comprobar: repite entonces «optimizar.sh instalar cvd»"
    else
        bien "vigilante en marcha: $CVD_ESTADO"
    fi
    if ! systemd-run --quiet --wait --pipe --collect -p "User=$CVD_USUARIO" -p "Group=$CVD_GRUPO" \
        -p "EnvironmentFile=$env" -p "EnvironmentFile=$ETC_DIR/cvd-$n.clave" "$PHP_CLI" -d opcache.enable_cli=0 "$CVD_VIG" --una; then
        cvd_deshacer "la autocomprobación del vigilante falla (arriba)"
    fi
    local puertas
    puertas=$(cvd_puertas) || cvd_deshacer "los puertos internos no están protegidos: $puertas"
    bien "puertos internos: 403 sin la clave de la instancia"
    bien "autocomprobación del vigilante: todas las tablas vigiladas"

    # Reparación automática. El usuario de MariaDB del vigilante solo lee y no puede crear disparadores: cuando ve una
    # tabla o una columna nueva sin vigilar (un módulo recién instalado o actualizado), apaga la caché y deja un aviso;
    # cvd-disparadores-<n>.path lo ve y lanza como root «optimizar.sh reparar cvd» desde una copia de este instalador que
    # solo root puede cambiar. Si algo de esto falla, la caché funciona igual: solo que esa reparación habrá que hacerla
    # a mano, reinstalando.
    if tiene mariadb-defaults; then
        def=$(readlink -f "$(op mariadb-defaults)")
    fi
    if [ "$AQUI" != "$OPT_DIR/instalar" ]; then
        rm -rf --one-file-system "$OPT_DIR/instalar.nuevo"
        cp -a "$AQUI" "$OPT_DIR/instalar.nuevo"
        find "$OPT_DIR/instalar.nuevo" -name __pycache__ -type d -prune -exec rm -rf {} +
        chown -R root:root "$OPT_DIR/instalar.nuevo"
        chmod -R go-w "$OPT_DIR/instalar.nuevo"
        rm -rf --one-file-system "$OPT_DIR/instalar"
        mv "$OPT_DIR/instalar.nuevo" "$OPT_DIR/instalar"
    fi
    if [[ "$def" =~ $raros ]]; then
        aviso "la ruta de --mariadb-defaults lleva % \$ \" o \\, que systemd no admite: sin reparación automática de los disparadores"
        if [ "$CVD_GEO" = 1 ]; then
            aviso "sin reparación automática, la lista de redes de $CVD_PAIS_ISO solo se rehace volviendo a instalar"
        fi
    else
        SUST=([N]="$n" [DOC]="$OPT_DIR/instalar/LEEME.md" [INSTALADOR]="$OPT_DIR/instalar" [DEFAULTS]="$def")
        BLOQUE=()
        rellenar "$PLANTILLAS/cvd-disparadores.service" "$u_rep"
        SUST=([N]="$n" [DOC]="$OPT_DIR/instalar/LEEME.md" [BANDERA]="$(cvd_bandera "$n")")
        if [ "$CVD_GEO" = 1 ]; then
            geo_path=$(printf '# La base de IP de la geolocalización: si cambia, hay que volver a sacar las redes.\nPathChanged=%s' "$CVD_MMDB")
        fi
        BLOQUE=([GEO_PATH]="$geo_path")
        rellenar "$PLANTILLAS/cvd-disparadores.path" "$p_rep"
        systemctl daemon-reload
        systemctl enable --quiet "cvd-disparadores-$n.path"
        if systemctl restart "cvd-disparadores-$n.path"; then
            bien "reparación automática: si un módulo crea una tabla o una columna, root rehace los disparadores solo (cvd-disparadores-$n)"
            if [ "$CVD_GEO" = 1 ]; then
                bien "si cambia la base de IP de PrestaShop, la lista de redes de $CVD_PAIS_ISO se rehace sola"
            fi
        else
            aviso "no arranca cvd-disparadores-$n.path: si un módulo crea tablas, la caché se apagará hasta reinstalar"
        fi
    fi

    # La lista del catálogo y el calentador. Si fallan, la caché funciona igual: solo que sin calentar.
    if [ "$CVD_CALIENTES" != no ]; then
        SUST=([N]="$n" [DOC]="$AQUI/LEEME.md" [USUARIO]="$CVD_USUARIO" [GRUPO]="$CVD_GRUPO" [RAIZ]="$CVD_RAIZ"
            [HOST]="$CVD_HOST" [PROTO]="$CVD_PROTO" [PHP]="$PHP_CLI" [URLS_PHP]="$CVD_OPT/cvd-urls.php")
        BLOQUE=()
        rellenar "$PLANTILLAS/cvd-urls.service" "$u_urls"
        SUST=([N]="$n" [DOC]="$AQUI/LEEME.md")
        rellenar "$PLANTILLAS/cvd-urls.timer" "$t_urls"
        SUST=([CLAVE]="$ETC_DIR/cvd-$n.clave" [N]="$n" [DOC]="$AQUI/LEEME.md" [BORDE]="$CVD_BORDE" [CONTROL]="$CVD_CONTROL" [HOST]="$CVD_HOST"
            [PROTO]="$CVD_PROTO" [LOG]="$log" [CUBOS]="$CVD_NCUBOS" [COD]="$([ "$CVD_BR" != 0 ] && printf br || printf gzip)"
            [CALIENTES]="$CVD_CALIENTES" [CONEXIONES]="$CVD_CONEXIONES" [MAXIMO]="$CVD_MAXIMO" [PYTHON]="$CVD_PYTHON3"
            [CALENTADOR]="$CVD_OPT/calentador.py" [GRUPO_LOG]="$grupo_log" [TOPE]="$CVD_TOPE")
        rellenar "$PLANTILLAS/cvd-calentador.service" "$u_cal"
        systemctl daemon-reload
        systemctl enable --now --quiet "cvd-urls-$n.timer"
        if systemctl start "cvd-urls-$n.service"; then
            lineas=$(wc -l <"/var/lib/cvd-urls-$n/urls.txt" 2>/dev/null || printf 0)
            bien "lista del catálogo: $lineas direcciones (se rehace cada noche)"
        else
            journalctl -u "cvd-urls-$n.service" -n 10 --no-pager >&2 || true
            aviso "no ha salido la lista del catálogo (arriba): el calentador solo mantendrá lo que aprenda de las visitas"
        fi
        systemctl enable --quiet "cvd-calentador-$n.service"
        systemctl restart "cvd-calentador-$n.service"
        sleep 3
        # En marcha no basta: sin permiso sobre el registro arranca igual y no aprende ninguna visita.
        if journalctl "_SYSTEMD_INVOCATION_ID=$(systemctl show -p InvocationID --value "cvd-calentador-$n.service")" --no-pager 2>/dev/null |
            grep -F 'no puedo leer' >&2; then
            aviso "el calentador no puede leer $log: recorre el catálogo, pero no mantiene calientes las páginas que se visitan"
        fi
        if systemctl is-active --quiet "cvd-calentador-$n.service"; then
            bien "calentador en marcha: mantiene guardadas las $CVD_CALIENTES páginas más pedidas y recorre el catálogo entero mientras sobran recursos"
        else
            journalctl -u "cvd-calentador-$n.service" -n 15 --no-pager >&2 || true
            aviso "el calentador no arranca (arriba): la caché funciona igual, solo que sin calentar"
        fi
    else
        cvd_parar_unidad "cvd-calentador-$n.service" "$u_cal"
        cvd_parar_unidad "cvd-urls-$n.timer" "$t_urls"
        cvd_parar_unidad "cvd-urls-$n.service" "$u_urls"
        systemctl daemon-reload
    fi

    # Una portada pedida dos veces al borde: la segunda tiene que salir de la caché. Entre las dos, dos segundos: lo que
    # la primera escriba en una tabla vigilada (una visita, un carrito) ya habrá cambiado la versión y saldría MISS.
    sleep 1
    if [ "$CVD_EN_PAUSA" = 1 ]; then
        cvd_borde_como_origen
    else
        cvd_portada >/dev/null || true
        sleep 2
        hit=$(cvd_cache_de '')
        if [ "$hit" = HIT ]; then
            bien "el borde guarda y sirve la portada (X-Nginx-Cache: HIT)"
        else
            aviso "la portada no sale de la caché del borde (X-Nginx-Cache: ${hit:-ninguna}): mira «Si no guarda nada» en LEEME.md"
        fi
        cvd_copia_sin_cookies
    fi
    if [ "$CVD_CARRITO" = si ] && [ "$CVD_EN_PAUSA" != 1 ]; then
        cvd_carrito_probar
    fi

    # La portada que acaba de guardar el borde tiene que haber pasado por el optimizador (la cabecera va con la copia).
    if [ "$CVD_OPTIMIZADOR" != no ] && [ "$CVD_EN_PAUSA" != 1 ]; then
        optimizada=$(cvd_portada | sed -n 's/^X-Cvd-Optimizada: *//Ip' | head -n 1 || true)
        if [ -n "$optimizada" ]; then
            bien "el optimizador arregla las páginas (portada: $optimizada)"
        else
            aviso "la portada sale sin arreglar (sin X-Cvd-Optimizada): la tienda funciona igual; mira journalctl -u cvd-optimizador-$n"
        fi
    fi

    # Las reglas de precarga: Chrome solo las usa si llegan con su tipo; con otro las descarta sin avisar a nadie.
    if [ "$CVD_PRECARGA" != no ]; then
        tipo=$(curl -s -o /dev/null -w '%{content_type}' --max-time 30 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
            "http://$CVD_BORDE/cvd-especulacion-$n.json" 2>/dev/null || true)
        # Y tal cual están en cvd-especulacion.json: una barra de menos en las exclusiones y Chrome descarta el JSON entero.
        cuerpo=$(curl -s --max-time 30 -H "Host: $CVD_HOST" -H "X-Forwarded-Proto: $CVD_PROTO" \
            "http://$CVD_BORDE/cvd-especulacion-$n.json" 2>/dev/null || true)
        if [ "${tipo%%;*}" != application/speculationrules+json ]; then
            aviso "las reglas de precarga salen como «${tipo:-nada}» y Chrome las descarta: la tienda funciona igual, sin precarga"
        elif [ "$cuerpo" != "$spec" ]; then
            aviso "las reglas de precarga no salen como en cvd-especulacion.json y Chrome las descarta: la tienda funciona igual, sin precarga"
        else
            bien "las reglas de precarga ($CVD_PRECARGA) salen con su tipo ($tipo) y enteras"
        fi
    fi

    # Con geolocalización: una dirección del país recibe la copia compartida y una de fuera, nunca.
    if [ "$CVD_GEO" = 1 ] && [ "$CVD_EN_PAUSA" != 1 ]; then
        cvd_geo_probar "$geo_conf"
    fi

    if [ "$CVD_MARCA" = 1 ] && [ "$CVD_MARCA_MODO" = pool ]; then
        cvd_marca_en_pool "$n" "$marca"
    fi

    # Un visitante nuevo con cookie de PrestaShop: el borde lo manda directo, la marca le pone cvd_p y con ella su
    # siguiente página ya sale de la copia compartida. Si PrestaShop falla con la marca, se quita y la tienda sigue.
    if [ "$CVD_MARCA" = 1 ]; then
        # ecom_no_cache=1: la caché de página de ecom_redis sirve sin cookies y la prueba daba la marca por perdida.
        cabeceras=$(cvd_portada 'PrestaShop-00000000000000000000000000000000=x; ecom_no_cache=1' || true)
        cod_http=$(printf '%s\n' "$cabeceras" | sed -n 's#^HTTP/[0-9.]* \([0-9]*\).*#\1#p' | tail -n 1)
        if [ -z "$cod_http" ] || [[ "$cod_http" =~ ^5 ]]; then
            cvd_marca_retirar "$n" "$marca" "$cod_http"
            aviso "con la marca, PrestaShop responde HTTP ${cod_http:-nada}: se ha quitado y los visitantes con cookie de PrestaShop irán siempre directos (mira el registro de errores de PHP)"
        else
            cvd_marca_segura "$cabeceras"
            # Las cookies que deja la respuesta, como las devolvería el navegador (la última de cada nombre).
            cookies=$(printf '%s\n' "$cabeceras" | sed -n 's/^[Ss]et-[Cc]ookie: *\([^;]*\).*/\1/p' |
                awk -F= '$1 != "ecom_no_cache" { if (!($1 in v)) o[++k] = $1; v[$1] = $0 } END { for (i = 1; i <= k; i++) printf "%s%s", (i > 1 ? "; " : ""), v[o[i]] }')
            if cvd_marcado "$cookies" && [ "$CVD_EN_PAUSA" = 1 ]; then
                bien "PrestaShop pone la marca cvd_p a un visitante nuevo (con la caché apagada no se ha probado que después salga de la copia)"
            elif cvd_marcado "$cookies"; then
                cvd_cache_de "$cookies" >/dev/null
                sleep 1
                hit=$(cvd_cache_de "$cookies")
                if [ "$hit" = HIT ]; then
                    bien "un visitante con cookie de PrestaShop recibe la marca y sale de la copia compartida (HIT)"
                else
                    aviso "con la marca puesta, un visitante con cookie no sale de la caché (X-Nginx-Cache: ${hit:-ninguna})"
                fi
            else
                aviso "PrestaShop no ha puesto la marca cvd_p a un visitante nuevo (cookies: $(printf '%s' "$cookies" | sed 's/=[^;]*//g')): los visitantes con cookie irán directos"
            fi
        fi
    fi

    if [ "$CVD_EN_PAUSA" != 1 ]; then
        cvd_mirar_robots
    fi

    estado_poner "$pieza" INSTALADA "$(hoy)"
    if cvd_revisar_poner "$n"; then
        bien "revisión cada 5 minutos (cvd-revisar-$n): si un panel rehace el pool de PHP-FPM y quita la marca, se repone sola"
    else
        aviso "no arranca cvd-revisar-$n.timer: si un panel quita la marca del pool de PHP-FPM, las páginas con dirección propia dejarán de guardarse sin que nada lo diga"
    fi
    echo
    decir "  Falta un paso, en el servidor público de $CVD_HOST (el que tiene el certificado): que lo mande TODO al borde,"
    decir "  páginas, imágenes, CSS y JS (el borde los comprime, convierte las fotos a WebP y le dice al navegador cuánto"
    decir "  tiempo guardarlos). Cambia lo que manda las páginas a PHP, y los «location» que sirven ficheros del disco, por:"
    decir ""
    decir "      location / {"
    decir "          proxy_pass http://$CVD_BORDE;"
    decir "          proxy_http_version 1.1;"
    decir "          proxy_set_header Connection \"\";"
    decir "          proxy_set_header Host \$host;"
    decir "          proxy_set_header X-Real-IP \$remote_addr;"
    decir "          proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
    decir "          proxy_set_header X-Forwarded-Proto \$scheme;"
    local c
    for c in $CVD_AJENAS; do
        decir "          proxy_set_header $c \"\";"
    done
    decir "          proxy_read_timeout 300s;"
    decir "          proxy_buffer_size 64k;"
    decir "          proxy_buffers 16 32k;"
    decir "          proxy_busy_buffers_size 128k;"
    decir "          proxy_temp_file_write_size 128k;"
    decir "      }"
    decir ""
    decir "  Y en ese mismo server, si no están:"
    decir "    - $(cvd_http2_como)"
    decir "    - «keepalive_timeout 300s;»: con menos, quien lee una página un rato y pulsa otra encuentra la conexión cerrada y"
    decir "      espera tres viajes de red en vez de uno (230 ms en vez de 50)."
    decir ""
    decir "  Si algún fichero va a seguir saliendo del disco, pon en ese dominio «gzip_static off;» (y «brotli_static off;»"
    decir "  si ese módulo está): con ellos Nginx entrega un .gz viejo aunque el fichero haya cambiado."
    decir ""
    case ${PANEL:-} in
    plesk)
        decir "  Plesk genera ese servidor y lo rehace solo: el cambio va en «Sitios web y dominios > $CVD_HOST > Apache y nginx >"
        decir "  Directivas nginx adicionales», que Plesk conserva. Plesk ya trae su propio «location /»: si choca, usa ahí un"
        decir "  location con expresión regular («location ~ ^/ { ... }») o desactiva el «modo proxy» del dominio. Pruébalo y mira"
        decir "  que \"nginx -t\" lo acepta antes de dar el dominio por hecho."
        decir ""
        ;;
    cpanel)
        decir "  cPanel genera ese servidor y lo rehace solo: con ea-nginx, el cambio va en un fichero propio,"
        decir "  /etc/nginx/conf.d/users/USUARIO/$CVD_HOST/*.conf (se conserva), y después «nginx -t» y recargar Nginx. Sin"
        decir "  ea-nginx (solo Apache) el borde no puede ponerse delante sin cambiar el proxy del dominio."
        decir ""
        ;;
    esac
    if [ -d /usr/local/hestia ] && [[ "$CVD_RAIZ" =~ ^/home/([^/]+)/web/([^/]+)/ ]]; then
        decir "  HestiaCP rehace ese servidor al actualizarse: el cambio va en ficheros propios, que incluye y conserva:"
        decir "  /home/${BASH_REMATCH[1]}/conf/web/${BASH_REMATCH[2]}/nginx.ssl.conf_cvd (el de https) y nginx.conf_cvd (el de http)."
        decir ""
    fi
    decir "  Para volver atrás: deshaz ese cambio y después «optimizar.sh quitar cvd --nombre=$n»."
}

# Un tiempo de Nginx (60s, 5m, 1h, 30d; sin unidad son segundos) que Nginx acepta: hasta 10 años. 12/12/2026: sin tope,
# «999999999999999999999d» pasaba la validación y Nginx rechazaba la configuración con la instalación ya a medias.
cvd_tiempo_valido() {
    local n u s
    [[ "$1" =~ ^([0-9]{1,9})([smhd]?)$ ]] || return 1
    n=$((10#${BASH_REMATCH[1]}))
    u=${BASH_REMATCH[2]}
    case "$u" in
        m) s=$((n * 60)) ;;
        h) s=$((n * 3600)) ;;
        d) s=$((n * 86400)) ;;
        *) s=$n ;;
    esac
    [ "$s" -le 315360000 ]
}

# Algo ha fallado instalando: si la instancia es nueva, se quita todo lo que se haya llegado a poner.
cvd_deshacer() {
    if [ "$CVD_PREVIO" = 0 ]; then
        aviso "deshaciendo lo que se ha llegado a poner de «$CVD_N»"
        if cvd_quitar_instancia "$CVD_N"; then
            fallo "$1. No ha quedado nada puesto"
        fi
        fallo "$1. Tampoco se ha podido quitar todo: repite «optimizar.sh quitar cvd --nombre=$CVD_N»"
    fi
    fallo "$1. La instancia «$CVD_N» ya estaba puesta y ha quedado a medias (la caché de páginas puede haber quedado apagada): repite la instalación con las mismas opciones o quítala con «optimizar.sh quitar cvd --nombre=$CVD_N»"
}

# Quita una instancia. Primero el vigilante y Nginx (la tienda vuelve a ir sin caché), después los disparadores y solo
# entonces la base de datos y el usuario: si los disparadores no se pueden quitar, se para ahí y la tienda sigue bien.
# El proceso es del servicio nginx de este sistema (no de otro Nginx de la máquina).
cvd_pid_del_nginx() { grep -qE '/nginx\.service$' "/proc/$1/cgroup" 2>/dev/null; }

# De quién es 127.0.0.1:$1: libre, nuestro (lo conserva el Nginx del sistema sin tenerlo ya en su configuración), ajeno
# (otro programa, otra configuración u otro Nginx) o duda (no se puede saber).
# El resultado y la configuración de esta ronda son locales de cvd_soltar_puertos.
cvd_puerto_de_quien() {
    local salida pid pids
    titular=duda
    salida=$(ss -ltnpH "sport = :$1" 2>/dev/null) || return 0
    salida=$(awk -v d="127.0.0.1:$1" '$4 == d' <<<"$salida") || return 0
    if [ -z "$salida" ]; then titular=libre; return 0; fi
    [[ "$salida" == *'users:'* && "$salida" != *$'\n'* ]] || return 0
    if [[ "$salida" != *'"nginx"'* ]]; then titular=ajeno; return 0; fi
    pids=$(grep -oE 'pid=[0-9]+' <<<"$salida" | cut -d= -f2)
    [ -n "$pids" ] || return 0
    for pid in $pids; do
        if ! cvd_pid_del_nginx "$pid"; then titular=ajeno; return 0; fi
    done
    # Una sola lectura por ronda, incluso cuando falla. Al empezar otra se descarta.
    if [ "$leida" = 0 ]; then
        leida=1
        config_ronda=$(nginx -T 2>/dev/null) || config_ronda=''
    fi
    [ -n "$config_ronda" ] || return 0
    # Una directiva puede ir tras una llave, en otra línea o entre comillas.
    # Ante una posible escucha del mismo puerto se conserva el servicio.
    if tr '\n' ' ' <<<"$config_ronda" | grep -E "(^|[[:space:];{}])listen[[:space:]]+[\"']?([^[:space:];]*:)?$1([^0-9]|$)" >/dev/null; then
        titular=ajeno
    elif [ "${PIPESTATUS[*]}" = '0 1' ]; then
        titular=nuestro
    fi
}

cvd_escuchas() {
    local listado
    listado=$(ss -ltnH 2>/dev/null) || return 1
    [ -n "$listado" ] || return 1
    ( set -o pipefail; awk 'NF < 4 || $1 != "LISTEN" { exit 1 } { print $4 }' <<<"$listado" | sort -u )
}

# Puertos de 127.0.0.1 que siguen abiertos después de quitar el borde (el proceso «logger» de ea-nginx hereda los sockets
# y los conserva tras recargar). Reiniciar Nginx corta todas las webs de la máquina (12/12/2026): solo se hace con
# --reiniciar-nginx y por un puerto que se sabe que es de esta instancia; si no, se avisa.
cvd_soltar_puertos() {
    local p i d nuestros ajenos dudas antes ahora faltan titular leida config_ronda
    [ $# -gt 0 ] || return 0
    # Se espera hasta 3 s a que el recargado los suelte.
    for i in 1 2 3; do
        sleep 1
        nuestros='' ajenos='' dudas='' leida=0 config_ronda=''
        for p in "$@"; do
            cvd_puerto_de_quien "$p"
            case $titular in
            nuestro) nuestros="$nuestros $p" ;;
            ajeno) ajenos="$ajenos $p" ;;
            duda) dudas="$dudas $p" ;;
            esac
        done
        [ -n "$nuestros$dudas" ] || break
    done
    [ -z "$ajenos" ] || aviso "Puertos abiertos por otro programa u otra configuración (no se reinicia Nginx por ellos):$ajenos"
    [ -z "$dudas" ] || aviso "No se puede saber quién tiene estos puertos, no se reinicia Nginx por ellos (míralo con «ss -ltnp»):$dudas"
    [ -n "$nuestros" ] || return 0
    if ! tiene reiniciar-nginx; then
        aviso "Nginx conserva abiertos puertos de la instancia quitada:$nuestros. No se reinicia solo porque corta un momento todas las webs; cuando se pueda: systemctl restart nginx (hasta entonces esos puertos no se pueden volver a usar)"
        return 0
    fi
    if ! antes=$(cvd_escuchas); then
        aviso "No se pudieron comprobar las escuchas previas. Se cancela el reinicio de Nginx"
        return 0
    fi
    leida=0
    for p in $nuestros; do
        cvd_puerto_de_quien "$p"
        if [ "$titular" != nuestro ]; then
            aviso "Ha cambiado la titularidad del puerto $p o no se puede comprobar. Se cancela el reinicio"
            return 0
        fi
    done
    if ! { nginx -t -q 2>/dev/null && systemctl restart nginx && systemctl is-active --quiet nginx; }; then
        aviso "No se ha podido reiniciar Nginx: compruébalo ya con «systemctl status nginx»"
        return 0
    fi
    sleep 1
    if ! ahora=$(cvd_escuchas); then
        aviso "Nginx se ha reiniciado, pero no se pudo comprobar la recuperación de las escuchas"
        return 0
    fi
    leida=0
    # Las demás webs: cada dirección en la que se escuchaba antes (menos las de la instancia) tiene que seguir.
    faltan=''
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [[ " $nuestros " == *" ${d##*:} "* && ${d%:*} == 127.0.0.1 ]] && continue
        grep -qxF -- "$d" <<<"$ahora" || faltan="$faltan $d"
    done <<<"$antes"
    ajenos=''
    for p in $nuestros; do
        cvd_puerto_de_quien "$p"
        [ "$titular" = libre ] || ajenos="$ajenos $p"
    done
    [ -z "$faltan" ] || aviso "Tras reiniciar Nginx ya no se escucha en:$faltan. Revisa esas webs ahora"
    [ -z "$ajenos" ] || aviso "Nginx reiniciado, pero siguen abiertos:$ajenos"
    [ -n "$faltan$ajenos" ] || bien "Nginx reiniciado: puertos soltados y se sigue escuchando en las mismas direcciones"
}

cvd_quitar_instancia() {
    local n=$1 c quedan tmp u nginx_ok=0 puertos
    local -a unidades=("cvd-revisar-$n.timer" "cvd-revisar-$n.service"
        "cvd-disparadores-$n.path" "cvd-disparadores-$n.service" "cvd-calentador-$n.service"
        "cvd-urls-$n.timer" "cvd-urls-$n.service" "cvd-webp-$n.service" "cvd-optimizador-$n.service"
        "cvd-vigilante-$n.service")
    c=cvd_$n
    estado_leer "cvd-$n" || return 0
    for u in "${unidades[@]}"; do
        systemctl disable --now --quiet "$u" 2>/dev/null || true
    done
    cvd_reponer "$CVD_UNIDADES/cvd-revisar-$n.timer"
    cvd_reponer "$CVD_UNIDADES/cvd-revisar-$n.service"
    cvd_reponer "${E_PATH_REPARAR:-}"
    cvd_reponer "${E_UNIDAD_REPARAR:-}"
    cvd_reponer "${E_UNIDAD:-}"
    cvd_reponer "${E_UNIDAD_WEBP:-}"
    cvd_reponer "${E_UNIDAD_OPTIMIZADOR:-}"
    cvd_reponer "${E_UNIDAD_CALENTADOR:-}"
    cvd_reponer "${E_UNIDAD_URLS:-}"
    cvd_reponer "${E_TIMER_URLS:-}"
    systemctl daemon-reload
    for u in "${unidades[@]}"; do
        systemctl reset-failed "$u" 2>/dev/null || true
    done
    # Los puertos del borde, antes de quitar sus ficheros: con ea-nginx (cPanel) el proceso «logger» que cuelga de Nginx
    # hereda los sockets de escucha y los conserva tras un reload, y el siguiente alta de la instancia no puede usarlos.
    puertos=$(grep -hoE 'listen +127\.0\.0\.1:[0-9]+' "${E_CONF:-/dev/null}" "${E_CONF_ORIGEN:-/dev/null}" \
        "${E_CONF_MARCA:-/dev/null}" 2>/dev/null | grep -oE '[0-9]+$' | sort -u || true)
    cvd_reponer "${E_CONF:-}"
    cvd_reponer "${E_CONF_ORIGEN:-}"
    cvd_reponer "${E_CONF_MARCA:-}"
    cvd_reponer "$NGINX_CONFD/optimizar-clave-$n.conf"
    cvd_reponer "$ETC_DIR/cvd-$n.clave"
    # Las listas que incluye el borde (redes de la geolocalización, países e idiomas del navegador) se van con él.
    cvd_reponer "${E_GEO_CONF:-}"
    cvd_reponer "${E_GEO_HUELLA:-}"
    cvd_reponer "${E_PAIS_CONF:-}"
    cvd_reponer "${E_IDIOMA_CONF:-}"
    if nginx_probar_y_recargar; then
        nginx_ok=1
        bien "Nginx sin el borde «$n»"
        cvd_soltar_puertos $puertos
    else
        aviso "Nginx no acepta su configuración después de quitar el borde (arriba): revísala"
    fi
    # La marca se carga con PHP_VALUE (--marca=origen) o desde el pool (--marca=pool) y se queda en los procesos de
    # PHP-FPM que la usaron: se recarga PHP-FPM antes de borrarla, o esos procesos fallarían al no encontrarla.
    # Con la pieza php-compilado el PHP-FPM de la versión que sustituye es optimizar-php-fpm y el del sistema está
    # enmascarado.
    if [ "${E_MARCA_MODO:-}" = pool ]; then
        if cvd_marca_fuera "$n" "${E_POOL:-}" "${E_FPM_BIN:-}" "${E_PHP_SERVICIO:-}" "${E_MARCA_PHP:-}"; then
            cvd_reponer "${E_MARCA_PHP:-}"
        else
            aviso "no he podido quitar la marca del pool ${E_POOL:-?} o recargar PHP-FPM: se deja ${E_MARCA_PHP:-?}; quita del pool el bloque «optimizar.sh cvd $n», recarga PHP-FPM y bórrala"
        fi
    elif [ -n "${E_MARCA_PHP:-}" ] && [ -e "$E_MARCA_PHP" ]; then
        local fpm=${E_PHP_SERVICIO:-}
        if php_compilado_sirve "$fpm"; then
            fpm=optimizar-php-fpm
        fi
        if [ "$nginx_ok" = 1 ] && [ -n "$fpm" ] && systemctl reload "$fpm" 2>/dev/null; then
            cvd_reponer "$E_MARCA_PHP"
        else
            aviso "no he podido recargar Nginx o PHP-FPM: se deja $E_MARCA_PHP (fuera de la tienda no hace nada); recárgalos y bórralo"
        fi
    fi
    # La carpeta de la marca que se hizo por el open_basedir de un panel: se quita si ha quedado vacía.
    if [[ "${E_MARCA_PHP:-}" == */.optimizar-cvd/marca-*.php ]] && [ ! -e "$E_MARCA_PHP" ]; then
        rmdir "$(dirname "$E_MARCA_PHP")" 2>/dev/null || true
    fi
    rm -rf --one-file-system "/var/lib/cvd-urls-$n" "/var/lib/private/cvd-calentador-$n"
    rm -f "/var/lib/cvd-calentador-$n"
    cvd_reponer "${E_LOG:-}"
    if [[ "${E_LOG:-}" =~ /optimizar-cvd-[a-z0-9_]+\.log$ ]]; then
        rm -f "$E_LOG".[0-9]*
    fi
    preparar_sql
    if [ -n "${E_ESQ:-}" ]; then
        tmp=$(mktemp)
        {
            printf 'SET SESSION lock_wait_timeout=30;\n'
            sql -e "$(cvd_sql_quitar_disparadores "$E_ESQ" "$c")"
        } > "$tmp"
        sql < "$tmp" || true
        rm -f "$tmp"
        quedan=$(sql -e "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA='$E_ESQ'
                         AND ACTION_STATEMENT LIKE '%\`$c\`.version%'" 2>/dev/null || true)
        if [ "$quedan" != 0 ]; then
            aviso "quedan ${quedan:-?} disparadores de $c en $E_ESQ: no se borra la base de datos ni el usuario para que la tienda no falle; repite «optimizar.sh quitar cvd --nombre=$n»"
            return 1
        fi
        bien "MariaDB: disparadores quitados de $E_ESQ"
    fi
    if ! sql -e "DROP DATABASE IF EXISTS \`$c\`; DROP USER IF EXISTS '$c'@'localhost', '$c.def'@'localhost';"; then
        aviso "no he podido borrar la base de datos o el usuario $c (arriba)"
        return 1
    fi
    cvd_reponer "${E_ENV:-}"
    cvd_reponer "${E_JS:-}"
    cvd_reponer "${E_CARRITO_JS:-}"
    if [ -n "${E_RAIZ:-}" ]; then
        rm -f "$E_RAIZ/var/cache/prod/.cvd-centinela" "$E_RAIZ/var/logs/cvd-grupo.log"
    fi
    if [ -z "$(cvd_instancias | grep -vx "$n" || true)" ]; then
        reponer "$CVD_VIG"
        reponer "$CVD_OPT/webp.py"
        reponer "$CVD_OPT/optimizador.py"
        reponer "$CVD_OPT/calentador.py"
        reponer "$CVD_OPT/cvd-urls.php"
        rm -rf --one-file-system "$OPT_DIR/instalar" "$OPT_DIR/instalar.nuevo"
        rmdir "$CVD_OPT" "$OPT_DIR" "$ETC_DIR" 2>/dev/null || true
    fi
    if [ "${E_CACHE_CREADA:-0}" = 1 ] && [[ "${E_CACHE:-}" =~ ^/[A-Za-z0-9_.-]+/[A-Za-z0-9/_.-]+$ ]] && [ -d "$E_CACHE" ]; then
        rm -rf --one-file-system "$E_CACHE"
    fi
    estado_borrar "cvd-$n"
    rm -f "$ESTADO_DIR/cvd-$n.cerrojo" "$ESTADO_DIR/cvd-$n.marca"
    bien "instancia «$n» quitada: la tienda va sin caché, como antes"
}

cvd_quitar() {
    local n lista
    if tiene nombre; then
        n=$(op nombre)
    else
        lista=$(cvd_instancias)
        if [ -z "$lista" ]; then
            bien "cvd no estaba puesto"
            return 0
        fi
        if [ "$(printf '%s\n' "$lista" | wc -l)" -gt 1 ]; then
            fallo "hay varias instancias de cvd ($(printf '%s' "$lista" | tr '\n' ' ')): di cuál con --nombre"
        fi
        n=$lista
    fi
    if [[ ! "$n" =~ ^[a-z][a-z0-9_]{0,15}$ ]]; then
        fallo "--nombre=$n no es válido"
    fi
    if ! estado_leer "cvd-$n"; then
        bien "la instancia «$n» no estaba puesta"
        return 0
    fi
    cvd_cerrojo "$n"
    detectar_nginx
    if printf '%s\n' "$NGINX_T" | grep -v '^[[:space:]]*#' |
        grep -E "proxy_pass[[:space:]]+https?://${E_BORDE//./\\.}([/;[:space:]]|\$)" >/dev/null && ! tiene forzar; then
        fallo "el servidor público todavía manda las visitas al borde ($E_BORDE): si se quita, la tienda dará error 502. Devuelve antes ese proxy_pass a como estaba, o repite con --forzar"
    fi
    cvd_quitar_instancia "$n" || fallo "cvd «$n» no se ha quitado del todo (arriba)"
}

cvd_copia_publica() {
    curl -skL --max-time 30 -D - -o /dev/null -H 'Accept-Encoding: gzip' -A "$2" "https://$1/" 2>/dev/null |
        grep -i '^x-cvd-optimizada:' > /dev/null
}

# El borde puede estar bien y no llegarle ningún robot: la regla de la web pública se pone a mano y en dos tiendas los
# mandaba por fuera (08/12/2026). Se pide la portada pública como persona y como el primer buscador admitido.
# $1 = dominio, $2 = configuración del borde.
cvd_mirar_publico() {
    local bot
    bot=$(sed -n '/_busca {$/,/^}/s/^ *"~\*(\([^|)]*\).*/\1/p' "$2" 2>/dev/null)
    [ -n "$bot" ] || return 0
    cvd_copia_publica "$1" 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/140.0 Safari/537.36' || return 0
    cvd_copia_publica "$1" "$(cvd_agente_de "$bot")" && return 0
    aviso "$bot no recibe la copia en https://$1/ y una persona sí: la regla de la web pública que manda peticiones al borde deja fuera a los robots. Quítales esa exclusión: el borde decide a cuáles da la copia y a cuáles pone tope"
}

# Lo que enciende HTTP/2 en el Nginx que hay. La directiva es de la 1.25.1; antes iba en cada «listen», y con ella Debian 12 (1.22)
# y Ubuntu 24.04 (1.24) no aceptan la configuración.
cvd_http2_como() {
    local v=${NGINX_V:-}
    if [ -z "$v" ]; then
        v=$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p' || true)
    fi
    if [ -n "$v" ] && [ "$(printf '%s\n' "$v" 1.25.1 | sort -V | sed -n 1p)" != 1.25.1 ]; then
        printf '«http2» en sus líneas «listen … ssl»: «listen 443 ssl http2;» (en Nginx %s no existe «http2 on;»)' "$v"
    else
        printf '«http2 on;»'
    fi
}

# Con HTTP/1.1 la foto y los estilos esperan a que se abran más conexiones, a tres viajes de red cada una.
cvd_mirar_http2() { # DOMINIO
    [[ "$1" =~ ^[A-Za-z0-9.-]+$ ]] || return 0
    curl -V 2>/dev/null | grep 'HTTP2' >/dev/null || return 0
    if [ "$(curl -s -o /dev/null --http2 --max-time 10 -w '%{http_version}' "https://$1/robots.txt" 2>/dev/null)" = 1.1 ]; then
        aviso "https://$1/ no habla HTTP/2. En su server de Nginx (en Plesk, en las directivas adicionales del dominio) pon $(cvd_http2_como)"
    fi
}

# Lo que la marca ha visto en 24 horas: visitantes sin cuenta con un grupo de precios que no es «Visitante». El fichero
# es de la tienda: no se sigue un enlace y solo se enseñan cifras y signos de fecha.
cvd_mirar_grupos() { # FICHERO
    if [ -f "$1" ] && [ ! -L "$1" ] && [ -n "$(find "$1" -mtime -1 2>/dev/null)" ]; then
        decir "    grupos: ATENCIÓN, a visitantes sin cuenta se les pone otro grupo de precios (último caso, fecha y grupo: $(head -c 100 "$1" | tr -cd '0-9 :-')); esas páginas no se guardan en la caché"
    else
        decir "    grupos: sin visitantes sin cuenta en otro grupo de precios en las últimas 24 horas"
    fi
}

cvd_estado() {
    local n lista marca pc pt rc rt
    lista=$(cvd_instancias)
    if [ -z "$lista" ]; then
        decir "  no puesto"
        return 0
    fi
    preparar_sql
    for n in $lista; do
        estado_leer "cvd-$n" || continue
        decir "  «$n»: $E_RAIZ (base de datos $E_ESQ), $E_HOST"
        decir "    borde $E_BORDE, control $E_CONTROL, origen $E_ORIGEN$([ "${E_ORIGEN_CREADO:-0}" = 1 ] && printf ' (creado)'), caché $E_CACHE"
        marca=${E_MARCA_MODO:-origen}
        if [ "$marca" = pool ]; then
            marca+=" (${E_POOL:-?})"
        fi
        if [ "${E_MARCA_MODO:-origen}" != no ]; then
            CVD_N=$n cvd_marca_mirar
            case $REV_MARCA in
            si) marca+=', y PHP la carga' ;;
            no) marca+='. ATENCIÓN: PHP no la carga; las páginas con dirección propia no se guardan' ;;
            *) marca+="; la portada del origen contesta ${REV_COD:-nada}: no se sabe si PHP la carga" ;;
            esac
        fi
        decir "    marca de visitantes: $marca"
        if [ -r "${E_LOG:-/nada}" ]; then
            read -r pc pt rc rt < <(cvd_copias_hora "$E_LOG")
            decir "    de la copia en la última hora: portada $pc de $pt, el resto de páginas $rc de $rt"
        fi
        decir "    vigilante: $(systemctl is-active "cvd-vigilante-$n.service" 2>/dev/null || true), WebP: $(systemctl is-active "cvd-webp-$n.service" 2>/dev/null || true), optimizador: $(systemctl is-active "cvd-optimizador-$n.service" 2>/dev/null || true), calentador: $(systemctl is-active "cvd-calentador-$n.service" 2>/dev/null || true), lista del catálogo: $(systemctl is-active "cvd-urls-$n.timer" 2>/dev/null || true), reparación automática: $(systemctl is-active "cvd-disparadores-$n.path" 2>/dev/null || true), revisión cada 5 minutos: $(systemctl is-active "cvd-revisar-$n.timer" 2>/dev/null || true)"
        if [ "${E_GEO:-0}" = 1 ]; then
            decir "    geolocalización: comparten copia las redes de ${E_PAIS_ISO:-?} ($(grep -c ' 0;$' "${E_GEO_CONF:-/dev/null}" 2>/dev/null || true) líneas en ${E_GEO_CONF:-?}); el resto va directo a PrestaShop"
        fi
        if [ -n "${E_PAIS_CONF:-}" ]; then
            decir "    por el idioma del navegador: van directos los países [$(sed -n 's/ 1;$//p' "$E_PAIS_CONF" 2>/dev/null | tr '\n' ' ')]; las direcciones sin idioma $(grep '^default 1;' "${E_IDIOMA_CONF:-/dev/null}" >/dev/null 2>&1 && printf 'van directas' || printf 'comparten copia')"
        fi
        if [ -n "${E_PYTHON3:-}" ] && [ -x "$E_PYTHON3" ] && [ -f "$CVD_OPT/calentador.py" ]; then
            decir "    calentador: $(STATE_DIRECTORY="/var/lib/private/cvd-calentador-$n" "$E_PYTHON3" -I "$CVD_OPT/calentador.py" --estado 2>/dev/null | head -c 600 || true)"
        fi
        decir "    Nginx: $(CVD_N=$n cvd_curl -s --max-time 2 "http://$E_CONTROL/estado" 2>/dev/null || printf 'no contesta')"
        decir "    resumen: $(CVD_N=$n cvd_curl -fsS --max-time 2 "http://$E_CONTROL/resumen" 2>/dev/null | tr -d '\n' | head -c 2000 || printf 'no disponible')"
        cvd_mirar_grupos "$E_RAIZ/var/logs/cvd-grupo.log"
        decir "    disparadores: $(sql -e "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA='$E_ESQ' AND ACTION_STATEMENT LIKE '%\`cvd_$n\`.version%'" 2>/dev/null || printf '?')"
        cvd_mirar_publico "$E_HOST" "${E_CONF:-/dev/null}"
        cvd_mirar_http2 "$E_HOST"
    done
}
