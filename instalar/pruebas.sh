#!/bin/bash
# pruebas.sh: pruebas del instalador que no necesitan root ni tocar el servidor. bash instalar/pruebas.sh
# Cada una caza un fallo que ya pasó; si se reintroduce el fallo, la prueba tiene que saltar.
set -u -o pipefail
AQUI=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
REPO=$(dirname "$AQUI")
PLANTILLAS=$AQUI/plantillas
MAL=0

no() {
    printf 'FALLA  %s\n' "$*"
    MAL=$((MAL + 1))
}
si() { printf 'ok     %s\n' "$*"; }

# shellcheck source=comun.sh
. "$AQUI/comun.sh"
# shellcheck source=piezas/cvd.sh
. "$AQUI/piezas/cvd.sh"

# 1. La lista de excluidas lleva varias tablas por línea: cada una tiene que salir por separado (04/12/2026: se juntaban
#    las de cada línea en un nombre que no existía y las tablas de visitas quedaban vigiladas; la caché no guardaba nada).
mapfile -t EXCL < <(cvd_excluidas)
for t in guest connections connections_source cart cart_product customer orders order_detail log \
    eventbus_incremental_sync eventbus_live_sync gls_envios gls_parcels redsys_transaction eay_store; do
    if printf '%s\n' "${EXCL[@]}" | grep -x "$t" >/dev/null; then
        si "excluida: $t"
    else
        no "la tabla $t no sale de cvd_excluidas"
    fi
done
for t in "${EXCL[@]}"; do
    if [[ ! "$t" =~ ^[a-z0-9_]+$ ]] || [ ${#t} -gt 40 ]; then
        no "nombre de tabla excluida raro: «$t»"
    fi
done
if [ ${#EXCL[@]} -lt 40 ]; then
    no "solo ${#EXCL[@]} tablas excluidas (la plantilla lleva más de 40)"
else
    si "${#EXCL[@]} tablas excluidas"
fi
# Las tablas que vigila el vigilante tienen que pintar páginas: ninguna de producto o categoría puede estar excluida.
for t in product product_lang product_shop category category_lang specific_price stock_available configuration; do
    if printf '%s\n' "${EXCL[@]}" | grep -x "$t" >/dev/null; then
        no "la tabla $t no puede estar excluida: una página la usa"
    fi
done

# 2. Con pipefail, «algo | grep -q» falla al azar: grep acaba antes que quien escribe y le corta la tubería (04/12/2026:
#    «php -m | grep -qx pdo_mysql» decía que faltaba pdo_mysql una vez sí y otra no). También la continuación de línea.
sospechosos=$(awk 'FNR == 1 { prev = "" }
    /\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*q/ { print FILENAME ":" FNR ": " $0 }
    prev ~ /\|[[:space:]]*$/ && /^[[:space:]]*grep[[:space:]]+-[a-zA-Z]*q/ { print FILENAME ":" FNR ": " $0 }
    { prev = $0 }' "$AQUI"/*.sh "$AQUI"/piezas/*.sh | grep -v 'pruebas.sh')
if [ -n "$sospechosos" ]; then
    no "grep -q al final de una tubería (con pipefail falla al azar):"
    printf '%s\n' "$sospechosos"
else
    si "ningún grep -q al final de una tubería"
fi

# 3. El vigilante que instala cvd tiene que existir en el repositorio.
if [ -f "$REPO/banco/vigilante.php" ]; then si "banco/vigilante.php"; else no "falta banco/vigilante.php"; fi

# 4. Reinstalar «ajustes» encima no puede cambiar lo que había antes de la caché de consultas (04/12/2026: la segunda
#    instalación apuntaba como «antes» el ON/64 MB de la primera y «quitar» dejaba la caché encendida). Con servidor de
#    pega: PHP, MariaDB y systemd sustituidos por funciones.
prueba_ajustes() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T/estado
    COPIAS_DIR=$ESTADO_DIR/copias
    QC=$T/qc
    mkdir -p "$T/confd" "$T/cnf"
    printf 'OFF 1048576\n' > "$QC"
    printf '[www]\npm = dynamic\npm.max_children = 5\n' > "$T/www.conf"
    cp "$T/www.conf" "$T/www.conf.orig"
    # shellcheck source=piezas/ajustes.sh
    . "$AQUI/piezas/ajustes.sh"
    detectar_php() { PHP_V=8.3; PHP_CONFD=$T/confd; PHP_POOL=$T/www.conf; PHP_FPM_BIN=true; PHP_SERVICIO=php-de-pega; }
    ajustes_rutas() { detectar_php; AJ_INI=$PHP_CONFD/99-optimizar.ini; AJ_CNF=$T/cnf/99-optimizar.cnf; }
    systemctl() { return 0; }
    preparar_sql() { :; }
    sql() {
        local q=$2 t s
        read -r t s < "$QC"
        case "$q" in
        *@@GLOBAL.query_cache_type*) echo "$t" ;;
        *@@GLOBAL.query_cache_size*) echo "$s" ;;
        SET*)
            if [[ "$q" =~ query_cache_type\ =\ ([A-Z0-9]+) ]]; then t=${BASH_REMATCH[1]}; fi
            if [[ "$q" =~ query_cache_size\ =\ ([0-9]+) ]]; then s=${BASH_REMATCH[1]}; fi
            echo "$t $s" > "$QC"
            ;;
        esac
    }
    OPT[con-query-cache]=1
    OPT[php-procesos]=4
    ajustes_instalar > /dev/null && ajustes_instalar > /dev/null && ajustes_quitar > /dev/null || exit 2
    read -r t s < "$QC"
    if [ "$t $s" != 'OFF 1048576' ]; then
        echo "caché de consultas tras quitar: $t $s (tenía OFF 1048576)"
        exit 1
    fi
    if [ -e "$T/confd/99-optimizar.ini" ] || ! cmp -s "$T/www.conf" "$T/www.conf.orig"; then
        echo "quitar no deja PHP como estaba"
        exit 1
    fi
)
if r=$(prueba_ajustes 2>&1); then
    si "ajustes: instalar dos veces y quitar deja la caché de consultas y PHP como estaban"
else
    no "ajustes: instalar dos veces y quitar no deja todo como estaba: $r"
fi

# 5. El nivel de gzip que vale para todos es el del bloque http, no el de un server{} (04/12/2026: con zlib-ng y el nivel
#    1 de Nginx por defecto, las páginas de PrestaShop salían un 20 % más grandes; el banco tenía un server{} a nivel 6 y
#    otro a nivel 1 que no cuentan para la tienda). Con un Nginx de pega en una carpeta.
prueba_gzip() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    NGINX_CONF=$T/nginx.conf
    NGINX_CONFD=$T/conf.d
    mkdir -p "$NGINX_CONFD"
    # shellcheck source=piezas/zlib-ng.sh
    . "$AQUI/piezas/zlib-ng.sh"
    printf 'events {\n}\nhttp {\n\tgzip on;\n\t# gzip_comp_level 6;\n\tinclude %s/*.conf;\n}\n' "$NGINX_CONFD" > "$NGINX_CONF"
    printf 'server {\n    listen 8080;\n    gzip_comp_level 6;\n    location / { gzip_comp_level 9; }\n}\n' > "$NGINX_CONFD/a.conf"
    printf 'upstream x { server 127.0.0.1:1; }\nserver { gzip_comp_level 1; }\n' > "$NGINX_CONFD/b.conf"
    local n
    n=$(zng_nivel_http)
    if [ -n "$n" ]; then echo "solo hay niveles dentro de server{} y sale «$n»"; exit 1; fi
    printf 'gzip_comp_level 5;\n' > "$ZNG_GZIP"
    n=$(zng_nivel_http)
    if [ -n "$n" ]; then echo "cuenta el fichero propio ($n)"; exit 1; fi
    printf 'gzip_comp_level 4; # el de http\n' > "$NGINX_CONFD/c.conf"
    n=$(zng_nivel_http)
    if [ "$n" != 4 ]; then echo "en conf.d fuera de bloques: esperaba 4 y sale «$n»"; exit 1; fi
    rm "$NGINX_CONFD/c.conf"
    printf 'http {\n    gzip_comp_level 3;\n    server { gzip_comp_level 8; }\n}\n' > "$NGINX_CONF"
    n=$(zng_nivel_http)
    if [ "$n" != 3 ]; then echo "en nginx.conf dentro de http: esperaba 3 y sale «$n»"; exit 1; fi
)
if r=$(prueba_gzip 2>&1); then
    si "zlib-ng: el nivel de gzip se lee del bloque http, no de los server{}"
else
    no "zlib-ng: nivel de gzip mal leído: $r"
fi
if grep -F 'gzip-nivel' "$AQUI/optimizar.sh" | grep -F 'CONOCIDAS' > /dev/null || grep -E '^[[:space:]]+acepto-zlib-ng .*gzip-nivel' "$AQUI/optimizar.sh" > /dev/null; then
    si "optimizar.sh conoce --gzip-nivel"
else
    no "optimizar.sh no acepta --gzip-nivel"
fi

# 6. Cada marca @X@ de las plantillas de cvd tiene que tener su valor en cvd.sh: si falta, rellenar corta la instalación
#    en el servidor a mitad (la v2 añadió @GRUPO_LOG@ al calentador).
faltan=''
for f in "$PLANTILLAS"/cvd* "$PLANTILLAS"/origen-prestashop.conf; do
    for k in $(grep -oE '@[A-Z_]+@' "$f" | tr -d @ | sort -u); do
        if ! grep -E "\[$k\]=" "$AQUI/piezas/cvd.sh" >/dev/null; then
            faltan+=" $(basename "$f"):$k"
        fi
    done
done
if [ -n "$faltan" ]; then no "marcas sin valor en cvd.sh:$faltan"; else si "todas las marcas de las plantillas de cvd tienen valor"; fi

# 7. Cada opción que lee una pieza tiene que estar en CONOCIDAS de optimizar.sh, o se rechaza al escribirla.
conocidas=$(awk '/^for k in /, /; do$/' "$AQUI/optimizar.sh" | sed -E 's/^for k in //; s/; do$//; s/\\$//' | tr -s ' \n' '\n')
faltan=''
for k in $(grep -ohE '(\$\(op|(if|elif|&&|\|\||!)[[:space:]]+tiene)[[:space:]]+[a-z][a-z0-9-]*' "$AQUI"/piezas/*.sh | awk '{print $NF}' | sort -u); do
    if ! printf '%s\n' "$conocidas" | grep -x -- "$k" >/dev/null; then
        faltan+=" $k"
    fi
done
if [ -n "$faltan" ]; then no "opciones que optimizar.sh no acepta:$faltan"; else si "optimizar.sh acepta todas las opciones de las piezas"; fi

# 8. El fichero que ya carga PHP con auto_prepend_file se encuentra (la marca lo taparía); los comentados, vacíos y
#    «none» no cuentan.
prueba_prepend() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    mkdir -p "$T/conf.d" "$T/pool.d" "$T/tienda"
    PHP_INI_FPM=$T/php.ini PHP_CONFD=$T/conf.d PHP_POOL=$T/pool.d/www.conf ETC_DIR=$T
    printf ';auto_prepend_file = /comentado.php\nauto_prepend_file =\n' > "$PHP_INI_FPM"
    printf 'auto_prepend_file = none\n' > "$T/conf.d/10-x.ini"
    printf '[www]\nuser = www-data\n' > "$PHP_POOL"
    local p
    p=$(cvd_prepend_previo "$T/tienda")
    if [ -n "$p" ]; then echo "sin ninguno de verdad sale «$p»"; exit 1; fi
    printf 'php_admin_value[auto_prepend_file] = /opt/cortafuegos.php\n' >> "$PHP_POOL"
    p=$(cvd_prepend_previo "$T/tienda")
    if [ "$p" != /opt/cortafuegos.php ]; then echo "el del pool: sale «$p»"; exit 1; fi
    printf '[www]\n' > "$PHP_POOL"
    printf 'auto_prepend_file = "/srv/x/proteger.php"  \n' > "$T/tienda/.user.ini"
    p=$(cvd_prepend_previo "$T/tienda")
    if [ "$p" != /srv/x/proteger.php ]; then echo "el de .user.ini: sale «$p»"; exit 1; fi
    rm "$T/tienda/.user.ini"
    printf 'auto_prepend_file = /opt/waf.php\n' > "$T/php-compilado.ini"
    p=$(cvd_prepend_previo "$T/tienda")
    if [ "$p" != /opt/waf.php ]; then echo "el del PHP compilado: sale «$p»"; exit 1; fi
    rm "$T/php-compilado.ini"
    printf '[otra]\nphp_admin_value[auto_prepend_file] = /opt/de-otra-web.php\n' > "$T/pool.d/otra.conf"
    p=$(cvd_prepend_previo "$T/tienda")
    if [ -n "$p" ]; then echo "el del pool de otra web no cuenta: sale «$p»"; exit 1; fi
    printf 'php_admin_value[auto_prepend_file] = /opt/trozo.php\n' > "$T/pool.d/zz-trozo.conf"
    p=$(cvd_prepend_previo "$T/tienda")
    if [ "$p" != /opt/trozo.php ]; then echo "el de un trozo sin cabecera: sale «$p»"; exit 1; fi
    rm "$T/pool.d/zz-trozo.conf"
    PHP_POOL=$T/pool.d/no-existe.conf
    p=$(cvd_prepend_previo "$T/tienda")
    if [ "$p" != /opt/de-otra-web.php ]; then echo "sin saber el pool se miran todos: sale «$p»"; exit 1; fi
)
if r=$(prueba_prepend 2>&1); then
    si "cvd: detecta un auto_prepend_file que ya había"
else
    no "cvd: auto_prepend_file mal leído: $r"
fi

# El instalador reconoce la marca de un visitante nuevo, con el país ya decidido («p») o sin decidir, y ninguna otra.
prueba_marcado() (
    m=0123456789abcdef
    for c in "cvd_p=${m}d" "cvd_p=${m}dp" "PrestaShop-0a=x; cvd_p=${m}dp; otra=1"; do
        cvd_marcado "$c" || { echo "no reconoce «$c»"; exit 1; }
    done
    for c in '' cvd_p=1 "cvd_p=${m}o" "cvd_p=${m}op" "cvd_p=${m}dc" "cvd_p=${m}dpc" "cvd_p=${m}dx" "xcvd_p=${m}d" "cvd_p=${m#0}d"; do
        if cvd_marcado "$c"; then echo "da por buena «$c»"; exit 1; fi
    done
)
if r=$(prueba_marcado 2>&1); then
    si "cvd: el instalador reconoce la marca de un visitante nuevo"
else
    no "cvd: marca de un visitante nuevo: $r"
fi

# 9. Los PHP que instala cvd se pueden cargar en PHP 7.4 en adelante, y la marca decide bien quién comparte copia.
PHP_PRUEBA=$(command -v php 2>/dev/null || true)
if [ -z "$PHP_PRUEBA" ] && [ -x /c/php/php ]; then PHP_PRUEBA=/c/php/php; fi
if [ -z "$PHP_PRUEBA" ]; then
    echo "--     sin php: no se prueban la marca, cvd-urls.php ni el vigilante"
else
    prueba_php() (
        T=$(mktemp -d)
        trap 'rm -rf "$T"' EXIT
        SUST=([N]=prueba [RAIZ]=/var/www/tienda [CARRITO]=no)
        BLOQUE=()
        rellenar "$PLANTILLAS/cvd-marca.php" "$T/marca.php"
        SUST=([N]=prueba [RAIZ]=/var/www/tienda [CARRITO]=si)
        rellenar "$PLANTILLAS/cvd-marca.php" "$T/marca-carrito.php"
        grep -F "\$compartible = 'si' !== 'si' ? null" "$T/marca-carrito.php" >/dev/null ||
            { echo "la marca no recibe --carrito-compartido"; exit 1; }
        for f in "$T/marca.php" "$T/marca-carrito.php" "$PLANTILLAS/cvd-urls.php" "$REPO/banco/vigilante.php"; do
            "$PHP_PRUEBA" -l "$f" >/dev/null 2>&1 || { echo "$(basename "$f") no pasa php -l"; exit 1; }
        done
        "$PHP_PRUEBA" "$AQUI/pruebas-marca.php" "$T/marca.php" || exit 1
        # php-cgi: la única forma de ver las cabeceras que salen sin montar un servidor web.
        CGI=$(command -v php-cgi 2>/dev/null || true)
        if [ -z "$CGI" ] && [ -x /c/php/php-cgi ]; then CGI=/c/php/php-cgi; fi
        if [ -z "$CGI" ]; then
            echo "--     sin php-cgi: no se prueba la marca en una petición"
        else
            mkdir "$T/www"
            "$PHP_PRUEBA" "$AQUI/pruebas-marca-peticion.php" "$CGI" "$PLANTILLAS/cvd-marca.php" "$T/www"
        fi
    )
    if r=$(prueba_php 2>&1); then
        printf '%s\n' "$r"
        si "cvd: los PHP pasan php -l y la marca acierta"
    else
        printf '%s\n' "$r"
        no "cvd: PHP de la marca, la lista o el vigilante"
    fi
fi

# El PHP de consola de Plesk, con opcache y el cargador de ionCube, se cae con violación de segmento hasta en «php -l»
# (07/12/2026: la instalación se deshacía). Toda llamada del instalador y sus servicios lo apaga.
sin=''
for u in cvd-vigilante.service cvd-urls.service; do
    grep -E '^ExecStart=@PHP@ -d opcache\.enable_cli=0 ' "$PLANTILLAS/$u" >/dev/null || sin+=" $u;"
done
if grep -E '"\$(PHP_CLI|php)" (-l|"\$CVD_VIG")' "$AQUI/piezas/cvd.sh" >/dev/null; then
    sin+=' piezas/cvd.sh;'
fi
if [ -z "$sin" ]; then
    si "PHP de consola siempre sin opcache (Plesk con ionCube)"
else
    no "PHP de consola con opcache en:$sin"
fi

# Una tienda real (07/12/2026): una ficha con id 0 en la base tumbaba la lista del calentador, y con la caché de página de
# ecom_redis delante la prueba de la marca de visitantes no recibía ninguna cookie.
sin=''
grep -F 'AND p.id_product > 0' "$PLANTILLAS/cvd-urls.php" >/dev/null || sin+=' lista sin filtrar la ficha 0;'
grep -F "\$escribir('paginacion', \$url);" "$PLANTILLAS/cvd-urls.php" >/dev/null || sin+=' el calentador no calienta la paginación;'
grep -F 'catch (Exception $e)' "$PLANTILLAS/cvd-urls.php" >/dev/null || sin+=' una ficha rota corta la lista;'
grep -F "=x; ecom_no_cache=1' || true)" "$AQUI/piezas/cvd.sh" >/dev/null || sin+=' la marca se prueba con la copia de ecom_redis;'
if [ -z "$sin" ]; then
    si "lista del calentador y prueba de la marca aguantan una ficha rota y ecom_redis"
else
    no "calentador o marca:$sin"
fi

# 10. Un módulo que crea una tabla apaga la caché del borde y el vigilante no puede rehacer los disparadores (su usuario
#     de MariaDB solo lee): lo hace root con «optimizar.sh reparar cvd», que lanza cvd-disparadores-N.path al ver el aviso
#     del vigilante (04/12/2026: un módulo creó ps_datalayer_failed_sends y la caché de la tienda de pruebas se quedó
#     apagada hasta reinstalar a mano). Las piezas tienen que estar enchufadas entre sí, y la reparación solo rehace los
#     disparadores cuando el vigilante dice que falta algo. Con systemd-run y MariaDB de pega.
enchufes=''
grep -x 'RuntimeDirectory=cvd-vigilante-@N@' "$PLANTILLAS/cvd-vigilante.service" >/dev/null ||
    enchufes+=' el vigilante no tiene RuntimeDirectory=cvd-vigilante-@N@;'
[ "$(cvd_bandera xy)" = /run/cvd-vigilante-xy/reparar ] || enchufes+=" el aviso no está en ese RuntimeDirectory: $(cvd_bandera xy);"
grep -x 'PathExists=@BANDERA@' "$PLANTILLAS/cvd-disparadores.path" >/dev/null ||
    enchufes+=' cvd-disparadores.path no mira el aviso;'
grep -x 'Unit=cvd-disparadores-@N@.service' "$PLANTILLAS/cvd-disparadores.path" >/dev/null ||
    enchufes+=' cvd-disparadores.path no lanza su servicio;'
grep -E '^ExecStart=.*/optimizar\.sh reparar cvd --nombre=@N@ ' "$PLANTILLAS/cvd-disparadores.service" >/dev/null ||
    enchufes+=' cvd-disparadores.service no lanza «optimizar.sh reparar cvd»;'
grep -F 'CVD_REPARAR="%s"' "$AQUI/piezas/cvd.sh" >/dev/null || enchufes+=' el entorno del vigilante no lleva CVD_REPARAR;'
grep -F "getenv('CVD_REPARAR')" "$REPO/banco/vigilante.php" >/dev/null || enchufes+=' vigilante.php no lee CVD_REPARAR;'
grep -E '^reparar\)' "$AQUI/optimizar.sh" >/dev/null || enchufes+=' optimizar.sh no tiene la acción reparar;'
if [ -n "$enchufes" ]; then no "reparar: piezas sin enchufar:$enchufes"; else si "reparar: vigilante, aviso, .path, servicio y acción enchufados"; fi

prueba_reparar() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T/estado
    CVD_VIG=$T/vigilante.php
    : > "$CVD_VIG"
    cvd_bandera() { printf '%s/reparar' "$T"; }
    if ! command -v flock >/dev/null 2>&1; then flock() { return 0; }; fi
    sleep() { :; }
    preparar_sql() { :; }
    cvd_bd() {
        echo x >> "$T/bd"
        [ ! -e "$T/bd-falla" ]
    }
    cvd_listas_al_dia() {
        printf '%s|%s|%s|%s|%s\n' "$CVD_N" "$CVD_C" "$CVD_BD" "$CVD_P" "$CVD_NCUBOS" > "$T/al-dia"
        [ ! -e "$T/al-dia-falla" ]
    }
    systemd-run() {
        local n
        n=$(($(cat "$T/llamadas" 2>/dev/null | wc -l) + 1))
        printf '%s\n' "$*" >> "$T/llamadas"
        echo 'sin vigilar: ps_prueba_cvd'
        return "$(sed -n "${n}p" "$T/codigos" | grep -E '^[0-9]+$' || echo 9)"
    }
    printf '[Service]\nUser=vigila\nGroup=vigila\nExecStart=/bin/sh %s --x\n' "$CVD_VIG" > "$T/unidad"
    # Con comillas invertidas, como el de verdad: si alguien lo carga en bash, se ejecutaría.
    printf 'CVD_N="prueba"\nCVD_CUBOS="64"\nCVD_APAGADA_SI="`touch %s/ejecutado`"\n' "$T" > "$T/env"
    OPT[nombre]=prueba
    # caso CÓDIGOS REHECHOS SALIDA: lo que contesta el vigilante a cada pregunta, cuántas veces se tienen que rehacer los
    # disparadores y con qué código tiene que acabar la reparación.
    caso() {
        local r=0 hechas
        rm -f "$T/llamadas" "$T/bd"
        printf '%s\n' $1 > "$T/codigos"
        echo aviso > "$(cvd_bandera prueba)"
        cvd_reparar > "$T/salida" 2>&1 || r=$?
        hechas=$(cat "$T/bd" 2>/dev/null | wc -l)
        if [ -e "$(cvd_bandera prueba)" ]; then
            echo "vigilante «$1»: el aviso sigue ahí (el .path lo volvería a lanzar sin parar)"
            exit 1
        fi
        if [ "$hechas" != "$2" ] || [ "$r" != "$3" ]; then
            echo "vigilante «$1»: rehechos $hechas veces (tocaba $2), acaba con $r (tocaba $3)"
            cat "$T/salida"
            exit 1
        fi
    }
    caso '0' 0 0                     # sin instalar: no hay nada que reparar
    estado_poner cvd-prueba INSTALADA 1
    estado_poner cvd-prueba UNIDAD "$T/unidad"
    estado_poner cvd-prueba ENV "$T/env"
    estado_poner cvd-prueba ESQ tienda
    estado_poner cvd-prueba P ps_
    if [ -s "$T/llamadas" ]; then echo "sin instalar ha preguntado al vigilante"; exit 1; fi
    caso '0' 0 0                     # todo vigilado: no se rehace nada
    [ "$(cat "$T/al-dia" 2>/dev/null)" = 'prueba|cvd_prueba|tienda|ps_|64' ] ||
        { echo "«reparar» no pone al día las listas de la tienda instalada: $(cat "$T/al-dia" 2>/dev/null)"; exit 1; }
    touch "$T/al-dia-falla"
    caso '0' 0 1                     # las listas fallan: se dice, y la reparación no acaba en verde
    grep -F 'no se han podido poner al día las listas' "$T/salida" >/dev/null || { echo "no dice que las listas han fallado"; exit 1; }
    caso '1 0' 1 1                   # …pero lo que falta se rehace igual
    rm -f "$T/al-dia-falla"
    caso '1 0' 1 0                   # falta una tabla: se rehace y el vigilante ya la ve
    grep -F 'disparadores rehechos' "$T/salida" >/dev/null || { echo "no dice que los ha rehecho"; exit 1; }
    caso '1 1 1' 3 1                 # no hay manera: tres intentos y lo dice
    caso '2' 0 1                     # el vigilante no llega a MariaDB: no se toca nada
    touch "$T/bd-falla"
    caso '1 0' 1 1                   # rehacerlos falla: se dice y no se sigue
    # Y sin opcache de consola: con el de Plesk y su ionCube, PHP se caía (07/12/2026).
    if ! grep -E -- '-p User=vigila -p Group=vigila -p EnvironmentFile=[^ ]*/env -p EnvironmentFile=-[^ ]*/cvd-prueba\.clave /bin/sh -d opcache.enable_cli=0 [^ ]*/vigilante.php --una$' \
        "$T/llamadas" >/dev/null; then
        echo "no pregunta al vigilante con su usuario y su entorno: $(head -c 300 "$T/llamadas")"
        exit 1
    fi
    if [ -e "$T/ejecutado" ]; then echo "ha cargado en bash el fichero de entorno"; exit 1; fi
    # Los países, los idiomas y la base de IP también los repone la reparación.
    cvd_listas_renovar() {
        printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$CVD_PAIS_NAV" "$CVD_SIN_IDIOMA" "$CVD_N" >> "$T/listas"
        [ ! -e "$T/listas-falla" ]
    }
    cvd_geo_renovar() {
        echo "$CVD_USUARIO" >> "$T/geo"
        [ ! -e "$T/geo-falla" ]
    }
    rm -f "$T/bd-falla" "$T/listas" "$T/geo"
    caso '0' 0 0                     # instalada con una versión que no miraba los países ni los idiomas del navegador
    grep -F 'repite «optimizar.sh instalar cvd»' "$T/salida" >/dev/null || { echo "no dice que hay que reinstalar"; exit 1; }
    if [ -e "$T/listas" ] || [ -e "$T/geo" ]; then echo "renueva lo que esa instalación no tiene"; exit 1; fi
    estado_poner cvd-prueba PAIS_CONF /x/pais.conf
    estado_poner cvd-prueba IDIOMA_CONF /x/idioma.conf
    estado_poner cvd-prueba PAIS_NAV compartido
    estado_poner cvd-prueba SIN_IDIOMA compartido
    caso '0' 0 0
    if [ "$(cat "$T/listas" 2>/dev/null)" != '/x/pais.conf|/x/idioma.conf|compartido|compartido|prueba' ]; then
        echo "las listas no se renuevan con lo apuntado al instalar: $(cat "$T/listas" 2>/dev/null)"
        exit 1
    fi
    if grep -F 'repite «optimizar.sh instalar cvd»' "$T/salida" >/dev/null; then echo "pide reinstalar sin motivo"; exit 1; fi
    # Con una sola tienda no hay filtro que recordar; en un multitienda, todo lo que se rehace es de la que se instaló.
    con_tienda() {
        apunta() { echo "$1|$CVD_SHOP|$CVD_F_TIENDA" >> "$T/tiendas"; }
        cvd_listas_renovar() { apunta cvd_listas_renovar; }
        cvd_geo_renovar() { apunta cvd_geo_renovar; }
        cvd_listas_al_dia() { apunta cvd_listas_al_dia; }
        cvd_bd() { apunta cvd_bd; echo x >> "$T/bd"; }
    }
    # Cada caso, en su propio proceso: se suelta antes el cerrojo de la última reparación, o la espera no acabaría.
    exec 9>&-
    ( con_tienda
      CVD_SHOP=7 CVD_F_TIENDA=vieja
      caso '1 0' 1 0
      [ "$(sort -u "$T/tiendas" | tr '\n' ' ')" = 'cvd_bd|| cvd_listas_al_dia|| cvd_listas_renovar|| ' ] ||
          { echo "con una sola tienda, la reparación filtra por tienda: $(head -c 400 "$T/tiendas")"; exit 1; } ) || exit 1
    filtro='AND (id_shop = 3 OR (id_shop IS NULL AND (id_shop_group IS NULL OR id_shop_group = 1)))'
    cp "$T/env" "$T/env.una"
    printf 'CVD_N="prueba"\nCVD_CUBOS="64"\nCVD_APAGADA_SI="SELECT x WHERE name=1 %s ORDER BY id_shop"\n' "$filtro" > "$T/env"
    ( con_tienda
      rm -f "$T/tiendas"
      estado_poner cvd-prueba GEO 1
      caso '1 0' 1 0
      estado_poner cvd-prueba GEO 0
      [ "$(sort -u "$T/tiendas" | sed 's/|.*//' | tr '\n' ' ')" = 'cvd_bd cvd_geo_renovar cvd_listas_al_dia cvd_listas_renovar ' ] &&
          [ "$(sed 's/^[^|]*//' "$T/tiendas" | sort -u)" = "|3|$filtro" ] ||
          { echo "en un multitienda, la reparación no recuerda de qué tienda es: $(head -c 600 "$T/tiendas")"; exit 1; } ) || exit 1
    rm -f "$T/geo"
    mv "$T/env.una" "$T/env"
    touch "$T/listas-falla"
    caso '0' 0 1                     # las listas fallan: la reparación no dice que ha ido bien
    rm -f "$T/listas-falla" "$T/geo"
    estado_poner cvd-prueba GEO 1
    caso '0' 0 0
    [ "$(cat "$T/geo" 2>/dev/null)" = vigila ] || { echo "las redes no se renuevan con el usuario del vigilante"; exit 1; }
    touch "$T/geo-falla"
    caso '0' 0 1                     # las redes fallan: tampoco
    # Solo el vigilante crea el aviso: si la reparación lo escribiera, el .path la volvería a lanzar sin parar.
    if declare -f cvd_reparar | grep -F cvd_bandera | grep -vF 'rm -f "$(cvd_bandera "$n")";' >/dev/null; then
        echo "la reparación hace con el aviso algo más que borrarlo"
        exit 1
    fi
)
# La reparación corre como root y la dispara la tienda (auditoría 08/12, S7): ni sus nombres de disparador llegan sueltos
# a SQL de root ni puede repetirla sin freno.
prueba_reparar_segura() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    q=$(cvd_sql_quitar_disparadores tienda cvd_prueba 'AND 1=1')
    case $q in
    *"CONCAT('DROP TRIGGER IF EXISTS \`tienda\`.\`', TRIGGER_NAME, '\`;')"*) ;;
    *) mal "la consulta de borrado no es la esperada: $q" ;;
    esac
    case $q in *"TRIGGER_NAME REGEXP '^cvd_[A-Za-z0-9_]+\$'"*) ;; *) mal "borra disparadores de cualquier nombre: $q" ;; esac
    case $q in *"LIKE '%\`cvd_prueba\`.version%' AND 1=1") ;; *) mal "pierde la base o el filtro: $q" ;; esac
    [ "$(grep -c 'DROP TRIGGER IF EXISTS' "$AQUI/piezas/cvd.sh")" = 1 ] ||
        mal "hay un DROP TRIGGER escrito fuera de cvd_sql_quitar_disparadores"
    [ "$(grep -c "TRIGGER_SCHEMA='\$CVD_BD' AND TRIGGER_NAME LIKE 'cvd" "$AQUI/piezas/cvd.sh")" = 2 ] ||
        mal "un disparador ajeno haría fallar la comprobación de la reparación"

    ESTADO_DIR=$T/estado
    reloj=100000
    date() { printf '%s' "$reloj"; }
    sleep() { echo "$1" >> "$T/esperas"; reloj=$((reloj + $1)); }
    decir() { :; }
    veces() { local i; for ((i = 0; i < $1; i++)); do cvd_reparar_turno prueba; reloj=$((reloj + 2)); done; }
    veces 3
    [ ! -e "$T/esperas" ] || mal "las tres primeras reparaciones esperan"
    veces 3
    [ "$(wc -l < "$T/esperas")" = 3 ] && [ "$(sort -n "$T/esperas" | head -n 1)" -ge 100 ] ||
        mal "a partir de la cuarta no hay freno: $(cat "$T/esperas" 2>/dev/null | tr '\n' ' ')"
    rm -f "$T/esperas"
    reloj=$((reloj + 700))
    veces 3
    [ ! -e "$T/esperas" ] || mal "pasados 10 minutos sigue frenando"

    # La unidad pide el freno y cvd_reparar lo usa.
    grep -qx 'Environment=CVD_REPARA_AUTO=1' "$AQUI/plantillas/cvd-disparadores.service" || mal "la unidad no pide el freno"
    cvd_reparar_turno() { echo turno >> "$T/turno"; }
    cvd_cerrojo() { :; }
    estado_leer() { return 1; }
    cvd_bandera() { printf '%s/reparar' "$T"; }
    OPT[nombre]=prueba
    CVD_REPARA_AUTO=1 cvd_reparar > /dev/null
    [ -e "$T/turno" ] || mal "la reparación automática no pasa por el freno"
    rm -f "$T/turno"
    CVD_REPARA_AUTO='' cvd_reparar > /dev/null
    [ ! -e "$T/turno" ] || mal "a mano también espera"
)
if r=$(prueba_reparar_segura 2>&1); then
    si "reparación como root: solo borra disparadores suyos y no se puede repetir sin freno"
else
    no "reparación como root: $r"
fi

if r=$(prueba_reparar 2>&1); then
    si "reparar: solo rehace los disparadores cuando el vigilante dice que falta algo, repone listas y redes, y borra el aviso"
else
    no "reparar: $r"
fi

# 11. El optimizador de páginas (05/12/2026: la ficha de producto tardaba 0,49 s en pintar la foto con la caché llena;
#     con los estilos críticos y los guiones pequeños dentro de la página, 0,3 s). Sus propias pruebas, que esté
#     enchufado entre el compresor de páginas y el origen con el origen de reserva, que la clave de la caché cambie con
#     él y que su unidad se rellene sin marcas sueltas.
PY_PRUEBA=''
for p in python3 python; do
    if command -v "$p" >/dev/null 2>&1 &&
        "$p" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 7) else 1)' >/dev/null 2>&1; then
        PY_PRUEBA=$p
        break
    fi
done
if [ -z "$PY_PRUEBA" ]; then
    echo "--     sin Python 3.7: no se prueba optimizador.py"
elif r=$("$PY_PRUEBA" -I "$AQUI/pruebas_optimizador.py" 2>&1); then
    si "${r##*$'\n'}"
else
    printf '%s\n' "$r" | tail -n 20
    no "optimizador: sus pruebas fallan"
fi

enchufes=''
C=$PLANTILLAS/cvd-prestashop.conf
awk '/^upstream cvd_@N@_paginas \{$/ { d = 1; next } d && /^\}/ { exit } d && /^@PAGINAS@$/ { v = 1 } END { exit !v }' "$C" ||
    enchufes+=' el bloque @PAGINAS@ no está dentro de upstream cvd_@N@_paginas;'
# El compresor de páginas es el servidor que comprime con @BR_PAGINAS@: es el que tiene que pedir a cvd_@N@_paginas.
awk '/^server \{/ { s = "" } { s = s "\n" $0 } /^\}/ && s ~ /@BR_PAGINAS@/ { print s }' "$C" |
    grep -F 'proxy_pass http://@DESTINO_PAGINAS@;' >/dev/null || enchufes+=' el compresor de páginas no pide a cvd_@N@_paginas;'
[ "$(grep -c 'proxy_pass http://@DESTINO_PAGINAS@;' "$C")" = 1 ] || enchufes+=' cvd_@N@_paginas se usa fuera del compresor de páginas;'
grep -E '^ *proxy_cache_key .*@OPT_CLAVE@";$' "$C" >/dev/null || enchufes+=' la clave de la caché no lleva @OPT_CLAVE@;'
# Una respuesta directa que cambia la cookie borra las páginas precargadas: el mapa existe y se usa en la directa.
grep -xF 'map $upstream_http_set_cookie $cvd_@N@_limpia {' "$C" >/dev/null || enchufes+=' falta el mapa $cvd_@N@_limpia;'
awk '/^ *location @cvd_@N@_directa \{/ { d = 1 } d && /^@PRECARGA_LIMPIA@$/ { v = 1 } d && /^    \}/ { exit } END { exit !v }' \
    "$C" || enchufes+=' @PRECARGA_LIMPIA@ no está en la respuesta directa;'
grep -F '[PRECARGA_LIMPIA]="$limpia"' "$AQUI/piezas/cvd.sh" >/dev/null || enchufes+=' cvd.sh no rellena @PRECARGA_LIMPIA@;'
grep -F "\$cvd_\${n}_limpia always;" "$AQUI/piezas/cvd.sh" >/dev/null || enchufes+=' cvd.sh no pone Clear-Site-Data;'
# Las reglas de precarga con su tipo: sin «types { }» el .json salía como application/json y Chrome las descartaba.
grep -F 'location = /cvd-especulacion-$n.json { types { } default_type application/speculationrules+json;' \
    "$AQUI/piezas/cvd.sh" >/dev/null || enchufes+=' las reglas de precarga no salen como application/speculationrules+json;'
grep -F '"http://$CVD_BORDE/cvd-especulacion-$n.json"' "$AQUI/piezas/cvd.sh" >/dev/null ||
    enchufes+=' la instalación no comprueba el tipo de las reglas de precarga;'
# Y enteras (11/12/2026): nginx quita una barra de cada «\\» de una cadena entre comillas; sin doblarlas, el «\\?» de las
# exclusiones llegaba como «\?», que no es JSON, y Chrome habría descartado todas las reglas.
grep -F "return 200 '\$(printf '%s' \"\$spec\" | sed 's/\\\\/\\\\\\\\/g')'; }" "$AQUI/piezas/cvd.sh" >/dev/null ||
    enchufes+=' cvd.sh no dobla las barras de las reglas de precarga;'
grep -F '[ "$cuerpo" != "$spec" ]' "$AQUI/piezas/cvd.sh" >/dev/null ||
    enchufes+=' la instalación no comprueba que las reglas de precarga salgan enteras;'
# Sin manejadores de «unload» en lo que sirve el borde, para que el botón de volver use la copia en memoria (bfcache).
grep -F 'cab="        add_header Permissions-Policy \"unload=()\" always;"' "$AQUI/piezas/cvd.sh" >/dev/null ||
    enchufes+=' el borde no pone Permissions-Policy unload=();'
grep -F '"$PLANTILLAS/optimizador.py"' "$AQUI/piezas/cvd.sh" >/dev/null || enchufes+=' cvd.sh no instala optimizador.py;'
awk '/^cvd_quitar_instancia\(\)/ { d = 1 } d && /local -a unidades=/ { u = 1 } u { s = s $0 } u && /\)$/ { exit }
    END { exit (s ~ /"cvd-optimizador-\$n\.service"/) ? 0 : 1 }' "$AQUI/piezas/cvd.sh" ||
    enchufes+=' quitar no para cvd-optimizador;'
# La cabecera con la que el instalador comprueba que la portada ha pasado por el optimizador es la que él pone.
grep -F "send_header('X-Cvd-Optimizada'" "$PLANTILLAS/optimizador.py" >/dev/null &&
    grep -F "s/^X-Cvd-Optimizada: *//Ip" "$AQUI/piezas/cvd.sh" >/dev/null ||
    enchufes+=' el instalador busca una cabecera que el optimizador no pone (X-Cvd-Optimizada);'
# Cada variable que le da la unidad la lee el programa, y al revés. CVD_SECRETO llega por el fichero de la clave.
grep -qxF '@CLAVE_ENV@' "$PLANTILLAS/cvd-optimizador.service" || enchufes+=' la unidad no recibe la clave (@CLAVE_ENV@);'
diff <(grep -oE '^Environment=CVD_[A-Z_]+' "$PLANTILLAS/cvd-optimizador.service" | cut -d= -f2 | sort -u) \
    <(grep -oE "environ(\.get)?[(\[]'CVD_[A-Z_]+'" "$PLANTILLAS/optimizador.py" | grep -oE 'CVD_[A-Z_]+' | grep -vx CVD_SECRETO | sort -u) >/dev/null ||
    enchufes+=' la unidad y optimizador.py no hablan de las mismas variables CVD_;'
grep -F 'reponer "$CVD_OPT/optimizador.py"' "$AQUI/piezas/cvd.sh" >/dev/null || enchufes+=' quitar no borra optimizador.py;'
grep -E '^ +compresor compresor-html origen-marca webp webp-calidad optimizador optimizador-imagen optimizador-procesos optimizador-tras-pintado ' "$AQUI/optimizar.sh" \
    >/dev/null || enchufes+=' optimizar.sh no conoce --optimizador;'
if [ -n "$enchufes" ]; then no "optimizador: piezas sin enchufar:$enchufes"; else si "optimizador: enchufado al compresor de páginas, a la clave y a quitar"; fi

# Las reglas de precarga, escritas como las escribe cvd.sh y leídas como las lee nginx: el mismo JSON, y sus exclusiones.
if command -v node >/dev/null 2>&1; then
    T_ESP=$(mktemp)
    T_REG=$(mktemp)
    # La función de verdad, sacada de cvd.sh: lo que ella recorte es lo que se prueba.
    eval "$(sed -n '/^cvd_reglas_precarga() {/,/^}/p' "$AQUI/piezas/cvd.sh")"
    for modo in prerender prefetch; do
        cvd_reglas_precarga "$modo" >"$T_REG"
        sed 's/\\/\\\\/g' "$T_REG" >"$T_ESP"
        if r=$(node "$AQUI/pruebas-especulacion.mjs" "$T_REG" "$T_ESP" "$modo" 2>&1); then
            si "precarga ($modo): ${r##*$'\n'}"
        else
            printf '%s\n' "$r" | tail -n 20
            no "precarga ($modo): las reglas no salen enteras o no apartan lo que cambia algo"
        fi
    done
    rm -f "$T_ESP" "$T_REG"
else
    echo "--     sin node: no se prueban las reglas de precarga"
fi

prueba_optimizador() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_N=prueba
    CVD_ORIGEN=127.0.0.1:8092
    CVD_OPTIMIZADOR=127.0.0.1:8098
    CVD_OPT_IMAGEN=10240
    CVD_OPT_TRAS=si
    CVD_PRECARGA=prefetch
    printf 'uno\n' > "$T/opt1.py"
    printf 'dos\n' > "$T/opt2.py"
    cvd_paginas "$T/opt1.py"
    a=$CVD_OPT_CLAVE
    [ "$CVD_PAGINAS" = "$(printf '    server 127.0.0.1:8098 max_fails=1 fail_timeout=10s;\n    server 127.0.0.1:8092 backup;')" ] ||
        { echo "con optimizador, el upstream no tiene el origen de reserva: «$CVD_PAGINAS»"; exit 1; }
    [[ "$a" =~ ^\|o[0-9a-f]{8}$ ]] || { echo "clave rara: «$a»"; exit 1; }
    cvd_paginas "$T/opt2.py"
    [ "$CVD_OPT_CLAVE" != "$a" ] || { echo "otro optimizador.py deja la misma clave: las copias viejas se seguirían sirviendo"; exit 1; }
    CVD_OPT_IMAGEN=0
    cvd_paginas "$T/opt1.py"
    [ "$CVD_OPT_CLAVE" != "$a" ] || { echo "otro tope de imagen deja la misma clave"; exit 1; }
    b=$CVD_OPT_CLAVE
    CVD_OPT_TRAS=no
    cvd_paginas "$T/opt1.py"
    [ "$CVD_OPT_CLAVE" != "$b" ] || { echo "con o sin JavaScript tras el pintado queda la misma clave"; exit 1; }
    c=$CVD_OPT_CLAVE
    CVD_PRECARGA=prerender
    cvd_paginas "$T/opt1.py"
    [ "$CVD_OPT_CLAVE" != "$c" ] ||
        { echo "con o sin la guardia del prerender queda la misma clave: se servirían páginas sin guardia"; exit 1; }
    CVD_OPTIMIZADOR=no
    cvd_paginas "$T/opt1.py"
    [ "$CVD_PAGINAS" = '    server 127.0.0.1:8092;' ] && [ -z "$CVD_OPT_CLAVE" ] ||
        { echo "sin optimizador no se pide al origen con la clave de antes: «$CVD_PAGINAS» «$CVD_OPT_CLAVE»"; exit 1; }
    SUST=([N]=prueba [DOC]=/opt/x/LEEME.md [PROGRAMA]=/opt/optimizar/cvd/optimizador.py [PYTHON]=/usr/bin/python3
        [ORIGEN]=127.0.0.9:7092 [BORDE]=127.0.0.9:7093 [HOST]=tienda.test [OPTIMIZADOR]=127.0.0.9:7098 [OPT_IMAGEN]=777
        [OPT_TRAS]=0 [OPT_PRERENDER]=1 [OPT_PROCESOS]=3 [OPT_MEMORIA]=2G [OPT_GUION]=/opt/optimizar/cvd/carrito-prueba.js)
    BLOQUE=([CLAVE_ENV]='EnvironmentFile=/etc/optimizar/cvd-prueba.clave')
    rellenar "$PLANTILLAS/cvd-optimizador.service" "$T/u" || { echo "la unidad no se rellena"; exit 1; }
    for l in 'Environment=CVD_ESCUCHA=127.0.0.9:7098' 'Environment=CVD_ORIGEN=127.0.0.9:7092' \
        'Environment=CVD_BORDE=127.0.0.9:7093' 'Environment=CVD_HOST=tienda.test' 'Environment=CVD_OPT_IMAGEN=777' \
        'Environment=CVD_OPT_TRAS_PINTADO=0' 'Environment=CVD_OPT_PRERENDER=1' \
        'Environment=CVD_OPT_GUION=/opt/optimizar/cvd/carrito-prueba.js' \
        'ExecStart=/usr/bin/python3 -I /opt/optimizar/cvd/optimizador.py'; do
        grep -xF "$l" "$T/u" >/dev/null || { echo "a la unidad le falta «$l»"; exit 1; }
    done
)
if r=$(prueba_optimizador 2>&1); then
    si "optimizador: origen de reserva, clave que cambia con su versión y su tope, y unidad bien rellenada"
else
    no "optimizador: $r"
fi

# 11b. Brotli sin el módulo de Nginx (22/12/2026): quién comprime las páginas y quién los ficheros, según CVD_BR. Si el borde
# pidiera brotli para un fichero a un Nginx que no lo tiene, el fichero saldría sin comprimir.
prueba_brotli() (
    mal() { echo "$*"; head -c 600 "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    n=prueba js=$T/cvd.js conf=$T/cvd.conf log=$T/aprende.log rutas='' webp_up='' webp_mapa='' regla='' cab='' limpia=''
    CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=/opt/optimizar/cvd CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:8086
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS='' CVD_GEO=0
    # Lo mismo que hace cvd_instalar con CVD_BR, leído de él.
    trozo=$(awk '/^        cod_br=/ { print antes; d = 1 } d { print } d && $0 == "    fi" && ++f == 2 { exit } { antes = $0 }' "$AQUI/piezas/cvd.sh")
    [[ "$trozo" == *brotli_types* ]] || mal "brotli: no encuentro en cvd_instalar cómo se eligen los compresores"
    mapa() { awk -v m="\$cvd_prueba_$1 {" 'index($0, m) { d = 1 } d { print } d && /^}/ { exit }' "$T/cvd.conf"; }
    for CVD_BR in 0 1 3; do
        cod_br='' cod_br_f='' br_f='' br_p='' tipos=''
        eval "$trozo"
        ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "brotli: el borde no se rellena (CVD_BR=$CVD_BR)"
        case "$CVD_BR" in
        0) paginas=0 ficheros=0 pide='""' nginx=0 ;;
        1) paginas=1 ficheros=1 pide='""' nginx=2 ;;
        3) paginas=1 ficheros=0 pide='"1"' nginx=0 ;;
        esac
        [ "$(mapa cod | grep -c ' br;$')" = "$paginas" ] || mal "brotli: CVD_BR=$CVD_BR, páginas: $(mapa cod)"
        [ "$(mapa codf | grep -c ' br;$')" = "$ficheros" ] || mal "brotli: CVD_BR=$CVD_BR, ficheros: $(mapa codf)"
        mapa br | grep -xF "    br $pide;" > /dev/null || mal "brotli: CVD_BR=$CVD_BR, al optimizador: $(mapa br)"
        [ "$(grep -c '^    brotli on;' "$T/cvd.conf")" = "$nginx" ] || mal "brotli: CVD_BR=$CVD_BR, Nginx no comprime lo que le toca"
        for m in cod codf; do mapa "$m" | grep -xF '    "~*gzip" gzip;' > /dev/null || mal "brotli: sin gzip en $m"; done
        # Si comprime el optimizador y no contesta, la página que da el origen la comprime Nginx con gzip: hay que admitírselo.
        [ "$(mapa codp | tr -s ' \n' ' ')" = 'map $cvd_prueba_br $cvd_prueba_codp { default $cvd_prueba_cod; 1 "br, gzip"; } ' ] ||
            mal "brotli: lo que se pide al compresor de páginas: $(mapa codp)"
    done
    # Quien rechaza brotli (q=0) no lo recibe; quien lo admite, con la prioridad que sea, sí.
    r=$(php -r '$e = "#" . $argv[1] . "#i";
        foreach (["gzip, deflate, br, zstd", "br", "br, gzip", "gzip,BR", "gzip, br;q=0.5", "br;q=1.0, gzip;q=0.8"] as $a) { preg_match($e, $a) or exit("sin brotli: $a"); }
        foreach (["", "gzip", "gzip, deflate", "gzip, br;q=0", "br ; q=0.0, gzip", "br;q=0", "x-br", "brotli"] as $a) { preg_match($e, $a) and exit("con brotli: $a"); }
        echo "bien";' "$(mapa cod | sed -n 's/^ *"~\*\(.*\)" br;$/\1/p')" 2>&1)
    [ "$r" = bien ] || mal "brotli: el borde se equivoca con quien pide «$r»"
    # La cabecera se pone siempre, aunque sea vacía: la que mande un visitante no decide nada.
    [ "$(grep -cxF '        proxy_set_header X-Cvd-Brotli $cvd_prueba_br;' "$T/cvd.conf")" = 1 ] || mal "brotli: el compresor no le dice nada al optimizador"
    grep -F '|f2|$cvd_prueba_fich|$cvd_prueba_codf$cvd_prueba_fv"' "$T/cvd.conf" > /dev/null &&
        [ "$(grep -cxF '        proxy_set_header Accept-Encoding $cvd_prueba_codf;' "$T/cvd.conf")" = 1 ] &&
        [ "$(grep -cxF '        proxy_set_header Accept-Encoding $cvd_prueba_codp;' "$T/cvd.conf")" = 1 ] ||
        mal "brotli: páginas y ficheros no piden cada uno su compresión"
    # El guion del carrito, al optimizador solo si el carrito se comparte (si no, tampoco lo mete Nginx).
    trozo=$(grep -F '[OPT_GUION]=' "$AQUI/piezas/cvd.sh")
    for CVD_CARRITO in si no; do
        eval "SUST=($trozo"
        [ "$CVD_CARRITO:${SUST[OPT_GUION]}" = si:/opt/optimizar/cvd/carrito-prueba.js ] || [ "$CVD_CARRITO:${SUST[OPT_GUION]}" = no: ] ||
            mal "brotli: con --carrito-compartido=$CVD_CARRITO el optimizador recibe «${SUST[OPT_GUION]}»"
    done
    # El optimizador solo cuenta si la biblioteca está.
    printf '#!/bin/sh\nexit 0\n' > "$T/si"; printf '#!/bin/sh\nexit 1\n' > "$T/no"; chmod +x "$T/si" "$T/no"
    CVD_OPTIMIZADOR=127.0.0.1:8098
    CVD_PYTHON_OPT=$T/si; cvd_brotli_optimizador || mal "brotli: con la biblioteca, el optimizador no comprime"
    CVD_PYTHON_OPT=$T/no; if cvd_brotli_optimizador; then mal "brotli: sin la biblioteca, el optimizador dice que comprime"; fi
    CVD_OPTIMIZADOR=no CVD_PYTHON_OPT=$T/si; if cvd_brotli_optimizador; then mal "brotli: sin optimizador no hay quien comprima"; fi
    trozo=$(awk '/^cvd_comprobar\(\)/ { d = 1 } d { print } d && /^}/ { exit }' "$AQUI/piezas/cvd.sh")
    [[ "$trozo" == *'CVD_BR=0'*'CVD_OPTIMIZADOR=$(op optimizador'*'cvd_brotli_optimizador'*'CVD_BR=3'* ]] ||
        mal "brotli: cvd_comprobar no mira el optimizador después de saber si lo hay"
)
if r=$(prueba_brotli 2>&1); then
    si "brotli: sin el módulo de Nginx, las páginas las comprime el optimizador y los ficheros siguen en gzip"
else
    no "$r"
fi

# 10. La ventana inicial (pieza red) se pone en las rutas por defecto sin repetir la que ya tuvieran, deja como están las
#     que anuncia el router y las de varios caminos (route change sin los nexthop los borraría), y una máquina sin IPv6
#     no la hace fallar. Con un «ip» de pega que apunta lo que le piden.
prueba_red() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    SUST=([VENTANA]=48 [RECEPCION]=32)
    BLOQUE=()
    rellenar "$PLANTILLAS/optimizar-ventana-inicial.sh" "$T/ventana" || { echo "la plantilla no se rellena"; exit 1; }
    mkdir "$T/bin"
    cat > "$T/bin/ip" <<'IP'
#!/bin/sh
case "$*" in
*' show '*)
    case "$1" in -4 | -6) f=$RUTAS$1 ;; *) f=$RUTAS-4 ;; esac
    [ -f "$f" ] || exit 2
    cat "$f"
    exit 0
    ;;
esac
echo "$*" >> "$PEDIDO"
IP
    chmod 755 "$T/bin/ip"
    printf 'default via 192.0.2.1 dev eth0 proto static initcwnd 10 initrwnd 10 \n' > "$T/r-4"
    printf 'default via fe80::1 dev eth0 proto ra metric 1024 expires 1790sec hoplimit 64 pref medium\n' > "$T/r-6"
    export RUTAS=$T/r PEDIDO=$T/pedido
    PATH=$T/bin:$PATH sh "$T/ventana" > /dev/null || { echo "falla con una ruta normal y otra del router"; exit 1; }
    [ "$(cat "$T/pedido")" = '-4 route change default via 192.0.2.1 dev eth0 proto static initcwnd 48 initrwnd 32' ] ||
        { echo "poner: «$(cat "$T/pedido")»"; exit 1; }
    : > "$T/pedido"
    PATH=$T/bin:$PATH sh "$T/ventana" quitar > /dev/null || { echo "quitar falla"; exit 1; }
    [ "$(cat "$T/pedido")" = '-4 route change default via 192.0.2.1 dev eth0 proto static' ] ||
        { echo "quitar: «$(cat "$T/pedido")»"; exit 1; }
    : > "$T/pedido"
    rm "$T/r-6"
    printf 'default proto static metric 100 \n\tnexthop via 192.0.2.1 dev eth0 weight 1 \n\tnexthop via 192.0.2.2 dev eth1 weight 1 \n' > "$T/r-4"
    PATH=$T/bin:$PATH sh "$T/ventana" > /dev/null || { echo "falla sin IPv6"; exit 1; }
    [ ! -s "$T/pedido" ] || { echo "toca una ruta de varios caminos: «$(cat "$T/pedido")»"; exit 1; }
)
if r=$(prueba_red 2>&1); then
    si "red: la ventana va en las rutas por defecto una sola vez; las del router y las de varios caminos, como estaban"
else
    no "red: $r"
fi
# 10b. La red rehace las rutas sin la ventana y nadie avisa (10/12/2026: una actualización de systemd reinició networkd y
#      dos servidores se quedaron sin ella; el servicio seguía «activo»). «vigilar» la repone solo donde falta, no hace
#      nada con el servicio parado, y con la ruta repetida que deja el DHCP cuenta la primera, que es la que se usa.
prueba_red_vigilar() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    SUST=([VENTANA]=48 [RECEPCION]=32)
    BLOQUE=()
    rellenar "$PLANTILLAS/optimizar-ventana-inicial.sh" "$T/ventana" || { echo "la plantilla no se rellena"; exit 1; }
    mkdir "$T/bin"
    printf '#!/bin/sh\ncase "$*" in\n*" show "*) cat "$RUTAS$1" ;;\n*) echo "$*" >> "$PEDIDO" ;;\nesac\n' > "$T/bin/ip"
    printf '#!/bin/sh\n[ "$*" = "is-active --quiet optimizar-ventana-inicial" ] && [ ! -e "$RUTAS-parado" ]\n' > "$T/bin/systemctl"
    chmod 755 "$T/bin/ip" "$T/bin/systemctl"
    export RUTAS=$T/r PEDIDO=$T/pedido
    seis='default via fe80::1 dev eth0 proto static metric 1024 onlink initcwnd 48 initrwnd 32 pref medium'
    vigilar() { # cómo está la ruta IPv4: deja en $T/pedido lo que se cambia
        : > "$T/pedido"
        printf '%s\n' "$@" > "$T/r-4"
        printf '%s \n' "$seis" > "$T/r-6"
        PATH=$T/bin:$PATH sh "$T/ventana" vigilar > "$T/salida" 2>&1 || { echo "vigilar falla: $(cat "$T/salida")"; exit 1; }
    }
    vigilar 'default via 192.0.2.1 dev eth0 proto static initcwnd 48 initrwnd 32 '
    [ ! -s "$T/pedido" ] && [ ! -s "$T/salida" ] || { echo "con la ventana puesta toca la ruta: $(cat "$T/pedido" "$T/salida")"; exit 1; }
    vigilar 'default via 192.0.2.1 dev eth0 proto static '
    [ "$(cat "$T/pedido")" = '-4 route change default via 192.0.2.1 dev eth0 proto static initcwnd 48 initrwnd 32' ] ||
        { echo "la ventana perdida no vuelve: «$(cat "$T/pedido")»"; exit 1; }
    dos='default via 192.0.2.1 dev eth0 proto dhcp src 192.0.2.9 metric 100'
    vigilar "$dos initcwnd 48 initrwnd 32 " "$dos "
    [ ! -s "$T/pedido" ] || { echo "la ruta repetida del DHCP se cambia una y otra vez: «$(cat "$T/pedido")»"; exit 1; }
    : > "$T/r-parado"
    vigilar 'default via 192.0.2.1 dev eth0 proto static '
    [ ! -s "$T/pedido" ] || { echo "con el servicio parado la vuelve a poner"; exit 1; }
    # «estado» usa la misma cuenta.
    . "$AQUI/piezas/red.sh"
    red_por_defecto() { printf '%s\n' "$RUTAS_DICE"; }
    RUTAS_DICE="$dos initcwnd 48 initrwnd 32
$dos "
    [ -z "$(red_sin_ventana 48)" ] || { echo "estado: ruta repetida dada por perdida"; exit 1; }
    RUTAS_DICE="$dos "
    [ -n "$(red_sin_ventana 48)" ] || { echo "estado: no ve la ventana perdida"; exit 1; }
)
if r=$(prueba_red_vigilar 2>&1); then
    si "red: la ventana que quita la red vuelve sola, sin tocar las rutas que ya la llevan"
else
    no "red, vigilar: $r"
fi
# 10c. Si la ruta no admite la ventana, la instalación se queda a medias y su aviso dice que «quitar» la deshace.
prueba_red_a_medias() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    . "$AQUI/piezas/red.sh"
    ESTADO_DIR=$T/estado COPIAS_DIR=$T/estado/copias
    mkdir -p "$COPIAS_DIR" "$T/sys" "$T/sbin" "$T/nwd" "$T/bin"
    # Nunca la orden de verdad: cambiaría las rutas de la máquina donde se prueba.
    printf '#!/bin/sh\nexit 2\n' > "$T/bin/ip"
    chmod 755 "$T/bin/ip"
    export PATH=$T/bin:$PATH
    red_rutas() {
        RED_SBIN=$T/sbin/ventana RED_UNIDAD=$T/sys/ventana.service RED_VIGILAR=$T/sys/vigilar.service
        RED_CADA=$T/sys/vigilar.timer RED_NWD=$T/nwd/50-ventana RED_NM=$T/no-hay/50-ventana RED_VENTANA=48 RED_RECEPCION=32
    }
    red_por_defecto() { echo 'default via 192.0.2.1 dev eth0 proto static '; }
    systemctl() { [ "$1 ${2:-}" != 'restart optimizar-ventana-inicial' ]; }
    if (red_instalar) > "$T/salida" 2>&1; then echo "la ventana no entra y dice que está puesta"; exit 1; fi
    [ -f "$T/sbin/ventana" ] && [ -f "$T/sys/vigilar.timer" ] || { echo "la prueba no llega a dejar nada a medias"; exit 1; }
    red_quitar > "$T/salida" 2>&1
    r=$(find "$T/sys" "$T/sbin" "$T/nwd" "$ESTADO_DIR" -type f)
    [ -z "$r" ] || { echo "«quitar» deja puesto: $r"; exit 1; }
)
if r=$(prueba_red_a_medias 2>&1); then
    si "red: si la ventana no entra, «quitar» deja la máquina como estaba"
else
    no "red, a medias: $r"
fi
enchufes=''
grep -E '^PIEZAS=\(.*\bred\b' "$AQUI/optimizar.sh" >/dev/null || enchufes+=' optimizar.sh no conoce la pieza;'
grep -E '^ +ventana \\$' "$AQUI/optimizar.sh" >/dev/null || enchufes+=' optimizar.sh no conoce --ventana;'
grep -F 'ExecStop=/usr/local/sbin/optimizar-ventana-inicial quitar' "$PLANTILLAS/optimizar-ventana-inicial.service" >/dev/null ||
    enchufes+=' parar el servicio no quita la ventana;'
grep -F 'RED_SBIN=/usr/local/sbin/optimizar-ventana-inicial' "$AQUI/piezas/red.sh" >/dev/null || enchufes+=' la unidad no llama al guion que se instala;'
grep -F 'ExecStart=/usr/local/sbin/optimizar-ventana-inicial vigilar' "$PLANTILLAS/optimizar-ventana-vigilar.service" >/dev/null &&
    grep -F 'systemctl enable --quiet optimizar-ventana-vigilar.timer' "$AQUI/piezas/red.sh" >/dev/null &&
    grep -F 'reponer "$RED_CADA"' "$AQUI/piezas/red.sh" >/dev/null || enchufes+=' nadie repone la ventana si la red la quita;'
if [ -n "$enchufes" ]; then no "red: piezas sin enchufar:$enchufes"; else si "red: enchufada a optimizar.sh y a su servicio"; fi

# 12. La pieza h3 (05/12/2026). El parche de la ventana encaja en la línea de Nginx y no toca nada con 10; el lector de la
#     configuración encuentra el server de cada dominio aunque el server_name ocupe dos líneas, haya comillas, ${var},
#     llaves dentro de cadenas y un stream{} con listen 443 ssl; las líneas que añade se quitan dejando el fichero igual
#     byte a byte, sin romper el enlace de sites-enabled, y al volver a leerlo no se ven; los server de la Nginx de HTTP/3
#     no expanden *.dominio con los ficheros de la carpeta ni repiten lo que «.dominio» ya cubre (Nginx lo rechaza).
prueba_h3_parche() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    SUST=([PREFIJO]=$T/p [FUENTES]=$T/f [TMP]=$T/t [LOG]=$T/l [PID]=$T/pid [VENTANA]=48 [UNIDAD]=x.service)
    BLOQUE=()
    rellenar "$PLANTILLAS/optimizar-h3-compilar.sh" "$T/compilar" > /dev/null || { echo "la plantilla no se rellena"; exit 1; }
    printf '    qc->congestion.window = ngx_min(10 * NGX_QUIC_MIN_INITIAL_SIZE,\n%36sngx_max(2 * NGX_QUIC_MIN_INITIAL_SIZE, 14720));\n' '' > "$T/q.c"
    cp "$T/q.c" "$T/q10.c"
    bash "$T/compilar" parche "$T/q.c" 48 || { echo "el parche no encaja en la línea de Nginx"; exit 1; }
    grep -F 'ngx_min(48 * NGX_QUIC_MIN_INITIAL_SIZE,' "$T/q.c" > /dev/null && grep -F 'INITIAL_SIZE, 57600));' "$T/q.c" > /dev/null ||
        { echo "el parche deja «$(tr '\n' ' ' < "$T/q.c")»"; exit 1; }
    cp "$T/q10.c" "$T/q-10.c"
    bash "$T/compilar" parche "$T/q-10.c" 10 || { echo "con 10 falla"; exit 1; }
    cmp -s "$T/q10.c" "$T/q-10.c" || { echo "con 10 cambia el fichero"; exit 1; }
    printf 'qc->congestion.window = ngx_min(10 * qc->path->mtu, 14720);\n' > "$T/otro.c"
    if bash "$T/compilar" parche "$T/otro.c" 48; then echo "dice que encaja en una línea que no es la suya"; exit 1; fi
)
if r=$(prueba_h3_parche 2>&1); then
    si "h3: el parche de la ventana encaja, con 10 no toca nada y si Nginx cambia la línea lo dice"
else
    no "h3: $r"
fi

prueba_h3_lector() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    # shellcheck source=piezas/h3.sh
    source "$AQUI/piezas/h3.sh"
    OPT_DIR=$T/opt
    OPT=([h3-dominio]='Tienda.test, www.tienda.test,otra.test')
    h3_rutas
    mkdir "$T/disponibles" "$T/activos"
    : > "$T/t.crt"
    : > "$T/t.key"
    : > "$T/o.crt"
    : > "$T/o.key"
    {
        printf 'stream {\n    server {\n        listen 443 ssl;\n        proxy_pass 127.0.0.1:9;\n    }\n}\n'
        printf 'http {\n    set_real_ip_from 127.0.0.2;\n    real_ip_header X-Real-IP;\n'
        printf '    server {\n        listen 80;\n        server_name tienda.test;\n        return 301 https://${host}$request_uri;\n    }\n'
        printf '    server {\n'
        printf '        listen 443 ssl http2;\n        listen [::]:443 ssl http2;\n'
        printf '        server_name tienda.test   # el { de este comentario no abre nada\n'
        printf '                    www.tienda.test;\n'
        printf '        ssl_certificate "%s";\n        ssl_certificate_key '"'"'%s'"'"';\n' "$T/t.crt" "$T/t.key"
        printf '        set $raro "a;b{c}#d";\n'
        printf '        location ~ "^/(x){2}$" {\n            return 404;\n        }\n'
        printf '        location / {\n            add_header X-Prueba "1";\n            proxy_pass http://127.0.0.1:8093;\n        }\n'
        printf '    }\n'
        printf '    server {\n        listen 127.0.0.2:443 ssl;\n        server_name otra.test;\n'
        printf '        ssl_certificate /c/${ssl_server_name}.crt;\n        ssl_certificate_key /c/${ssl_server_name}.key;\n    }\n}\n'
    } > "$T/disponibles/sitio.conf"
    cp "$T/disponibles/sitio.conf" "$T/original"
    # R es el fichero de verdad. En Git Bash sin permiso de enlaces, ln -s copia: ahí no se prueba el enlace.
    R=$T/disponibles/sitio.conf
    ln -s "$R" "$T/activos/sitio"
    enlace=1
    [ -L "$T/activos/sitio" ] || { enlace=0; R=$T/activos/sitio; }
    NGINX_T="# configuration file $T/activos/sitio:
...
# configuration file $T/activos/sitio:"
    [ "$(h3_ficheros)" = "$T/activos/sitio" ] || { echo "h3_ficheros repite o pierde ficheros: «$(h3_ficheros)»"; exit 1; }
    NOS=0
    h3_leer > /dev/null
    [ "${#H3_REG[@]}" = 2 ] || { echo "esperaba 2 server con 443 cifrado y salen ${#H3_REG[@]} (¿el del stream?)"; exit 1; }
    [ "$H3_G_RIH|$H3_G_RIF" = 'X-Real-IP|127.0.0.2' ] || { echo "real_ip de fuera de los server: «$H3_G_RIH|$H3_G_RIF»"; exit 1; }
    h3_buscar > /dev/null || { echo "h3_buscar no encuentra los dominios"; exit 1; }
    [ "$H3_N" = 2 ] || { echo "esperaba 2 bloques y salen $H3_N"; exit 1; }
    l=$(($(grep -n 'listen 443 ssl http2;' "$T/original" | cut -d: -f1) - 1))
    a=$(grep -n 'add_header X-Prueba' "$T/original" | cut -d: -f1)
    e="$T/activos/sitio|$l|    |tienda.test www.tienda.test|*;[::]|$T/t.crt|$T/t.key|||$T/activos/sitio:$a|tienda.test www.tienda.test"
    v="${H3_F[1]}|${H3_INI[1]}|${H3_SANG[1]}|${H3_NOM[1]}|${H3_LIS[1]}|${H3_CER[1]}|${H3_KEY[1]}|${H3_RIH[1]}|${H3_SEN[1]}|${H3_ANID[1]}|${H3_DOMS[1]}"
    [ "$v" = "$e" ] || { printf 'bloque 1:\n  sale     %s\n  esperaba %s\n' "$v" "$e"; exit 1; }
    [ "$(sed -n "${H3_FIN[1]}p" "$T/original")" = '    }' ] && [ "${H3_FIN[1]}" -gt "$a" ] || { echo "el cierre del bloque 1 está mal: línea ${H3_FIN[1]}"; exit 1; }
    [ "${H3_NOM[2]}|${H3_LIS[2]}|${H3_DOMS[2]}" = 'otra.test|127.0.0.2|otra.test' ] || { echo "bloque 2: «${H3_NOM[2]}|${H3_LIS[2]}|${H3_DOMS[2]}»"; exit 1; }
    h3_revisar_bloque 1 > "$T/r1"
    h3_revisar_bloque 2 > "$T/r2"
    [ "$NOS" = 1 ] && grep -F 'ya usa real_ip' "$T/r1" > /dev/null ||
        { echo "el bloque 1 (llega de 127.0.0.1 y real_ip solo se fía de 127.0.0.2) tenía que dar un NO: $(cat "$T/r1")"; exit 1; }
    [ "${H3_REALIP[2]}|${H3_IP[2]}" = '0|127.0.0.2' ] || { echo "bloque 2: ya recoge X-Real-IP de su IP y sale «${H3_REALIP[2]}|${H3_IP[2]}»"; exit 1; }
    [ "${H3_CER[2]}|${H3_KEY[2]}" = '/c/${ssl_server_name}.crt|/c/${ssl_server_name}.key' ] ||
        { echo "certificados con \${variable}: «${H3_CER[2]}|${H3_KEY[2]}»"; exit 1; }
    [ "${H3_IP[1]}|${H3_IPURL[1]}" = '127.0.0.1|127.0.0.1' ] || { echo "listen 443 a secas tiene que ir a 127.0.0.1: «${H3_IP[1]}|${H3_IPURL[1]}»"; exit 1; }
    H3_LIS[9]='[::]'
    h3_destino 9
    H3_LIS[8]='[2001:db8::5];[::]'
    h3_destino 8
    [ "${H3_IP[9]}|${H3_IPURL[9]}|${H3_IP[8]}|${H3_IPURL[8]}" = '::1|[::1]|2001:db8::5|[2001:db8::5]' ] ||
        { echo "destino IPv6: «${H3_IP[9]}|${H3_IPURL[9]}|${H3_IP[8]}|${H3_IPURL[8]}»"; exit 1; }
    grep -F 'add_header' "$T/r1" > /dev/null || { echo "no avisa del add_header de la location"; exit 1; }
    # Lo que acaba escrito sin comillas en los ficheros de Nginx de root: un certificado con comillas o barras y un listen
    # que no es una dirección dan NO; los de bien (con ${variable}, *, [::], una IP) no.
    gc=${H3_CER[2]}
    gl=${H3_LIS[2]}
    for raro in '/c/a"b.crt' '/c/a\b.crt' $'/c/a\tb.crt'; do
        H3_CER[2]=$raro
        NOS=0
        h3_revisar_bloque 2 > "$T/r3"
        [ "$NOS" = 1 ] && grep -F 'lleva comillas, barras invertidas' "$T/r3" > /dev/null ||
            { echo "el certificado «$raro» no da NO: $(cat "$T/r3")"; exit 1; }
    done
    H3_CER[2]=$gc
    for raro in '127.0.0.2;evil}x' 'tienda.test' '127.0.0.2;unix:/x' '[::1];1.2.3.4 ssl'; do
        H3_LIS[2]=$raro
        NOS=0
        h3_revisar_bloque 2 > "$T/r3"
        [ "$NOS" -ge 1 ] && grep -F 'no sé leer la dirección de su listen' "$T/r3" > /dev/null ||
            { echo "el listen «$raro» no da NO: $(cat "$T/r3")"; exit 1; }
    done
    for bueno in '*' '*;[::]' '[2001:db8::5]' '127.0.0.2'; do
        H3_LIS[2]=$bueno
        h3_revisar_bloque 2 > "$T/r3"
        if grep -F 'no sé leer la dirección' "$T/r3" > /dev/null; then echo "el listen «$bueno» da NO: $(cat "$T/r3")"; exit 1; fi
    done
    H3_LIS[2]=$gl
    NOS=0
    h3_revisar_bloque 2 > /dev/null
    # Poner y quitar: el fichero, igual byte a byte, y el enlace, enlace.
    H3_REALIP[1]=1
    antes=$(h3_bloques "$T/activos/sitio" | grep '^B' | sed -n 1p)
    h3_poner_lineas || { echo "h3_poner_lineas falla"; exit 1; }
    [ "$enlace" = 0 ] || [ -L "$T/activos/sitio" ] || { echo "poner las líneas rompe el enlace de sites-enabled"; exit 1; }
    [ "$(grep -c '# optimizar.sh h3$' "$R")" = 4 ] || { echo "esperaba 3 + 1 líneas marcadas"; exit 1; }
    [ "$(sed -n "$((l + 1))p" "$R")" = "        add_header Alt-Svc 'h3=\":443\"; ma=86400' always; # optimizar.sh h3" ] ||
        { echo "la línea de Alt-Svc no va tras la llave del server: «$(sed -n "$((l + 1))p" "$R")»"; exit 1; }
    despues=$(h3_bloques "$T/activos/sitio" | grep '^B' | sed -n 1p)
    IFS=$H3_SEP read -r _ _ i1 f1 resto1 <<< "$antes"
    IFS=$H3_SEP read -r _ _ i2 f2 resto2 <<< "$despues"
    [ "$i1|${resto1%"$H3_SEP"*}" = "$i2|${resto2%"$H3_SEP"*}" ] && [ "$((f1 + 3))" = "$f2" ] &&
        [ "${resto2##*"$H3_SEP"}" = "$T/activos/sitio:$((a + 3))" ] ||
        { printf 'con las líneas puestas el server se lee distinto:\n  %s\n  %s\n' "${antes//$H3_SEP/|}" "${despues//$H3_SEP/|}"; exit 1; }
    h3_retirar "$T/activos/sitio"
    [ "$enlace" = 0 ] || [ -L "$T/activos/sitio" ] || { echo "quitar las líneas rompe el enlace de sites-enabled"; exit 1; }
    cmp -s "$T/original" "$R" || { echo "tras quitar las líneas el fichero no queda como estaba"; exit 1; }
    # Un dominio en dos server: se pide --h3-vhost.
    cp "$T/original" "$T/disponibles/dos.conf"
    NGINX_T="# configuration file $T/activos/sitio:
# configuration file $T/disponibles/dos.conf:"
    OPT=([h3-dominio]=otra.test)
    NOS=0
    h3_leer > /dev/null
    if h3_buscar > /dev/null; then echo "un dominio en dos server no da NO"; exit 1; fi
    OPT[h3-vhost]=$T/disponibles/dos.conf
    h3_buscar > /dev/null && [ "$H3_N" = 1 ] && [ "${H3_F[1]}" = "$T/disponibles/dos.conf" ] ||
        { echo "con --h3-vhost no elige ese fichero"; exit 1; }
)
if r=$(prueba_h3_lector 2>&1); then
    si "h3: lee bien los server, pone y quita sus líneas sin dejar rastro ni romper el enlace, y no se ve a sí misma"
else
    no "h3: $r"
fi
if command -v mawk > /dev/null; then
    if r=$(H3_AWK=mawk prueba_h3_lector 2>&1); then
        si "h3: lo mismo con mawk (el awk de Debian y Ubuntu)"
    else
        no "h3 con mawk: $r"
    fi
fi

prueba_h3_servidores() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    source "$AQUI/piezas/h3.sh"
    OPT_DIR=$T/opt
    OPT=()
    h3_rutas
    cd "$T" || exit 1
    : > x.tienda.test
    H3_N=2
    H3_NOM=([1]='*.Tienda.test .tienda.test tienda.test www.tienda.test _ ~^z\.test$ $host www.tienda.test x;return a"b {y} c\d' [2]='otra.test')
    H3_LIS=([1]='*;[::]' [2]='*')
    H3_IPURL=([1]=127.0.0.1 [2]='[::1]')
    H3_CER=([1]='/c/a.crt;/c/b.crt' [2]='/c/o.crt')
    H3_KEY=([1]='/c/a.key;/c/b.key' [2]='/c/o.key')
    h3_servidores > s
    grep -F 'x.tienda.test' s > /dev/null && { echo "*.tienda.test se ha expandido con los ficheros de la carpeta"; exit 1; }
    # Van sin comillas a un fichero de Nginx de root: lo que no es un nombre de dominio no se escribe (revisión 09/12).
    grep -E 'x;return|a"b|\{y\}|c\\d' s && { echo "un server_name raro llega a la Nginx de HTTP/3"; exit 1; }
    [ "$(sed -n '/map $host $optimizar_h3_1 {/,/}/p' s | grep -c ' 1;$')" = 2 ] &&
        grep -xF '        .tienda.test 1;' s > /dev/null && grep -xF '        www.tienda.test 1;' s > /dev/null ||
        { echo "el map 1 tenía que llevar solo .tienda.test y www.tienda.test: $(sed -n '/optimizar_h3_1 {/,/}/p' s | tr '\n' ' ')"; exit 1; }
    grep -xF '        server_name .tienda.test www.tienda.test;' s > /dev/null || { echo "server_name: $(grep server_name s | head -n 1)"; exit 1; }
    [ "$(grep -c 'listen 443 quic reuseport;' s)|$(grep -c 'listen 443 quic;' s)|$(grep -c 'listen \[::\]:443 quic reuseport;' s)" = '1|1|1' ] ||
        { echo "reuseport tiene que ir una vez por dirección: $(grep 'quic' s | tr '\n' ' ')"; exit 1; }
    grep -xF '        server [::1]:443;' s > /dev/null || { echo "el upstream de IPv6 va sin corchetes"; exit 1; }
    [ "$(grep -c 'ssl_certificate "/c/' s)" = 3 ] || { echo "los certificados no van por parejas"; exit 1; }
    SUST=([USUARIO]=www-data [PID]=/run/x.pid [LOG]=/var/log/x [SBIN]=/usr/local/sbin/x [PREFIJO]=/opt/x [CONF]=/opt/x/c.conf [SOCK]=/run/x.sock)
    BLOQUE=([SERVIDORES]="$(cat s)")
    for p in optimizar-h3.conf optimizar-h3.service optimizar-h3-actualizar.service optimizar-h3-actualizar.timer optimizar-h3.logrotate; do
        ( rellenar "$PLANTILLAS/$p" "$T/$p" > /dev/null ) || { echo "la plantilla $p no se rellena con lo que le da h3.sh"; exit 1; }
    done
    grep -F 'proxy_pass https://optimizar_h3_2;' "$T/optimizar-h3.conf" > /dev/null || { echo "los server no llegan a optimizar-h3.conf"; exit 1; }
)
if r=$(prueba_h3_servidores 2>&1); then
    si "h3: los server de la Nginx de HTTP/3 sin expandir *.dominio ni nombres que choquen, y sus plantillas se rellenan"
else
    no "h3: $r"
fi
enchufes=''
grep -E '^PIEZAS=\(.*\bh3\b' "$AQUI/optimizar.sh" > /dev/null || enchufes+=' optimizar.sh no conoce la pieza;'
grep -E '^ +acepto-h3 h3-dominio h3-vhost h3-ventana \\$' "$AQUI/optimizar.sh" > /dev/null || enchufes+=' optimizar.sh no conoce sus opciones;'
grep -xF 'ExecStart=@SBIN@ actualizar' "$PLANTILLAS/optimizar-h3-actualizar.service" > /dev/null || enchufes+=' el temporizador no llama al guion;'
grep -F 'H3_SBIN=/usr/local/sbin/optimizar-h3-compilar' "$AQUI/piezas/h3.sh" > /dev/null || enchufes+=' el guion no se instala donde se le llama;'
grep -xF 'Unit=optimizar-h3-actualizar.service' "$PLANTILLAS/optimizar-h3-actualizar.timer" > /dev/null || enchufes+=' el temporizador no lanza su servicio;'
grep -xF 'ExecStartPre=-/bin/rm -f @SOCK@' "$PLANTILLAS/optimizar-h3.service" > /dev/null || enchufes+=' un enchufe viejo impide arrancar;'
grep -F 'UNIDAD]=optimizar-h3.service' "$AQUI/piezas/h3.sh" > /dev/null || enchufes+=' el guion de compilar no sabe qué servicio reiniciar;'
if [ -n "$enchufes" ]; then no "h3: piezas sin enchufar:$enchufes"; else si "h3: enchufada a optimizar.sh, a su servicio y a su temporizador"; fi

# 13. La lectura de la base de IP de la geolocalización (plantillas/geo.py), con bases de pega.
if [ -z "$PY_PRUEBA" ]; then
    echo "--     sin Python 3.7: no se prueba geo.py"
elif r=$("$PY_PRUEBA" -I "$AQUI/pruebas_geo.py" 2>&1); then
    r=${r//$'\r'/}
    si "${r##*$'\n'}"
else
    printf '%s\n' "$r" | tail -n 20
    no "geo.py: sus pruebas fallan"
fi

# 14. Las listas de países e idiomas que Nginx incluye (05/12/2026: si Nginx rechazaba la primera lista, el fichero se
#     quedaba puesto; en la reparación siguiente parecía ya cargada, se apuntaba y la caché volvía a encenderse con Nginx
#     sin ella).
prueba_listas() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_N=prueba CVD_BD=tienda CVD_P=ps_ CVD_C=cvd_prueba CVD_PAIS_NAV=directo CVD_SIN_IDIOMA=directo
    nginx_probar_y_recargar() {
        echo x >> "$T/recargas"
        [ ! -e "$T/nginx-falla" ]
    }
    sql() {
        if [ $# = 0 ]; then
            cat >> "$T/apuntado"
            return 0
        fi
        [ ! -e "$T/sql-falla" ] || return 1
        case "$*" in
        *'_country`'*) cat "$T/paises-sql" 2>/dev/null || true ;;
        *'_lang`'*) cat "$T/idiomas-sql" 2>/dev/null || true ;;
        *) return 1 ;;
        esac
    }
    cvd_leer_tienda() { sql -e "$1"; }
    cuerpo() { grep -v '^#' "$1" | tr '\n' '/'; }
    cvd_lista_escribir paises $'fr\npt' "$T/l"
    [ "$(cuerpo "$T/l")" = 'fr 1;/pt 1;/' ] || mal "listas: países mal escritos: $(cuerpo "$T/l")"
    cvd_lista_escribir paises '' "$T/l"
    [ "$(cuerpo "$T/l")" = '' ] || mal "listas: sin países no puede quedar ninguno: $(cuerpo "$T/l")"
    cvd_lista_escribir idiomas $'en\nes' "$T/l"
    [ "$(cuerpo "$T/l")" = 'default 1;/"~^/(en|es)(/|$)" 0;/' ] || mal "listas: dos idiomas: $(cuerpo "$T/l")"
    cvd_lista_escribir idiomas es "$T/l"
    [ "$(cuerpo "$T/l")" = 'default 0;/' ] || mal "listas: con un idioma nada va directo: $(cuerpo "$T/l")"
    cvd_lista_escribir idiomas '' "$T/l"
    [ "$(cuerpo "$T/l")" = 'default 0;/' ] || mal "listas: sin idiomas nada va directo: $(cuerpo "$T/l")"
    if compgen -G "$T/*.tmp" > /dev/null; then
        mal "listas: quedan ficheros a medias"
    fi
    printf 'fr\nFR\nx\npt\nfr\n' > "$T/paises-sql"
    cvd_lista_leer paises || mal "listas: no se lee la de países"
    [ "$CVD_LISTA" = $'fr\npt' ] || mal "listas: códigos leídos: $CVD_LISTA"
    CVD_PAIS_NAV=compartido
    rm "$T/paises-sql"
    cvd_lista_leer paises || mal "listas: sin países directos no se consulta nada"
    [ -z "$CVD_LISTA" ] || mal "listas: sin países directos la lista va vacía"
    CVD_PAIS_NAV=directo
    cvd_lista_apuntar paises $'fr\npt'
    a=$(tr '\n' ' ' < "$T/apuntado")
    [ "$a" = "START TRANSACTION; DELETE FROM \`cvd_prueba\`.\`paises\`; INSERT INTO \`cvd_prueba\`.\`paises\` (iso) VALUES ('fr'); INSERT INTO \`cvd_prueba\`.\`paises\` (iso) VALUES ('pt'); COMMIT; " ] ||
        mal "listas: lo apuntado: $a"
    rm "$T/apuntado"
    cvd_lista_apuntar paises ''
    if grep -F INSERT "$T/apuntado" > /dev/null; then
        mal "listas: una lista vacía no apunta códigos"
    fi
    # Deja «código|recargas de Nginx» de una reparación de las dos listas.
    renovar() {
        rm -f "$T/recargas" "$T/apuntado"
        local r=0
        cvd_listas_renovar "$T/pais.conf" "$T/idioma.conf" > "$T/salida" 2>&1 || r=$?
        echo "$r|$(cat "$T/recargas" 2>/dev/null | wc -l | tr -d ' ')"
    }
    apuntado() { grep -F -- "$1" "$T/apuntado" > /dev/null 2>&1; }
    echo fr > "$T/paises-sql"
    printf 'es\nen\n' > "$T/idiomas-sql"
    r=$(renovar)
    [ "$r" = '0|2' ] || mal "listas: la primera vez: $r"
    [ "$(cuerpo "$T/pais.conf")" = 'fr 1;/' ] || mal "listas: países puestos: $(cuerpo "$T/pais.conf")"
    [ "$(cuerpo "$T/idioma.conf")" = 'default 1;/"~^/(en|es)(/|$)" 0;/' ] || mal "listas: idiomas puestos"
    apuntado "\`paises\` (iso) VALUES ('fr')" && apuntado "\`idiomas\` (iso) VALUES ('en')" ||
        mal "listas: no se apunta lo que Nginx ya tiene"
    r=$(renovar)
    [ "$r" = '0|0' ] || mal "listas: sin cambios no se recarga Nginx: $r"
    printf 'fr\npt\n' > "$T/paises-sql"
    r=$(renovar)
    [ "$r" = '0|1' ] || mal "listas: un país nuevo: $r"
    echo it > "$T/paises-sql"
    touch "$T/nginx-falla"
    r=$(renovar)
    [ "$r" = '1|1' ] || mal "listas: Nginx rechaza la lista nueva: $r"
    [ "$(cuerpo "$T/pais.conf")" = 'fr 1;/pt 1;/' ] || mal "listas: al rechazarla tiene que volver la anterior"
    if apuntado 'DELETE FROM `cvd_prueba`.`paises`'; then
        mal "listas: se apunta una lista que Nginx no tiene"
    fi
    apuntado 'DELETE FROM `cvd_prueba`.`idiomas`' || mal "listas: la otra lista se tiene que apuntar igual"
    rm "$T/nginx-falla"
    touch "$T/sql-falla"
    r=$(renovar)
    [ "$r" = '1|0' ] || mal "listas: sin base de datos: $r"
    [ "$(cuerpo "$T/pais.conf")" = 'fr 1;/pt 1;/' ] || mal "listas: sin base de datos no se toca la lista"
    [ ! -s "$T/apuntado" ] || mal "listas: sin base de datos no se apunta nada"
    rm "$T/sql-falla" "$T/pais.conf"
    touch "$T/nginx-falla"
    r=$(renovar)
    [ "$r" = '1|1' ] || mal "listas: Nginx rechaza la primera lista: $r"
    r=$(renovar)
    if [ "$r" != '1|1' ] || apuntado 'DELETE FROM `cvd_prueba`.`paises`'; then
        mal "listas: la vez siguiente da por cargada una lista que Nginx rechazó: $r"
    fi
    rm "$T/nginx-falla"
    r=$(renovar)
    [ "$r" = '0|1' ] || mal "listas: cuando Nginx la admite: $r"
    [ "$(cuerpo "$T/pais.conf")" = 'it 1;/' ] || mal "listas: la lista puesta al final: $(cuerpo "$T/pais.conf")"
)
if r=$(prueba_listas 2>&1); then
    si "listas: países e idiomas se escriben, se recargan solo si cambian y solo se apuntan cuando Nginx los tiene"
else
    no "$r"
fi

# 15. La condición de apagado pide «reparar» cuando la lista de países o de idiomas de Nginx ya no es la de la tienda, y
#     va entre comillas en el fichero de entorno.
prueba_apagada() (
    mal() { echo "$*"; exit 1; }
    CVD_BD=tienda CVD_P=ps_ CVD_C=cvd_prueba CVD_PAIS=6 CVD_PAIS_ISO=ES
    CVD_SIN_IDIOMA=compartido CVD_PAIS_NAV=compartido
    [ "$(cvd_sql_apagada 'SELECT 0')" = 'SELECT 0' ] || mal "sin listas no hay nada que añadir a la condición"
    junta="\`),'') OR BINARY COALESCE("
    for base in 'SELECT 0' "$(cvd_geo_apagada)"; do
        for caso in 'directo compartido' 'compartido directo' 'directo directo'; do
            # shellcheck disable=SC2086
            set -- $caso
            CVD_SIN_IDIOMA=$1 CVD_PAIS_NAV=$2
            s=$(cvd_sql_apagada "$base")
            case "$s" in
            "SELECT IF(($base) <> 0, 1, IF("*", 'reparar', 0))") ;;
            *) mal "$caso: la forma de la condición: $s" ;;
            esac
            i=compartido p=compartido
            case "$s" in *'`cvd_prueba`.`idiomas`'*) i=directo ;; esac
            case "$s" in *'`cvd_prueba`.`paises`'*) p=directo ;; esac
            [ "$i $p" = "$caso" ] || mal "$caso: compara las listas «$i $p»"
            if [ "$caso" = 'directo directo' ]; then
                case "$s" in *"$junta"*) ;; *) mal "las dos listas se juntan con OR: $s" ;; esac
            fi
            case "$s" in *'"'* | *\\* | *'$'*) mal "$caso: comillas dobles, barras invertidas o «\$» en la condición: $s" ;; esac
        done
    done
)
if r=$(prueba_apagada 2>&1); then
    si "listas: la condición de apagado pide reparar cuando cambian y cabe en el fichero de entorno"
else
    no "$r"
fi

# 16. Las redes de la geolocalización: se rehacen cuando cambia la base de IP, y si no se pueden sacar o Nginx no las
#     admite no se da la base por mirada (la huella es lo que vigila el vigilante).
prueba_geo() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T/estado CVD_OPT=$T CVD_N=prueba CVD_USUARIO=vigila
    "$PY_PRUEBA" -I "$AQUI/pruebas_geo.py" --escribir "$T/pega.mmdb" > /dev/null || mal "geo: no se escribe la base de pega"
    nginx_probar_y_recargar() {
        echo x >> "$T/recargas"
        [ ! -e "$T/nginx-falla" ]
    }
    # runuser -u USUARIO -- orden: apunta el usuario y, con $T/cambia, cambia la base mientras se lee.
    runuser() {
        local r=0
        echo "$2" >> "$T/generado"
        shift 3
        "$@" | tr -d '\r' || r=$?
        if [ -e "$T/cambia" ]; then
            touch -d "2001-01-01 00:00:$(printf '%02d' "$(cat "$T/generado" | wc -l)")" "$T/pega.mmdb"
        fi
        return "$r"
    }
    estado() {
        E_MMDB=$T/pega.mmdb E_PAIS_ISO=${2:-ES} E_GEO_PYTHON=$PY_PRUEBA E_GEO_CONF=$T/geo.conf E_GEO_FIRMA=$1
        E_GEO_HUELLA=$T/huella
    }
    renovar() {
        rm -f "$T/recargas" "$T/generado"
        R=0
        cvd_geo_renovar > "$T/salida" 2>&1 || R=$?
    }
    guardada() { (estado_leer "cvd-$CVD_N" && printf '%s' "${E_GEO_FIRMA:-}"); }
    veces() { cat "$T/$1" 2>/dev/null | wc -l | tr -d ' '; }
    cuerpo() { grep -v '^#' "$T/geo.conf" | tr '\n' '/'; }
    hay() { grep -xF -- "$1" "$T/geo.conf" > /dev/null; }
    estado ''
    renovar
    [ "$R|$(veces generado)|$(veces recargas)" = '0|1|1' ] || mal "geo: la primera lista: $R|$(veces generado)|$(veces recargas)"
    [ "$(cat "$T/generado")" = vigila ] || mal "geo: la base se descodifica como el usuario del vigilante"
    for l in '127.0.0.0/8 0;' '::1/128 0;' '10.0.0.0/24 0;' '192.0.2.0/24 0;' '2001:db8::/32 0;'; do
        hay "$l" || mal "geo: falta «$l» en la lista"
    done
    if hay '11.0.0.0/8 0;'; then
        mal "geo: la lista lleva redes de otro país"
    fi
    f=$(cvd_geo_firma "$T/pega.mmdb")
    [ "$(cat "$T/huella")|$(guardada)" = "$f|$f" ] || mal "geo: la huella no es la de la base leída"
    rm "$T/huella"
    estado "$f"
    renovar
    [ "$R|$(veces generado)|$(veces recargas)" = '0|0|0' ] || mal "geo: con la misma base no hay que volver a leerla"
    [ "$(cat "$T/huella")" = "$f" ] || mal "geo: la huella se vuelve a escribir"
    touch -d '2000-02-02 02:02:02' "$T/pega.mmdb"
    estado "$(guardada)"
    renovar
    [ "$R|$(veces generado)|$(veces recargas)" = '0|1|0' ] || mal "geo: base nueva con las mismas redes: no se recarga"
    f=$(cvd_geo_firma "$T/pega.mmdb")
    [ "$(cat "$T/huella")|$(guardada)" = "$f|$f" ] || mal "geo: la huella tiene que ser la de la base nueva"
    touch -d '2000-03-03 03:03:03' "$T/pega.mmdb"
    estado "$(guardada)" FR
    renovar
    [ "$R|$(veces recargas)" = '0|1' ] && hay '11.0.0.0/8 0;' && ! hay '10.0.0.0/24 0;' ||
        mal "geo: otras redes se ponen en Nginx: $R"
    printf 'esto no es una base' > "$T/pega.mmdb"
    estado "$(guardada)"
    renovar
    [ "$R" = 1 ] || mal "geo: una base que no se lee no puede dar por buena la lista"
    [ "$(veces generado)" = 1 ] && grep -F 'no se han podido sacar las redes' "$T/salida" > /dev/null ||
        mal "geo: una base que no se lee se avisa como ilegible, sin repetir la lectura: $(veces generado)"
    [ "$(cuerpo)" = '127.0.0.0/8 0;/::1/128 0;/' ] || mal "geo: sin poder leer la base solo comparte la propia máquina"
    [ -z "$(cat "$T/huella")$(guardada)" ] || mal "geo: sin lista no se guarda la huella"
    "$PY_PRUEBA" -I "$AQUI/pruebas_geo.py" --escribir "$T/pega.mmdb" > /dev/null || mal "geo: no se escribe la base de pega"
    touch "$T/cambia"
    estado ''
    renovar
    [ "$R|$(veces generado)" = '1|3' ] && grep -F 'no para de cambiar' "$T/salida" > /dev/null ||
        mal "geo: una base que cambia mientras se lee: $R|$(veces generado)"
    rm "$T/cambia"
    estado ''
    renovar
    [ "$R" = 0 ] || mal "geo: con la base quieta vuelve a ir"
    touch -d '2000-04-04 04:04:04' "$T/pega.mmdb"
    antes="$(cuerpo)|$(cat "$T/huella")|$(guardada)"
    touch "$T/nginx-falla"
    estado "$(guardada)" FR
    renovar
    [ "$R" = 1 ] && grep -F 'se queda la anterior' "$T/salida" > /dev/null || mal "geo: Nginx rechaza la lista: $R"
    [ "$(cuerpo)|$(cat "$T/huella")|$(guardada)" = "$antes" ] || mal "geo: si Nginx la rechaza, todo queda como estaba"
)
if [ -z "$PY_PRUEBA" ]; then
    echo "--     sin Python 3.7: no se prueba la renovación de las redes"
elif r=$(prueba_geo 2>&1); then
    si "geo: las redes se renuevan al cambiar la base, y sin poder leerla o cargarla no se da por buena"
else
    no "$r"
fi

# 17. Con geolocalización, el cambio de la base de IP tiene que despertar a la reparación; sin ella, no se vigila más.
prueba_disparadores() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    for geo in $'# La base de IP: si cambia, hay que volver a sacar las redes.\nPathChanged=/usr/share/GeoIP/pais.mmdb' ''; do
        SUST=([N]=prueba [DOC]=/opt/optimizar/instalar/LEEME.md [BANDERA]="$(cvd_bandera prueba)")
        BLOQUE=([GEO_PATH]="$geo")
        ( rellenar "$PLANTILLAS/cvd-disparadores.path" "$T/x.path" ) > "$T/salida" 2>&1 ||
            mal "disparadores: la plantilla no se rellena: $(cat "$T/salida")"
        grep -x '\[Path\]' "$T/x.path" > /dev/null || mal "disparadores: sin sección [Path]"
        grep -xF 'PathExists=/run/cvd-vigilante-prueba/reparar' "$T/x.path" > /dev/null ||
            mal "disparadores: no se mira el aviso del vigilante"
        n=$(grep -c '^PathChanged=' "$T/x.path")
        if [ -n "$geo" ]; then
            [ "$n" = 1 ] && grep -xF 'PathChanged=/usr/share/GeoIP/pais.mmdb' "$T/x.path" > /dev/null ||
                mal "disparadores: con geolocalización no se mira la base de IP"
        else
            [ "$n" = 0 ] || mal "disparadores: sin geolocalización sobra PathChanged"
        fi
    done
    grep -F "PathChanged=%s' \"\$CVD_MMDB\"" "$AQUI/piezas/cvd.sh" > /dev/null &&
        grep -F 'BLOQUE=([GEO_PATH]="$geo_path")' "$AQUI/piezas/cvd.sh" > /dev/null ||
        mal "disparadores: cvd.sh no pasa la base de IP a la plantilla"
)
if r=$(prueba_disparadores 2>&1); then
    si "reparar: la unidad mira el aviso del vigilante y, con geolocalización, la base de IP"
else
    no "$r"
fi

# 18. Los grupos de fichas solo valen si cada ficha lleva en la dirección el número de su producto.
prueba_fichas() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_HOST=tienda.test CVD_PROTO=https CVD_PORTADA=/es/ CVD_BD=tienda CVD_P=ps_
    curl() {
        printf '%s\n' "$*" >> "$T/curl"
        [ ! -e "$T/curl-falla" ] || return 22
        cat "$T/pagina"
    }
    cvd_leer_tienda() {
        [ ! -e "$T/sql-falla" ] || return 1
        # La consulta de los enlaces sin número: cuántos productos se llaman así («liquidacion» es el único).
        case "$*" in
        *"COUNT(*)"*)
            case "$*" in *"'liquidacion'"*) echo 1 ;; *) echo 0 ;; esac
            return 0
            ;;
        esac
        cat "$T/filas"
    }
    printf '1\tcamiseta-azul\n2\tpantalon\n3\tzapatilla\n4\tcafé\n12\t12-en-1\n' > "$T/filas"
    pagina() {
        local h
        : > "$T/pagina"
        for h in "$@"; do printf '<a href="%s">x</a>\n' "$h" >> "$T/pagina"; done
    }
    mirar() { cvd_fichas_con_id http://127.0.0.1:8081; }
    buenas=(https://tienda.test/es/camisetas/1-camiseta-azul.html '/es/2-7-pantalon.html#/1-talla-s'
        //tienda.test/es/3-zapatilla-1234567890123.html /es/4-caf%C3%A9.html /es/12-12-en-1.html
        https://otra.test/blog/entrada.html ../relativa.html)
    pagina "${buenas[@]}"
    mirar || mal "grupos: fichas buenas rechazadas"
    for t in '-H Host: tienda.test' 'X-Forwarded-Proto: https' 'http://127.0.0.1:8081/es/'; do
        grep -F -- "$t" "$T/curl" > /dev/null || mal "grupos: la portada se pide sin «$t»"
    done
    CVD_NCUBOS=64
    cvd_mirar_cubos http://127.0.0.1:8081 > /dev/null
    [ "$CVD_NCUBOS" = 64 ] || mal "grupos: con fichas buenas hay grupos"
    # 18/12/2026: un enlace sin número que no es ningún producto apagaba los grupos en toda la tienda.
    pagina "${buenas[@]}" /es/blog/category/sample-category.html
    mirar || mal "grupos: un enlace que no es de ningún producto apaga los grupos"
    for mala in /es/ofertas/liquidacion.html /es/ofertas/liquidacion-2.html /es/o%27hara.html /es/1-pipas.html /es/100-pipas.html; do
        pagina "${buenas[@]}" "$mala"
        if mirar; then mal "grupos: $mala no lleva el número de su producto"; fi
    done
    CVD_NCUBOS=64
    cvd_mirar_cubos http://127.0.0.1:8081 > /dev/null
    [ "$CVD_NCUBOS" = 0 ] || mal "grupos: sin el número en la dirección no puede haber grupos"
    pagina
    if mirar; then mal "grupos: una portada sin fichas no demuestra nada"; fi
    pagina https://otra.test/blog/entrada.html
    if mirar; then mal "grupos: las direcciones de otra web no cuentan"; fi
    pagina "${buenas[@]}"
    touch "$T/sql-falla"
    if mirar; then mal "grupos: sin base de datos no se pueden dar por buenas"; fi
    rm "$T/sql-falla"
    touch "$T/curl-falla"
    if mirar; then mal "grupos: sin portada no se pueden dar por buenas"; fi
)
if r=$(prueba_fichas 2>&1); then
    si "grupos: solo si todas las fichas de la portada llevan el número de su producto"
else
    no "$r"
fi

# 19. Lo que se pide al origen y al borde al instalar, y qué origen se acepta.
prueba_origen() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_HOST=tienda.test CVD_PROTO=https CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082 CVD_PORTADA=/es/
    curl() { printf '%s\n' "$*" > "$T/curl"; }
    lleva() { grep -F -- "$1" "$T/curl" > /dev/null; }
    cvd_codigo_origen /x > /dev/null
    for t in '-H Host: tienda.test' 'X-Real-IP: 127.0.0.1' '--max-time 60' 'http://127.0.0.1:8081/x'; do
        lleva "$t" || mal "origen: la petición al origen va sin «$t»"
    done
    cvd_portada > /dev/null
    lleva 'X-Real-IP: 127.0.0.1' && ! lleva Cookie || mal "borde: la portada sin cookies y con X-Real-IP: $(cat "$T/curl")"
    cvd_portada 'a=1' 192.0.2.1 > /dev/null
    lleva 'Cookie: a=1' && lleva 'X-Real-IP: 192.0.2.1' || mal "borde: la cookie y la dirección pedidas: $(cat "$T/curl")"
    cvd_codigo_origen() {
        local r=${1:-${CVD_PORTADA:-/}}
        awk -v r="$r" '$1 == r { printf "%s", $2 }' "$T/codigos"
    }
    cvd_conf() { cat "$T/conf-$1" 2>/dev/null || true; }
    falta() { echo "falta $*" >> "$T/salida"; }
    bien() { echo "bien $*" >> "$T/salida"; }
    # PORTADA, SIN_IDIOMA, código de la portada, código de «/», lo que tiene que decir.
    origen() {
        CVD_PORTADA=$1 CVD_SIN_IDIOMA=$2 CVD_COD_ORIGEN=''
        printf '%s %s\n' "$1" "$3" > "$T/codigos"
        [ "$1" = / ] || printf '/ %s\n' "$4" >> "$T/codigos"
        : > "$T/salida"
        cvd_origen_existente
        grep -F -- "$5" "$T/salida" > /dev/null || mal "origen: $1 $2 $3 $4 tenía que decir «$5»"
    }
    echo 1 > "$T/conf-PS_SHOP_ENABLE"
    origen / compartido 200 - 'bien '
    origen /es/ compartido 200 302 'bien '
    [ "$CVD_PORTADA" = /es/ ] || mal "origen: si / redirige, la portada sigue siendo /es/"
    origen /es/ directo 200 200 'varios idiomas'
    origen /es/ compartido 200 200 'bien '
    origen /es/ compartido 404 200 'bien '
    [ "$CVD_PORTADA|$CVD_COD_ORIGEN" = '/|200' ] || mal "origen: la portada buena es /: $CVD_PORTADA|$CVD_COD_ORIGEN"
    origen /es/ compartido 404 302 'HTTP 404'
    origen / compartido 301 - 'HTTP 301'
    origen / compartido 503 - 'no da la portada'
    echo 0 > "$T/conf-PS_SHOP_ENABLE"
    origen / compartido 503 - 'está en mantenimiento'
    for caso in '0||0' '0|192.0.2.5|0' '0|127.0.0.1|1' '0|192.0.2.5, 127.0.0.1|1' '0|127.0.0.10|0' '1||1'; do
        IFS='|' read -r abierta ips esperado <<< "$caso"
        echo "$abierta" > "$T/conf-PS_SHOP_ENABLE"
        echo "$ips" > "$T/conf-PS_MAINTENANCE_IP"
        r=0
        cvd_mantenimiento_cerrado || r=1
        [ "$r" = "$esperado" ] || mal "mantenimiento: tienda abierta «$abierta», permitidas «$ips»: $r"
    done
    cvd_codigo_origen() { printf '%s' "$COD_O"; }
    cvd_portada() { [ -z "$COD_B" ] || printf 'HTTP/1.1 %s OK\n' "$COD_B"; }
    cvd_deshacer() {
        echo "deshecho $*" >> "$T/salida"
        exit 7
    }
    for caso in '200|200|bien ' '302|302|bien ' '503|503|deshecho ' '200|302|deshecho ' '||deshecho '; do
        IFS='|' read -r COD_O COD_B esperado <<< "$caso"
        : > "$T/salida"
        ( cvd_borde_como_origen ) || true
        grep -F -- "$esperado" "$T/salida" > /dev/null || mal "borde: origen «$COD_O», borde «$COD_B»: tenía que ser $esperado"
    done
)
if r=$(prueba_origen 2>&1); then
    si "origen y borde: lo que se les pide, qué origen vale, el mantenimiento y la portada con la caché apagada"
else
    no "$r"
fi

# 20. Al reinstalar, el vigilante anterior se para antes de tocar Nginx, y al arrancar el nuevo se espera a verlo: con
#     una versión nueva o diciendo que está en pausa.
prueba_vigilante() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_CONTROL=127.0.0.1:8083
    sleep() { :; }
    curl() {
        [ ! -e "$T/curl-falla" ] || return 7
        printf '%s' "$(< "$T/estado.json")"
    }
    json() { printf '{"version":"%s","guardada":"","latido_ms":1,"pausa":"%s"}' "$1" "$2"; }
    # versión y pausa de antes, versión y pausa de ahora, «código|en pausa» esperado
    esperar() {
        json "$3" "$4" > "$T/estado.json"
        local r=0
        cvd_vigilante_esperar "$(json "$1" "$2")" || r=$?
        [ "$r|$CVD_EN_PAUSA" = "$5" ] || mal "vigilante: de «$1» «$2» a «$3» «$4»: $r|$CVD_EN_PAUSA"
    }
    esperar '' '' v1.1 '' '0|0'
    esperar v1.1 '' v1.1 '' '1|0'
    esperar '' k1 '' k2 '0|1'
    esperar '' k1 '' k1 '1|0'
    touch "$T/curl-falla"
    esperar '' '' v2.1 '' '1|0'
    rm "$T/curl-falla"
    systemctl() {
        case "$1" in
        stop) echo "$2" >> "$T/parados" ;;
        is-active) [ -e "$T/sigue" ] ;;
        *) return 1 ;;
        esac
    }
    cvd_vigilante_parar prueba || mal "vigilante: parado y da error"
    grep -xF cvd-vigilante-prueba.service "$T/parados" > /dev/null || mal "vigilante: no se para su servicio"
    touch "$T/sigue"
    if cvd_vigilante_parar prueba; then mal "vigilante: si sigue en marcha no se puede seguir"; fi
    awk '/^cvd_instalar\(\)/ { d = 1 }
        d && /cvd_vigilante_parar "\$n"/ && !p { p = NR }
        d && /nginx_probar_y_recargar/ && !n { n = NR }
        d && /^}/ { exit }
        END { exit !(p && n && p < n) }' "$AQUI/piezas/cvd.sh" ||
        mal "vigilante: al reinstalar hay que parar el anterior antes de tocar Nginx"
)
if r=$(prueba_vigilante 2>&1); then
    si "vigilante: se para antes de reinstalar y se espera a ver el nuevo, también en pausa"
else
    no "$r"
fi

# 21. Al deshacer o quitar, la marca sale de todos los pools que la nombren antes de que su fichero se pueda borrar.
prueba_marca_fuera() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T/estado
    sleep() { :; }
    systemctl() {
        case "$1" in
        is-active) [ -e "$T/activo-${*: -1}" ] ;;
        reload)
            echo "$2" >> "$T/recargados"
            [ ! -e "$T/recarga-falla" ]
            ;;
        *) return 1 ;;
        esac
    }
    M=/opt/optimizar/cvd/marca-prueba.php
    mkdir "$T/pool.d"
    pool() { printf '[%s]\nuser = www-data\n' "$1" > "$T/pool.d/$1.conf"; }
    fuera() { # servicio: deja «código|recargados»
        rm -f "$T/recargados"
        local r=0
        cvd_marca_fuera prueba "$T/pool.d/tienda.conf" true "$1" "$M" > "$T/salida" 2>&1 || r=$?
        echo "$r|$(cat "$T/recargados" 2>/dev/null | tr '\n' ' ')"
    }
    touch "$T/activo-php8.3-fpm"
    pool tienda
    cvd_pool_poner "$T/pool.d/tienda.conf" prueba "$M" || mal "marca: no se pone en el pool"
    r=$(fuera php8.3-fpm)
    [ "$r" = '0|php8.3-fpm ' ] && ! grep -F "$M" "$T/pool.d/tienda.conf" > /dev/null || mal "marca: no se quita: $r"
    rm "$T/pool.d/tienda.conf"
    pool otro
    cvd_pool_poner "$T/pool.d/otro.conf" prueba "$M" || mal "marca: no se pone en el pool"
    r=$(fuera php8.3-fpm)
    [ "${r%%|*}" = 0 ] && ! grep -F "$M" "$T/pool.d/otro.conf" > /dev/null ||
        mal "marca: en otro pool de la carpeta tampoco puede quedar: $r"
    echo "php_admin_value[auto_prepend_file] = $M" >> "$T/pool.d/otro.conf"
    r=$(fuera php8.3-fpm)
    [ "${r%%|*}" = 1 ] || mal "marca: si un pool la sigue nombrando no se puede dar por quitada: $r"
    pool otro
    pool tienda
    cvd_pool_poner "$T/pool.d/tienda.conf" prueba "$M" || mal "marca: no se pone en el pool"
    rm "$T/activo-php8.3-fpm"
    r=$(fuera php8.3-fpm)
    [ "$r" = '0|' ] || mal "marca: un PHP-FPM parado no se recarga: $r"
    touch "$T/activo-php8.3-fpm" "$T/recarga-falla"
    r=$(fuera php8.3-fpm)
    [ "${r%%|*}" = 1 ] || mal "marca: si PHP-FPM no recarga, la sigue teniendo cargada: $r"
    rm "$T/recarga-falla"
    r=$(fuera '')
    [ "${r%%|*}" = 1 ] || mal "marca: sin saber el servicio no se puede asegurar: $r"
    if cvd_marca_fuera prueba "$T/pool.d/tienda.conf" true php8.3-fpm '' > /dev/null 2>&1; then
        mal "marca: sin saber el fichero de la marca no se puede asegurar"
    fi
    touch "$T/activo-optimizar-php-fpm"
    r=$(fuera php8.3-fpm)
    [ "$r" = '0|optimizar-php-fpm ' ] || mal "marca: con el PHP compilado se recarga el suyo: $r"
)
if r=$(prueba_marca_fuera 2>&1); then
    si "marca: sale de todos los pools y PHP-FPM la suelta antes de poder borrar su fichero"
else
    no "$r"
fi

# 21c. La revisión periódica (22/12/2026). Al actualizarse, un panel rehízo los pools de PHP-FPM y se llevó la marca: la
#      portada seguía saliendo de la copia y las fichas no se guardaban, sin ningún aviso en cuatro días. Con una tienda y
#      un PHP-FPM de pega (la tienda lleva la marca si estaba en su pool la última vez que se recargó): la repone, también
#      si el panel ha cambiado la versión de PHP; no toca nada si la tienda no contesta; si con ella la tienda falla, la
#      quita y no insiste; no tapa el auto_prepend_file de otro; y si algo la quita sin parar, deja de recargar PHP-FPM.
revisar_tienda() {
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T/estado ETC_DIR=$T/etc PHP_ETC=$T/php PHP_SBIN=$T/sbin CVD_OPT=$T/opt
    M=$T/opt/marca-prueba.php
    P1=$T/php/8.1/fpm/pool.d/tienda.test.conf P3=$T/php/8.3/fpm/pool.d/tienda.test.conf
    mkdir -p "$ESTADO_DIR" "$ETC_DIR" "$T/opt" "$T/web" "$T/sbin" "$(dirname "$P1")" "$(dirname "$P3")"
    : > "$M"
    for v in 8.1 8.3; do
        printf '#!/bin/sh\nexit 0\n' > "$T/sbin/php-fpm$v"
        chmod 755 "$T/sbin/php-fpm$v"
    done
    sleep() { :; }
    flock() { :; }
    systemctl() {
        case "$1" in
        is-active) [ "${*: -1}" != optimizar-php-fpm ] ;;
        reload)
            echo "$2" >> "$T/recargados"
            rm -f "$T/cargada"
            ! grep -qsF "php_admin_value[auto_prepend_file] = $M" "$(cat "$T/en-uso")" || : > "$T/cargada"
            ;;
        esac
    }
    curl() { # la tienda: contesta $T/codigo o, con la marca cargada, $T/con-marca; «/» puede mandar a otra parte
        local url=${*: -1} cod
        cod=$(cat "$T/codigo")
        if [ -s "$T/manda" ] && [ "$url" = http://127.0.0.1:8080/ ]; then
            printf 'HTTP/1.1 302 Found\r\nLocation: %s\r\n\r\n' "$(cat "$T/manda")"
            return 0
        fi
        [ ! -e "$T/cargada" ] || cod=$(cat "$T/con-marca")
        printf 'HTTP/1.1 %s X\r\nServer: Apache\r\n' "$cod"
        if [ -e "$T/cargada" ] && [ "$cod" = 200 ]; then printf 'X-Cvd-Pagina: publica\r\n'; fi
        printf '\r\n'
    }
    OPT=([nombre]=prueba)
    # Como la deja el instalador y como la deja el panel después de rehacer el pool.
    de_cero() {
        rm -f "$ESTADO_DIR"/* "$T/recargados" "$T/cargada" "$T/manda" "$P1" "$P3" "$T/registro"
        echo 200 > "$T/codigo"
        echo 200 > "$T/con-marca"
        printf '%s' "$P1" > "$T/en-uso"
        printf '[tienda.test]\nuser = web\n' > "$P1"
        printf '%s\n' "E_HOST=tienda.test" "E_ORIGEN=127.0.0.1:8080" "E_ORIGEN_CREADO=0" "E_ORIGEN_MARCA=''" "E_MARCA_MODO=pool" \
            "E_MARCA_PHP=$M" "E_POOL=$P1" "E_PHP_SERVICIO=php8.1-fpm" "E_RAIZ=$T/web" "E_LOG=$T/registro" \
            "E_INSTALADA=hoy" > "$ESTADO_DIR/cvd-prueba.estado"
    }
    revisar() { # deja en $r «código|servicios recargados»
        local c=0
        rm -f "$T/recargados"
        (cvd_revisar) > "$T/salida" 2>&1 || c=$?
        r="$c|$(cat "$T/recargados" 2>/dev/null | tr '\n' ' ')"
    }
    con_marca() { grep -cF "php_admin_value[auto_prepend_file] = $M" "$1"; }
}
prueba_revisar() (
    revisar_tienda
    de_cero
    cvd_pool_poner "$P1" prueba "$M" || mal "no se pone en el pool"
    : > "$T/cargada"
    revisar
    [ "$r" = '0|' ] && [ ! -s "$T/salida" ] || mal "revisar: con la marca cargada tiene que callar y no recargar: $r"

    de_cero
    revisar
    [ "$r" = '0|php8.1-fpm ' ] && [ "$(con_marca "$P1")" = 1 ] || mal "revisar: el panel quita la marca y no vuelve: $r"
    grep -qE ' bien$' "$ESTADO_DIR/cvd-prueba.marca" || mal "revisar: no apunta la reposición"
    revisar
    [ "$r" = '0|' ] || mal "revisar: repuesta, vuelve a recargar: $r"

    # El pool la lleva y PHP-FPM no la ha leído (una copia restaurada sin recargar).
    de_cero
    cvd_pool_poner "$P1" prueba "$M"
    revisar
    [ "$r" = '0|php8.1-fpm ' ] && [ "$(con_marca "$P1")" = 1 ] || mal "revisar: en el pool y sin cargar, no recarga: $r"

    # El panel pasa la tienda a otra versión de PHP: borra el pool de la de antes.
    de_cero
    mv "$P1" "$P3"
    printf '%s' "$P3" > "$T/en-uso"
    revisar
    [ "$r" = '0|php8.3-fpm ' ] && [ "$(con_marca "$P3")" = 1 ] || mal "revisar: con otra versión de PHP no sigue a la tienda: $r"
    (estado_leer cvd-prueba && [ "$E_POOL|$E_PHP_SERVICIO|$E_FPM_BIN|$E_PHP_V" = "$P3|php8.3-fpm|$T/sbin/php-fpm8.3|8.3" ]) ||
        mal "revisar: no apunta el pool nuevo, y «quitar» no sabría de dónde sacarla"

    # «/» manda a la portada del idioma, o a otra web.
    de_cero
    echo https://tienda.test/es/ > "$T/manda"
    revisar
    [ "$r" = '0|php8.1-fpm ' ] || mal "revisar: no sigue la redirección al idioma: $r"
    de_cero
    echo https://tienda.test.otra.test/es/ > "$T/manda"
    revisar
    [ "$r" = '0|' ] || mal "revisar: con una redirección a otra web no se sabe nada y recarga: $r"
)
prueba_revisar_limites() (
    revisar_tienda
    de_cero
    echo 503 > "$T/codigo"
    revisar
    [ "$r" = '0|' ] && [ "$(con_marca "$P1")" = 0 ] || mal "revisar: con la tienda sin contestar toca PHP-FPM: $r"

    de_cero
    echo 500 > "$T/con-marca"
    revisar
    [ "$r" = '1|php8.1-fpm php8.1-fpm ' ] && [ "$(con_marca "$P1")" = 0 ] && [ ! -e "$T/cargada" ] ||
        mal "revisar: con la marca la tienda falla y no se quita: $r"
    revisar
    [ "$r" = '1|' ] || mal "revisar: tras fallar insiste y vuelve a recargar PHP-FPM: $r"

    de_cero
    echo 'php_admin_value[auto_prepend_file] = /otro/muro.php' >> "$P1"
    revisar
    [ "$r" = '1|' ] && [ "$(con_marca "$P1")" = 0 ] || mal "revisar: tapa el auto_prepend_file de otro: $r"

    de_cero
    for i in 1 2 3 4 5 6; do echo "$(date +%s) bien"; done > "$ESTADO_DIR/cvd-prueba.marca"
    revisar
    [ "$r" = '1|' ] || mal "revisar: algo la quita sin parar y sigue recargando PHP-FPM: $r"
    for i in 1 2 3 4 5 6; do echo "$(($(date +%s) - 30000)) mal"; done > "$ESTADO_DIR/cvd-prueba.marca"
    revisar
    [ "$r" = '0|php8.1-fpm ' ] || mal "revisar: lo de hace más de 6 horas no cuenta: $r"

    # El panel a medio rehacer los pools: PHP-FPM no acepta su configuración. No se toca nada y la próxima vez se repone.
    de_cero
    printf '#!/bin/sh\necho "syntax error" >&2\nexit 78\n' > "$T/sbin/php-fpm8.1"
    revisar
    [ "$r" = '1|' ] && [ "$(con_marca "$P1")" = 0 ] || mal "revisar: toca el pool con PHP-FPM sin aceptar su configuración: $r"
    printf '#!/bin/sh\nexit 0\n' > "$T/sbin/php-fpm8.1"
    revisar
    [ "$r" = '0|php8.1-fpm ' ] && [ "$(con_marca "$P1")" = 1 ] ||
        mal "revisar: cuando PHP-FPM vuelve a aceptar su configuración no repone la marca: $r"

    # Las copias de la última hora: la portada aparte; lo viejo y lo que no es un 200 no cuenta.
    de_cero
    cvd_pool_poner "$P1" prueba "$M"
    : > "$T/cargada"
    ahora=$(date +%s)
    {
        echo "$((ahora - 9000)).123 200 d gzip HIT /5-vieja"
        echo "$ahora.123 200 d gzip HIT /"
        echo "$ahora.123 200 m  HIT /es/?page=2"
        echo "$ahora.123 200 d gzip MISS /es/"
        echo "$ahora.123 200 d gzip STALE /12-categoria"
        echo "$ahora.123 200 d gzip EXPIRED /marcas/ficha"
        echo "$ahora.123 404 d gzip MISS /no-existe"
    } > "$T/registro"
    [ "$(cvd_copias_hora "$T/registro")" = '2 3 1 2' ] || mal "copias de la última hora: $(cvd_copias_hora "$T/registro")"
    revisar
    [ "$r" = '0|' ] || mal "revisar: con pocas visitas avisa: $r"
    for ((i = 0; i < 120; i++)); do echo "$ahora.123 200 d gzip MISS /marcas/ficha-$i"; done >> "$T/registro"
    revisar
    [ "$r" = '1|' ] && grep -F '1 de 122' "$T/salida" > /dev/null || mal "revisar: 1 copia de 122 páginas y no avisa: $r"
)
if r=$(prueba_revisar 2>&1); then
    si "revisar: la marca que se lleva un panel vuelve sola, también si cambia la versión de PHP"
else
    no "$r"
fi
if r=$(prueba_revisar_limites 2>&1); then
    si "revisar: si la tienda falla con la marca la quita y no insiste, no tapa otro auto_prepend_file y avisa si no hay copias"
else
    no "$r"
fi
# La instalación retira la marca porque la tienda falla con ella (dos sitios: al ponerla en el pool y al probar una visita con
# cookie): queda apuntado, y la revisión de cada 5 minutos ni la repone ni falla sin parar.
prueba_marca_retirada() (
    revisar_tienda
    MODO() { sed -n 's/^E_MARCA_MODO=//p' "$ESTADO_DIR/cvd-prueba.estado"; }
    cvd_codigo_origen() { curl http://127.0.0.1:8080/es/ | sed -n 's#^HTTP/[0-9.]* \([0-9]*\).*#\1#p'; }
    cvd_deshacer() { echo "DESHACE $*"; exit 7; }
    PHP_POOL=$P1 PHP_FPM_BIN=$T/sbin/php-fpm8.1 PHP_SERVICIO=php8.1-fpm CVD_MARCA_EN='' CVD_MARCA_MODO=pool CVD_MARCA=1
    instala() { # orden: la ejecuta y deja en $r «código|MARCA_MODO apuntado»
        local c=0
        ( "$@"; echo "marca=$CVD_MARCA" ) > "$T/salida" 2>&1 || c=$?
        r="$c|$(MODO)"
    }
    # Con la tienda bien, la marca se queda y sigue apuntada: la revisión la repone si un panel la quita.
    de_cero
    instala cvd_marca_en_pool prueba "$M"
    [ "$r" = '0|pool' ] && [ "$(con_marca "$P1")" = 1 ] && grep -qx marca=1 "$T/salida" || mal "marca: con la tienda bien no se queda: $r"

    # Con ella la tienda da un 500.
    de_cero
    echo 500 > "$T/con-marca"
    instala cvd_marca_en_pool prueba "$M"
    [ "$r" = '0|no' ] && [ "$(con_marca "$P1")" = 0 ] && grep -qx marca=0 "$T/salida" || mal "marca: la tienda falla con ella en el pool: $r"
    revisar
    [ "$r" = '0|' ] && [ "$(con_marca "$P1")" = 0 ] && [ ! -s "$T/salida" ] || mal "revisar: repone la marca que retiró la instalación: $r"

    # El fallo sale después, con una visita que ya trae cookie.
    de_cero
    cvd_pool_poner "$P1" prueba "$M"
    echo 500 > "$T/con-marca"
    instala cvd_marca_retirar prueba "$M" 500
    [ "$r" = '0|no' ] && [ "$(con_marca "$P1")" = 0 ] || mal "marca: no se retira del pool: $r"
    revisar
    [ "$r" = '0|' ] && [ "$(con_marca "$P1")" = 0 ] || mal "revisar: repone la marca retirada tras la visita con cookie: $r"

    # Si no se puede quitar del pool, se deshace la instalación y sigue apuntada: «quitar» tiene que saber dónde está.
    de_cero
    cvd_pool_poner "$P1" prueba "$M"
    ( cvd_marca_fuera() { return 1; }; instala cvd_marca_retirar prueba "$M" 500; echo "$r" > "$T/r" )
    [ "$(cat "$T/r")" = '7|pool' ] || mal "marca: no se ha podido quitar y no se deshace: $(cat "$T/r")"

    # Con la marca en el servidor de visitas directas (--marca=origen) sale de él, y la revisión no falla cada 5 minutos.
    CVD_MARCA_MODO=origen
    for caso in 0 1; do
        de_cero
        estado_poner cvd-prueba MARCA_MODO origen
        ( cvd_origenes() { echo "origen sin marca: «$1»"; }
          nginx_probar_y_recargar() { return "$caso"; }
          instala cvd_marca_retirar prueba "$M" ''
          echo "$r" > "$T/r" )
        grep -qx 'origen sin marca: «»' "$T/salida" || mal "marca: no se rehace el servidor de visitas directas"
        toca='0|no'
        [ "$caso" = 0 ] || toca='7|origen'
        [ "$(cat "$T/r")" = "$toca" ] || mal "marca en el origen, con Nginx contestando $caso: $(cat "$T/r")"
        [ "$caso" = 0 ] || break
        revisar
        [ "$r" = '0|' ] || mal "revisar: falla por la marca que se retiró del origen: $r"
    done
)
if r=$(prueba_marca_retirada 2>&1); then
    si "marca: si la instalación la retira porque la tienda falla con ella, la revisión de cada 5 minutos no la vuelve a poner"
else
    no "$r"
fi

# HTTP/2 se enciende de una forma hasta Nginx 1.25.0 y de otra desde el 1.25.1; con la que no toca, Nginx no arranca.
prueba_http2_como() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    for caso in '1.9.15 listen' '1.18.0 listen' '1.22.1 listen' '1.24.0 listen' '1.25.0 listen' '1.25.1 on' '1.25.10 on' '1.30.9 on' '1.31.11 on'; do
        for de in variable orden; do
            NGINX_V=''
            nginx() { echo "nginx version: nginx/${caso% *} (Ubuntu)" >&2; }
            if [ "$de" = variable ]; then
                NGINX_V=${caso% *}
                nginx() { echo "nginx version: nginx/0.0.1" >&2; }
            fi
            r=$(cvd_http2_como)
            case "${caso#* }:$r" in
            'on:«http2 on;»' | "listen:«http2» en sus líneas «listen … ssl»: «listen 443 ssl http2;» (en Nginx ${caso% *} no existe «http2 on;»)") ;;
            *) mal "HTTP/2 con Nginx ${caso% *} ($de): $r" ;;
            esac
        done
    done
    curl() { if [ "$1" = -V ]; then echo 'Features: HTTP2 HTTPS-proxy'; else printf '%s' "$habla"; fi; }
    aviso() { echo "AVISO $*"; }
    for caso in '1.24.0|1.1|pon «http2» en sus líneas' '1.31.11|1.1|pon «http2 on;»' '1.24.0|2|' '1.31.11|2|'; do
        IFS='|' read -r NGINX_V habla toca <<< "$caso"
        cvd_mirar_http2 tienda.test > "$T/salida"
        if [ -n "$toca" ]; then
            grep -F "$toca" "$T/salida" > /dev/null || mal "Nginx $NGINX_V sin HTTP/2: no dice cómo se enciende: $(cat "$T/salida")"
        else
            [ ! -s "$T/salida" ] || mal "avisa con HTTP/2 encendido: $(cat "$T/salida")"
        fi
    done
    grep -F '    - $(cvd_http2_como)"' <(awk '/^cvd_instalar\(\)/ { d = 1 } d' "$AQUI/piezas/cvd.sh") > /dev/null || mal "las instrucciones del final no lo dicen"
    # Los manuales que mandan poner «http2 on;» dan también la otra forma.
    for f in "$AQUI/LEEME.md" "$AQUI/../README.md" "$AQUI/../README.es.md"; do
        [ -f "$f" ] && grep -F 'http2 on;' "$f" > /dev/null || continue
        grep -F 'listen 443 ssl http2;' "$f" > /dev/null || mal "$(basename "$f") manda «http2 on;» sin decir qué poner antes de Nginx 1.25.1"
    done
)
if r=$(prueba_http2_como 2>&1); then
    si "HTTP/2: se dice la forma que admite el Nginx que hay, también en los manuales"
else
    no "$r"
fi

enchufes=''
grep -F 'cvd_marca_retirar "$n" "$marca" "$cod_http"' "$AQUI/piezas/cvd.sh" > /dev/null || enchufes+=' instalar no retira la marca con la que falla la tienda;'
grep -F 'optimizar.sh revisar cvd --nombre=@N@' "$PLANTILLAS/cvd-revisar.service" > /dev/null || enchufes+=' la unidad no lanza «revisar»;'
grep -E '^    cvd_revisar$' "$AQUI/optimizar.sh" > /dev/null || enchufes+=' optimizar.sh no conoce «revisar»;'
grep -F 'if cvd_revisar_poner "$n"; then' "$AQUI/piezas/cvd.sh" > /dev/null || enchufes+=' instalar no pone el temporizador;'
grep -F 'local -a unidades=("cvd-revisar-$n.timer" "cvd-revisar-$n.service"' "$AQUI/piezas/cvd.sh" > /dev/null &&
    grep -F 'cvd_reponer "$CVD_UNIDADES/cvd-revisar-$n.timer"' "$AQUI/piezas/cvd.sh" > /dev/null || enchufes+=' quitar no quita el temporizador;'
if [ -n "$enchufes" ]; then no "revisar: piezas sin enchufar:$enchufes"; else si "revisar: enchufada a optimizar.sh, a instalar y a quitar"; fi

# 21a. Las listas del núcleo crecen con el instalador y «reparar» las lleva a una tienda ya instalada (22/12/2026: una
# tienda real seguía con las del día en que se instaló y dos módulos nuevos tiraban toda la caché 2.300 veces al día).
prueba_listas_al_dia() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_N=prueba CVD_C=cvd_prueba CVD_BD=mi_tienda CVD_P=ps_ CVD_NCUBOS=64 CVD_EXCLUIR=mi_registro
    CVD_CONFIG_IGNORAR='' CVD_IGNORAR_COLUMNAS=''
    columnas=$'ps_configuration\t0\tid:int name:varchar value:text\nps_ybc_blog_post\t0\tid:int click_number:int title:varchar'
    # MariaDB de mentira: contesta lo que hay instalado y apunta, en orden, todo lo que se le manda escribir.
    sql() {
        local o l tab
        if [ $# = 0 ]; then
            o=$(cat)
            if [ -e "$T/falla" ] && [[ "$o" == *"$(cat "$T/falla")"* ]]; then return 1; fi
            printf '%s\n' "$o" >> "$T/escrito"
            return 0
        fi
        o="$*"
        if [ -e "$T/falla" ] && [[ "$o" == *"$(cat "$T/falla")"* ]]; then return 1; fi
        case "$o" in
        *"CONCAT('DROP TRIGGER"*) cat "$T/sobran" ;;
        *'GROUP_CONCAT(CONCAT(c.COLUMN_NAME'*)
            # Solo las tablas por las que se pregunta.
            while IFS= read -r l; do
                tab=${l%%$'\t'*}
                [[ "$o" != *"'$tab'"* ]] || printf '%s\n' "$l"
            done <<< "$columnas"
            ;;
        *"COLUMN_NAME IN ('comercial', 'traducciones')"*) echo "$contadores" ;;
        *'CONCAT(TRIGGER_NAME'*) cat "$T/puestos" ;;
        *'SELECT tabla FROM'*) cat "$T/excluidas" ;;
        *) echo "consulta que no se esperaba: $o" >> "$T/escrito" ;;
        esac
    }
    cvd_definidor() { echo definidor >> "$T/escrito"; }
    cvd_bd() { echo 'todo rehecho' >> "$T/escrito"; }
    # instalada: la tienda tal como la deja la versión actual del instalador.
    instalada() {
        { cvd_excluidas; echo mi_registro; } | sed 's/^/ps_/' > "$T/excluidas"
        cvd_sql_disparadores <<< "$columnas" | sed -E 's/^.* TRIGGER `mi_tienda`\.`([^`]+)` .* FOR EACH ROW (.*);;$/\1 \2/' > "$T/puestos"
        : > "$T/sobran"
        : > "$T/escrito"
        rm -f "$T/falla"
    }
    listos=0 calendario=0 contadores=1
    instalada
    [ "$(wc -l < "$T/puestos")" = 6 ] || mal "la prueba no genera los seis disparadores de las dos tablas"
    cvd_listas_al_dia > "$T/salida" || mal "falla con todo al día"
    if [ -s "$T/escrito" ] || [ -s "$T/salida" ]; then mal "con todo al día escribe: $(head -c 300 "$T/escrito" "$T/salida")"; fi

    # Una instalación anterior a los contadores comercial y de traducciones, con columnas que no renuevan en esas tablas: sus
    # disparadores se cambian sin nombrar lo que su base de datos no tiene. Con las columnas, sí lo nombran.
    ( CVD_IGNORAR_COLUMNAS=product.date_upd,product_lang.meta_keywords
      columnas=$'ps_product\t0\tid_product:int price:decimal date_upd:datetime\nps_product_lang\t0\tid_product:int id_lang:int name:varchar meta_keywords:varchar'
      for contadores in 0 1; do
          instalada
          : > "$T/puestos"
          cvd_listas_al_dia > "$T/salida" || mal "contadores=$contadores: falla"
          [ "$(grep -c 'CREATE OR REPLACE' "$T/escrito")" = 6 ] || mal "contadores=$contadores: no pone los seis disparadores: $(head -c 400 "$T/escrito")"
          n=$(grep -cE 'comercial|traducciones|idioma' "$T/escrito" || true)
          [ "$contadores:$n" = 0:0 ] || [ "$contadores:$n" = 1:4 ] || mal "contadores=$contadores: $n disparadores nombran los contadores nuevos"
          [ "$(grep -cF 'SET v = v + 1' "$T/escrito")" = 6 ] || mal "contadores=$contadores: algún disparador no sube la versión"
      done ) || exit 1

    # Una tabla que estrena el núcleo.
    instalada
    sed -i '/^ps_datalayer_meta_view$/d' "$T/excluidas"
    echo 'DROP TRIGGER IF EXISTS `mi_tienda`.`cvd_ps_datalayer_meta_view_i`;' > "$T/sobran"
    cvd_listas_al_dia > "$T/salida" || mal "falla con una tabla nueva"
    grep -F "INSERT IGNORE INTO \`cvd_prueba\`.excluidas VALUES ('ps_datalayer_meta_view');" "$T/escrito" > /dev/null || mal "la tabla nueva no entra en la lista"
    [ "$(grep -c '^INSERT' "$T/escrito")" = 1 ] || mal "vuelve a meter tablas que ya estaban"
    grep '^DELETE FROM `cvd_prueba`.columnas ' "$T/escrito" > /dev/null || mal "la tabla nueva sigue en la huella de columnas"
    [ "$(grep -nE '^(INSERT|DROP)' "$T/escrito" | sed 's/^[0-9]*:\([A-Z]*\).*/\1/' | tr '\n' ' ')" = 'INSERT DROP ' ] ||
        mal "quita el disparador antes de que la tabla esté en la lista: el vigilante apagaría la caché"
    grep '^SET SESSION lock_wait_timeout=5;' "$T/escrito" > /dev/null || mal "espera sin tope a que la tabla quede libre"
    if grep -E 'CREATE OR REPLACE|definidor|SET v = v|todo rehecho' "$T/escrito" > /dev/null; then mal "rehace disparadores o vacía la caché sin hacer falta"; fi
    grep -F '1 nombres de tabla más' "$T/salida" > /dev/null || mal "no dice lo que ha hecho: $(cat "$T/salida")"

    # Un disparador que se quedó puesto en una tabla ya excluida (la vez anterior estaba ocupada).
    instalada
    echo 'DROP TRIGGER IF EXISTS `mi_tienda`.`cvd_ps_datalayer_meta_view_i`;' > "$T/sobran"
    cvd_listas_al_dia > /dev/null || mal "falla con un disparador de sobra"
    grep '^DROP TRIGGER' "$T/escrito" > /dev/null || mal "no quita el disparador que quedó de la vez anterior"

    # Claves de configuración nuevas: cambian los tres disparadores de esa tabla y nada más.
    instalada
    sed -i 's/|^(RRSSFEED_[^$]*[$]//' "$T/puestos"
    cvd_listas_al_dia > "$T/salida" || mal "falla con claves nuevas"
    [ "$(grep -c '^CREATE OR REPLACE' "$T/escrito")" = 3 ] || mal "claves nuevas: cambia $(grep -c '^CREATE OR REPLACE' "$T/escrito") disparadores y son 3"
    [ "$(grep '^CREATE OR REPLACE' "$T/escrito" | grep -c 'ON `mi_tienda`.`ps_configuration`.*RRSSFEED_')" = 3 ] || mal "claves nuevas: no son los de la configuración"
    [ "$(grep -nE '^(definidor|CREATE)' "$T/escrito" | head -n 1 | cut -d: -f2)" = definidor ] || mal "pone disparadores sin asegurar antes la cuenta que los firma (1449)"
    if grep -E 'SET v = v \+ 1 WHERE id = 0|todo rehecho|^INSERT' "$T/escrito" > /dev/null; then mal "claves nuevas: vacía la caché o toca la lista de tablas"; fi
    # Una columna nueva que no cuenta (--ignorar-columnas): cambia solo el disparador de cambio de su tabla.
    instalada
    sed -i 's/^\(cvd_ps_ybc_blog_post_u .*SET cvd_g = NOT (\)/\1NEW.`click_number` <=> OLD.`click_number` AND /' "$T/puestos"
    cvd_listas_al_dia > /dev/null || mal "falla con una columna nueva"
    [ "$(grep '^CREATE OR REPLACE' "$T/escrito" | grep -c 'cvd_ps_ybc_blog_post_u')" = 1 ] && [ "$(grep -c '^CREATE OR REPLACE' "$T/escrito")" = 1 ] ||
        mal "columna nueva: no cambia justo su disparador"

    # Una tabla que sale de la lista vuelve a vigilarse: eso es rehacerlo todo.
    instalada
    echo ps_ya_no_se_excluye >> "$T/excluidas"
    cvd_listas_al_dia > /dev/null || mal "falla con una tabla de menos"
    [ "$(cat "$T/escrito")" = 'todo rehecho' ] || mal "una tabla que sale de la lista se queda sin vigilar"

    # Y si MariaDB falla en cualquiera de los pasos, no dice que ha ido bien.
    for paso in '.excluidas' "CONCAT('DROP TRIGGER" 'CONCAT(TRIGGER_NAME' 'GROUP_CONCAT(CONCAT(c.COLUMN_NAME' 'INSERT IGNORE' 'DROP TRIGGER IF' 'CREATE OR REPLACE'; do
        instalada
        sed -i '/^ps_datalayer_meta_view$/d' "$T/excluidas"
        sed -i 's/|^(RRSSFEED_[^$]*[$]//' "$T/puestos"
        echo 'DROP TRIGGER IF EXISTS `mi_tienda`.`cvd_ps_datalayer_meta_view_i`;' > "$T/sobran"
        printf '%s' "$paso" > "$T/falla"
        if cvd_listas_al_dia > "$T/salida" 2>&1; then mal "MariaDB falla en «$paso» y dice que ha ido bien"; fi
        if grep -F 'listas al día' "$T/salida" > /dev/null; then mal "MariaDB falla en «$paso» y lo da por hecho"; fi
    done
    exit 0
)
if r=$(prueba_listas_al_dia 2>&1); then
    si "listas: «reparar» las pone al día tocando solo lo que cambia y sin vaciar la caché"
else
    no "listas al día: $r"
fi

# 21a-1. Rehacer los disparadores sin poder leer las columnas: los de antes siguen puestos, así que la cuenta salía bien.
prueba_bd_sin_columnas() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_N=prueba CVD_C=cvd_prueba CVD_BD=mi_tienda CVD_P=ps_ CVD_NCUBOS=0 CVD_EXCLUIR='' CVD_CONFIG_IGNORAR='' CVD_IGNORAR_COLUMNAS=''
    sql() {
        if [ $# = 0 ]; then cat >> "$T/escrito"; return 0; fi
        case "$*" in
        *'GROUP_CONCAT(CONCAT(c.COLUMN_NAME'*)
            [ ! -e "$T/falla" ] || return 1
            printf 'ps_configuration\t0\tid:int name:varchar value:text\n'
            ;;
        *"IN ('ps_guest'"*) echo 0 ;;
        *'COUNT(*) FROM information_schema.TRIGGERS'*) echo 3 ;;
        *'COUNT(*) FROM information_schema.TABLES'*) echo 1 ;;
        esac
    }
    cvd_definidor() { return 0; }
    cvd_bd > "$T/salida" 2>&1 || mal "falla sin motivo: $(cat "$T/salida")"
    [ "$(grep -c '^CREATE OR REPLACE' "$T/escrito")" = 3 ] || mal "no escribe los tres disparadores de la tabla"
    grep 'SET v = v + 1 WHERE id = 0' "$T/escrito" > /dev/null || mal "no renueva la caché al rehacer los disparadores"
    : > "$T/escrito"
    touch "$T/falla"
    if cvd_bd > "$T/salida" 2>&1; then mal "sin poder leer las columnas dice que ha ido bien"; fi
    if grep 'SET v = v + 1 WHERE id = 0' "$T/escrito" > /dev/null; then mal "sin poder leer las columnas vacía la caché"; fi
    exit 0
)
if r=$(prueba_bd_sin_columnas 2>&1); then
    si "disparadores: si no se pueden leer las columnas, no se dan por hechos"
else
    no "disparadores sin columnas: $r"
fi

# 21a-2. Los dos servicios de Python, con una sola zona de memoria: con una por hilo llegaban a MemoryMax y systemd los
# mataba (22/12/2026: 27 muertes del optimizador en 14 días en una tienda).
memoria=''
for u in cvd-optimizador cvd-webp; do
    grep -x 'Environment=MALLOC_ARENA_MAX=1' "$PLANTILLAS/$u.service" > /dev/null || memoria+=" $u (zonas)"
done
grep -x 'Environment=MALLOC_MMAP_THRESHOLD_=131072' "$PLANTILLAS/cvd-webp.service" > /dev/null || memoria+=' cvd-webp (fotos grandes)'
if [ -n "$memoria" ]; then no "memoria: sin ajustar en$memoria"; else si "memoria: optimizador y conversor con una sola zona para todos los hilos"; fi

# 21b. --ignorar-columnas: un contador de lecturas no renueva la caché y el resto de la fila, sí.
prueba_columnas() (
    mal() { echo "$*"; exit 1; }
    CVD_P=ps_ CVD_IGNORAR_COLUMNAS=blog_post.click_number,blog_post.likes
    r=$(cvd_sin_ignoradas ps_blog_post 'id:int click_number:int likes:int title:varchar')
    [ "$r" = 'id:int title:varchar' ] || mal "ignorar-columnas: «$r»"
    r=$(cvd_sin_ignoradas ps_product 'likes:int click_number:int')
    [ "$r" = 'likes:int click_number:int' ] || mal "ignorar-columnas: se ha tocado otra tabla: «$r»"
    r=$(CVD_IGNORAR_COLUMNAS= cvd_sin_ignoradas ps_ybc_blog_post 'id_post:int click_number:int likes:int image:varchar')
    [ "$r" = 'id_post:int image:varchar' ] || mal "ignorar-columnas: los contadores del núcleo: «$r»"
    cvd_columnas_validas "$CVD_COLUMNAS_SIEMPRE" || mal "ignorar-columnas: la lista del núcleo no vale"
    cvd_columnas_validas blog_post.likes,a.b || mal "ignorar-columnas: una lista buena rechazada"
    for e in blog_post "a.b;c" 'a.b c.d' configuration.value x.y,stock_available.quantity; do
        if cvd_columnas_validas "$e"; then mal "ignorar-columnas: «$e» no puede valer"; fi
    done
    grep -qF 'cvd_igual "$(cvd_sin_ignoradas "$t" "$cols")"' "$AQUI/piezas/cvd.sh" || mal "ignorar-columnas: el disparador no la usa"
    for t in 'CVD_IGNORAR_COLUMNAS=${E_IGNORAR_COLUMNAS:-}' 'estado_poner "$pieza" IGNORAR_COLUMNAS'; do
        grep -qF "$t" "$AQUI/piezas/cvd.sh" || mal "ignorar-columnas: se pierde al reparar ($t)"
    done
)

# 22. --config-ignorar va dentro de un disparador: ni signos raros ni expresiones que dejen sin renovar la caché.
prueba_regex() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    sql() {
        printf '%s\n' "$*" >> "$T/sql"
        [ ! -e "$T/sql-falla" ]
    }
    cvd_regex_valida '^(PS_FOO_|OTRO_[0-9]+)$' || mal "config-ignorar: una expresión buena rechazada"
    rm -f "$T/sql"
    for e in "PS'X" 'PS\X' 'PS;X' 'PS X' 'PS"X' 'PS`X'; do
        if cvd_regex_valida "$e"; then mal "config-ignorar: «$e» no puede valer"; fi
    done
    [ ! -e "$T/sql" ] || mal "config-ignorar: una expresión con signos raros no puede llegar a MariaDB"
    cvd_regex_amplia PS_FOO
    grep -F "WHERE '' REGEXP 'PS_FOO'" "$T/sql" > /dev/null || mal "config-ignorar: no se mira la cadena vacía"
    for t in $CVD_TESTIGOS; do
        grep -F "SELECT '$t' FROM DUAL WHERE '$t' REGEXP 'PS_FOO'" "$T/sql" > /dev/null || mal "config-ignorar: no se mira $t"
    done
    for t in PS_TAX PS_SHOP_ENABLE PS_CURRENCY_DEFAULT PS_LANG_DEFAULT; do
        [[ " $CVD_TESTIGOS " == *" $t "* ]] || mal "config-ignorar: falta el testigo $t"
    done
    touch "$T/sql-falla"
    if cvd_regex_amplia PS_FOO; then mal "config-ignorar: sin MariaDB no se puede dar por mirada"; fi
    if cvd_regex_valida PS_FOO; then mal "config-ignorar: si MariaDB no la entiende, no vale"; fi
    trozo=$(awk '/^cvd_comprobar\(\)/ { d = 1 } d { print } d && /^}/ { exit }' "$AQUI/piezas/cvd.sh")
    [[ "$trozo" == *'cvd_regex_valida "$CVD_CONFIG_IGNORAR"'*'cvd_regex_amplia "$CVD_CONFIG_IGNORAR"'* ]] &&
        [ "$(printf '%s\n' "$trozo" | grep -cF "CVD_CONFIG_IGNORAR=''")" = 3 ] ||
        mal "config-ignorar: cvd_comprobar no la descarta en los tres casos"
)
if r=$(prueba_columnas 2>&1); then
    si "ignorar-columnas: un contador de lecturas no renueva la caché"
else
    no "$r"
fi
if r=$(prueba_regex 2>&1); then
    si "config-ignorar: solo expresiones seguras y estrechas"
else
    no "$r"
fi

# 23. El borde se rellena sin marcas sueltas, con y sin geolocalización.
prueba_borde_pintado() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    n=prueba js=$T/cvd.js conf=$T/cvd.conf log=$T/aprende.log rutas='' cod_br='' br_f='' br_p='' webp_up='' webp_mapa=''
    regla='' cab='' limpia=''
    CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=/opt/optimizar/cvd CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:8086
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS=''
    geo_de() { awk '/^geo \$cvd_prueba_fuera \{/ { d = 1 } d { print } d && /^}/ { exit }' "$T/cvd.conf"; }
    borde_de() { awk '/listen 127\.0\.0\.1:8082/ { s = 1 } s && /^    location \/ \{/ { d = 1 } d { print } d && /^    }/ { exit }' "$T/cvd.conf"; }
    for CVD_GEO in 0 1; do
        ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "borde: no se rellena (geo $CVD_GEO)"
        geo=$(geo_de)
        pagina=$(borde_de)
        if [ "$CVD_GEO" = 0 ]; then
            [[ "$geo" == *'default 0;'* && "$geo" != *include* ]] || mal "borde: sin geolocalización nadie va fuera: $geo"
        else
            [[ "$geo" == *'default 1;'*'include /opt/optimizar/cvd/geo-prueba.conf;'* ]] ||
                mal "borde: con geolocalización solo comparten las redes del país: $geo"
        fi
        # Con y sin ella: lo que no entra en la clave de la copia no llega a PrestaShop al llenarla.
        [[ "$pagina" == *'proxy_set_header X-Forwarded-For $remote_addr;'* ]] ||
            mal "borde: a la copia compartida solo llega la dirección comprobada"
        for c in CF-Connecting-IP True-Client-IP X-Client-IP Fastly-Client-IP X-Cluster-Client-IP Client-IP CF-IPCountry \
            Authorization Forwarded X-Forwarded-Host; do
            [[ "$pagina" == *"proxy_set_header $c \"\";"* ]] || mal "borde: la cabecera $c del visitante llega a la copia"
        done
        # Las que Mobile_Detect mira además del User-Agent (revisión 09/12): con ellas un ordenador pedía la de móvil.
        for c in X-Wap-Profile Profile X-OperaMini-Phone-UA X-Device-User-Agent X-Original-User-Agent Device-Stock-UA \
            X-UCBrowser-Device-UA UA-OS X-Att-Deviceid CloudFront-Is-Mobile-Viewer CloudFront-Is-Tablet-Viewer; do
            [ "$(grep -c "^        proxy_set_header $c \"\";" "$T/cvd.conf")" = 3 ] ||
                mal "borde: la cabecera de dispositivo $c llega a alguna copia"
        done
        # «.php/» lo contesta PHP aunque acabe en .css: va directa, y antes que las ubicaciones de ficheros.
        php=$(grep -n '^    location ~\* "\\\.php/" {$' "$T/cvd.conf" | cut -d: -f1)
        fich=$(grep -n '^    location ~\* "^/((themes|' "$T/cvd.conf" | head -n 1 | cut -d: -f1)
        [ -n "$php" ] && [ -n "$fich" ] && [ "$php" -lt "$fich" ] ||
            mal "borde: no hay ubicación para «.php/» antes de las de ficheros ($php, $fich)"
        [ "$(sed -n "$((php + 1)),$((php + 3))p" "$T/cvd.conf" | tr -s ' ' | tr '\n' '|')" = ' error_page 418 = @cvd_prueba_directa;| return 418;| }|' ] ||
            mal "borde: la ubicación de «.php/» no va directa: $(sed -n "$php,$((php + 3))p" "$T/cvd.conf")"
        for u in /modules/m/ajax.php/x.css /index.php/a.jpg /admin1/index.php/sell/catalog; do
            printf '%s\n' "$u" | LC_ALL=C.UTF-8 grep -iP '\.php/' > /dev/null || mal "borde: «$u» no entra en la ubicación de «.php/»"
        done
        printf '%s\n' /modules/m/x.css /themes/t/a.php.css | LC_ALL=C.UTF-8 grep -iP '\.php/' > /dev/null &&
            mal "borde: un fichero normal entra en la ubicación de «.php/»"
        # Las tres ubicaciones con caché sin cuerpo ni X-Forwarded-For del visitante; la directa, tal como llega.
        [ "$(grep -c '^        proxy_pass_request_body off;' "$T/cvd.conf")" = 3 ] ||
            mal "borde: alguna ubicación con caché pasa el cuerpo de la petición"
        [ "$(grep -c '^        proxy_set_header Authorization "";' "$T/cvd.conf")" = 3 ] ||
            mal "borde: alguna ubicación con caché pasa Authorization"
        [ "$(grep -c '^        proxy_set_header X-Forwarded-For $cvd_prueba_xff;' "$T/cvd.conf")" = 1 ] ||
            mal "borde: solo las visitas directas pasan la X-Forwarded-For del visitante"
    done
    grep -F "'X-Real-IP': '127.0.0.1'," "$PLANTILLAS/calentador.py" > /dev/null ||
        mal "borde: el calentador pide sin X-Real-IP y con geolocalización no calentaría la copia"
    # --carrito-compartido: sin él, ni filtro ni clave nueva; con él, el guion entra en lo que va a la caché y su huella
    # en la clave.
    CVD_GEO=0
    if grep -E 'sub_filter|\|c[0-9a-f]{8}' "$T/cvd.conf" > "$T/salida"; then
        mal "borde: sin --carrito-compartido no se toca la página ni la clave"
    fi
    if grep -E '_atras|add_header Cache-Control "?no-cache' "$T/cvd.conf" > "$T/salida"; then
        mal "borde: sin el guion del carrito la página no puede quedarse para «atrás»: enseñaría el carrito de antes"
    fi
    CVD_CARRITO=si
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "borde: no se rellena con --carrito-compartido=si"
    grep -F "sub_filter '</head>' \$cvd_prueba_guion;" "$T/cvd.conf" > /dev/null ||
        mal "borde: con --carrito-compartido=si la copia sale sin el guion"
    grep -F 'map "$cvd_prueba_noindex$cvd_prueba_sinconfirmar" $cvd_prueba_atras {' "$T/cvd.conf" > /dev/null &&
        grep -A2 -F '$cvd_prueba_atras {' "$T/cvd.conf" | grep -F '"00" "no-cache";' > /dev/null ||
        mal "borde: la copia de todos no sale con «no-cache»: «atrás» vuelve a pedir la página"
    [ "$(grep -cF 'add_header Cache-Control $cvd_prueba_atras always;' "$T/cvd.conf")" = 1 ] ||
        mal "borde: la cabecera de «atrás» tiene que ir solo en la copia, nunca en la página directa"
    grep -F -B4 'add_header Cache-Control $cvd_prueba_atras always;' "$T/cvd.conf" | grep -F 'proxy_hide_header Cache-Control;' > /dev/null ||
        mal "borde: sin ocultar la del origen salen dos Cache-Control y manda el «no-store»"
    huella=$(sha256sum <"$PLANTILLAS/cvd-carrito.js" | cut -c1-8)
    grep -E "^ *proxy_cache_key .*\|c$huella" "$T/cvd.conf" > /dev/null ||
        mal "borde: la clave no cambia con el guion del carrito: las copias viejas saldrían sin él"
    grep -F "const CARRITO = 'si' === 'si';" "$js" > /dev/null || mal "borde: el módulo no se entera del carrito"
    grep -F "fs.readFileSync('/opt/optimizar/cvd/carrito-prueba.js'" "$js" > /dev/null ||
        mal "borde: el módulo lee el guion de otro sitio"
    # --respaldo: apagado, el borde es el de siempre; encendido, la página sin copia nueva se pide al respaldo, lo que
    # sale de él no se guarda con la clave nueva y su clave es la del borde con la versión anterior.
    CVD_RESPALDO=0
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "borde: no se rellena con --respaldo=0"
    grep -F 'proxy_pass http://cvd_prueba_comph$cvd_prueba_uri;' "$T/cvd.conf" > /dev/null || mal "respaldo: apagado, el borde ya no pide al compresor"
    if grep -E 'location = /respaldo|_via|upstream_http_x_cvd_respaldo|_resp\b' "$T/cvd.conf" > "$T/salida"; then
        mal "respaldo: apagado queda algo suyo en el borde"
    fi
    CVD_RESPALDO=120
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "borde: no se rellena con --respaldo=120"
    grep -F 'location = /respaldo {' "$T/cvd.conf" > /dev/null || mal "respaldo: falta su ubicación en el servidor de control"
    grep -F 'proxy_pass http://$cvd_prueba_via;' "$T/cvd.conf" > /dev/null || mal "respaldo: el borde no elige a quién pedir"
    grep -F 'map "$cvd_prueba_resp|$http_x_cvd_calentador$cvd_prueba_admin" $cvd_prueba_via {' "$T/cvd.conf" > /dev/null ||
        mal "respaldo: quien administra la tienda recibiría la copia anterior"
    grep -F '"~(^|;)[ ]*cvd_a=1" 1;' "$T/cvd.conf" > /dev/null || mal "respaldo: no se reconoce la cookie de administración"
    grep -E 'proxy_no_cache \$cvd_prueba_noindex \$cvd_prueba_sinconfirmar \$upstream_http_x_cvd_grupo \$upstream_http_x_cvd_respaldo;' "$T/cvd.conf" > /dev/null ||
        mal "respaldo: lo que llega del respaldo se guardaría con la clave nueva"
    grep -F 'js_set $cvd_prueba_resp cvd_prueba.respaldo;' "$T/cvd.conf" > /dev/null || mal "respaldo: la variable no sale del módulo"
    grep -F 'const RESPALDO_MS = 120 * 1000;' "$js" > /dev/null || mal "respaldo: el módulo no se entera de la ventana"
    fuera=$(grep -E '^ *proxy_cache_key .*\$cvd_prueba_ver\|\$cvd_prueba_cubo' "$T/cvd.conf" | head -n 1 | sed 's/^ *//')
    dentro=$(grep -E '^ *proxy_cache_key .*\$http_x_cvd_uri' "$T/cvd.conf" | head -n 1 | sed 's/^ *//')
    esperado=$(printf '%s' "$fuera" | sed 's/\$cvd_prueba_uri/$http_x_cvd_uri/; s/\$cvd_prueba_ver/$cvd_prueba_resp/; s/\$cvd_prueba_cubo/$http_x_cvd_cubo/')
    [ -n "$fuera" ] && [ "$dentro" = "$esperado" ] ||
        mal "respaldo: su clave no es la del borde con la versión anterior: «$dentro» y tocaba «$esperado»"
    CVD_RESPALDO=0
    # --limite-fallos (08/12/2026, auditoría: una IP pedía 500 direcciones nuevas y se guardaban las 500). El límite va en
    # los compresores, que solo reciben lo que no está guardado; el borde les dice la IP del visitante, nunca el visitante.
    CVD_LIMITE=0
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "borde: no se rellena con --limite-fallos=0"
    if grep -E '^ *limit_req' "$T/cvd.conf" > "$T/salida"; then mal "límite: apagado y queda puesto"; fi
    CVD_LIMITE=20
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "borde: no se rellena con --limite-fallos=20"
    grep -F 'limit_req_zone $http_x_cvd_ip zone=cvdlp_prueba:10m rate=20r/s;' "$T/cvd.conf" > /dev/null || mal "límite: falta la zona de páginas"
    grep -F 'limit_req_zone $http_x_cvd_ip zone=cvdlf_prueba:10m rate=20r/s;' "$T/cvd.conf" > /dev/null || mal "límite: falta la zona de ficheros"
    r=$(awk '
        /listen 127\.0\.0\.1:8084;/ { s = "f" } /listen 127\.0\.0\.1:8085;/ { s = "p" } /^}/ { s = "" }
        s == "f" && /limit_req zone=cvdlf_prueba burst=600 nodelay;/ { f = 1 }
        s == "p" && /limit_req zone=cvdlp_prueba burst=60 nodelay;/ { p = 1 }
        END { if (!f) print "el compresor de ficheros no limita"; if (!p) print "el compresor de páginas no limita" }' "$T/cvd.conf")
    [ -z "$r" ] || mal "límite: $r"
    r=$(awk '
        /listen 127\.0\.0\.1:8082/ { s = 1 }
        s && /^    location / { d = 1; nombre = $0; comp = 0; ip = 0 }
        d && /^        proxy_pass http:\/\/(cvd_prueba_comph?[$;]|\$cvd_prueba_via;)/ { comp = 1 }
        d && /^        proxy_set_header X-Cvd-Ip \$cvd_prueba_ip;/ { ip = 1 }
        d && /^    }/ { if (comp) { n++; if (!ip) print "sin X-Cvd-Ip: " nombre } d = 0 }
        /^}/ { s = 0 }
        END { if (n < 3) print "solo " n + 0 " locations van a un compresor" }' "$T/cvd.conf")
    [ -z "$r" ] || mal "límite: $r"
    awk '/^map \$remote_addr \$cvd_prueba_ip \{/ { d = 1 } d { print } d && /^}/ { exit }' "$T/cvd.conf" | grep -F '127.0.0.1 "";' > /dev/null ||
        mal "límite: el calentador (esta misma máquina) contaría"
    CVD_LIMITE=0
)
if r=$(prueba_borde_pintado 2>&1); then
    si "borde: se rellena con y sin geolocalización, y el calentador pide como la propia máquina"
else
    no "$r"
fi

# 23b. --respaldo: sin la opción son 180 s; solo segundos enteros de 0 a 3600, y lo demás se avisa y queda apagado. Se ejecuta el trozo de
#      cvd_comprobar que lo valida, con op y falta de pega.
prueba_respaldo_valida() (
    trozo=$(awk '/CVD_RESPALDO=\$\(op respaldo 180\)/ { d = 1 } d { print } d && /CVD_RESPALDO=\$\(\(10#/ { exit }' "$AQUI/piezas/cvd.sh")
    [ -n "$trozo" ] || { echo "respaldo: no encuentro su validación en cvd.sh"; exit 1; }
    NOS=0
    falta() { NOS=$((NOS + 1)); }
    op() { printf '%s' "${2:-}"; }
    eval "$trozo"
    [ "$CVD_RESPALDO" = 180 ] && [ "$NOS" = 0 ] || { echo "respaldo: sin la opción da $CVD_RESPALDO y tocaban 180"; exit 1; }
    op() { printf '%s' "$VALOR"; }
    for caso in '0|0|0' '120|120|0' '3600|3600|0' '0120|120|0' '3601|0|1' '99999|0|1' 'abc|0|1' '-5|0|1' '1.5|0|1' '|0|1'; do
        VALOR=${caso%%|*}
        esperado=${caso#*|}
        avisos=${esperado#*|}
        esperado=${esperado%%|*}
        NOS=0
        eval "$trozo"
        [ "$CVD_RESPALDO" = "$esperado" ] && [ "$NOS" = "$avisos" ] ||
            { echo "respaldo: «$VALOR» da $CVD_RESPALDO con $NOS aviso(s) y tocaba $esperado con $avisos"; exit 1; }
    done
)
if r=$(prueba_respaldo_valida 2>&1); then
    si "respaldo: 180 s por defecto, solo segundos de 0 a 3600, y lo raro avisa y queda apagado"
else
    no "$r"
fi

# 24. Las reglas del borde que deciden quién usa la copia compartida (PCRE), la condición de apagado del vigilante y el
#     módulo njs.
if [ -z "$PHP_PRUEBA" ]; then
    echo "--     sin php: no se prueban las reglas del borde"
elif r=$("$PHP_PRUEBA" "$AQUI/pruebas-borde.php" 2>&1); then
    si "$r"
else
    printf '%s\n' "$r" | head -n 20
    no "borde: sus reglas fallan"
fi
PHP_SQLITE=''
for p in "$PHP_PRUEBA" /d/dev-tools/php/php-8.3/php.exe; do
    if [ -n "$p" ] && "$p" -r 'exit(class_exists("PDO") && in_array("sqlite", PDO::getAvailableDrivers(), true) ? 0 : 1);' \
        > /dev/null 2>&1; then
        PHP_SQLITE=$p
        break
    fi
done
if [ -z "$PHP_SQLITE" ]; then
    echo "--     sin PHP con pdo_sqlite: no se prueba la condición de apagado del vigilante"
elif r=$("$PHP_SQLITE" "$AQUI/pruebas-vigilante.php" 2>&1); then
    si "$r"
else
    printf '%s\n' "$r" | head -n 20
    no "vigilante: la condición de apagado falla"
fi
# El usuario del vigilante solo lee: ni TRIGGER ni PROCESS, y lo que tuviera de antes se le quita.
prueba_permisos() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    sql() { cat > "$T/sql"; }
    CVD_C=cvd_prueba CVD_BD=mi_tienda CVD_P=ps_
    cvd_permisos 'clave.de-pega' || mal "permisos: cvd_permisos falla"
    if grep -E '^GRANT .*(TRIGGER|PROCESS)' "$T/sql" > /dev/null; then mal "permisos: se vuelve a dar TRIGGER o PROCESS"; fi
    if grep -E '^ *decir .*(TRIGGER en \$CVD_BD|, PROCESS\))' "$AQUI/piezas/cvd.sh" > /dev/null; then
        mal "permisos: el plan anuncia permisos que ya no se dan"
    fi
    quita=$(grep -n -xF "REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'cvd_prueba'@'localhost';" "$T/sql" | cut -d: -f1)
    [ -n "$quita" ] || mal "permisos: no se quita lo que tuviera el usuario"
    [ "$quita" -lt "$(grep -n '^GRANT ' "$T/sql" | head -n 1 | cut -d: -f1)" ] || mal "permisos: se quita después de dar"
    u="'cvd_prueba'@'localhost'"
    {
        printf 'GRANT SELECT ON `cvd\\_prueba`.* TO %s;\n' "$u"
        for t in configuration specific_price country lang lang_shop shop; do
            printf 'GRANT SELECT ON `mi_tienda`.`ps_%s` TO %s;\n' "$t" "$u"
        done
    } > "$T/esperados"
    diff <(grep '^GRANT ' "$T/sql") "$T/esperados" || mal "permisos: los permisos no son los esperados"
    for v in tablas disparadores diccionario columnas; do
        grep "^CREATE OR REPLACE SQL SECURITY DEFINER VIEW \`cvd_prueba\`\.ver_$v AS " "$T/sql" > "$T/vista" ||
            mal "permisos: falta la vista ver_$v"
        grep -E "= 'mi_tienda';\$|LIKE 'mi\\\\_tienda/%';\$" "$T/vista" > /dev/null ||
            mal "permisos: la vista ver_$v no se limita a la base de datos de la tienda"
    done
)
if r=$(prueba_permisos 2>&1); then
    si "permisos: el vigilante solo lee, por vistas limitadas a la tienda, sin TRIGGER ni PROCESS"
else
    printf '%s\n' "$r" | head -n 20
    no "permisos: el usuario del vigilante"
fi

# Los disparadores no pueden ejecutarse como root: leen tablas de la tienda, y quien controle esa base de datos puede
# cambiar una por una vista que llame a una función suya (09/12/2026, reproducido: la función corría como root@localhost).
prueba_definidor() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    sql() { if [ $# = 0 ]; then cat >> "$T/sql"; else printf '%s\n' "$*" >> "$T/sql"; fi; }
    CVD_C=cvd_prueba CVD_BD=mi_tienda CVD_P=ps_
    cvd_definidor || mal "definidor: cvd_definidor falla"
    grep -F "CREATE USER IF NOT EXISTS 'cvd_prueba.def'@'localhost'" "$T/sql" > /dev/null || mal "definidor: no se crea"
    grep -F "ALTER USER 'cvd_prueba.def'@'localhost' ACCOUNT LOCK" "$T/sql" > /dev/null || mal "definidor: no se bloquea"
    [ "$(grep -c '^GRANT ' "$T/sql")" = 2 ] || mal "definidor: tendría que llevar dos permisos"
    grep -F 'GRANT SELECT, TRIGGER ON `mi\_tienda`.* TO' "$T/sql" > /dev/null || mal "definidor: permisos en la tienda"
    grep -F 'GRANT SELECT, UPDATE ON `cvd\_prueba`.* TO' "$T/sql" > /dev/null || mal "definidor: permisos en el contador"
    if grep -E 'ON \*\.\*|ALL PRIVILEGES|REVOKE' "$T/sql" > /dev/null; then
        mal "definidor: tiene permisos de más, o quita permisos con la tienda en marcha"
    fi
    f="$(declare -f cvd_sql_disparadores) $(declare -f cvd_bd)"
    [[ "$f" == *'CREATE OR REPLACE DEFINER=`%s.def`@`localhost` TRIGGER'* ]] || mal "definidor: los disparadores no lo usan"
    [[ "$f" != *'DEFINER=CURRENT_USER'* ]] || mal "definidor: un disparador queda a nombre de quien instala"
    [[ "$f" == *'cvd_definidor'* ]] || mal "definidor: cvd_bd no crea la cuenta"
    [[ "$(declare -f cvd_quitar_instancia)" == *'$c.def'* ]] || mal "definidor: «quitar» deja la cuenta"

    # «reparar» lo dispara el usuario de la tienda: lee sus tablas con la cuenta del vigilante, no como root.
    printf '#!/bin/sh\necho "$MYSQL_PWD $*" > "%s/orden"\n' "$T" > "$T/cliente"
    chmod +x "$T/cliente"
    printf 'CVD_DSN="mysql:unix_socket=/run/x.sock;charset=utf8mb4"\nCVD_USUARIO="cvd_prueba"\nCVD_CLAVE="Pega.1234"\n' > "$T/env"
    printf 'CVD_APAGADA_SI="SELECT `a`"\n' >> "$T/env"
    : > "$T/sql"
    SQL_BIN=$T/cliente CVD_LEER_ENV=$T/env
    cvd_leer_tienda 'SELECT 7' || mal "lectura: cvd_leer_tienda falla"
    [ ! -s "$T/sql" ] || mal "lectura: con el fichero de entorno sigue leyendo como root"
    [[ "$(cat "$T/orden")" == 'Pega.1234 --no-defaults --local-infile=0 --default-character-set=utf8mb4 --socket=/run/x.sock --user=cvd_prueba '*'SELECT 7' ]] ||
        mal "lectura: no entra con la cuenta del vigilante: $(cat "$T/orden")"
    [[ "$(declare -f cvd_reparar)" == *'CVD_LEER_ENV=$E_ENV'* ]] || mal "lectura: «reparar» no la usa"

    # «comprobar» e «instalar» corren como root: leen la tienda con su propio usuario de MariaDB y como su dueño.
    runuser() { [ "$1 $2 $3" = '-u tienda --' ] || return 9; shift 3; : > "$T/como-tienda"; "$@"; }
    rm -f "$T/orden"
    CVD_LEER_ENV='' CVD_BDUSUARIO=ps_user CVD_BDCLAVE='Otra.5678' CVD_BDDUENO=tienda CVD_SOCKET=/run/y.sock CVD_BDHOST=localhost
    cvd_conexion_tienda
    cvd_leer_tienda 'SELECT 8' || mal "lectura: con el usuario de la tienda falla"
    [ ! -s "$T/sql" ] || mal "lectura: con el usuario de la tienda sigue leyendo como root"
    [[ "$(cat "$T/orden")" == 'Otra.5678 --no-defaults --local-infile=0 --default-character-set=utf8mb4 --socket=/run/y.sock --user=ps_user '*'SELECT 8' ]] ||
        mal "lectura: no entra con el usuario de la tienda: $(cat "$T/orden")"
    [ -e "$T/como-tienda" ] || mal "lectura: el cliente de MariaDB corre como root y no como el dueño de la tienda"
    CVD_BDHOST=127.0.0.1:3306; cvd_conexion_tienda
    [ "${CVD_BDCONEXION[*]}" = '--protocol=TCP --host=127.0.0.1 --port=3306' ] || mal "lectura: 127.0.0.1:3306 mal: ${CVD_BDCONEXION[*]}"
    CVD_BDHOST=localhost:/var/lib/mysql/mysql.sock; cvd_conexion_tienda
    [ "${CVD_BDCONEXION[*]}" = '--socket=/var/lib/mysql/mysql.sock' ] || mal "lectura: socket de parameters.php mal: ${CVD_BDCONEXION[*]}"
    rm -f "$T/orden"
    CVD_BDUSUARIO=''
    if cvd_leer_tienda 'SELECT 9'; then mal "lectura: sin usuario de la tienda no tendría que leer"; fi
    [ ! -s "$T/sql" ] && [ ! -e "$T/orden" ] || mal "lectura: sin usuario de la tienda lee por otro camino"
    unset -f runuser
    cd "$(dirname "${BASH_SOURCE[0]}")" || mal "lectura: no encuentro piezas/"
    sueltas=$(grep -nE '\bsql\b[^|]*(cvd_t |cvd_sql_(paises|idiomas|conf))' piezas/cvd.sh | grep -vE '^[0-9]+:\s*#' || true)
    [ -z "$sueltas" ] || mal "lectura: tablas de la tienda leídas como root: $sueltas"

    # Una vista donde tenía que haber una tabla para la instalación.
    falta() { echo "$*" >> "$T/faltas"; }
    sql() { echo ps_lang; }
    if cvd_sin_vistas; then mal "vistas: deja instalar con una vista en lugar de una tabla"; fi
    sql() { :; }
    cvd_sin_vistas || mal "vistas: se niega sin que haya ninguna"
    sql() { return 1; }
    if cvd_sin_vistas; then mal "vistas: sigue aunque no se haya podido mirar"; fi
    exit 0
)
if r=$(prueba_definidor 2>&1); then
    si "disparadores: sin permisos de root, y las lecturas automáticas con la cuenta del vigilante"
else
    printf '%s\n' "$r" | head -n 20
    no "disparadores: se ejecutan o se lee con permisos de más"
fi

prueba_njs() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    carrito_js=$T/carrito.js
    ! command -v cygpath > /dev/null 2>&1 || carrito_js=$(cygpath -m "$carrito_js")
    SUST=([N]=prueba [CUBOS]=64 [IDIOMAS]='es|en' [COOKIES]='st_list_grid|vista' [FECHA]="$(hoy)"
        [CARRITO]=no [CARRITO_JS]="$(cygpath -m "$T" 2>/dev/null || echo "$T")/carrito.js" [RESPALDO]=0 [CAMPANAS]=compartidas
        [CAMPANAS_PHP]='')
    BLOQUE=()
    rellenar "$PLANTILLAS/cvd.js" "$T/cvd.mjs"
    node "$AQUI/pruebas-cvd.mjs" "$T/cvd.mjs" || exit 1
    # Con módulos activos que leen en PHP la etiqueta de su plataforma: esas visitas quedan como llegan, las demás no.
    SUST[CAMPANAS_PHP]='|epik=|ttclid='
    rellenar "$PLANTILLAS/cvd.js" "$T/cvd-etiquetas.mjs"
    SUST[CAMPANAS_PHP]=''
    node "$AQUI/pruebas-cvd.mjs" "$T/cvd-etiquetas.mjs" etiquetas || exit 1
    # El respaldo: la versión anterior vale durante la ventana y el resto del tiempo no.
    SUST[RESPALDO]=120
    rellenar "$PLANTILLAS/cvd.js" "$T/cvd-respaldo.mjs"
    SUST[RESPALDO]=0
    node "$AQUI/pruebas-respaldo.mjs" "$T/cvd-respaldo.mjs" "$T/cvd.mjs" || exit 1
    # El resumen está en el control (tras su clave) y «estado» lo enseña.
    for u in aviso resumen; do
        grep -F "location = /$u { js_content cvd_@N@.$u; }" "$PLANTILLAS/cvd-prestashop.conf" >/dev/null ||
            { echo "falta /$u en el control"; exit 1; }
    done
    grep -F 'http://$E_CONTROL/resumen' "$AQUI/piezas/cvd.sh" >/dev/null || { echo "estado no enseña el resumen"; exit 1; }
    # La copia de respaldo lleva el grupo de ahora: la ficha que acaba de cambiar no recibe la anterior.
    grep -F 'proxy_cache_key' "$PLANTILLAS/cvd-respaldo-servidor.conf" | grep -F '$cvd_@N@_resp|$http_x_cvd_cubo' >/dev/null ||
        { echo "la clave del respaldo no lleva el grupo de la ficha"; exit 1; }
    cp "$PLANTILLAS/cvd-carrito.js" "$T/carrito.js"
    SUST[CARRITO]=si
    rellenar "$PLANTILLAS/cvd.js" "$T/cvd-carrito.mjs"
    node "$AQUI/pruebas-cvd.mjs" "$T/cvd-carrito.mjs" carrito || exit 1
    node "$AQUI/pruebas-carrito.mjs" "$PLANTILLAS/cvd-carrito.js"
)
# 09/12/2026, auditoría: root seguía un enlace dejado por el usuario de la tienda donde va la marca.
prueba_marca_segura() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    # Git Bash en Windows no crea enlaces de verdad ni tiene el uid 0: se sustituyen.
    stat() { echo "$DUENO"; }
    DUENO=0
    cvd_marca_dir_libre "$T/no-existe" || mal "no deja crear la carpeta"
    mkdir "$T/d"
    cvd_marca_dir_libre "$T/d" || mal "rechaza su propia carpeta"
    DUENO=1000
    ! cvd_marca_dir_libre "$T/d" || mal "acepta una carpeta del usuario de la tienda"
    DUENO=0
    : > "$T/f"
    ! cvd_marca_dir_libre "$T/f" || mal "acepta un fichero"
    if MSYS=winsymlinks:nativestrict ln -s "$T/d" "$T/e" 2>/dev/null && [ -L "$T/e" ]; then
        ! cvd_marca_dir_libre "$T/e" || mal "sigue un enlace"
    fi
    grep -qF '[ ! -L "$1" ] || return 1' "$AQUI/piezas/cvd.sh" || mal "ya no mira si es un enlace"
    grep -B1 -F 'cvd_deshacer "$CVD_MARCA_DIR ya existe' "$AQUI/piezas/cvd.sh" | grep -qF 'cvd_marca_dir_libre "$CVD_MARCA_DIR"' ||
        mal "el instalador no lo comprueba antes de crearla"
)
if r=$(prueba_marca_segura 2>&1); then
    si "la marca: root no escribe donde el usuario de la tienda haya dejado un enlace o una carpeta suya"
else
    no "carpeta de la marca: $r"
fi

# 09/12/2026, auditoría: repetir «instalar» del guardián de njs y que fallara borraba el que ya estaba puesto.
prueba_guardia_repetida() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    eval "$(tr -d '\r' < "$AQUI/guardia-njs.sh" | sed -n '/^o_instalar() {/,/^}/p')"
    ETC=$T/etc VAR=$T/var LIB=$T/lib UNIDADES=$T/unidades NGX=true NGX_ETC=$T/nginx CARGA=$T/carga.conf CORREO=a@ejemplo.test
    NOMBRE=servidor GUARDIA_REPO=http://repo.test
    mkdir -p "$NGX_ETC" "$T/plantillas"
    echo 'include modules.conf.d/*.conf;' > "$NGX_ETC/nginx.conf"
    : > "$T/plantillas/cvd.js"
    set -- "$T/guardia.sh"
    command() { return 0; }
    curl() { return 0; }
    gpg() { return 0; }
    install() { mkdir -p "$ETC" "$VAR/modulos" "$LIB" "$UNIDADES"; : > "$VAR/clave.gpg"; }
    cerrojo() { return 0; }
    sed() { :; }
    PORQUE=prueba
    for caso in preparar activar; do
        if [ "$caso" = preparar ]; then
            preparar_modulo() { return 1; }
        else
            preparar_modulo() { return 0; }
        fi
        a_activo() { return 1; }
        rm -rf "$ETC" "$VAR" "$LIB"
        mkdir -p "$ETC" "$VAR" "$LIB"
        echo x > "$ETC/njs.conf"
        echo x > "$LIB/guardia.sh"
        echo x > "$CARGA"
        o_instalar --correo=a@ejemplo.test > /dev/null 2>&1 && mal "$caso: da por buena una instalación fallida"
        [ -e "$LIB/guardia.sh" ] && [ -d "$VAR" ] && [ -e "$ETC/njs.conf" ] && [ -e "$CARGA" ] ||
            mal "$caso: al fallar una reinstalación borra la que había"
        rm -rf "$ETC" "$VAR" "$LIB"
        o_instalar --correo=a@ejemplo.test > /dev/null 2>&1 && mal "$caso: da por buena una primera instalación fallida"
        [ ! -e "$LIB" ] && [ ! -e "$VAR" ] || mal "$caso: una primera instalación fallida deja restos"
    done
)
if r=$(prueba_guardia_repetida 2>&1); then
    si "la guardia njs: repetir la instalación y que falle no borra la que había"
else
    no "guardia njs repetida: $r"
fi

# 09/12/2026, auditoría: una reinstalación fallida del PHP compilado reponía lo de antes de la primera (sin la unidad) y
# dejaba el PHP de la distribución enmascarado: al reiniciar no había PHP.
prueba_pco_repetida() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    . "$AQUI/piezas/php-compilado.sh"
    ESTADO_DIR=$T/estado PCO_GEN=$T/e/gen.sh PCO_INI=$T/e/php.ini PCO_CONF=$T/e/fpm.conf PCO_UNIT_FILE=$T/e/unidad.service
    mkdir -p "$ESTADO_DIR" "$T/e"
    for f in "$PCO_GEN" "$PCO_INI" "$PCO_CONF" "$PCO_UNIT_FILE" "$ESTADO_DIR/php-compilado.estado"; do
        echo anterior > "$f"
    done
    d=$(pco_guardar) || mal "no guarda la instalación que hay"
    for f in "$PCO_GEN" "$PCO_INI" "$PCO_CONF" "$PCO_UNIT_FILE" "$ESTADO_DIR/php-compilado.estado"; do
        echo nuevo > "$f"
    done
    pco_deshacer_ficheros "$d"
    for f in "$PCO_GEN" "$PCO_INI" "$PCO_CONF" "$PCO_UNIT_FILE" "$ESTADO_DIR/php-compilado.estado"; do
        [ "$(cat "$f")" = anterior ] || mal "no vuelve el de la instalación que había: $f"
    done
    [ ! -e "$d" ] || mal "deja la carpeta temporal"
    [ "$(grep -c 'pco_deshacer_ficheros "$antes"' "$AQUI/piezas/php-compilado.sh")" = 3 ] ||
        mal "algún fallo de la instalación no pasa por ahí"
)
if r=$(prueba_pco_repetida 2>&1); then
    si "PHP compilado: una reinstalación fallida deja la instalación que había"
else
    no "PHP compilado reinstalado: $r"
fi

# Las cookies que mandan directo: las dichas, la que se reconoce sola y lo que acaba pintado en el módulo (05/12/2026:
# el tema Panda lee st_list_grid en PHP y la copia compartida habría enseñado la cuadrícula a quien eligió lista).
prueba_cookies() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    SELECTOR=0
    cvd_conf() { [ "$1" = STSN_PRODUCT_VIEW_SWITHER ] && printf '%s' "$SELECTOR"; return 0; }
    OPT=()
    cvd_cookies_directas > "$T/salida" 2>&1
    [ "${#CVD_COOKIES[@]}" = 0 ] || mal "cookies: sin opción ni selector no hay ninguna: ${CVD_COOKIES[*]}"
    SELECTOR=1
    cvd_cookies_directas > "$T/salida" 2>&1
    [ "${CVD_COOKIES[*]}" = st_list_grid ] || mal "cookies: el selector de lista no se reconoce: ${CVD_COOKIES[*]}"
    OPT[cookie-directa]='vista,st_list_grid'
    cvd_cookies_directas > "$T/salida" 2>&1
    [ "${CVD_COOKIES[*]}" = 'vista st_list_grid' ] || mal "cookies: las dichas, sin repetir: ${CVD_COOKIES[*]}"
    NOS=0
    SELECTOR=0
    OPT[cookie-directa]='a|b'
    cvd_cookies_directas > "$T/salida" 2>&1
    [ "$NOS" != 0 ] && [ "${#CVD_COOKIES[@]}" = 0 ] || mal "cookies: un nombre que no vale tiene que cortar"
    n=prueba js=$T/cvd.mjs conf=$T/cvd.conf log=$T/aprende.log rutas='' cod_br='' br_f='' br_p='' webp_up='' webp_mapa=''
    regla='' cab='' limpia=''
    CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=/opt/optimizar/cvd CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:8086
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS='' CVD_GEO=0
    command -v node > /dev/null 2>&1 || exit 0
    CVD_COOKIES=(st_list_grid vista)
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "cookies: el borde no se rellena"
    node "$AQUI/pruebas-cvd.mjs" "$js" > "$T/salida" 2>&1 || mal "cookies: pintadas desde el instalador no mandan directo"
    CVD_COOKIES=()
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "cookies: sin ninguna el borde no se rellena"
    node "$AQUI/pruebas-cvd.mjs" "$js" ninguna > "$T/salida" 2>&1 || mal "cookies: sin ninguna nadie va directo por ellas"
)
if r=$(prueba_cookies 2>&1); then
    si "cvd: las cookies que cambian la página mandan directo a PrestaShop"
else
    no "$r"
fi
if ! command -v node > /dev/null 2>&1; then
    echo "--     sin node: no se prueba el módulo njs"
elif r=$(prueba_njs 2>&1); then
    si "$r"
else
    printf '%s\n' "$r" | head -n 20
    no "cvd.js: sus pruebas fallan"
fi

# 25. El PHP-FPM compilado solo sustituye al servicio apuntado en su estado: en un servidor con varias versiones, las
#     tiendas de las demás siguen con el suyo (05/12/2026: se daba por hecho que servía a todas).
prueba_compilado() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T
    ACTIVO=1
    systemctl() { [ "$ACTIVO" = 1 ] && [ "$*" = 'is-active --quiet optimizar-php-fpm' ]; }
    estado_poner php-compilado SERVICIO php8.3-fpm
    php_compilado_sirve php8.3-fpm || mal "compilado: no se reconoce el servicio que sustituye"
    php_compilado_sirve php8.3-fpm.service || mal "compilado: con «.service» es el mismo servicio"
    php_compilado_sirve optimizar-php-fpm || mal "compilado: su propia unidad"
    if php_compilado_sirve php7.4-fpm; then
        mal "compilado: otra versión sigue con su PHP-FPM"
    fi
    E_OTRA=intacta
    php_compilado_sirve php8.3-fpm
    [ "$E_OTRA" = intacta ] || mal "compilado: mirar no puede borrar el estado que se estaba usando"
    rm "$T/php-compilado.estado"
    php_compilado_sirve php7.4-fpm || mal "compilado: sin servicio apuntado y la unidad en marcha, se da por suya"
    ACTIVO=0
    if php_compilado_sirve optimizar-php-fpm; then
        mal "compilado: parado no sirve a nadie"
    fi
)
if r=$(prueba_compilado 2>&1); then
    si "php-compilado: solo cuenta para el servicio que sustituye"
else
    no "$r"
fi

# 25 b. Lo que root ejecuta o carga (el PHP compilado, la zlib-ng de Nginx) tiene que ser solo de root en toda su ruta y
#       en la de lo que señalan sus enlaces: si otro usuario pudiera cambiar una carpeta, root ejecutaría lo suyo (09/12/2026).
prueba_ruta_de_root() (
    mal() { echo "$*"; exit 1; }
    declare -A ST=() RL=()
    stat() { local d=${!#}; [ -n "${ST[$d]+x}" ] || return 1; printf '%s\n' "${ST[$d]}"; }
    readlink() { local d=${!#}; printf '%s\n' "${RL[$d]:-$d}"; }
    ST[/]='0 0 755 directory'
    ST[/opt]='0 0 755 directory'
    ST[/opt/p]='0 0 755 directory'
    ST[/opt/p/php]='0 0 755 regular file'
    ST[/home]='0 0 755 directory'
    ST[/home/u]='1000 1000 755 directory'
    ST[/home/u/php]='1000 1000 755 regular file'
    ruta_de_root /opt/p/php || mal "ruta_de_root: todo de root y 755 tiene que valer"
    ruta_de_root /opt/p/php /opt/p || mal "ruta_de_root: con dos rutas buenas tiene que valer"
    ST[/opt/p]='0 0 775 directory'
    ruta_de_root /opt/p/php || mal "ruta_de_root: escribible por el grupo de root tiene que valer"
    for raro in '1000 0 755 directory' '0 0 757 directory' '0 0 1777 directory' '0 1000 775 directory' '0 0 7x5 directory'; do
        ST[/opt/p]=$raro
        if ruta_de_root /opt/p/php; then mal "ruta_de_root: una carpeta «$raro» por en medio tiene que fallar"; fi
    done
    ST[/opt/p]='0 0 755 directory'
    ST[/opt]='0 0 777 directory'
    if ruta_de_root /opt/p/php; then mal "ruta_de_root: /opt escribible por todos tiene que fallar"; fi
    ST[/opt]='0 0 755 directory'
    ST[/opt/p/php]='1000 1000 755 regular file'
    if ruta_de_root /opt/p/php; then mal "ruta_de_root: el fichero de otro usuario tiene que fallar"; fi
    # Un enlace de root (777 como todos) vale si lo que señala es de root; si señala a /home, no.
    ST[/opt/p/php]='0 0 777 symbolic link'
    RL[/opt/p/php]=/opt/p/php-real
    ST[/opt/p/php-real]='0 0 755 regular file'
    ruta_de_root /opt/p/php || mal "ruta_de_root: un enlace de root a un fichero de root tiene que valer"
    RL[/opt/p/php]=/home/u/php
    if ruta_de_root /opt/p/php; then mal "ruta_de_root: un enlace a un fichero de /home/u tiene que fallar"; fi
    ST[/opt/p/php]='1000 1000 777 symbolic link'
    RL[/opt/p/php]=/opt/p/php-real
    if ruta_de_root /opt/p/php; then mal "ruta_de_root: un enlace de otro usuario tiene que fallar"; fi
    ST[/opt/p/php]='0 0 755 regular file'
    unset 'RL[/opt/p/php]'
    if ruta_de_root opt/p/php; then mal "ruta_de_root: una ruta relativa tiene que fallar"; fi
    if ruta_de_root /opt/p/no-existe; then mal "ruta_de_root: lo que no existe tiene que fallar"; fi
    if ruta_de_root /opt/p/php /home/u/php; then mal "ruta_de_root: con la segunda ruta mala tiene que fallar"; fi
    # Y quien ejecuta o carga algo como root lo mira antes.
    [ "$(grep -c 'ruta_de_root "$PCO_FPM" "$PCO_CLI"' "$AQUI/piezas/php-compilado.sh")" = 1 ] ||
        mal "php-compilado: comprobar no mira que el PHP compilado sea solo de root"
    [ "$(grep -c 'ruta_de_root "$dir/lib/libz.so.1"' "$AQUI/piezas/zlib-ng.sh")" = 3 ] ||
        mal "zlib-ng: comprobar e instalar (las dos carpetas) no miran que la biblioteca sea solo de root"
)
if r=$(prueba_ruta_de_root 2>&1); then
    si "lo que root ejecuta o carga (PHP compilado, zlib-ng) tiene que ser solo de root en toda su ruta"
else
    no "$r"
fi

# 26. Direcciones propias de la tienda (05/12/2026: con rutas como «{rewrite}.html» no se guardaba ni una ficha): se leen
#     de la base de datos, se convierten, se pintan en el borde y solo se guardan las páginas que PrestaShop confirma.
prueba_rutas_propias() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    mkdir -p "$T/tienda/blog" "$T/tienda/themes" "$T/tienda/es" "$T/tienda/.well-known"
    cvd_t() { echo "ps_$1"; }
    REGLAS=1
    cvd_leer_tienda() {
        case "$*" in
        *PS_ROUTE_*)
            [ "$REGLAS" = 1 ] || return 0
            printf 'R\tPS_ROUTE_product_rule\t{rewrite}.html\nR\tPS_ROUTE_category_rule\t{rewrite}/\n'
            printf 'R\tPS_ROUTE_cms_rule\tcontent/{rewrite}\nR\tPS_ROUTE_supplier_rule\tsupplier/{id}-{rewrite}\n'
            ;;
        *meta_lang*) printf 'M\tcarrito\nM\trecuperar-contraseña\nM\tmi-cuenta\n' ;;
        esac
    }
    PHP_CLI=$PHP_PRUEBA
    n=prueba js=$T/cvd.js conf=$T/cvd.conf log=$T/aprende.log cod_br='' br_f='' br_p='' webp_up='' webp_mapa=''
    regla='' cab='' limpia=''
    CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=/opt/optimizar/cvd CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:8086
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS='' CVD_GEO=0 CVD_MARCA=1 CVD_CREA_ORIGEN=1 CVD_MARCA_MODO=origen
    CVD_RUTAS=('^/$' '^/(?:es|en)/$') CVD_EXTRA=()
    pintar() {   # SI O NO HAY DIRECCIONES PROPIAS
        cvd_rutas_propias "$T/tienda" "$CVD_IDIOMAS" > "$T/salida" 2>&1
        rutas='' privadas='' derivadas=''
        cvd_lineas_rutas
        ( cvd_pintar_borde ) >> "$T/salida" 2>&1 || mal "rutas: el borde no se rellena"
        "$PHP_PRUEBA" "$AQUI/pruebas_rutas.php" mapas "$T/cvd.conf" "$1" > "$T/salida" 2>&1 ||
            mal "rutas: el borde no decide bien (direcciones propias: $1)"
    }
    pintar si
    REGLAS=0
    pintar no
    REGLAS=1 CVD_CREA_ORIGEN=0
    pintar no
    CVD_MARCA_MODO=pool
    pintar si
    # Sin reglas en la configuración, pero con un override que cambia las direcciones (una tienda real, 05/12/2026).
    cvd_conf() { [ "$1" != PS_REWRITING_SETTINGS ] || echo "$REESCRITURA"; }
    REGLAS=0 REESCRITURA=1
    pintar no
    mkdir -p "$T/tienda/override/classes"
    : > "$T/tienda/override/classes/Dispatcher.php"
    pintar todas
    REESCRITURA=0
    pintar no
)
if [ -z "$PHP_PRUEBA" ]; then
    echo "--     sin php: no se prueban las direcciones propias"
else
    if r=$("$PHP_PRUEBA" "$AQUI/pruebas_rutas.php" 2>&1); then
        si "$r"
    else
        printf '%s\n' "$r" | head -n 20
        no "direcciones propias: la conversión o la marca fallan"
    fi
    if r=$(prueba_rutas_propias 2>&1); then
        si "direcciones propias: de la base de datos al borde, y sin marca donde pide la caché van directas"
    else
        printf '%s\n' "$r" | head -n 20
        no "direcciones propias: fallan en el borde"
    fi
fi

# 27. Con varios PHP-FPM en marcha (05/12/2026: «estado» moría en ajustes sin enseñar las piezas de detrás): lo puesto
#     se mira con el PHP apuntado, y una pieza que no se puede mirar no tapa las demás.
prueba_varios_php() (
    mal() { echo "$*"; exit 1; }
    # shellcheck source=piezas/ajustes.sh
    . "$AQUI/piezas/ajustes.sh"
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    systemctl() {
        [ "$1" = list-units ] || return 1
        printf 'php7.4-fpm.service loaded active running x\nphp8.1-fpm.service loaded active running x\n'
    }
    ESTADO_DIR=$T/estado
    PHP_V=''
    r=$(ajustes_estado 2>&1) || mal "varios PHP: sin ajustes puestos no hay nada que preguntar: $r"
    estado_poner ajustes V 7.4
    estado_poner ajustes CONFD "$T/conf.d"
    estado_poner ajustes POOL "$T/pool.conf"
    printf 'pm = static\npm.max_children = 7\n' > "$T/pool.conf"
    r=$(ajustes_estado 2>&1) || mal "varios PHP: no se mira lo puesto: $r"
    case $r in *'static de 7'*) ;; *) mal "varios PHP: no se lee el pool apuntado: $r" ;; esac
    ajustes_rutas
    [ "$PHP_V" = 7.4 ] && [ "$PHP_POOL" = "$T/pool.conf" ] || mal "varios PHP: se trabaja sobre $PHP_V y $PHP_POOL"
    if tiene php || tiene php-pool; then
        mal "varios PHP: mirar lo puesto no puede dejar --php puesto para las demás piezas"
    fi
    r=$(
        OPT[php]=8.1
        NOS=0
        ajustes_comprobar 2>&1
    )
    case $r in *'ya está puesto en PHP 7.4'*) ;; *) mal "varios PHP: ponerlo en otra versión sin quitarlo: $r" ;; esac

    # El programa entero: ajustes sin versión apuntada falla, y la pieza de detrás se sigue enseñando.
    rm -rf "$ESTADO_DIR"
    estado_poner ajustes PUESTO 1
    id() { echo 0; }
    export -f id systemctl
    r=$(OPTIMIZAR_ESTADO="$ESTADO_DIR" timeout 60 bash "$AQUI/optimizar.sh" estado ajustes h3 2>&1) &&
        mal "varios PHP: una pieza que no se puede mirar no puede acabar bien"
    case $r in *'hay varios PHP-FPM'*'==> h3'*) ;; *) mal "varios PHP: estado se corta: $r" ;; esac
    case $r in *'==> red'*) mal "varios PHP: estado enseña piezas que no se han pedido" ;; esac
)
if r=$(prueba_varios_php 2>&1); then
    si "varios PHP-FPM: lo puesto se mira con su versión y «estado» enseña todas las piezas"
else
    no "$r"
fi

# 38. El conversor de fotos (05/12/2026: no pedía WebP al origen y rehacía, el doble o más de pesadas, las que la tienda
#     ya servía). Se ejercita con un origen de pega.
if [ -z "$PY_PRUEBA" ]; then
    echo "--     sin Python 3.7: no se prueba webp.py"
elif r=$("$PY_PRUEBA" -I "$AQUI/pruebas_webp.py" 2>&1); then
    si "${r##*$'\n'}"
else
    printf '%s\n' "$r" | tail -n 20
    no "webp.py: sus pruebas fallan"
fi

# 28. El calentador (05/12/2026: terminada la pasada del catálogo volvía a empezar sin parar).
if [ -z "$PY_PRUEBA" ]; then
    echo "--     sin Python 3.7: no se prueba calentador.py"
elif r=$("$PY_PRUEBA" -I "$AQUI/pruebas_calentador.py" 2>&1); then
    si "${r##*$'\n'}"
else
    printf '%s\n' "$r" | tail -n 20
    no "calentador.py: sus pruebas fallan"
fi

# 29. El pool que se supone sin --php-pool (05/12/2026: se daba por hecho www.conf aunque no existiera, y la caché no
#     se podía instalar en una tienda cuyo único pool tiene otro nombre).
prueba_pool() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    mkdir -p "$T/uno" "$T/varios" "$T/tienda"
    : > "$T/tienda/index.php"
    yo=$(stat -c %U "$T/tienda/index.php")
    mira() { r=$(pool_de_la_tienda "$1" "${3:-}"); [ "$r" = "$2" ] || { echo "pool: $r en vez de $2"; exit 1; }; }
    printf '[tienda]\nuser = otro-usuario\n' > "$T/uno/tienda.conf"
    : > "$T/uno/www.conf.sin-uso"
    mira "$T/uno" "$T/uno/tienda.conf"
    printf '[www]\nuser = www-data\n' > "$T/varios/www.conf"
    printf '[a]\r\nuser = %s\r\n' "$yo" > "$T/varios/a.conf"
    mira "$T/varios" "$T/varios/www.conf"
    mira "$T/varios" "$T/varios/a.conf" "$T/tienda"
    printf '[b]\n;user = x\n  user=%s\n' "$yo" > "$T/varios/b.conf"
    mira "$T/varios" "$T/varios/www.conf" "$T/tienda"
    rm "$T/varios/www.conf"
    mira "$T/varios" "$T/varios/www.conf" "$T/tienda"
)
if r=$(prueba_pool 2>&1); then
    si "sin --php-pool: el pool del dueño de la tienda, o el único que haya; con dudas no se adivina"
else
    no "$r"
fi

# 30. Instalar encima con varios PHP-FPM (05/12/2026: PS 9.2 con PHP compilado junto a un 7.4 y un 8.1 pedía --php, y con
#     un solo PHP ajeno en marcha habría elegido ese).
prueba_php_anterior() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    ESTADO_DIR=$T/estado
    : > "$T/pool.conf"
    VIVOS='php7.4-fpm optimizar-php-fpm'
    systemctl() {
        case $1 in
        list-units) printf 'php7.4-fpm.service loaded active running x\n' ;;
        is-active)
            shift
            [ "$1" = --quiet ] && shift
            case " $VIVOS " in *" ${1%.service} "*) return 0 ;; esac
            return 1
            ;;
        *) return 1 ;;
        esac
    }
    estado_poner php-compilado V 8.3
    estado_poner php-compilado SERVICIO php8.3-fpm
    r=$(PHP_V=''; detectar_php 2>&1) && mal "compilado 8.3 y un 7.4 ajeno: no se puede elegir solo: $r"
    case $r in *'7.4 8.3'*) ;; *) mal "compilado junto a otro: no se nombran los dos: $r" ;; esac
    (
        PHP_V='' E_PHP_V='' E_PHP_SERVICIO=php8.3-fpm E_POOL=$T/pool.conf
        php_anterior >/dev/null
        detectar_php
        [ "$PHP_V" = 8.3 ] && [ "$PHP_POOL" = "$T/pool.conf" ]
    ) || mal "instalar encima: no se toma el PHP y el pool de antes"
    VIVOS='php7.4-fpm'
    (
        PHP_V='' E_PHP_V=8.1 E_PHP_SERVICIO=php8.1-fpm E_POOL=$T/pool.conf
        php_anterior >/dev/null
        [ -z "${PHP_V_ANTERIOR:-}" ]
    ) || mal "instalar encima: se toma un PHP que ya no sirve"
)
prueba_opciones() (
    mal() { echo "$*"; exit 1; }
    declare -A OPT=([si]=1 [raiz]=/x [tope]=1h [excluir]=a,b [calentador]=300 [acepto-zlib-ng]=1)
    r=$(opciones_usadas)
    [ "$r" = 'calentador excluir tope' ] || mal "opciones apuntadas: «$r»"
    unset 'OPT[excluir]'
    r=$(E_OPCIONES='calentador excluir tope'; opciones_que_faltan 2>&1)
    case $r in *'--excluir:'*) ;; *) mal "opciones que faltan: «$r»" ;; esac
    r=$(E_OPCIONES='tope'; opciones_que_faltan 2>&1)
    [ -z "$r" ] || mal "opciones que faltan: avisa sin faltar ninguna: «$r»"
)
# 32. Si el Nginx que hay no cuadra con la última zlib-ng (una alerta por respuesta), se pone la 2.1 (05/12/2026:
#     23.744 alertas con Nginx 1.24). Sin compilar nada: la medida y la compilación son de pega.
prueba_zng_elegir() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    OPT_DIR=$T
    declare -A OPT=()
    # shellcheck source=piezas/zlib-ng.sh
    . "$AQUI/piezas/zlib-ng.sh"
    zng_alertas() { case $1 in *-2.1) printf 0 ;; *) printf 10 ;; esac; }
    zng_ultima() { printf 2.1.9; }
    zng_probar() { return 0; }
    zlib_ng_compilar() { mkdir -p "$1/lib"; : > "$1/lib/libz.so.1"; echo "$2" > "$T/version"; }
    zng_elegir "$T/zlib-ng" > /dev/null
    [ "$ZNG_USAR" = "$T/zlib-ng-2.1" ] || mal "con alertas no pasa a la 2.1: $ZNG_USAR"
    [ "$(cat "$T/version")" = 2.1.9 ] || mal "no compila la 2.1 que toca"
    [ "$(zng_dir)" = "$T/zlib-ng-2.1" ] || mal "al instalar encima no toma la 2.1: $(zng_dir)"
    zng_alertas() { printf 0; }
    zng_elegir "$T/zlib-ng" > /dev/null
    [ "$ZNG_USAR" = "$T/zlib-ng" ] || mal "sin alertas cambia de biblioteca: $ZNG_USAR"
    zng_alertas() { printf 10; }
    OPT[zlib-ng-version]=2.2.4
    if (zng_elegir "$T/zlib-ng") > /dev/null 2>&1; then mal "con la versión pedida y alertas no se niega"; fi
    OPT=()
    zng_alertas() { return 1; }
    if (zng_elegir "$T/zlib-ng") > /dev/null 2>&1; then mal "sin poder medir, la pone igual"; fi
)
if r=$(prueba_zng_elegir 2>&1); then
    si "zlib-ng: si este Nginx deja alertas con la última, se pone la 2.1; sin poder medir, no se pone"
else
    no "zlib-ng: elección de versión: $r"
fi

# zlib-ng se compila como root y va dentro de Nginx: sin una suma apuntada que cuadre no se compila (auditoría 08/12,
# S6). La bajada y la compilación son de pega.
prueba_zng_sumas() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    OPT_DIR=$T
    declare -A OPT=()
    # shellcheck source=piezas/zlib-ng.sh
    . "$AQUI/piezas/zlib-ng.sh"
    paso() { :; }
    decir() { echo "$*"; }
    aviso() { echo "AVISO $*"; }
    fallo() { echo "NO $*"; exit 1; }
    estado_poner() { :; }
    # La bajada deja un paquete cualquiera; «tar» apunta que se ha llegado a abrir y no sigue.
    curl() { local a; while [ $# -gt 0 ]; do [ "$1" != -o ] || a=$2; shift; done; echo paquete > "$a"; : > "$T/bajado"; }
    tar() { : > "$T/abierto"; return 1; }
    buena=$(echo paquete | sha256sum | cut -c1-64)
    abre() { rm -f "$T/abierto"; salida=$( (zlib_ng_compilar "$T/dir" "$@") 2>&1 ); [ -f "$T/abierto" ]; }

    ZNG_SUMAS="9.9.1 $buena
9.9.2 $(printf '%064d' 0)"
    abre 9.9.1 || mal "con la suma que cuadra no compila: $salida"
    if abre 9.9.2; then mal "con una suma que no cuadra, compila"; fi
    case $salida in *'no es la esperada'*) ;; *) mal "no dice que la suma no cuadra: $salida" ;; esac
    rm -f "$T/bajado"
    if abre 9.9.3; then mal "una versión sin suma apuntada, la compila"; fi
    [ ! -f "$T/bajado" ] || mal "una versión sin suma apuntada, la baja antes de negarse"
    OPT[zlib-ng-sin-comprobar]=1
    abre 9.9.3 || mal "con --zlib-ng-sin-comprobar no compila: $salida"
    case $salida in *AVISO*'SIN COMPROBAR'*) ;; *) mal "se salta la suma sin avisar: $salida" ;; esac
    abre 9.9.2 || mal "con --zlib-ng-sin-comprobar no compila la que no cuadra"
    case $salida in *AVISO*'SIN COMPROBAR'*) ;; *) mal "se salta la suma distinta sin avisar: $salida" ;; esac

    # La que se elige sola sale de la tabla, y la petición de una desconocida se corta antes de instalar.
    OPT=()
    [ "$(zng_ultima '[0-9]*\.[0-9]*\.[0-9]*')" = 9.9.2 ] || mal "no elige la más nueva de la tabla"
    OPT[zlib-ng-version]=9.9.3
    if zng_version_pedida; then mal "en la revisión previa admite una versión sin suma"; fi
    OPT[zlib-ng-version]=9.9.1
    zng_version_pedida || mal "en la revisión previa rechaza una versión de la tabla"

    # La tabla de verdad: sumas enteras, con una 2.1 para los Nginx que no conocen las nuevas, y la opción declarada.
    . "$AQUI/piezas/zlib-ng.sh"
    [ "$(printf '%s\n' "$ZNG_SUMAS" | grep -cvxE '[0-9]+\.[0-9]+\.[0-9]+ [0-9a-f]{64}')" = 0 ] || mal "hay líneas mal escritas en ZNG_SUMAS"
    [ -n "$(zng_ultima '2\.1\.[0-9]*')" ] || mal "no hay ninguna 2.1 en la tabla"
    grep -q 'zlib-ng-version zlib-ng-sin-comprobar' "$AQUI/optimizar.sh" || mal "optimizar.sh no conoce --zlib-ng-sin-comprobar"
)
if r=$(prueba_zng_sumas 2>&1); then
    si "zlib-ng: solo se compila lo que cuadra con su suma apuntada; saltárselo hay que pedirlo y avisa"
else
    no "zlib-ng: sumas de la descarga: $r"
fi
# 33. zlib-ng se comprueba en los procesos de nginx.service, no en los de otro Nginx de la máquina, y si al instalar
#     encima falla se queda como estaba antes del intento (05/12/2026: con h3 en marcha decía «3 de 6» y quitaba la puesta).
prueba_zng_procesos() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    # shellcheck source=piezas/zlib-ng.sh
    . "$AQUI/piezas/zlib-ng.sh"
    systemctl() { printf '100\n'; }
    pgrep() { if [ "$1 $2" = '-P 100' ]; then printf '101\n102\n'; else printf '100\n101\n102\n900\n901\n'; fi; }
    r=$(zng_procesos | tr '\n' ' ')
    [ "$r" = '100 101 102 ' ] || mal "procesos: «$r»"
    ZNG_DROPIN=$T/dropin.conf
    reponer() { rm -f "$1"; }
    echo nuevo > "$ZNG_DROPIN"
    zng_volver 'el de antes'
    [ "$(cat "$ZNG_DROPIN")" = 'el de antes' ] || mal "no vuelve al de antes del intento"
    zng_volver ''
    [ ! -e "$ZNG_DROPIN" ] || mal "sin nada antes, no lo quita"
    if grep -F "pgrep -f 'nginx:" "$AQUI/piezas/zlib-ng.sh" > /dev/null; then mal "aún cuenta todos los Nginx"; fi
)
if r=$(prueba_zng_procesos 2>&1); then
    si "zlib-ng: se comprueba en nginx.service y un intento fallido deja lo que había"
else
    no "zlib-ng: procesos o vuelta atrás: $r"
fi
# 31. El paso público que enseña el instalador y el del LEEME llevan búferes para las cabeceras grandes (05/12/2026: 502
#     al entrar en una cuenta de PS 9.2 detrás de un «location /» sin ellos).
if grep -q 'decir "          proxy_buffer_size 64k;"' "$AQUI/piezas/cvd.sh" &&
    sed -n '/El último paso es tuyo/,/Permisos de MariaDB/p' "$AQUI/LEEME.md" | tr -d '\r' | grep -x '    proxy_buffer_size 64k;' >/dev/null; then
    si "el paso público lleva búferes para las cabeceras grandes"
else
    no "al paso público del instalador o del LEEME le falta proxy_buffer_size"
fi
# 18/12/2026: con los ficheros saliendo del disco, gzip_static daba .gz de hace un año a los navegadores.
if grep -q 'decir ".*«gzip_static off;»' "$AQUI/piezas/cvd.sh" &&
    sed -n '/El último paso es tuyo/,/Permisos de MariaDB/p' "$AQUI/LEEME.md" | grep -q 'gzip_static off;'; then
    si "el paso público avisa de apagar los precomprimidos del disco"
else
    no "al paso público del instalador o del LEEME le falta «gzip_static off;»"
fi
if r=$(prueba_opciones 2>&1); then
    si "al instalar encima se avisa de las opciones de la vez anterior que faltan"
else
    no "$r"
fi
if r=$(prueba_php_anterior 2>&1); then
    si "instalar encima toma el PHP y el pool de antes si siguen sirviendo; el compilado cuenta junto a otras versiones"
else
    no "$r"
fi
# 34. Las sondas de directivas no escriben en el registro de errores de la Nginx en marcha (05/12/2026: ocho [emerg]
#     «unknown directive» en el de una tienda al comprobar). Con -e donde existe; sin él en las Nginx antiguas.
prueba_sonda_registro() (
    set -u
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    # shellcheck source=comun.sh
    . "$AQUI/comun.sh"
    NGINX_T=''
    NGINX_COMPILADO='--prefix=/etc/nginx'
    nginx() {
        if [ "$1" = -h ]; then printf '%s\n' "$AYUDA_NGINX" >&2; return 0; fi
        printf '%s\n' "$*" > "$T/sonda.args"
    }
    AYUDA_NGINX='  -e filename   : set error log file (default: /var/log/nginx/error.log)'
    nginx_acepta 'brotli on;' || mal "con -e: da que no la admite"
    grep -E -- '-e [^ ]+/error\.log -c ' "$T/sonda.args" > /dev/null || mal "sin -e: «$(cat "$T/sonda.args")»"
    AYUDA_NGINX='  -c filename   : set configuration file'
    nginx_acepta 'brotli on;' || mal "nginx antigua: da que no la admite"
    if grep -E -- '(^| )-e ' "$T/sonda.args" > /dev/null; then mal "nginx antigua: se le pasa -e"; fi
)
if r=$(prueba_sonda_registro 2>&1); then
    si "las sondas de Nginx no escriben en el registro de errores de la tienda"
else
    no "sondas de Nginx: $r"
fi

# 35. Donde se fija el tamaño del búfer de cabeceras van también busy y temp (05/12/2026: una Nginx de Hestia traía
#     proxy_busy_buffers_size 32k global y la caché no se podía instalar).
sin_busy=$(for f in "$AQUI/plantillas/cvd-prestashop.conf" "$AQUI/plantillas/origen-prestashop.conf"; do
    tr -d '\r' < "$f" | awk -v f="${f##*/}" '
        /^[[:space:]]*(proxy|fastcgi)_buffer_size /{t++}
        /^[[:space:]]*(proxy|fastcgi)_busy_buffers_size /{b++}
        /^[[:space:]]*(proxy|fastcgi)_temp_file_write_size /{w++}
        END{if (!t || b != t || w != t) printf "%s: %d tamaños, %d busy, %d temp; ", f, t, b, w}'
done)
for f in "$AQUI/piezas/cvd.sh" "$AQUI/LEEME.md"; do
    grep -q 'proxy_busy_buffers_size 128k;' "$f" && grep -q 'proxy_temp_file_write_size 128k;' "$f" || sin_busy+="${f##*/} (paso público); "
done
if [ -z "$sin_busy" ]; then
    si "los búferes de cabeceras no chocan con los globales de la Nginx"
else
    no "búferes sin busy o temp: $sin_busy"
fi

# 36. El vigilante no llama a pcntl donde php.ini lo prohíbe (05/12/2026: dos «PHP Warning» al arrancar en Hestia).
if command -v php > /dev/null; then
    r=$(t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
        awk '/^\/\/ Al pararlo \(systemctl stop\)/,/^\/\/ En milésimas/' "$REPO/banco/vigilante.php" > "$t/trozo.php"
        { echo '<?php $cfg = []; function nginx() {} function registro() {}'; cat "$t/trozo.php"; echo 'echo "fin\n";'; } > "$t/p.php"
        php -d disable_functions=pcntl_signal -d display_errors=stderr "$t/p.php" 2>&1)
    if [ "$r" = fin ]; then
        si "el vigilante arranca sin avisos con pcntl prohibido"
    else
        no "vigilante con pcntl prohibido: $(printf '%s' "$r" | head -c 300)"
    fi
fi

# 37. La copia compartida no reparte cookies (05/12/2026: Hestia pone «proxy_pass_header Set-Cookie» en nginx.conf, que
#     anulaba el proxy_hide_header: todos los visitantes recibían la sesión y el carrito de quien llenó la portada).
r=$(tr -d '\r' < "$AQUI/plantillas/cvd-prestashop.conf" | awk '
    /^    location /{c=0; p=0}
    /^[[:space:]]*proxy_cache cvdc_/{c=1}
    /^[[:space:]]*proxy_pass_header /{p=1}
    /^[[:space:]]*proxy_pass_header Set-Cookie/{malas++}
    /^    }/{if (c) {n++; if (!p) malas++} c=0; p=0}
    END{printf "%d %d", n, malas}')
if ! tr -d '\r' < "$AQUI/plantillas/cvd-prestashop.conf" | grep -x '        error_page 418 401 403 301 302 = @cvd_@N@_directa;' > /dev/null; then
    no "las páginas con caché no repiten directa la petición que acaba en 403"
fi
if [ "$r" = "3 0" ]; then
    si "las tres direcciones con caché tienen su propia lista de proxy_pass_header"
else
    no "direcciones con caché y sin lista propia de proxy_pass_header (con caché, mal): $r"
fi

prueba_copia_sin_cookies() (
    set -u
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    # shellcheck source=comun.sh
    . "$AQUI/comun.sh"
    # shellcheck source=piezas/cvd.sh
    . "$AQUI/piezas/cvd.sh"
    CVD_N=prueba CVD_CONTROL=127.0.0.1:9
    cvd_portada() { printf '%s\n' "$CABECERAS"; }
    systemctl() { printf '%s\n' "$*" >> "$T/ordenes"; }
    curl() { printf '%s\n' "$*" >> "$T/ordenes"; }
    cvd_deshacer() { echo "DESHACE $1"; exit 7; }
    CABECERAS=$'HTTP/1.1 200 OK\nX-Nginx-Cache: HIT'
    s=$(cvd_copia_sin_cookies) || mal "sin cookies: falla ($s)"
    CABECERAS=$'HTTP/1.1 200 OK\nX-Ps-Borde: directa\nSet-Cookie: PrestaShop-1=a; path=/'
    s=$(cvd_copia_sin_cookies) || mal "una visita directa con cookie no es de la copia: falla ($s)"
    CABECERAS=$'HTTP/1.1 200 OK\nX-Nginx-Cache: HIT\nSet-Cookie: PHPSESSID=a; path=/\nset-cookie: PrestaShop-1=b'
    s=$(cvd_copia_sin_cookies)
    [ $? = 7 ] || mal "una copia con cookies no corta la instalación ($s)"
    case "$s" in *PHPSESSID*PrestaShop-1* | *PrestaShop-1*PHPSESSID*) ;; *) mal "no dice qué cookies: $s" ;; esac
    grep -q '^disable --now --quiet cvd-vigilante-prueba.service' "$T/ordenes" || mal "no para el vigilante"
    grep -q '127.0.0.1:9/apagar' "$T/ordenes" || mal "no apaga la caché"
)
# Cookies de la marca y cabecera Accept de la copia compartida (auditoría 08/12, S8).
prueba_marca_segura() (
    set -u
    mal() { echo "$*"; exit 1; }
    # shellcheck source=comun.sh
    . "$AQUI/comun.sh"
    # shellcheck source=piezas/cvd.sh
    . "$AQUI/piezas/cvd.sh"
    cvd_deshacer() { echo "DESHACE $1"; exit 7; }
    CVD_PROTO=https
    s=$(cvd_marca_segura $'HTTP/1.1 200 OK\nSet-Cookie: cvd_p=1; Path=/; Max-Age=604800; HttpOnly; Secure') ||
        mal "con Secure falla ($s)"
    s=$(cvd_marca_segura $'HTTP/1.1 200 OK\nSet-Cookie: PrestaShop-1=a; path=/') || mal "sin marca falla ($s)"
    s=$(cvd_marca_segura $'HTTP/1.1 200 OK\nSet-Cookie: cvd_p=1; Path=/; SameSite=Lax; HttpOnly')
    [ $? = 7 ] || mal "una marca sin Secure por https no corta la instalación"
    CVD_PROTO=http
    s=$(cvd_marca_segura $'HTTP/1.1 200 OK\nSet-Cookie: cvd_p=1; Path=/') || mal "por http exige Secure ($s)"
    grep -q '^            cvd_marca_segura "\$cabeceras"$' "$AQUI/piezas/cvd.sh" || mal "la instalación no la comprueba"
    # La de cvd_p solo la ve en marcha pruebas-marca-peticion.php, que necesita php-cgi: la duración se mira además aquí.
    grep -F "'Set-Cookie: cvd_p=' . \$marca . '; Path=/; Max-Age=604800; " "$PLANTILLAS/cvd-marca.php" >/dev/null ||
        mal "la marca de visitante no caduca a los 7 días"
    # El monitor de grupos: el borde no guarda la página de otro grupo de precios, «estado» lo dice y «quitar» lo borra.
    grep -F 'proxy_no_cache $cvd_@N@_noindex $cvd_@N@_sinconfirmar $upstream_http_x_cvd_grupo@NO_GUARDAR@' \
        "$PLANTILLAS/cvd-prestashop.conf" >/dev/null || mal "el borde guarda páginas de otro grupo de precios"
    grep -F 'proxy_set_header Cookie "ecom_no_cache=1";' "$PLANTILLAS/cvd-prestashop.conf" >/dev/null ||
        mal "el borde no pide la copia con la cookie por la que el monitor de grupos la reconoce"
    grep -F 'cvd_mirar_grupos "$E_RAIZ/var/logs/cvd-grupo.log"' "$AQUI/piezas/cvd.sh" >/dev/null ||
        mal "«estado» no mira los grupos de precios"
    grep -F '.cvd-centinela" "$E_RAIZ/var/logs/cvd-grupo.log"' "$AQUI/piezas/cvd.sh" >/dev/null ||
        mal "«quitar» deja el apunte de grupos"
    awk '$0 == "    location / {" { d = 1; next } d && $0 == "    }" { d = 0 } d && /proxy_cache cvdc_/ { c = 1 }
         d && /proxy_set_header Accept "text\/html,application\/xhtml\+xml,\*\/\*;q=0.8";/ { a = 1 }
         END { exit !(c && a) }' "$PLANTILLAS/cvd-prestashop.conf" ||
        mal "la copia compartida se pide con la cabecera Accept del visitante"
)
if r=$(prueba_marca_segura 2>&1); then
    si "la marca por https exige «Secure» y la copia compartida se pide siempre con el mismo Accept"
else
    no "cookies de la marca y Accept: $r"
fi

if r=$(prueba_copia_sin_cookies 2>&1); then
    si "una copia con cookies apaga la caché y corta la instalación"
else
    no "comprobación de cookies en la copia: $r"
fi

# Lo mismo con una Nginx de verdad, donde la haya: las directivas de cada dirección con caché, bajo un proxy_pass_header
# Set-Cookie global como el de Hestia.
prueba_nginx_cookies() (
    set -u
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'nginx -p "$T" -c "$T/n.conf" -s stop > /dev/null 2>&1; rm -rf "$T"' EXIT
    chmod 755 "$T"
    P1=18917 P2=18918
    {
        printf 'pid %s/n.pid;\nerror_log %s/e.log;\nevents {}\nhttp {\n access_log off;\n proxy_pass_header Set-Cookie;\n' "$T" "$T"
        printf ' proxy_temp_path %s/pt;\n proxy_cache_path %s/c keys_zone=z:1m;\n' "$T" "$T"
        printf ' map "$arg_reto:$http_cookie" $vetada { default 0; "~^1:(?!.*ecs=1)" 1; }\n'
        printf ' server { listen 127.0.0.1:%s; location / { if ($vetada = 1) { return 403 reto; } add_header Set-Cookie "galleta=1"; return 200 x; } }\n' "$P1"
        printf ' server { listen 127.0.0.1:%s;\n  location @cvd_@N@_directa { proxy_pass http://127.0.0.1:%s; add_header X-Ps-Borde directa always; }\n' "$P2" "$P1"
        tr -d '\r' < "$AQUI/plantillas/cvd-prestashop.conf" | awk -v p="$P1" '
            /^    location /{c=0; b=""}
            /^[[:space:]]*proxy_cache cvdc_/{c=1}
            /^[[:space:]]*(proxy_(ignore|pass|hide)_header|proxy_intercept_errors|proxy_set_header Cookie|error_page)/{b=b $0 "\n"}
            /^    }/{if (c) printf "  location /%d { proxy_pass http://127.0.0.1:%s/; proxy_cache z; proxy_cache_key $request_uri; proxy_cache_valid 200 1m;\n%s  add_header X-Nginx-Cache $upstream_cache_status; }\n", ++n, p, b; c=0}'
        printf ' }\n}\n'
    } > "$T/n.conf"
    nginx -p "$T" -c "$T/n.conf" > "$T/arranque" 2>&1 || mal "no arranca: $(head -c 300 "$T/arranque")"
    for i in 1 2 3; do
        curl -s -o /dev/null --max-time 10 "http://127.0.0.1:$P2/$i" || mal "no contesta /$i"
        h=$(curl -s -o /dev/null -D - --max-time 10 "http://127.0.0.1:$P2/$i" | tr -d '\r')
        printf '%s\n' "$h" | grep -i '^X-Nginx-Cache:' > /dev/null || mal "/$i no pasa por la caché: $h"
        # La de las páginas guarda aunque el origen ponga cookie; las de ficheros no, y tampoco la pueden dejar pasar.
        if [ "$i" = 1 ] && ! printf '%s\n' "$h" | grep -i '^X-Nginx-Cache: HIT' > /dev/null; then
            mal "la portada no sale de la copia: $h"
        fi
        if printf '%s\n' "$h" | grep -i '^Set-Cookie:' > /dev/null; then mal "la copia de la dirección $i reparte cookies"; fi
    done
    # Un reto por cookie (403) sin ella se ve igual; con ella llega al origen, no a la copia, y no se guarda.
    reto="http://127.0.0.1:$P2/1?reto=1"
    h=$(curl -s -o /dev/null -D - --max-time 10 "$reto" | tr -d '\r')
    printf '%s\n' "$h" | grep '^HTTP/1.1 403' > /dev/null || mal "el reto no llega al visitante: $h"
    h=$(curl -s -o /dev/null -D - --max-time 10 -H 'Cookie: ecs=1' "$reto" | tr -d '\r')
    printf '%s\n' "$h" | grep '^HTTP/1.1 200' > /dev/null || mal "quien ha resuelto el reto sigue vetado: $h"
    printf '%s\n' "$h" | grep -i '^X-Ps-Borde: directa' > /dev/null || mal "quien ha resuelto el reto no va directo: $h"
    h=$(curl -s -o /dev/null -D - --max-time 10 "$reto" | tr -d '\r')
    printf '%s\n' "$h" | grep '^HTTP/1.1 403' > /dev/null || mal "la respuesta de quien pasó el reto se ha guardado: $h"
)
if command -v nginx > /dev/null && [ "$(id -u)" = 0 ]; then
    if r=$(prueba_nginx_cookies 2>&1); then
        si "con una Nginx de verdad, la copia no reparte cookies ni con proxy_pass_header Set-Cookie global, y un reto 403 se puede resolver"
    else
        no "Nginx de verdad: $r"
    fi
fi

# Con Nginx de verdad: de una página que el navegador prepara por adelantado, qué se sirve y qué se rechaza cuando no está
# en la caché (22/12/2026: el cartel de una portada recibía un 503).
prueba_precarga() (
    set -u
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'nginx -p "$T" -c "$T/n.conf" -s stop > /dev/null 2>&1; rm -rf "$T"' EXIT
    chmod 755 "$T"
    P=18919
    {
        printf 'pid %s/n.pid;\nerror_log %s/e.log;\nevents {}\nhttp {\n access_log off;\n map $uri $cvd_prueba_directa { default 1; ~^/copia 0; }\n' "$T" "$T"
        tr -d '\r' < "$AQUI/plantillas/cvd-prestashop.conf" | sed 's/@N@/prueba/g' > "$T/borde"
        awk '/^map .* \$cvd_prueba_precarga(_mala)? \{/ { d = 1 } d { print } /^}/ { d = 0 }' "$T/borde"
        printf ' server { listen 127.0.0.1:%s; error_page 418 = @cvd_prueba_directa;\n' "$P"
        # Las dos comprobaciones, las de la plantilla; lo que viene detrás, de pega.
        awk '/^    listen @BORDE@/ { s = 1 }
            s && (/^    location \/ \{$/ || /^    location @cvd_prueba_directa \{$/) { print; d = 1; next }
            d && /^        if \(\$cvd_prueba_(precarga|precarga_mala|directa)\) \{$/ { c = 1 }
            c { print }
            c && /^        }$/ { c = 0 }
            d && /^    }$/ { print (++v == 1 ? "        return 200 copia;" : "        return 200 tienda;"); print; d = 0 }' "$T/borde"
        printf ' }\n}\n'
    } > "$T/n.conf"
    nginx -p "$T" -c "$T/n.conf" > "$T/arranque" 2>&1 || mal "no arranca: $(head -c 300 "$T/arranque")"
    while read -r toca ruta destino cabecera; do
        r=$(curl -s --max-time 10 -w ' %{http_code}' -H "Sec-Fetch-Dest: $destino" ${cabecera:+-H "Sec-Purpose: $cabecera"} "http://127.0.0.1:$P$ruta" |
            tr -d '\r\n' | sed -E 's/^.*<html>.* 503$/503/; s/ 200$//')
        [ "$r" = "$toca" ] || mal "$ruta como $destino con «$cabecera»: «$r» y tocaba $toca"
    done <<'FIN'
copia /copia document prefetch
copia /copia document prefetch;prerender
copia /copia image prefetch;prerender
503 /carrito document prefetch
503 /carrito document prefetch;prerender
503 /consulta empty prefetch;prerender
tienda /cartel_sin_extension image prefetch;prerender
tienda /modulo/guion script prefetch;prerender
tienda /cartel_sin_extension image
tienda /carrito document
FIN
)
if command -v nginx > /dev/null && [ "$(id -u)" = 0 ]; then
    if r=$(prueba_precarga 2>&1); then
        si "con una Nginx de verdad, a una página pintada por adelantado no le faltan sus fotos y otra página que iría a la tienda se rechaza"
    else
        no "precarga: $r"
    fi
fi

# Con Nginx de verdad: qué idioma del navegador le llega a PrestaShop en lo que va directo. Con --pais-navegador=compartido,
# ninguno si el visitante todavía no tiene cookie de la tienda (22/12/2026: la página, de la copia, decía un precio y al
# elegir talla PrestaShop contestaba con el de su país, sin IVA); en una dirección sin idioma, siempre.
prueba_pais_compartido() (
    set -u
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'nginx -p "$T" -c "$T/n.conf" -s stop > /dev/null 2>&1; rm -rf "$T"' EXIT
    chmod 755 "$T"
    P1=18931 P2=18932
    n=prueba js=$T/cvd.js conf=$T/cvd.conf log=$T/aprende.log rutas='' cod_br='' br_f='' br_p='' webp_up='' webp_mapa=''
    regla='' cab='' limpia=''
    CVD_N=prueba CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=$T CVD_ORIGEN=127.0.0.1:$P1 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:$P1
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS='' CVD_GEO=0 CVD_RESPALDO=0
    cvd_lista_escribir idiomas 'es en' "$T/idioma-prueba.conf"
    for CVD_PAIS_NAV in compartido directo; do
        ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "no se rellena: $(head -c 300 "$T/salida")"
        {
            printf 'pid %s/n.pid;\nerror_log %s/e.log;\nevents {}\nhttp {\n access_log off;\n' "$T" "$T"
            printf ' server { listen 127.0.0.1:%s; location / { return 200 "idioma=$http_accept_language."; } }\n' "$P1"
            awk '/^map .* \$cvd_prueba_(sinidioma|idioma_php) \{/ { d = 1 } d { print } /^}/ { d = 0 }' "$T/cvd.conf"
            printf ' server { listen 127.0.0.1:%s;\n  location / { proxy_pass http://127.0.0.1:%s;\n' "$P2" "$P1"
            # Del bloque de lo que va directo, las cabeceras que se le ponen al idioma.
            awk '/^    location @cvd_prueba_directa \{/ { d = 1 } d && /proxy_set_header Accept-Language / { print } d && /^    }/ { exit }' "$T/cvd.conf"
            printf '  }\n }\n}\n'
        } > "$T/n.conf"
        nginx -p "$T" -c "$T/n.conf" > "$T/arranque" 2>&1 || mal "no arranca: $(head -c 300 "$T/arranque")"
        while IFS='|' read -r compartido directo ruta cookies; do
            toca=$compartido
            [ "$CVD_PAIS_NAV" = compartido ] || toca=$directo
            r=$(curl -s --max-time 10 -H 'Accept-Language: en-US,en;q=0.9' ${cookies:+-H "Cookie: $cookies"} "http://127.0.0.1:$P2$ruta")
            [ "$r" = "idioma=$toca." ] || mal "$CVD_PAIS_NAV, $ruta con las cookies «$cookies»: «$r» y tocaba «$toca»"
        done <<'FIN'
|en-US,en;q=0.9|/es/ficha|
|en-US,en;q=0.9|/en/ficha?refresco=1|PHPSESSID=a; cvd_p=1
en-US,en;q=0.9|en-US,en;q=0.9|/es/ficha|PHPSESSID=a; PrestaShop-0a1b=x; cvd_p=1
en-US,en;q=0.9|en-US,en;q=0.9|/es/ficha|PrestaShop-0a1b=x
en-US,en;q=0.9|en-US,en;q=0.9|/|
en-US,en;q=0.9|en-US,en;q=0.9|/modulo|PHPSESSID=a
FIN
        nginx -p "$T" -c "$T/n.conf" -s stop > /dev/null 2>&1
        for ((i = 0; i < 50; i++)); do [ -e "$T/n.pid" ] || break; sleep 0.1; done
    done
)
if command -v nginx > /dev/null && [ "$(id -u)" = 0 ]; then
    if r=$(prueba_pais_compartido 2>&1); then
        si "con una Nginx de verdad y --pais-navegador=compartido, a quien no tiene cookie de la tienda no le cambia el precio el país de su navegador"
    else
        no "país compartido: $r"
    fi
fi

# S1 (08/12/2026, auditoría): una X-Forwarded-Host del visitante hacía que PrestaShop pintara OTRA tienda y esa página
# se guardaba para todos. Ningún «location» que pregunte a la tienda deja pasar esas cabeceras, con y sin respaldo.
prueba_cabeceras_ajenas() (
    set -u
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap '[ -f "$T/n.pid" ] && kill "$(cat "$T/n.pid")" 2>/dev/null; rm -rf "$T"' EXIT
    chmod 755 "$T"
    n=prueba js=$T/cvd.js conf=$T/cvd.conf log=$T/aprende.log rutas='' cod_br='' br_f='' br_p='' webp_up='' webp_mapa=''
    regla='' cab='' limpia=''
    CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=/opt/optimizar/cvd CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:8086
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS='' CVD_GEO=0
    for CVD_RESPALDO in 0 180; do
        ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "no se rellena (respaldo $CVD_RESPALDO): $(head -c 300 "$T/salida")"
        r=$(awk -v cs="$CVD_AJENAS" '
            BEGIN { k = split(cs, c, " ") }
            /^    location / { d = 1; nombre = $0; b = "" }
            d { b = b $0 "\n" }
            d && /^    }/ {
                d = 0
                if (b ~ /\n[[:space:]]*proxy_pass /) {
                    total++
                    for (i = 1; i <= k; i++)
                        if (index(b, "proxy_set_header " c[i] " \"\";") == 0) { print "falta " c[i] " en" nombre; exit 1 }
                }
            }
            END { print total }' "$T/cvd.conf") || mal "$r"
        [ "$r" -ge $((CVD_RESPALDO ? 7 : 6)) ] || mal "solo veo $r bloques que preguntan a la tienda (respaldo $CVD_RESPALDO)"
    done
    command -v nginx > /dev/null && [ "$(id -u)" = 0 ] || exit 0
    # Con una Nginx de verdad: las líneas generadas del bloque de páginas, y la tienda de pega repite lo que recibe.
    P1=18927 P2=18928
    {
        printf 'pid %s/n.pid;\nerror_log %s/e.log;\nevents {}\nhttp {\n access_log off;\n' "$T" "$T"
        printf ' server { listen 127.0.0.1:%s; location / { return 200 "h=$http_x_forwarded_host p=$http_x_forwarded_port s=$http_x_forwarded_server o=$http_x_original_url w=$http_x_rewrite_url f=$http_forwarded."; } }\n' "$P1"
        printf ' server { listen 127.0.0.1:%s;\n  location / { proxy_pass http://127.0.0.1:%s;\n' "$P2" "$P1"
        awk '/listen 127\.0\.0\.1:8082/ { s = 1 } s && /^    location \/ \{/ { d = 1 } d && /proxy_set_header [A-Za-z-]+ "";/ { print } d && /^    }/ { exit }' "$T/cvd.conf"
        printf '  }\n }\n}\n'
    } > "$T/n.conf"
    nginx -p "$T" -c "$T/n.conf" > "$T/arranque" 2>&1 || mal "no arranca: $(head -c 300 "$T/arranque")"
    r=$(curl -s --max-time 10 -H 'X-Forwarded-Host: otra.test' -H 'X-Forwarded-Port: 1' -H 'X-Forwarded-Server: otra.test' \
        -H 'X-Original-URL: /x' -H 'X-Rewrite-URL: /x' -H 'Forwarded: host=otra.test' "http://127.0.0.1:$P2/")
    [ "$r" = 'h= p= s= o= w= f=.' ] || mal "a la tienda le llega lo que invente el visitante: $r"
)
if r=$(prueba_cabeceras_ajenas 2>&1); then
    si "ninguna cabecera reenviada del visitante (X-Forwarded-Host y parientes) llega a la tienda"
else
    no "cabeceras ajenas: $r"
fi

# 38. Multitienda (06/12/2026, una instalación con 7 tiendas en una base de datos): con --tienda=ID, los valores de
#     configuración, el idioma y la dirección se piden SOLO de esa tienda (los generales siguen valiendo). Sin él, nada cambia.
prueba_multitienda() (
    mal() { echo "$*"; exit 1; }
    CVD_BD=bd CVD_P=ps_
    visto=''
    cvd_leer_tienda() { visto="$*"; }
    CVD_F_TIENDA=''
    cvd_conf PS_TIMEZONE
    case "$visto" in *"name='PS_TIMEZONE'"*) ;; *) mal "la configuración no se lee con el usuario de la tienda: $visto" ;; esac
    case "$visto" in *"id_shop = "*) mal "sin --tienda, la configuración se filtra por tienda: $visto" ;; esac
    CVD_SHOP=3 CVD_F_TIENDA="AND (id_shop = 3 OR (id_shop IS NULL AND (id_shop_group IS NULL OR id_shop_group = 1)))"
    cvd_conf PS_TIMEZONE
    case "$visto" in *"id_shop = 3 OR (id_shop IS NULL"*) ;; *) mal "con --tienda=3, la configuración no se filtra: $visto" ;; esac
    case "$visto" in *"ORDER BY id_shop IS NULL"*) ;; *) mal "la configuración de la tienda no tiene prioridad sobre la general: $visto" ;; esac
    # El texto del filtro está en la función de comprobación: si alguien lo quita, la prueba salta.
    grep -q 'CVD_F_TIENDA="AND (id_shop = $CVD_SHOP OR (id_shop IS NULL' "$AQUI/piezas/cvd.sh" || mal "la comprobación ya no construye el filtro de tienda"
    grep -q 'AND id_shop=$CVD_SHOP} LIMIT 1' "$AQUI/piezas/cvd.sh" || mal "la dirección de la tienda ya no se pide por --tienda"
    # La condición de apagado vale el mantenimiento DE ESA tienda: mirar todas las filas apagaba la caché de una tienda
    # abierta por el valor general (0) que la suya ya sustituía o por una hermana cerrada (una tienda real, 06/12/2026).
    apagada=$(cvd_apagada_tienda)
    case "$apagada" in *"id_shop = 3 OR (id_shop IS NULL"*"ORDER BY id_shop IS NULL"*) ;; *) mal "la condición de apagado no es la de la tienda: $apagada" ;; esac
    case "$apagada" in *"SELECT COUNT(*)"*) mal "la condición de apagado cuenta las filas de todas las tiendas: $apagada" ;; esac
    grep -q 'apagada=$(cvd_apagada_tienda)' "$AQUI/piezas/cvd.sh" || mal "la instalación ya no usa la condición de apagado de la tienda"
    # «reparar» saca la tienda de lo que el instalador dejó escrito para el vigilante, y con ella sus consultas son las mismas:
    # si no lo fueran, la lista que rehace no coincidiría nunca y la caché se quedaría apagada (22/12/2026).
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    CVD_C=cvd_prueba CVD_PAIS=6 CVD_PAIS_ISO=ES filtro=$CVD_F_TIENDA
    for caso in 'directo directo' 'directo compartido' 'compartido directo' 'compartido compartido'; do
        CVD_PAIS_NAV=${caso% *} CVD_SIN_IDIOMA=${caso#* }
        for base in cvd_apagada_tienda cvd_geo_apagada; do
            CVD_SHOP=3 CVD_F_TIENDA=$filtro
            printf 'CVD_CLAVE="x"\nCVD_APAGADA_SI="%s"\n' "$(cvd_sql_apagada "$("$base")")" > "$T/env"
            CVD_SHOP=9 CVD_F_TIENDA=otra
            cvd_tienda_instalada "$T/env"
            [ "$CVD_SHOP|$CVD_F_TIENDA" = "3|$filtro" ] || mal "$caso: «reparar» no recuerda la tienda: $CVD_SHOP|$CVD_F_TIENDA"
            [ "$CVD_PAIS_NAV" != directo ] || grep -qF "$(cvd_sql_distinto "$(cvd_sql_paises)" paises)" "$T/env" ||
                mal "$caso: los países de «reparar» no son los que compara el vigilante"
            [ "$CVD_SIN_IDIOMA" != directo ] || grep -qF "$(cvd_sql_distinto "$(cvd_sql_idiomas)" idiomas)" "$T/env" ||
                mal "$caso: los idiomas de «reparar» no son los que compara el vigilante"
        done
    done
    # Con una sola tienda, o sin fichero, no queda nada de la vez anterior.
    printf 'CVD_APAGADA_SI="SELECT COUNT(*) FROM x"\n' > "$T/env"
    for f in "$T/env" "$T/no-existe"; do
        CVD_SHOP=9 CVD_F_TIENDA=otra
        cvd_tienda_instalada "$f"
        [ -z "$CVD_SHOP$CVD_F_TIENDA" ] || mal "con una sola tienda, «reparar» filtra: $CVD_SHOP|$CVD_F_TIENDA"
    done
)
if r=$(prueba_multitienda 2>&1); then
    si "multitienda: con --tienda la configuración sale solo de esa tienda; sin él, igual que antes"
else
    no "multitienda: $r"
fi

# 45. Plesk y cPanel (06/12/2026: en un servidor con panel el instalador no veía el PHP-FPM del panel, que no es el de la
#     distribución, y se quedaba con el PHP que hubiera en el sistema: pool, usuario y socket de otra web; además, la marca
#     en /opt la bloqueaba el open_basedir de la tienda). Se ejercita con árboles de pega y las rutas del panel cambiadas.
prueba_panel() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    PLESK_MARCADOR=$T/psa/version PLESK_VHOSTS=$T/vhosts PLESK_PHP=$T/opt/plesk/php
    CPANEL_MARCADOR=$T/cp/version CPANEL_HOMES=$T/home CPANEL_PHP=$T/opt/cpanel
    mkdir -p "$T/psa" "$T/cp" "$T/vhosts/d.test/httpdocs" "$T/vhosts/system/d.test" "$T/home/u/public_html"
    : > "$T/vhosts/d.test/httpdocs/index.php"
    : > "$T/home/u/public_html/index.php"
    yo=$(stat -c %U "$T/home/u/public_html/index.php")
    mkdir -p "$T/opt/plesk/php/8.1/etc/php-fpm.d" "$T/opt/plesk/php/8.3/etc/php-fpm.d"
    printf '[d.test]\nuser = %s\n' "$yo" > "$T/opt/plesk/php/8.1/etc/php-fpm.d/d.test.conf"
    printf '[otra]\nuser = otro-usuario\n' > "$T/opt/plesk/php/8.3/etc/php-fpm.d/otra.conf"
    mkdir -p "$T/opt/cpanel/ea-php82/root/etc/php-fpm.d" "$T/opt/cpanel/ea-php84/root/etc/php-fpm.d"
    printf '[u]\nuser = %s\n' "$yo" > "$T/opt/cpanel/ea-php82/root/etc/php-fpm.d/u.conf"

    # Plesk: sin el marcador del panel no hay panel; con él, la tienda de su carpeta de webs sí.
    OPT[raiz]=$T/vhosts/d.test/httpdocs
    detectar_panel
    [ -z "$PANEL" ] || mal "panel: sin Plesk instalado se ve «$PANEL»"
    : > "$PLESK_MARCADOR"
    detectar_panel
    [ "$PANEL" = plesk ] && [ "$PANEL_DOMINIO" = d.test ] || mal "panel: Plesk no se detecta ($PANEL, $PANEL_DOMINIO)"
    OPT[panel]=no
    detectar_panel
    [ -z "$PANEL" ] || mal "panel: --panel=no no apaga la detección"
    unset 'OPT[panel]'
    OPT[raiz]=$T/vhosts/system/d.test
    detectar_panel
    [ -z "$PANEL" ] || mal "panel: la carpeta «system» de Plesk no es una web"
    OPT[raiz]=$T/vhosts/d.test/httpdocs

    # El PHP de Plesk: el pool del dueño de la tienda, no el de otra web, y de ahí la versión, el servicio y los binarios.
    PHP_V=''
    detectar_php > /dev/null
    [ "$PHP_V" = 8.1 ] || mal "panel: Plesk usa PHP «$PHP_V» en vez del 8.1 del pool de la tienda"
    [ "$PHP_POOL" = "$T/opt/plesk/php/8.1/etc/php-fpm.d/d.test.conf" ] || mal "panel: pool de Plesk «$PHP_POOL»"
    [ "$PHP_SERVICIO" = plesk-php81-fpm ] || mal "panel: servicio de Plesk «$PHP_SERVICIO»"
    [ "$PHP_FPM_BIN" = "$T/opt/plesk/php/8.1/sbin/php-fpm" ] || mal "panel: binario de Plesk «$PHP_FPM_BIN»"
    [ "$PHP_INI_FPM" = "$T/opt/plesk/php/8.1/etc/php.ini" ] || mal "panel: php.ini de Plesk «$PHP_INI_FPM»"
    # Dos pools del mismo usuario: no se adivina.
    printf '[d2]\nuser = %s\n' "$yo" > "$T/opt/plesk/php/8.3/etc/php-fpm.d/d2.conf"
    r=$(PHP_V='' detectar_php 2>&1) && mal "panel: con dos pools del dueño tendría que pararse"
    case $r in *'varios pools'*) ;; *) mal "panel: dos pools sin explicación: $r" ;; esac

    # cPanel.
    rm -f "$PLESK_MARCADOR"
    : > "$CPANEL_MARCADOR"
    OPT[raiz]=$T/home/u/public_html
    detectar_panel
    [ "$PANEL" = cpanel ] && [ "$PANEL_USUARIO" = u ] || mal "panel: cPanel no se detecta ($PANEL, $PANEL_USUARIO)"
    PHP_V=''
    detectar_php > /dev/null
    [ "$PHP_V" = 8.2 ] && [ "$PHP_SERVICIO" = ea-php82-php-fpm ] || mal "panel: cPanel usa PHP «$PHP_V», servicio «$PHP_SERVICIO»"
    [ "$PHP_FPM_BIN" = "$T/opt/cpanel/ea-php82/root/usr/sbin/php-fpm" ] || mal "panel: binario de cPanel «$PHP_FPM_BIN»"
    OPT[php-servicio]=mio-fpm
    PHP_V=''
    detectar_php > /dev/null
    [ "$PHP_SERVICIO" = mio-fpm ] || mal "panel: --php-servicio no manda sobre el del panel"

    # open_basedir: la marca en /opt solo vale si PHP puede leerla.
    CVD_BASEDIR=''
    PHP_POOL=$T/pool.conf PHP_INI_FPM=/dev/null PHP_CONFD=$T/no-hay
    printf '[x]\nuser = a\n' > "$PHP_POOL"
    cvd_basedir_deja /opt/optimizar/cvd || mal "open_basedir: sin él, la marca en /opt tiene que valer"
    printf '[x]\nphp_admin_value[open_basedir] = %s/vh/:/tmp/\n' "$T" > "$PHP_POOL"
    cvd_basedir_deja /opt/optimizar/cvd && mal "open_basedir: deja leer /opt/optimizar/cvd con «$CVD_BASEDIR»"
    cvd_basedir_deja "$T/vh/.optimizar-cvd" || mal "open_basedir: no deja leer dentro de su propia carpeta"
    # En Plesk la marca va por «pool» y el open_basedir no deja leer /opt: tiene que irse junto a la raíz, no fallar.
    CVD_OPT=/opt/optimizar/cvd
    cvd_marca_carpeta "$T/vh/httpdocs" && [ "$CVD_MARCA_DIR" = "$T/vh/.optimizar-cvd" ] ||
        mal "open_basedir: la marca no se va junto a la raíz ($CVD_MARCA_DIR)"
    PANEL=plesk PHP_FPM_BIN=/bin/sh PHP_SERVICIO=x NOS=0
    cvd_pool_comprobar "$T/vh/httpdocs" > /dev/null 2>&1
    [ "$NOS" = 0 ] || mal "open_basedir: --marca=pool se niega con una carpeta que PHP puede leer"
    cvd_marca_carpeta /otro/sitio/httpdocs && mal "open_basedir: da por buena una carpeta que PHP no puede leer"
    # La marca que ya puso en esa carpeta no es «otro auto_prepend_file».
    mkdir -p "$T/vh/httpdocs"
    printf 'auto_prepend_file=%s/vh/.optimizar-cvd/marca-x.php\n' "$T" > "$T/vh/httpdocs/.user.ini"
    CVD_N=x
    [ -z "$(cvd_prepend_previo "$T/vh/httpdocs")" ] || mal "open_basedir: toma su propia marca por otra"

    # En un panel la marca no va en el pool (lo rehace el panel): va en las directivas de Apache de Plesk, o no va.
    grep -F 'CVD_MARCA_EN=/var/www/vhosts/system/$dom/conf/vhost_ssl.conf' "$AQUI/piezas/cvd.sh" > /dev/null ||
        mal "panel: la marca no va a las directivas de Apache"
    grep -F 'solo sé poner la marca con Plesk' "$AQUI/piezas/cvd.sh" > /dev/null || mal "panel: ya no se rechaza el resto"
)
if r=$(prueba_panel 2>&1); then
    si "Plesk y cPanel: se ve el panel, su PHP-FPM por el pool de la tienda, y la marca respeta el open_basedir"
else
    no "panel: $r"
fi

# Etiquetas de campaña leídas en PHP y nombres de configuración que nunca renuevan la caché.
prueba_campanas() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    . "$AQUI/piezas/cvd.sh"
    mkdir -p "$T/tc/modules/a" "$T/tc/modules/b" "$T/tc/modules/c/vendor" "$T/tc/override" "$T/tc/classes" "$T/tc/controllers" "$T/tc/themes"
    printf '<?php $x = $_GET["gclid"];\n' > "$T/tc/modules/a/a.php"
    printf '<?php $x = Tools::getValue("utm_source");\n' > "$T/tc/modules/b/b.php"
    printf '<?php $x = $_REQUEST["fbclid"];\n' > "$T/tc/modules/c/vendor/c.php"
    CVD_BD=x CVD_P=ps_
    r=$(cvd_lee_campanas "$T/tc")
    [[ "$r" == *modules/a/a.php* && "$r" == *modules/b/b.php* && "$r" != *vendor* ]] || { echo "lectores vistos: «$r»"; exit 1; }
    # Un módulo que no está activo no corre: su carpeta no manda las visitas de los anuncios a PrestaShop. El tema y los
    # overrides, sí. «b_1» es «b» con la carpeta cambiada de nombre: PrestaShop tampoco lo carga.
    mkdir -p "$T/tc/modules/b_1"
    cp "$T/tc/modules/b/b.php" "$T/tc/modules/b_1/b.php"
    cp "$T/tc/modules/b/b.php" "$T/tc/override/o.php"
    cp "$T/tc/modules/b/b.php" "$T/tc/themes/t.php"
    lee() { cvd_lee_campanas "$T/tc" | sed "s# $T/tc/# #" | LC_ALL=C sort | paste -sd, -; }
    cvd_leer_tienda() { printf 'a\nb\n'; }
    r=$(lee)
    [ "$r" = '-utm_source modules/b_1/b.php,gclid modules/a/a.php,utm_source modules/b/b.php,utm_source override/o.php,utm_source themes/t.php' ] ||
        { echo "con a y b activos: «$r»"; exit 1; }
    cvd_leer_tienda() { return 1; }
    [[ "$(lee)" == gclid\ modules/a/a.php* ]] || { echo "sin poder leer los módulos, no cuentan todos"; exit 1; }
    # Dos en la misma línea y una detrás de otra dentro de la misma llamada: se ven las dos.
    printf '<?php $x = [$_GET["gclid"], $_GET["ttclid"]]; $y = Tools::getValue("epik", "utm_id");\n' > "$T/tc/modules/a/a.php"
    r=$(lee)
    for e in gclid ttclid epik utm_id; do [[ ",$r," == *",$e modules/a/a.php,"* ]] || { echo "no ve $e: «$r»"; exit 1; }; done
    # Un PHP con un byte nulo o con letras que no son UTF-8 se lee igual.
    printf '<?php /* a\361o */ $k = "\000"; $x = $_GET["gclid"];\n' > "$T/tc/modules/a/a.php"
    [[ ",$(lee)," == *",gclid modules/a/a.php,"* ]] || { echo "un PHP con un byte nulo se escapa: «$(lee)»"; exit 1; }
    printf '<?php $x = $_GET["gclid"];\n' > "$T/tc/modules/a/a.php"
    # Qué se decide con eso y qué se avisa.
    aviso() { printf '%s\n' "$*" >> "$T/avisos"; }
    decide() { : > "$T/avisos"; CVD_CAMPANAS=x CVD_CAMPANAS_PHP=x; cvd_decide_campanas "$T/tc"; r="$CVD_CAMPANAS $CVD_CAMPANAS_PHP"; }
    cvd_leer_tienda() { printf 'a\n'; }
    decide
    [ "$r" = 'directas ' ] && grep -F 'modules/a/a.php' "$T/avisos" > /dev/null || { echo "con gclid leído: «$r»"; exit 1; }
    rm "$T/tc/override/o.php" "$T/tc/themes/t.php"
    cvd_leer_tienda() { printf 'otro\n'; }
    decide
    [ "$r" = 'compartidas ' ] || { echo "sin nadie activo que las lea: «$r»"; exit 1; }
    [ "$(wc -l < "$T/avisos")" = 1 ] && grep -F 'campaña: a b b_1. ' "$T/avisos" > /dev/null || { echo "no avisa de los módulos parados: $(cat "$T/avisos")"; exit 1; }
    # 22/12/2026: cvd quitaba ttclid y epik sin mirar si alguien las lee. Las lee su módulo: van directas esas visitas.
    mkdir -p "$T/tc/modules/tik" "$T/tc/modules/pin"
    printf '<?php if (Tools::getIsset("ttclid")) { $c = Tools::getValue("ttclid"); }\n' > "$T/tc/modules/tik/tik.php"
    printf "<?php \$c = \$request->query->get('epik');\n" > "$T/tc/modules/pin/pin.php"
    cvd_leer_tienda() { printf 'tik\npin\n'; }
    decide
    [ "$r" = 'compartidas |epik=|ttclid=' ] && grep -F 'traen epik ttclid van' "$T/avisos" > /dev/null || { echo "con TikTok y Pinterest activos: «$r»"; exit 1; }
    cvd_leer_tienda() { printf 'tik\npin\na\n'; }
    decide
    [ "$r" = 'directas ' ] || { echo "con TikTok y un lector de gclid: «$r»"; exit 1; }
    # Toda etiqueta que quita cvd.js se busca antes en el PHP: la que falte se perdería sin que nadie avise.
    quita=$(sed -n 's/^const CAMPANA = \/^(\(.*\))(=|\$)|.*/\1/p' "$PLANTILLAS/cvd.js" | tr '|' '\n' | LC_ALL=C sort)
    busca=$(tr '|' '\n' <<< "$CVD_CAMPANAS_GENERALES|$CVD_CAMPANAS_DE_UNA" | LC_ALL=C sort)
    [ -n "$quita" ] && [ "$quita" = "$busca" ] ||
        { echo "cvd.js quita y el instalador no busca, o al revés: $(diff <(echo "$quita") <(echo "$busca") | grep '^[<>]' | paste -sd' ' -)"; exit 1; }
    grep -F "'') cvd_decide_campanas \"\$(op raiz)\" ;;" "$AQUI/piezas/cvd.sh" > /dev/null || { echo "la decisión no se usa al instalar"; exit 1; }
    grep -F '[CAMPANAS_PHP]="${CVD_CAMPANAS_PHP:-}")' "$AQUI/piezas/cvd.sh" > /dev/null || { echo "lo decidido no llega a cvd.js"; exit 1; }
    CVD_CONFIG_IGNORAR='^MIA$'
    r=$(cvd_guarda_config INSERT)
    [[ "$r" == *'WAF_GEO_'* && "$r" == *'|^MIA$'* ]] || { echo "guarda: $r"; exit 1; }
    CVD_CONFIG_IGNORAR=''
    r=$(cvd_guarda_config DELETE)
    [[ "$r" == OLD.*'WAF_GEO_'* ]] || { echo "guarda sin --config-ignorar: $r"; exit 1; }
    # El CSS que el constructor de Panda rehace al pintar no renueva; borrar uno con fichero, sí.
    r=$(cvd_guarda_constructor INSERT)
    [ "$r" = "NEW.\`meta_key\` <> '_elementor_css'" ] || { echo "constructor, alta: $r"; exit 1; }
    r=$(cvd_guarda_constructor DELETE)
    [ "$r" = "OLD.\`meta_key\` <> '_elementor_css' OR OLD.\`meta_value\` LIKE '%\"file\"%'" ] || { echo "constructor, baja: $r"; exit 1; }
    [[ "$(cvd_guarda_constructor UPDATE)" == 'NOT (NEW.'* ]] || { echo "constructor, cambio"; exit 1; }
    grep -F 'guarda=$(cvd_guarda_constructor "$ev")' "$AQUI/piezas/cvd.sh" > /dev/null || { echo "la guarda del constructor no se usa"; exit 1; }
)
if r=$(prueba_campanas 2>&1); then
    si "campañas leídas en PHP y configuración que nunca renueva la caché"
else
    no "campañas: $r"
fi

# Plesk y módulos propios (07/12/2026, una tienda real): la caché se renovaba cada 1-3 minutos por las estadísticas de
# ecom_centinela, el calentador no podía leer el registro y el invitado con carrito y el prerender venían apagados.
prueba_plesk_modulos() (
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    lista=$(cvd_excluidas)
    for t in ecom_shield_log ecom_statsbots ecomsec_log ecom_centinela_rum ecom_centinela_limite ecom_checkmd5_alert \
        ecom_abc_event ecom_passkey_session psgdpr_log opc_customer_address ecom_wa_log ecom_secureps_event \
        offers_worten_ecom_orders customized_data image_bck datalayer_meta_view ecom_rrssfeed_fp; do
        printf '%s\n' "$lista" | grep -x "$t" > /dev/null || { echo "la tabla $t de un módulo propio no está excluida"; exit 1; }
    done
    for t in product product_shop stock_available specific_price cart_rule configuration category_product \
        ecom_pruebasocial_visita preventa_reserva stock_reservation resenasfoto; do
        ! printf '%s\n' "$lista" | grep -x "$t" > /dev/null || { echo "la tabla $t pinta páginas y está excluida"; exit 1; }
    done
    for c in ECOM_SEARCH_SEM_CURSOR LENGOW_LAST_IMPORT_CRON ECOMSEC_LAST_PURGE GMARTOS_LAST_PING_x ECOMCENTINELA_FOTO \
        ECOM_MAG_POOL_LOCK_77 ECOMCHECKMD5_CRITLIST_TS ECOMSEOCONNECT_TEMA SEQURA_AUTOCRON_NEXT op_zohocrm_time \
        update_adminmenu update_dboptimization update_masscarrier PS_ACCOUNTS_SHOP_STATUS RRSSFEED_PASS_UNTIL \
        RRSSFEED_LAST_PASS RRSSFEED_SWEEP RRSSFEED_LAST_DELCHK RRSSFEED_LAST_PRUNE ECOMCHECKMD5_OVERRIDE_PASS_TS; do
        printf '%s\n' "$c" | grep -E "$CVD_CONFIG_SIEMPRE" > /dev/null || { echo "la clave $c renueva la caché"; exit 1; }
    done
    for c in PS_SHOP_ENABLE PS_SHOP_NAME ECOM_ASISTENTE_PERFIL ECOM_SEARCH_SEM_CURSOR_X STSN_FAVICON_UPDATE_TIME \
        RRSSFEED_TITULO ECOMCHECKMD5_OVERRIDE; do
        ! printf '%s\n' "$c" | grep -E "$CVD_CONFIG_SIEMPRE" > /dev/null || { echo "la clave $c no renovaría la caché"; exit 1; }
    done
    [[ "$CVD_CONFIG_SIEMPRE" == *'ECOMCENTINELA_FOTO'* ]] || { echo "la foto de ecom_centinela renueva la caché"; exit 1; }
    grep -F 'op carrito-compartido auto' "$AQUI/piezas/cvd.sh" > /dev/null || { echo "el carrito compartido no viene puesto"; exit 1; }
    grep -F 'op precarga prerender' "$AQUI/piezas/cvd.sh" > /dev/null || { echo "el prerender no viene puesto"; exit 1; }
    grep -E '^ExecStartPre=-\+/usr/bin/setfacl -m g:@GRUPO_LOG@:x /var/log/nginx' "$AQUI/plantillas/cvd-calentador.service" > /dev/null ||
        { echo "el calentador no puede entrar en /var/log/nginx en Plesk"; exit 1; }
    grep -F 'ExecStartPre=-+/usr/bin/find /var/log/nginx -maxdepth 0 -group root ! -perm -o=x -exec chgrp @GRUPO_LOG@ {} +' \
        "$AQUI/plantillas/cvd-calentador.service" > /dev/null || { echo "sin setfacl el calentador no aprende las visitas"; exit 1; }
    grep -F "grep -F 'no puedo leer' >&2" "$AQUI/piezas/cvd.sh" > /dev/null || { echo "el instalador no avisa si el calentador no lee el registro"; exit 1; }
    cvd_es_apache /var/www/vhosts/system/tienda.test/conf/vhost_ssl.conf || { echo "no reconoce las directivas de Plesk"; exit 1; }
    ! cvd_es_apache /var/www/vhosts/tienda.test/httpdocs/.user.ini || { echo "la marca no puede ir en un .user.ini"; exit 1; }
    cvd_es_apache() { [[ "$1" == *vhost_ssl.conf ]]; }
    f="$T/vhost_ssl.conf"
    printf '# propio\n' > "$f"
    cvd_pool_poner "$f" tienda /opt/x/marca.php || { echo "no escribe en vhost_ssl.conf"; exit 1; }
    grep -F 'ProxyFCGISetEnvIf "true" PHP_VALUE "auto_prepend_file=/opt/x/marca.php"' "$f" > /dev/null ||
        { echo "falta la línea de Apache"; exit 1; }
    ! grep -E '^;|php_admin_value' "$f" > /dev/null || { echo "sintaxis de pool en un fichero de Apache"; exit 1; }
    cvd_pool_quitar "$f" tienda || { echo "no la quita"; exit 1; }
    [ "$(cat "$f")" = '# propio' ] || { echo "al quitar queda: $(cat "$f")"; exit 1; }
    # Poner la marca en Plesk rehace Apache y no recarga PHP-FPM (cortaba peticiones en curso); sin cambios, nada.
    HECHO=
    cvd_apache_aplicar() { HECHO="${HECHO}apache "; }
    cvd_fpm_recargar() { HECHO="${HECHO}fpm "; }
    cvd_pool_poner "$f" tienda /opt/x/marca.php
    cvd_marca_activar "$f" '# propio' /bin/true php-fpm || { echo "no activa la marca en Plesk"; exit 1; }
    [ "$HECHO" = 'apache ' ] || { echo "marca nueva en Plesk hace: $HECHO"; exit 1; }
    HECHO=
    cvd_marca_activar "$f" "$(cat "$f")" /bin/true php-fpm || { echo "falla sin cambios"; exit 1; }
    [ -z "$HECHO" ] || { echo "sin cambios en Plesk hace: $HECHO"; exit 1; }
    cvd_marca_activar "$T/pool.conf" '' /bin/true php-fpm || { echo "no activa la marca en el pool"; exit 1; }
    [ "$HECHO" = 'fpm ' ] || { echo "la marca en un pool hace: $HECHO"; exit 1; }
)
if r=$(prueba_plesk_modulos 2>&1); then
    si "módulos propios excluidos, carrito y prerender puestos, y marca y calentador de Plesk"
else
    no "plesk/módulos: $r"
fi

# Las cabeceras de depuración (08/12/2026, auditoría): la guardia njs tampoco se las dice a cualquiera, y las
# comprobaciones del instalador, que preguntan haciéndose pasar por un visitante de fuera, llevan la clave.
prueba_cabeceras_depuracion() (
    mal() { echo "$*"; exit 1; }
    g=$(tr -d '\r' < "$AQUI/guardia-njs.sh")
    printf '%s\n' "$g" | grep -F 'add_header X-Ps-Borde \$cvdg_${n}_borde always;' > /dev/null ||
        mal "la guardia envía X-Ps-Borde a cualquiera"
    printf '%s\n' "$g" | grep -F -A2 'map "\$remote_addr|\$http_x_forwarded_for" \$cvdg_${n}_borde {' |
        grep -F 'default "";' > /dev/null || mal "la guardia no vacía la cabecera para los de fuera"
    # La entrada solo se lee con «-K -»: si no, se quedaría esperando (o comiéndose la de quien lanza las pruebas).
    curl() { [[ "$*" != '-K -'* ]] || cat; printf '%s\n' "$*"; }
    cvd_clave() { echo secreto-de-prueba; }
    CVD_HOST=tienda.test CVD_PROTO=https CVD_BORDE=127.0.0.1:1 CVD_PORTADA=/
    r=$(cvd_portada '' 192.0.2.1)
    [[ "$r" == *'header = "X-Cvd-Clave: secreto-de-prueba"'* ]] || mal "las comprobaciones piden sin la clave"
    [[ "$r" == *'X-Real-IP: 192.0.2.1'* ]] || mal "se pierde la dirección del visitante de prueba"
    ordenes=$(printf '%s\n' "$r" | grep -v '^header = ')
    [[ "$ordenes" != *secreto-de-prueba* ]] || mal "la clave va en la orden y sale en la lista de procesos"
)
if r=$(prueba_cabeceras_depuracion 2>&1); then
    si "las cabeceras de depuración, solo en casa; el instalador pregunta con la clave"
else
    no "cabeceras de depuración: $r"
fi

# 46. Los parámetros de listado se guardan en caché solo con valores que la tienda entiende (08/12/2026, auditoría: se
#     guardaban page=999999999, page=abc y textos de 900 letras, una copia por cada valor inventado). Lo demás va directo.
prueba_valores_listado() (
    mal() { echo "$*"; exit 1; }
    valores=$(sed -n "s/^CVD_ARGS='\(.*\)'.*/\1/p" "$AQUI/piezas/cvd.sh" | tr -d '\r')
    patron=$(tr -d '\r' < "$AQUI/plantillas/cvd-prestashop.conf" | sed -n 's/^    "~\(.*@ARGS@.*\)" 1;$/\1/p')
    [ -n "$valores" ] && [ -n "$patron" ] || mal "no encuentro CVD_ARGS o el mapa de parámetros"
    patron=${patron//@ARGS@/"$valores"}
    idioma=C
    printf 'a\n' | LC_ALL=C grep -P a > /dev/null 2>&1 || idioma=C.UTF-8
    vale() { printf '%s\n' "$1" | LC_ALL=$idioma timeout 5 grep -P -- "$patron" > /dev/null 2>&1; }
    for v in 'page=2' 'page=9999' 'order=product.price.asc' 'order=product.date_add.desc' 'order=product.position.asc&page=3' \
             'resultsPerPage=48' 'q=Categor%C3%ADas-Men' 'q=Color-Negro/Talla-M&page=2' 's=jam%C3%B3n' 's=' \
             'controller=search&s=sal'; do
        vale "$v" || mal "va directo un listado normal: $v"
    done
    largo=$(printf 'a%.0s' $(seq 1 900))
    for v in 'page=999999999' 'page=abc' 'page=' 'order=zzz' 'order=product.price.zzz' 'resultsPerPage=999999999' \
             'resultsPerPage=-1' "q=$largo" "s=$largo" 'otro=1' 'page=2&otro=1' 'controller=product'; do
        vale "$v" && mal "se guarda en caché: ${v:0:60}"
    done
    # Cadena hecha para que una expresión mal escrita pruebe todas las particiones: tiene que decir «no», no rendirse.
    r=0
    printf '%s\n' "$(printf 'q=q=q=&s=s=&%.0s' $(seq 1 300))x" | LC_ALL=$idioma timeout 5 grep -P -- "$patron" > /dev/null 2>&1 || r=$?
    [ "$r" = 1 ] || mal "la expresión se atraganta con una cadena larga (código $r)"
)
if r=$(prueba_valores_listado 2>&1); then
    si "los listados solo se guardan con valores que la tienda entiende"
else
    no "valores de listado: $r"
fi

# 47. Los ficheros se guardan por su ruta y su versión, no por la dirección tal cual (08/12/2026, auditoría: 500 peticiones
#     de «theme.css?a=N» dejaban 500 copias iguales), y un mes si el nombre dice ya qué contenido es.
prueba_clave_ficheros() (
    mal() { echo "$*"; exit 1; }
    C="$AQUI/plantillas/cvd-prestashop.conf"
    claves=$(tr -d '\r' < "$C" | grep 'proxy_cache_key .*|\(f2\|i5\)|')
    [ "$(printf '%s\n' "$claves" | grep -c '|\$cvd_@N@_fich|')" = 2 ] || mal "las claves de ficheros e imágenes no usan la dirección limpia: $claves"
    r=$(tr -d '\r' < "$C" | awk '
        /^    location / { fuera = 1 }
        fuera && /^        location / { dentro = 1; n++; pasa = 0; dura = 0; next }
        dentro && /^            proxy_pass http:\/\/cvd_@N@_comp\$cvd_@N@_fich;$/ { pasa = 1 }
        dentro && /^            proxy_cache_valid 200 30d;$/ { dura = 1 }
        dentro && /proxy_set_header/ { print "una location anidada declara cabeceras y deja de heredar las del borde"; exit }
        dentro && /^        }$/ { if (!pasa || !dura) print "location anidada sin dirección limpia o sin los 30 días"; dentro = 0 }
        /^    }$/ { fuera = 0 }
        END { if (n != 3) print "esperaba 3 locations de un mes y hay " n + 0 }')
    [ -z "$r" ] || mal "$r"
    grep -q '\[VALIDEZ_FICHEROS\]="\$CVD_VALIDEZ_FICHEROS"' "$AQUI/piezas/cvd.sh" || mal "nadie rellena @VALIDEZ_FICHEROS@"
    # 18/12/2026: un módulo actualizado seguía saliendo como estaba («un año, immutable» del .htaccess y claves fijas).
    [ "$(printf '%s\n' "$claves" | grep -c '\$cvd_@N@_fv";')" = 2 ] || mal "las claves no llevan la huella de los ficheros"
    tr -d '\r' < "$C" | grep -A3 'proxy_pass http://\$cvd_@N@_img;' | grep -q 'add_header Cache-Control \$cvd_@N@_cc_origen always;' ||
        mal "el compresor deja pasar las vidas largas del origen"
    tr -d '\r' < "$C" | grep -q 'proxy_set_header X-Cvd-Ficheros \$cvd_@N@_sello;' || mal "el optimizador no recibe la huella"
    # 18/12/2026: en disco hay .br y .gz viejos que ya no son su original; cvd pide el original sin comprimir.
    tr -d '\r' < "$C" | awk '/^    listen @COMPRESOR@;/{d=1} d&&/^server \{/{d=0} d' | grep -q 'proxy_set_header Accept-Encoding "";' ||
        mal "el compresor puede recibir del origen un .br o .gz precomprimido"
    ! tr -d '\r' < "$C" | grep -qE '^[^#]*(gzip_static|brotli_static)[[:space:]]+(on|always)' || mal "cvd sirve precomprimidos del disco"
)
if r=$(prueba_clave_ficheros 2>&1); then
    si "una sola copia por fichero y versión, y un mes para lo que lleva el contenido en el nombre"
else
    no "clave de los ficheros: $r"
fi

# S3: control, compresores y origen propio solo contestan con la clave de la instancia, y nadie la lleva a la vista
#     (08/12/2026: cualquier programa de la máquina apagaba la caché con /apagar y le daba a PHP la IP que quisiera).
prueba_clave_interna() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    # 09/12/2026, servidor limpio (cPanel de pruebas): /etc/optimizar no existía y la clave no se escribía.
    ( ETC_DIR=$T/no/existe NGINX_CONFD=$T CVD_N=t0; cvd_clave_crear && [ -s "$T/no/existe/cvd-t0.clave" ] ) ||
        mal "la clave no se crea si /etc/optimizar no existe"
    # 09/12/2026, ea-nginx: el «logger» conserva los puertos tras quitar una instancia; cvd los suelta reiniciando Nginx.
    ( declare -F cvd_soltar_puertos >/dev/null && cvd_soltar_puertos ) || mal "falta cvd_soltar_puertos (puertos que ea-nginx conserva)"
    grep -q 'cvd_soltar_puertos \$puertos' "$AQUI/piezas/cvd.sh" || mal "cvd_quitar_instancia no suelta los puertos de ea-nginx"
    # 12/12/2026: reiniciar Nginx corta todas las webs: solo con --reiniciar-nginx y por un puerto que se sabe que es de
    #     esta instancia; sin datos, o si lo tiene otro (otra IP, otro programa, otra configuración, otro Nginx), no.
    (
        reinicios=$T/reinicios avisos=$T/avisos
        sleep() { :; }
        bien() { :; }
        aviso() { echo "$*" >> "$avisos"; }
        systemctl() { [ "$1" != restart ] || echo "$*" >> "$reinicios"; }
        nginx() { [ "$1" != -T ] || { [ "$ng_conf" != falla ] && echo "$ng_conf"; }; }
        cvd_pid_del_nginx() { [ "$1" = 11 ]; }
        # ss: lo que hay antes del reinicio en $ss_antes y lo que hay después en $ss_despues.
        ss() {
            local v=$ss_antes
            [ "$ss_antes" != falla ] || return 1
            [ ! -s "$reinicios" ] || v=$ss_despues
            if [ "$1" = -ltnH ]; then
                [ "${inventario:-}" != previo ] || return 1
                if [ "${inventario:-}" = posterior ] && [ -s "$reinicios" ]; then return 1; fi
            fi
            [ -z "$v" ] || printf '%s\n' "$v"
        }
        l() { printf 'LISTEN 0 511 %s 0.0.0.0:* users:(("%s",pid=%s,fd=5))' "$1" "$2" "${3:-11}"; }
        # caso: se limpia, se llama y se mira cuántos reinicios y si ha avisado.
        caso() { # nombre reinicios avisa(si|no)
            : > "$reinicios"
            : > "$avisos"
            cvd_soltar_puertos 9
            [ "$(wc -l < "$reinicios")" -eq "$2" ] || { echo "$1: reinicios $(wc -l < "$reinicios")"; exit 1; }
            if [ "$3" = si ]; then
                [ -s "$avisos" ] || { echo "$1: no avisa"; exit 1; }
            else
                [ ! -s "$avisos" ] || { echo "$1: avisa $(cat "$avisos")"; exit 1; }
            fi
        }
        ng_conf='listen 127.0.0.1:8;' ss_despues=''
        OPT=([reiniciar-nginx]=1)
        ss_antes=$(l 127.0.0.1:9 php-fpm8.1)
        caso "lo tiene php-fpm" 0 si
        ss_antes='LISTEN 0 511 127.0.0.1:9 0.0.0.0:*'
        caso "sin datos del proceso" 0 si
        ss_antes=falla
        caso "ss falla" 0 si
        ss_antes=$(l 192.0.2.1:9 nginx)
        caso "nginx en otra IP" 0 no
        ss_antes=$(l 192.0.2.1:9 nginx; echo; l 127.0.0.1:9 php-fpm8.1)
        caso "nginx en otra IP y php-fpm en la nuestra" 0 si
        ss_antes=$(l 127.0.0.1:9 nginx 22)
        caso "otro Nginx" 0 si
        ss_antes=$(l 127.0.0.1:9 nginx)
        ng_conf='    listen 127.0.0.1:9;'
        caso "otra configuración lo usa" 0 si
        ng_conf='server { listen 127.0.0.1:9; }'
        caso "escucha en la misma línea" 0 si
        ng_conf=$'server { listen\n "127.0.0.1:9"; }'
        caso "escucha entre comillas y con salto" 0 si
        ng_conf=falla
        caso "nginx -T falla" 0 si
        ng_conf='listen 127.0.0.1:99;'
        ss_antes=''
        caso "no escucha nadie" 0 no
        ss_antes=$(l 127.0.0.1:9 nginx; echo; l '*:80' nginx; echo; l '[::]:443' nginx)
        ss_despues=$(l '*:80' nginx; echo; l '[::]:443' nginx)
        OPT=()
        caso "sin --reiniciar-nginx" 0 si
        grep -q 'systemctl restart nginx' "$avisos" || { echo "no dice cómo reiniciar"; exit 1; }
        OPT=([reiniciar-nginx]=1)
        inventario=previo
        caso "falla el inventario previo" 0 si
        inventario=posterior
        caso "falla el inventario posterior" 1 si
        inventario=''
        caso "con --reiniciar-nginx" 1 no
        ss_despues=$(l '[::]:443' nginx)
        caso "una web no vuelve" 1 si
        grep -qF '*:80' "$avisos" || { echo "no nombra la dirección perdida"; exit 1; }
        ss_despues=$ss_antes
        caso "el puerto sigue abierto" 1 si
    ) > "$T/casos" || mal "cvd_soltar_puertos: $(cat "$T/casos")"
    [[ " $(OPT=([reiniciar-nginx]=1 [sin-jit]=1); opciones_usadas) " = ' sin-jit ' ]] || mal "reiniciar-nginx se guarda como opción de la instalación"
    grep -qw 'reiniciar-nginx' <<<"$(awk '/^for k in/,/; do$/' "$AQUI/optimizar.sh")" || mal "optimizar.sh no conoce --reiniciar-nginx"
    # 12/12/2026: --sin-uso con un número enorme pasaba la validación y Nginx rechazaba la configuración ya a medias.
    ( cvd_tiempo_valido 30d && cvd_tiempo_valido 0 && cvd_tiempo_valido 3650d && cvd_tiempo_valido 60s &&
        ! cvd_tiempo_valido 999999999999999999999d && ! cvd_tiempo_valido 3651d && ! cvd_tiempo_valido 1w &&
        ! cvd_tiempo_valido '' ) || mal "cvd_tiempo_valido deja pasar un tiempo que Nginx rechaza (o rechaza uno bueno)"
    grep -qF 'cvd_tiempo_valido "$CVD_SIN_USO"' "$AQUI/piezas/cvd.sh" || mal "--sin-uso no se valida con cvd_tiempo_valido"
    # 09/12/2026, cPanel: los php.ini de ea-php traen allow_url_fopen apagado y el vigilante habla con Nginx con file_get_contents.
    grep -qE '^ExecStart=@PHP@ .*-d allow_url_fopen=1 ' "$PLANTILLAS/cvd-vigilante.service" || mal "la unidad del vigilante no enciende allow_url_fopen"
    ETC_DIR=$T NGINX_CONFD=$T CVD_N=t1
    [ -z "$(cvd_clave)" ] || mal "hay clave antes de crearla"
    cvd_clave_crear || mal "no se crea"
    s=$(cvd_clave)
    [[ "$s" =~ ^[0-9a-f]{64}$ ]] || mal "la clave no son 32 octetos en hexadecimal"
    cvd_clave_crear
    [ "$(cvd_clave)" = "$s" ] || mal "reinstalar cambia la clave"
    grep -qF "map \"\" \$cvd_t1_clave { default \"$s\"; }" "$T/optimizar-clave-t1.conf" || mal "Nginx no tiene la clave"
    if [ "$(uname -s)" = Linux ]; then
        [ "$(stat -c %a "$T/cvd-t1.clave")$(stat -c %a "$T/optimizar-clave-t1.conf")" = 600600 ] || mal "la clave la puede leer cualquiera"
    fi
    # En la orden no sale (se vería en la lista de procesos); al origen que ya había no se le manda.
    curl() { local e=''; case " $* " in *" -K - "*) e=$(cat) ;; esac; printf '%s|%s\n' "$*" "$e"; }
    [[ "$(cvd_curl -s http://x)" == *"|header = \"X-Cvd-Clave: $s\"" ]] || mal "cvd_curl no la manda"
    [[ "$(cvd_curl -s http://x | cut -d'|' -f1)" != *"$s"* ]] || mal "la clave va en la orden"
    [[ "$(CVD_CREA_ORIGEN=1 cvd_curl_origen http://x)" == *X-Cvd-Clave* ]] || mal "al origen propio no va"
    [[ "$(CVD_CREA_ORIGEN=0 cvd_curl_origen http://x)" != *X-Cvd-Clave* ]] || mal "va a un origen ajeno"
    # Cada servidor interno con su puerta.
    f=$PLANTILLAS/cvd-prestashop.conf
    [ "$(grep -cF 'if ($http_x_cvd_clave != $cvd_@N@_clave)' "$f")" = 3 ] || mal "falta la puerta en el control o en un compresor"
    grep -qF 'if ($http_x_cvd_clave != $cvd_@N@_clave)' "$PLANTILLAS/origen-prestashop.conf" || mal "el origen no tiene puerta"
    grep -qF 'fastcgi_param HTTP_X_CVD_CLAVE "";' "$PLANTILLAS/origen-prestashop.conf" || mal "PHP ve la clave"
    # Donde el borde pasa una petición, pone la suya: la del visitante no llega.
    r=$(grep -c 'proxy_set_header X-Cvd-Clave' "$f")
    [ "$r" = 6 ] || mal "el borde pone la clave en $r sitios, no en 6"
    ! grep -q 'add_header X-Cvd-Clave' "$f" || mal "el borde devuelve la clave"
    # Las piezas la mandan.
    grep -qF "'X-Cvd-Clave: ' . getenv('CVD_SECRETO')" "$REPO/banco/vigilante.php" || mal "el vigilante no la manda"
    grep -qF "'X-Cvd-Clave': SECRETO" "$PLANTILLAS/calentador.py" || mal "el calentador no la manda"
    grep -qF "cabeceras['X-Cvd-Clave']" "$PLANTILLAS/optimizador.py" || mal "el optimizador no la manda"
    grep -qF "'X-Cvd-Clave'):" "$PLANTILLAS/webp.py" || mal "el conversor WebP la pierde"
    grep -qF 'EnvironmentFile=@CLAVE@' "$PLANTILLAS/cvd-vigilante.service" || mal "la unidad del vigilante no la carga"
    grep -qF 'EnvironmentFile=@CLAVE@' "$PLANTILLAS/cvd-calentador.service" || mal "la unidad del calentador no la carga"
    grep -q '^@CLAVE_ENV@' "$PLANTILLAS/cvd-optimizador.service" || mal "la unidad del optimizador no la carga"
    r=$(grep -nE '(^|[^_a-z])curl [^|]*http://\$(CVD_CONTROL|E_CONTROL|CVD_ORIGEN)' "$AQUI/piezas/cvd.sh")
    [ -z "$r" ] || mal "hay un curl sin clave: $r"
)
if r=$(prueba_clave_interna 2>&1); then
    si "los puertos internos piden la clave de la instancia"
else
    no "clave interna: $r"
fi

# S3: la guardia njs (modo directo y comprobaciones) usa la clave, la copia instalada se renueva y no se deja a
#     nadie más apuntando al origen.
prueba_clave_guardia() (
    mal() { echo "$*"; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    s=$(printf 'a%.0s' $(seq 64))
    G=$AQUI/guardia-njs.sh
    eval "$(tr -d '\r' < "$G" | sed -n -e '/^clave_de() {/p' -e '/^curl_clave() {/,/^}/p')"
    CONFD=$T
    printf 'map "" $cvd_t1_clave { default "%s"; }\n' "$s" > "$T/optimizar-clave-t1.conf"
    [ "$(clave_de t1)" = "$s" ] || mal "la guardia no lee la clave"
    [ -z "$(clave_de otra)" ] || mal "se inventa la clave de otra"
    for v in 'clave-origen //p' 'clave-directo //p' 'proxy_set_header X-Cvd-Clave \$cvdg_'; do
        grep -qF "$v" "$G" || mal "la guardia no tiene «$v»"
    done
    ! grep -qE '(^|[^_])curl -fsS [^|]*\$control/estado' "$G" || mal "la guardia pregunta al control sin clave"
    # El sustituto del modo directo, generado de verdad: con las notas de la clave y con un borde de antes de ella.
    eval "$(tr -d '\r' < "$G" | sed -n -e '/^MARCA=/p' -e '/^instancia() {/p' -e '/^servidor_de() {/,/^}/p' \
        -e '/^sustituto() {/,/^# El «server» del upstream/p')"
    printf '%s\n' '#   clave-origen $cvd_t1_clave' '#   clave-directo $cvd_t1_clave' 'upstream cvd_t1_origen {' \
        '    server 127.0.0.1:8092;' '}' 'server {' '    listen 127.0.0.1:8093 reuseport;' \
        '    proxy_set_header Host tienda.test;' '}' > "$T/optimizar-cvd-t1.conf"
    sustituto "$T/optimizar-cvd-t1.conf" "$T/stub" || mal "no genera el sustituto"
    [ "$(grep -c 'set \$cvdg_t1_clave \$cvd_t1_clave;' "$T/stub")" = 2 ] || mal "el sustituto no pone la clave"
    grep -qF 'proxy_set_header X-Cvd-Clave $cvdg_t1_clave;' "$T/stub" || mal "el sustituto no manda la clave"
    sed -i '/clave-/d' "$T/optimizar-cvd-t1.conf"
    sustituto "$T/optimizar-cvd-t1.conf" "$T/stub" || mal "no genera el sustituto de un borde anterior"
    [ "$(grep -c 'set \$cvdg_t1_clave "";' "$T/stub")" = 2 ] || mal "el sustituto de un borde anterior queda mal"
    GUARDIA_LIB=$T/lib
    cvd_guardia_actualizar && [ ! -e "$T/lib/guardia.sh" ] || mal "instala una guardia donde no la había"
    mkdir "$T/lib"
    echo vieja > "$T/lib/guardia.sh"
    cvd_guardia_actualizar || mal "no renueva la guardia"
    grep -q '^curl_clave() {' "$T/lib/guardia.sh" || mal "la guardia instalada sigue siendo la de antes"
    mkdir -p "$T/w/sitio/logs"
    echo '    proxy_pass http://127.0.0.1:8092;' > "$T/w/sitio/vhost.conf"
    echo '    proxy_pass http://127.0.0.1:8092;' > "$T/w/optimizar-cvd-t1.conf"
    echo '    # proxy_pass http://127.0.0.1:8092;' > "$T/w/comentado.conf"
    echo '    proxy_pass http://127.0.0.1:80920;' > "$T/w/otro-puerto.conf"
    echo '    GET http://127.0.0.1:8092/' > "$T/w/sitio/logs/access"
    r=$(cvd_otros_al_origen 8092 "$T/w" "$T/no-existe")
    [ "$r" = "$T/w/sitio/vhost.conf" ] || mal "quién apunta al origen: $r"
    grep -qF 'otros=$(cvd_otros_al_origen "${CVD_ORIGEN##*:}"' "$AQUI/piezas/cvd.sh" || mal "el instalador no lo mira"
    grep -qF 'cvd_guardia_actualizar || cvd_deshacer' "$AQUI/piezas/cvd.sh" || mal "el instalador no renueva la guardia"
    grep -qF 'puertas=$(cvd_puertas) || cvd_deshacer' "$AQUI/piezas/cvd.sh" || mal "el instalador no comprueba las puertas"
    CVD_CONTROL=c CVD_ORIGEN=o CVD_HOST=h CVD_CREA_ORIGEN=1
    cvd_sin_clave() { echo 403; }
    cvd_curl() { echo 200; }
    cvd_puertas >/dev/null || mal "da por malas unas puertas buenas"
    cvd_sin_clave() { echo 200; }
    ! cvd_puertas >/dev/null || mal "no ve un control abierto"
    cvd_sin_clave() { case "$*" in *http://c/*) echo 403 ;; *) echo 200 ;; esac; }
    ! cvd_puertas >/dev/null || mal "no ve un origen abierto"
)
if r=$(prueba_clave_guardia 2>&1); then
    si "la guardia njs usa la clave interna y se renueva al instalar"
else
    no "clave interna y guardia njs: $r"
fi

# Robots (08/12/2026). Los buscadores pueden salir de la copia compartida (opción, solo si la tienda les pinta lo mismo);
# las familias de agentes de IA tienen un tope de páginas por segundo; el calentador no aprende lo que piden los robots.
prueba_robots() (
    mal() { echo "$*"; cat "$T/salida" 2>/dev/null; exit 1; }
    T=$(mktemp -d)
    trap 'rm -rf "$T"' EXIT
    n=prueba js=$T/cvd.js conf=$T/cvd.conf log=$T/aprende.log rutas='' cod_br='' br_f='' br_p='' webp_up='' webp_mapa=''
    regla='' cab='' limpia=''
    CVD_NCUBOS=64 CVD_IDIOMAS='es|en' CVD_OPT=/opt/optimizar/cvd CVD_ORIGEN=127.0.0.1:8081 CVD_BORDE=127.0.0.1:8082
    CVD_CONTROL=127.0.0.1:8083 CVD_COMPRESOR=127.0.0.1:8084 CVD_COMPRESOR_HTML=127.0.0.1:8085 CVD_DIRECTO=127.0.0.1:8086
    CVD_CACHE=/var/cache/nginx/cvd-prueba CVD_TAMANO=1g CVD_ARGS='' CVD_CUERPO=1m CVD_HOST=tienda.test CVD_TOPE=1m
    CVD_OPT_CLAVE=00000000 CVD_OPT_TXT='' CVD_PAGINAS='' CVD_GEO=0
    mapa_de() { awk -v m="$1 {" 'index($0, m) { d = 1 } d { print } d && /^}/ { exit }' "$T/cvd.conf"; }

    # Las opciones.
    declare -A OP=()
    op() { printf '%s' "${OP[$1]:-}"; }
    tiene() { [ -n "${OP[$1]+x}" ]; }
    falta() { echo "$*" >> "$T/faltas"; }
    cvd_opciones_robots
    [ "$CVD_BUSCADORES" = no ] && [ "$CVD_LIMITE_IA" = 1 ] && [ "$CVD_UN_DISP" = 0 ] || mal "valores de serie: $CVD_BUSCADORES $CVD_LIMITE_IA $CVD_UN_DISP"
    [[ ",$CVD_BUSCADORES_LISTA," == *,Googlebot,* && ",$CVD_LIMITE_IA_LISTA," == *,meta-external,* ]] || mal "las listas de serie"
    [[ ",$CVD_LIMITE_IA_LISTA," != *facebookexternalhit* && ",$CVD_LIMITE_IA_LISTA," != *ChatGPT-User* ]] ||
        mal "al compartir un enlace o preguntar una persona a un asistente no se les limita"
    [ ! -e "$T/faltas" ] || mal "se queja sin opciones: $(cat "$T/faltas")"
    OP=([buscadores]=quiza [buscadores-lista]='Googlebot|.*' [limite-ia]=-1 [limite-ia-agentes]='a b')
    cvd_opciones_robots
    [ "$(wc -l < "$T/faltas")" = 4 ] && [ "$CVD_BUSCADORES" = no ] && [ "$CVD_LIMITE_IA" = 0 ] || mal "no rechaza opciones malas"
    OP=([buscadores]=si [limite-ia]=2 [un-dispositivo]='')
    cvd_opciones_robots
    [ "$CVD_BUSCADORES" = si ] && [ "$CVD_LIMITE_IA" = 2 ] && [ "$CVD_UN_DISP" = 1 ] || mal "no lee las opciones"

    # El borde de serie: tres dispositivos, ningún robot con la copia.
    OP=()
    cvd_opciones_robots
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "no se rellena"
    r=$(mapa_de '$cvd_prueba_disp')
    [[ "$r" == *' t;'*' m;'* ]] || mal "de serie faltan los tres dispositivos: $r"
    [ "$(mapa_de '$cvd_prueba_robot' | grep -c '" 0;')" = 0 ] || mal "de serie ningún robot recibe la copia"
    # Sin --buscadores, el compresor pide donde siempre y no queda nada de lo suyo.
    [ "$(grep -c 'proxy_pass http://cvd_prueba_paginas;' "$T/cvd.conf")" = 1 ] || mal "sin buscadores el compresor no pide a cvd_prueba_paginas"
    if grep -E '_busca|_sinopt|_pag\b' "$T/cvd.conf" > "$T/salida"; then mal "sin --buscadores queda algo suyo"; fi
    grep -F 'limit_req_zone $cvd_prueba_ia zone=cvdia_prueba:1m rate=1r/s;' "$T/cvd.conf" > /dev/null || mal "falta la zona de IA"
    [ "$(grep -c 'limit_req zone=cvdia_prueba burst=5 nodelay;' "$T/cvd.conf")" = 2 ] || mal "el tope de IA va en la caché y en las visitas directas"
    r=$(awk '/^    location \/ \{/ || /^    location @cvd_prueba_directa \{/ { d = 1; hay = 0 }
        d && /limit_req zone=cvdia_prueba/ { hay = 1 }
        d && /^    }/ { if (hay) n++; d = 0 }
        END { print n + 0 }' "$T/cvd.conf")
    [ "$r" = 2 ] || mal "el tope de IA no está en las dos ubicaciones del borde: $r"

    # Con buscadores y un solo dispositivo.
    OP=([buscadores]=si [un-dispositivo]='' [limite-ia]=0)
    cvd_opciones_robots
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "no se rellena con las opciones"
    r=$(mapa_de '$cvd_prueba_disp')
    [[ "$r" == *'default d;'* && "$r" != *' t;'* && "$r" != *' m;'* ]] || mal "--un-dispositivo no deja una sola copia: $r"
    if grep -E 'cvdia_|_ia \{' "$T/cvd.conf" > "$T/salida"; then mal "--limite-ia=0 y queda puesto"; fi
    [ -n "$PHP_PRUEBA" ] || exit 0

    # Los mapas, evaluados como Nginx: gana la primera expresión que casa.
    OP=([buscadores]=si)
    cvd_opciones_robots
    ( cvd_pintar_borde ) > "$T/salida" 2>&1 || mal "no se rellena con --buscadores=si"
    cat > "$T/mapa.php" <<'FIN'
<?php
$conf = file_get_contents($argv[1]);
$casos = [
    'robot' => [['Mozilla/5.0 (compatible; Googlebot/2.1)', '0'], ['Mozilla/5.0 (compatible; bingbot/2.0)', '0'],
        ['meta-externalagent/1.1', '1'], ['Mozilla/5.0 (compatible; GPTBot/1.2)', '1'], ['Mozilla/5.0 (compatible; SemrushBot/7)', '1'],
        ['Mozilla/5.0 Chrome/140', '0']],
    'ia' => [['meta-externalagent/1.1', 'meta-external'], ['meta-webindexer/1.0', 'meta-webindexer'],
        ['Mozilla/5.0 (compatible; GPTBot/1.2)', 'gptbot'], ['facebookexternalhit/1.1', ''], ['ChatGPT-User/1.0', ''],
        ['Mozilla/5.0 (compatible; Googlebot/2.1)', ''], ['Mozilla/5.0 Chrome/140', '']],
    'aprende' => [[':Mozilla/5.0 Chrome/140', '1'], [':Mozilla/5.0 (compatible; Googlebot/2.1)', '0'],
        [':meta-externalagent/1.1', '0'], [':facebookexternalhit/1.1', '0'], ['1:Mozilla/5.0 Chrome/140', '0'],
        [':' . str_repeat('bo cra spi met ', 600), '1']],
];
foreach ($casos as $mapa => $lista) {
    if (!preg_match('/\$cvd_prueba_' . $mapa . ' \{\n(.*?)\n\}/s', $conf, $b)) {
        exit("falta el mapa $mapa\n");
    }
    preg_match('/^\s*default\s+"?([^";]*)"?;/m', $b[1], $d);
    preg_match_all('/^\s*"~\*(.*)"\s+"?([^";]*)"?;/m', $b[1], $reglas, PREG_SET_ORDER);
    foreach ($lista as [$valor, $esperado]) {
        $sale = $d[1];
        foreach ($reglas as $r) {
            $casa = preg_match('#' . $r[1] . '#i', $valor);
            if ($casa === false) {
                exit("$mapa: la expresión se pasa de coste\n");
            }
            if ($casa) {
                $sale = $r[2];
                break;
            }
        }
        if ($sale !== $esperado) {
            exit("$mapa con «" . substr($valor, 0, 60) . "»: sale «{$sale}» y tocaba «{$esperado}»\n");
        }
    }
}
echo 'bien';
FIN
    r=$("$PHP_PRUEBA" "$T/mapa.php" "$T/cvd.conf")
    [ "$r" = bien ] || mal "$r"
    # Los buscadores leen la copia, pero si no la hay no fabrican ninguna: sin optimizador y sin guardar.
    grep -F 'map $http_user_agent $cvd_prueba_busca {' "$T/cvd.conf" > /dev/null || mal "falta el mapa de buscadores"
    grep -F 'proxy_set_header X-Cvd-Sin-Optimizar $cvd_prueba_busca;' "$T/cvd.conf" > /dev/null || mal "el borde no avisa de que es un buscador"
    grep -E '^ *proxy_no_cache .* \$cvd_prueba_busca;' "$T/cvd.conf" > /dev/null || mal "lo que pide un buscador se guardaría sin optimizar"
    grep -F 'proxy_pass http://$cvd_prueba_pag;' "$T/cvd.conf" > /dev/null || mal "el compresor no se salta el optimizador"
    r=$(mapa_de '$cvd_prueba_pag')
    [[ "$r" == *'default cvd_prueba_paginas;'*'1 cvd_prueba_sinopt;'* ]] || mal "a dónde va cada cual: $r"
    if grep -E '^ *proxy_cache_bypass .*_busca' "$T/cvd.conf" > "$T/salida"; then mal "un buscador tiene que leer la copia"; fi

    # La comparación de páginas.
    comparar() { "$PHP_PRUEBA" "$PLANTILLAS/cvd-comparar.php" "$T/a" "$T/b" "$T/c" | tr -d '\r\n'; }
    pagina() { printf '<html><!-- %s --><input name="token" value="%s"><script nonce="%s">var t=%s, k="%s";</script><p>%s</p></html>' "$@"; }
    pagina uno AAAAbbbbCCCCddddEEEEffff n1 1796000001 0123456789abcdef Precio > "$T/a"
    pagina dos GGGGhhhhIIIIjjjjKKKKllll n2 1796000999 fedcba9876543210 Precio > "$T/b"
    cp "$T/b" "$T/c"
    [ "$(comparar)" = igual ] || mal "los testigos y las horas cuentan como diferencia"
    printf '<span data-target="#top_sub_menu_27406"></span><div id="top_sub_menu_27406">M</div>' | tee "$T/a" > /dev/null
    printf '<span data-target="#top_sub_menu_91794"></span><div id="top_sub_menu_91794">M</div>' | tee "$T/b" "$T/c" > /dev/null
    [ "$(comparar)" = igual ] || mal "los desplegables numerados al azar del menú cuentan como diferencia"
    printf '<label for="facet_input_5310_0"></label><ul id="facet_9"></ul><p id="facet_label_8023"></p><i id="slider-range_8023"></i><div data-slider-id="83465">F</div>' | tee "$T/a" > /dev/null
    printf '<label for="facet_input_41524_0"></label><ul id="facet_777"></ul><p id="facet_label_2689"></p><i id="slider-range_2689"></i><div data-slider-id="56994">F</div>' | tee "$T/b" "$T/c" > /dev/null
    [ "$(comparar)" = igual ] || mal "los filtros numerados al azar cuentan como diferencia"
    printf '<label for="facet_input_41524_0"></label><ul id="facet_777"></ul><p id="facet_label_2689"></p><i id="slider-range_2689"></i><div data-slider-id="56994">G</div>' > "$T/c"
    [ "$(comparar)" = distinta ] || mal "al quitar los números al azar se pierde lo que de verdad cambia"
    pagina dos GGGGhhhhIIIIjjjjKKKKllll n2 1796000999 fedcba9876543210 Robot > "$T/c"
    [ "$(comparar)" = distinta ] || mal "no ve que la página es otra"
    cp "$T/c" "$T/b"
    [ "$(comparar)" = inestable ] || mal "compara contra una página que cambia sola"
    # Lo que ponen al azar la analítica y los rompecachés de los guiones, visto en cuatro tiendas (08/12/2026).
    analitica() {
        printf '<script>d=[{"event_id":"ps_view_%s"}];w=JSON.parse(atob(\x27%s\x27));</script><script src="/m.js?%s"></script>' \
            "$1" "$(printf '{"eventId":"ps_viewcategory_%s","n":"%s"}' "$1" "$2" | base64 | tr -d '\n')" "$3"
    }
    analitica 9c7ee8fc Mesa 9115 > "$T/a"
    analitica 92731c3d Mesa 3048 > "$T/b"
    analitica 0319dda3 Mesa 6715 > "$T/c"
    [ "$(comparar)" = igual ] || mal "los identificadores de la analítica cuentan como diferencia"
    analitica 0319dda3 Silla 6715 > "$T/c"
    [ "$(comparar)" = distinta ] || mal "no ve lo que cambia dentro del atob"

    # Sin número en la dirección también hay categoría de muestra.
    (
        CVD_PORTADA=/ CVD_HOST=tienda.test CVD_PROTO=https CVD_ORIGEN=origen
        cvd_curl_origen() {
            case "${!#}" in
            http://origen/) printf '<a href="https://tienda.test/contacto">c</a><a href="https://tienda.test/zapatillas/">z</a><a href="https://tienda.test/balon.html">b</a>\n' ;;
            http://origen/zapatillas/) printf '<body class="x" id="category">\n' ;;
            *) printf '<body id="cms">\n' ;;
            esac
        }
        [ "$(cvd_muestras | tr '\n' ' ')" = '/ /zapatillas/ /balon.html ' ]
    ) || mal "en una tienda sin número en las direcciones no encuentra la categoría"

    # La decisión tras instalar.
    PHP_CLI=$PHP_PRUEBA CVD_ORIGEN=origen CVD_COMPRESOR_HTML=compresor
    cvd_muestras() { printf '/\n/3-ropa\n'; }
    cvd_pedir_muestra() {
        local texto=Precio
        case "$caso:$3" in
        distinta:*Googlebot* | movil:*iPhone*) texto=Otra ;;
        inestable:*) texto="Otra vez ${4##*/}" ;;
        vetado:*Googlebot*) echo 403; return ;;
        esac
        printf '<p>%s</p>' "$texto" > "$4"
        echo 200
    }
    for caso in igual:igual distinta:distinta vetado:distinta inestable:nosesabe; do
        esperado=${caso#*:} caso=${caso%:*}
        r=$(cvd_comparar_agentes origen 'compatible; Googlebot/2.1')
        [ "${r%% *}" = "$esperado" ] || mal "comparar agentes en el caso $caso: $r"
    done
    aviso() { echo "AVISO $*"; }
    bien() { echo "BIEN $*"; }
    decir() { echo "$*"; }
    cvd_pintar_borde() { echo REPINTADO; }
    nginx_probar_y_recargar() { return 0; }
    caso=igual CVD_BUSCADORES=si CVD_UN_DISP=0 CVD_BUSCADORES_LISTA=Googlebot,bingbot,Applebot
    cvd_mirar_robots > "$T/salida"
    [ "$CVD_BUSCADORES" = si ] && grep -q -- '--un-dispositivo' "$T/salida" || mal "con páginas iguales: se queda y propone"
    [ "$CVD_UN_DISP" = 0 ] || mal "--un-dispositivo se propone, no se aplica"
    for caso in distinta vetado inestable; do
        CVD_BUSCADORES=si CVD_BUSCADORES_LISTA=Googlebot
        cvd_mirar_robots > "$T/salida"
        [ "$CVD_BUSCADORES" = no ] && grep -q REPINTADO "$T/salida" || mal "caso $caso: los buscadores siguen con la copia"
    done
    # Uno que pinta distinto no se lleva por delante a los demás (una tienda real, 08/12/2026: solo cambiaba para bingbot).
    caso=distinta CVD_BUSCADORES=si CVD_BUSCADORES_LISTA=Googlebot,bingbot
    cvd_mirar_robots > "$T/salida"
    [ "$CVD_BUSCADORES:$CVD_BUSCADORES_LISTA" = si:bingbot ] && grep -q REPINTADO "$T/salida" ||
        mal "con un buscador distinto: $CVD_BUSCADORES:$CVD_BUSCADORES_LISTA"
    caso=distinta CVD_BUSCADORES=forzar
    cvd_mirar_robots > "$T/salida"
    [ "$CVD_BUSCADORES" = forzar ] || mal "forzar no se discute"
    caso=movil CVD_BUSCADORES=no
    cvd_mirar_robots > "$T/salida"
    ! grep -q -- '--un-dispositivo' "$T/salida" || mal "propone una sola copia con el móvil distinto"
    grep -qF 'cvd_mirar_robots' <(awk '/^cvd_instalar\(\)/ { d = 1 } d' "$AQUI/piezas/cvd.sh") || mal "el instalador no lo llama"

    # La web pública tiene que dejar pasar a los robots (dos tiendas reales, 08/12/2026).
    printf 'map $http_user_agent $cvd_prueba_busca {\n    default "";\n    "~*(bingbot|Googlebot)" 1;\n}\n' > "$T/borde.conf"
    curl() {
        local a="$*"
        case "$publico:$a" in
        fuera:*bingbot* | apagada:*) printf 'HTTP/2 200\r\ncache-control: no-store\r\n' ;;
        *) printf 'HTTP/2 200\r\nx-cvd-optimizada: css 1\r\n' ;;
        esac
    }
    publico=fuera
    cvd_mirar_publico tienda.test "$T/borde.conf" > "$T/salida"
    grep -q 'AVISO bingbot no recibe la copia' "$T/salida" || mal "no avisa de que la web pública deja fuera a los robots"
    for publico in dentro apagada; do
        cvd_mirar_publico tienda.test "$T/borde.conf" > "$T/salida"
        [ ! -s "$T/salida" ] || mal "avisa sin motivo ($publico)"
    done
    publico=fuera
    cvd_mirar_publico tienda.test /dev/null > "$T/salida"
    [ ! -s "$T/salida" ] || mal "avisa sin buscadores activados"
    grep -qF 'cvd_mirar_publico "$E_HOST"' <(awk '/^cvd_estado\(\)/ { d = 1 } d' "$AQUI/piezas/cvd.sh") || mal "estado no lo mira"
)
if r=$(prueba_robots 2>&1); then
    si "robots: buscadores con copia solo si reciben lo mismo, tope a los agentes de IA y un dispositivo opcional"
else
    no "robots: $r"
fi

echo
if [ "$MAL" -gt 0 ]; then
    echo "$MAL prueba(s) fallan"
    exit 1
fi
echo "todas bien"
