# Funciones comunes de optimizar.sh. No se ejecuta sola: la carga optimizar.sh.
#
# Todo lo que se toca se copia antes en /var/lib/optimizar/copias/<ruta> (solo la primera vez: la copia es siempre el
# original) y cada pieza apunta lo que ha hecho en /var/lib/optimizar/<pieza>.estado, para que «quitar» deje el
# servidor exactamente como estaba.

ESTADO_DIR=${OPTIMIZAR_ESTADO:-/var/lib/optimizar}
COPIAS_DIR=$ESTADO_DIR/copias
ETC_DIR=/etc/optimizar
OPT_DIR=/opt/optimizar
NOS=0

if [ -t 1 ]; then
    C_V=$'\e[32m'; C_A=$'\e[33m'; C_R=$'\e[31m'; C_N=$'\e[1m'; C_0=$'\e[0m'
else
    C_V=''; C_A=''; C_R=''; C_N=''; C_0=''
fi

decir() { printf '%s\n' "$*"; }
paso() { printf '%s==> %s%s\n' "$C_N" "$*" "$C_0"; }
bien() { printf '  %sok%s     %s\n' "$C_V" "$C_0" "$*"; }
aviso() { printf '  %sAVISO%s  %s\n' "$C_A" "$C_0" "$*"; }
# Un problema que impide instalar: se cuenta y se sigue mirando (comprobar enseña todos de una vez).
falta() { printf '  %sNO%s     %s\n' "$C_R" "$C_0" "$*"; NOS=$((NOS + 1)); }
# Un problema que corta la ejecución en el acto.
fallo() { printf '  %sNO%s     %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
# Falta una opción sin la que la pieza no se puede mirar. Si se están mirando todas las piezas sin haberlas pedido
# («optimizar.sh comprobar» a secas), es solo un aviso: no impide instalar las demás.
sin_opcion() {
    if [ "${TODAS:-0}" = 1 ]; then
        aviso "$* (sin eso no se mira más)"
    else
        falta "$*"
    fi
}

# --- Opciones ----------------------------------------------------------------------------------------------------------
declare -A OPT=()
declare -A CONOCIDAS=()
RUTAS_EXTRA=()
POSICIONALES=()

leer_opciones() {
    local a k v
    for a in "$@"; do
        case "$a" in
        --*=*) k=${a%%=*}; k=${k#--}; v=${a#*=} ;;
        --*) k=${a#--}; v=1 ;;
        *) POSICIONALES+=("$a"); continue ;;
        esac
        if [ -z "${CONOCIDAS[$k]:-}" ]; then
            fallo "opción desconocida: --$k (optimizar.sh --ayuda)"
        fi
        if [ "$k" = ruta-extra ]; then
            RUTAS_EXTRA+=("$v")
        else
            OPT[$k]=$v
        fi
    done
}

op() { printf '%s' "${OPT[$1]:-${2:-}}"; }
tiene() { [ -n "${OPT[$1]:-}" ]; }

# confirmar "pregunta": --si responde que sí; sin terminal y sin --si, no se hace nada.
confirmar() {
    if tiene si; then
        return 0
    fi
    if [ ! -t 0 ]; then
        fallo "hace falta confirmar «$1»: sin terminal, repite con --si"
    fi
    local r
    read -r -p "  $1 [s/N] " r
    [[ "$r" =~ ^[sSyY] ]]
}

requiere_root() {
    if [ "$(id -u)" != 0 ]; then
        fallo "hay que ejecutarlo como root (sudo)"
    fi
}

# --- Copias y estado ---------------------------------------------------------------------------------------------------
copia() {
    local f=$1 d=$COPIAS_DIR$1
    if [ -e "$d" ] || [ -e "$d.no-existia" ]; then
        return 0
    fi
    mkdir -p "$(dirname "$d")"
    chmod 700 "$ESTADO_DIR" "$COPIAS_DIR"
    if [ -e "$f" ]; then
        cp -a "$f" "$d"
    else
        : > "$d.no-existia"
    fi
}

# reponer /ruta: deja el fichero como estaba antes de la primera copia (o lo borra si no existía) y olvida la copia.
reponer() {
    local f=$1 d=$COPIAS_DIR$1
    if [ -e "$d.no-existia" ]; then
        rm -f "$f" "$d.no-existia"
    elif [ -e "$d" ]; then
        cp -a "$d" "$f"
        rm -f "$d"
    fi
}

tiene_copia() { [ -e "$COPIAS_DIR$1" ] || [ -e "$COPIAS_DIR$1.no-existia" ]; }

estado_poner() {
    local f=$ESTADO_DIR/$1.estado
    mkdir -p "$ESTADO_DIR"
    chmod 700 "$ESTADO_DIR"
    touch "$f"
    chmod 600 "$f"
    grep -v "^E_$2=" "$f" > "$f.tmp" || true
    printf 'E_%s=%q\n' "$2" "$3" >> "$f.tmp"
    mv -f "$f.tmp" "$f"
}

# estado_leer pieza: carga sus variables E_*; falla si la pieza no está puesta.
estado_leer() {
    local f=$ESTADO_DIR/$1.estado
    if [ ! -f "$f" ]; then
        return 1
    fi
    # Sin restos de la última pieza leída.
    unset "${!E_@}"
    # shellcheck disable=SC1090
    . "$f"
}

estado_borrar() { rm -f "$ESTADO_DIR/$1.estado"; }

# --- Detección ---------------------------------------------------------------------------------------------------------
# PHP-FPM de la distribución: versión, carpetas, servicio y binarios. Con más de uno en marcha hay que decir cuál (--php).
# pool_de_la_tienda CARPETA [RAIZ]: el fichero de pool que se supone si no se dice --php-pool. Por este orden: el único
# cuyo usuario es el dueño de la tienda; www.conf; el único que haya. Si no se puede saber, www.conf (y se pedirá).
pool_de_la_tienda() {
    local dir=$1 raiz=${2:-} dueno='' f suyos=() todos=()
    if [ -n "$raiz" ] && [ -f "$raiz/index.php" ]; then
        dueno=$(stat -c %U "$raiz/index.php" 2>/dev/null || true)
    fi
    for f in "$dir"/*.conf; do
        [ -f "$f" ] || continue
        todos+=("$f")
        if [ -n "$dueno" ] && awk -F= -v u="$dueno" '$1 ~ /^[ \t]*user[ \t]*$/ { v = $2; gsub(/[ \t\r"]/, "", v)
            if (v == u) si = 1 } END { exit !si }' "$f"; then
            suyos+=("$f")
        fi
    done
    if [ "${#suyos[@]}" -eq 1 ]; then
        printf '%s' "${suyos[0]}"
    elif [ ! -f "$dir/www.conf" ] && [ "${#todos[@]}" -eq 1 ]; then
        printf '%s' "${todos[0]}"
    else
        printf '%s' "$dir/www.conf"
    fi
}

# --- Paneles de alojamiento (Plesk, cPanel) ----------------------------------------------------------------------------
# En un panel, el PHP-FPM de la tienda no es el de la distribución: cada versión cuelga de la carpeta del panel, con su
# servicio, sus binarios y un pool por dominio que el panel REHACE solo (cualquier cambio a mano se pierde). Las rutas
# son variables para poder cambiarlas en las pruebas.
PLESK_MARCADOR=${PLESK_MARCADOR:-/usr/local/psa/version}
PLESK_VHOSTS=${PLESK_VHOSTS:-/var/www/vhosts}
PLESK_PHP=${PLESK_PHP:-/opt/plesk/php}
CPANEL_MARCADOR=${CPANEL_MARCADOR:-/usr/local/cpanel/version}
CPANEL_HOMES=${CPANEL_HOMES:-/home}
CPANEL_PHP=${CPANEL_PHP:-/opt/cpanel}

# detectar_panel: PANEL=plesk|cpanel|'' (y PANEL_DOMINIO o PANEL_USUARIO) según dónde está la tienda: hace falta el panel
# instalado Y la tienda en su carpeta de webs (una tienda a mano en un servidor con panel sigue siendo «sin panel»).
# --panel=no lo ignora.
detectar_panel() {
    local r
    PANEL='' PANEL_DOMINIO='' PANEL_USUARIO=''
    if [ "$(op panel auto)" = no ]; then
        return 0
    fi
    r=$(op raiz '')
    r=${r%/}/
    if [ -f "$PLESK_MARCADOR" ] && [[ "$r" =~ ^"$PLESK_VHOSTS"/([^/]+)/ ]] && [ "${BASH_REMATCH[1]}" != system ]; then
        PANEL=plesk
        PANEL_DOMINIO=${BASH_REMATCH[1]}
    elif [ -f "$CPANEL_MARCADOR" ] && [[ "$r" =~ ^"$CPANEL_HOMES"[0-9]*/([^/]+)/ ]]; then
        PANEL=cpanel
        PANEL_USUARIO=${BASH_REMATCH[1]}
    fi
}

# pool_es_de FICHERO USUARIO: ¿tiene el fichero de pool una línea «user = USUARIO»?
pool_es_de() {
    awk -F= -v u="$2" '$1 ~ /^[ \t]*user[ \t]*$/ { v = $2; gsub(/[ \t\r"]/, "", v); if (v == u) si = 1 } END { exit !si }' "$1"
}

# php_del_panel: PHP_* de la versión de PHP-FPM que el panel da a esta tienda. Se busca su pool por el dueño de la tienda
# (los dos paneles hacen un usuario de sistema por web) y de su carpeta salen la versión, el servicio y los binarios.
# --php, --php-pool, --php-servicio, --php-fpm-bin, --php-ini, --php-confd y --php-cli mandan sobre lo que se encuentre.
php_del_panel() {
    local raiz dueno='' f v='' base='' lista=() pools=() d=''
    raiz=$(op raiz '')
    if [ -f "$raiz/index.php" ]; then
        dueno=$(stat -c %U "$raiz/index.php" 2>/dev/null || true)
    fi
    if tiene php-pool; then
        pools=("$(op php-pool)")
    elif [ -n "$dueno" ]; then
        case $PANEL in
        plesk) lista=("$PLESK_PHP"/*/etc/php-fpm.d/*.conf "$PLESK_VHOSTS/system/$PANEL_DOMINIO/etc/php-fpm.conf") ;;
        cpanel) lista=("$CPANEL_PHP"/ea-php*/root/etc/php-fpm.d/*.conf) ;;
        esac
        for f in "${lista[@]}"; do
            if [ -f "$f" ] && pool_es_de "$f" "$dueno"; then
                pools+=("$f")
            fi
        done
    fi
    if tiene php; then
        v=$(op php)
    elif [ "${#pools[@]}" -ge 1 ]; then
        case $PANEL in
        plesk) [[ "${pools[0]}" =~ ^"$PLESK_PHP"/([0-9]+\.[0-9]+)/ ]] && v=${BASH_REMATCH[1]} ;;
        cpanel) [[ "${pools[0]}" =~ /ea-php([0-9])([0-9]+)/ ]] && v=${BASH_REMATCH[1]}.${BASH_REMATCH[2]} ;;
        esac
    fi
    if [ "${#pools[@]}" -gt 1 ]; then
        for f in "${pools[@]}"; do d="$d ${f}"; done
        fallo "$PANEL: hay varios pools del usuario «$dueno» ($d ): elige el de la tienda con --php-pool=FICHERO"
    fi
    if [ -z "$v" ] || [[ ! "$v" =~ ^[0-9]+\.[0-9]+$ ]]; then
        fallo "$PANEL: no encuentro el pool de PHP-FPM de la tienda (dueño «${dueno:-?}»): dilo con --php=X.Y y --php-pool=FICHERO"
    fi
    PHP_V=$v
    case $PANEL in
    plesk) base=$PLESK_PHP/$v ;;
    cpanel) base=$CPANEL_PHP/ea-php${v//./}/root ;;
    esac
    if [ ! -d "$base" ]; then
        fallo "$PANEL: no existe $base para PHP $v (--php=X.Y, o --php-fpm-bin, --php-cli, --php-ini, --php-confd y --php-servicio)"
    fi
    if [ "$PANEL" = plesk ]; then
        PHP_FPM_BIN=$(op php-fpm-bin "$base/sbin/php-fpm")
        PHP_CLI=$(op php-cli "$base/bin/php")
        PHP_SERVICIO=$(op php-servicio "plesk-php${v//./}-fpm")
    else
        PHP_FPM_BIN=$(op php-fpm-bin "$base/usr/sbin/php-fpm")
        PHP_CLI=$(op php-cli "$base/usr/bin/php")
        PHP_SERVICIO=$(op php-servicio "ea-php${v//./}-php-fpm")
    fi
    PHP_INI_FPM=$(op php-ini "$base/etc/php.ini")
    PHP_CONFD=$(op php-confd "$base/etc/php.d")
    PHP_POOL=${pools[0]:-}
    PHP_SERVICIO=${PHP_SERVICIO%.service}
    if [ -z "$PHP_POOL" ]; then
        fallo "$PANEL: no encuentro el pool de PHP $v de la tienda (dueño «${dueno:-?}»): dilo con --php-pool=FICHERO"
    fi
    aviso "$PANEL: PHP $v, pool $PHP_POOL, servicio $PHP_SERVICIO. El panel rehace los pools: no se toca ninguno (la marca va por --marca=origen)"
}

detectar_php() {
    if [ -n "${PHP_V:-}" ]; then
        return 0
    fi
    local vs
    detectar_panel
    if [ -n "$PANEL" ]; then
        php_del_panel
        return 0
    fi
    if tiene php; then
        PHP_V=$(op php)
    elif [ -n "${PHP_V_ANTERIOR:-}" ]; then
        PHP_V=$PHP_V_ANTERIOR
    else
        vs=$(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null |
            awk '{print $1}' | sed -n 's/^php\([0-9]\.[0-9]\)-fpm\.service$/\1/p' | sort -u)
        # Con la pieza php-compilado puesta, el de la distribución está parado: la versión es la que se apuntó, que
        # cuenta aunque haya otras en marcha (si no, se elegiría la de otra web).
        if [ -f "$ESTADO_DIR/php-compilado.estado" ] &&
            { [ -z "$vs" ] || systemctl is-active --quiet optimizar-php-fpm 2>/dev/null; }; then
            vs=$(printf '%s\n%s\n' "$vs" "$(sed -n 's/^E_V=//p' "$ESTADO_DIR/php-compilado.estado")" | sed '/^$/d' | sort -u)
            if grep -q '^E_RHEL=1$' "$ESTADO_DIR/php-compilado.estado"; then
                PHP_RHEL=1
            fi
        fi
        if [ -z "$vs" ] && systemctl is-active --quiet php-fpm 2>/dev/null; then
            vs=$(php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;' 2>/dev/null || true)
            PHP_RHEL=1
        fi
        if [ -z "$vs" ]; then
            fallo "no encuentro PHP-FPM en marcha: dilo con --php=8.3 (y --php-confd, --php-pool, --php-servicio)"
        fi
        if [ "$(printf '%s\n' "$vs" | wc -l)" -gt 1 ]; then
            fallo "hay varios PHP-FPM en marcha ($(printf '%s' "$vs" | tr '\n' ' ')): elige uno con --php=X.Y"
        fi
        PHP_V=$vs
    fi
    if [[ ! "$PHP_V" =~ ^[0-9]+\.[0-9]+$ ]]; then
        fallo "--php debe ser X.Y (por ejemplo 8.3)"
    fi
    if [ -n "${PHP_RHEL:-}" ] || [ -d /etc/php-fpm.d ]; then
        PHP_CONFD=$(op php-confd /etc/php.d)
        PHP_POOL=$(op php-pool "${PHP_POOL_ANTERIOR:-$(pool_de_la_tienda /etc/php-fpm.d "$(op raiz '')")}")
        PHP_SERVICIO=$(op php-servicio php-fpm)
        PHP_FPM_BIN=/usr/sbin/php-fpm
        PHP_CLI=$(op php-cli /usr/bin/php)
        PHP_INI_FPM=/etc/php.ini
    else
        PHP_CONFD=$(op php-confd "/etc/php/$PHP_V/fpm/conf.d")
        PHP_POOL=$(op php-pool "${PHP_POOL_ANTERIOR:-$(pool_de_la_tienda "/etc/php/$PHP_V/fpm/pool.d" "$(op raiz '')")}")
        PHP_SERVICIO=$(op php-servicio "php$PHP_V-fpm")
        PHP_FPM_BIN=/usr/sbin/php-fpm$PHP_V
        PHP_CLI=$(op php-cli "/usr/bin/php$PHP_V")
        PHP_INI_FPM=/etc/php/$PHP_V/fpm/php.ini
    fi
    PHP_FPM_BIN=$(op php-fpm-bin "$PHP_FPM_BIN")
    PHP_INI_FPM=$(op php-ini "$PHP_INI_FPM")
    PHP_SERVICIO=${PHP_SERVICIO%.service}
}

# php_compilado_sirve SERVICIO: ¿sirve la unidad optimizar-php-fpm (pieza php-compilado) lo que servía SERVICIO? Solo
# sustituye al servicio apuntado en su estado: los demás PHP-FPM del servidor (otra versión) siguen con el suyo.
php_compilado_sirve() {
    local sustituido
    systemctl is-active --quiet optimizar-php-fpm 2>/dev/null || return 1
    if [ "${1%.service}" = optimizar-php-fpm ]; then
        return 0
    fi
    sustituido=$(estado_leer php-compilado >/dev/null 2>&1 && printf '%s' "${E_SERVICIO:-}")
    [ -z "$sustituido" ] || [ "${1%.service}" = "$sustituido" ]
}

# php_anterior: al instalar encima sin --php, el PHP y el pool de la vez anterior (con el estado de la instancia ya
# leído), siempre que ese PHP siga sirviendo. Con varios en marcha no hay que volver a decirlos.
php_anterior() {
    local v=${E_PHP_V:-} servicio=${E_PHP_SERVICIO:-}
    if tiene php || [ -n "${PHP_V:-}" ] || [ -z "$servicio" ]; then
        return 0
    fi
    # En un panel el PHP sale siempre del pool de la tienda, no de lo apuntado.
    detectar_panel
    if [ -n "$PANEL" ]; then
        return 0
    fi
    if [ -z "$v" ] && [[ "$servicio" =~ ^php([0-9]+\.[0-9]+)-fpm$ ]]; then
        v=${BASH_REMATCH[1]}
    fi
    if [ -z "$v" ]; then
        return 0
    fi
    systemctl is-active --quiet "$servicio" 2>/dev/null || php_compilado_sirve "$servicio" || return 0
    PHP_V_ANTERIOR=$v
    if [ -f "${E_POOL:-}" ]; then
        PHP_POOL_ANTERIOR=$E_POOL
    fi
    aviso "PHP $v, el de la instalación anterior (para otro: --php=X.Y)"
}

# Las opciones con las que se instala, para apuntarlas (las de la propia orden no cuentan).
opciones_usadas() {
    local o r=''
    for o in $(printf '%s\n' "${!OPT[@]}" | sort); do
        case $o in
        si | plataforma | raiz | nombre | instalar-paquetes | reiniciar-nginx | acepto-*) ;;
        *) tiene "$o" && r="$r${r:+ }$o" ;;
        esac
    done
    printf '%s' "$r"
}

# opciones_que_faltan: al instalar encima, las que se dieron la vez anterior (E_OPCIONES) y ahora no están.
opciones_que_faltan() {
    local o r=''
    for o in ${E_OPCIONES:-}; do
        tiene "$o" || r="$r${r:+ }--$o"
    done
    if [ -n "$r" ]; then
        aviso "la vez anterior se instaló además con $r: si no las quitas a propósito, repítelas"
    fi
}

# Dónde escucha un pool de PHP-FPM: la primera línea «listen =» del fichero (ruta del socket, host:puerto o puerto).
pool_escucha() {
    awk -F'=' '/^[[:space:]]*listen[[:space:]]*=/ {v = $2; gsub(/[[:space:]";]/, "", v); print v; exit}' "$1"
}

detectar_nginx() {
    if [ -n "${NGINX_LISTO:-}" ]; then
        return 0
    fi
    if ! command -v nginx >/dev/null 2>&1; then
        fallo "no hay Nginx en este servidor"
    fi
    NGINX_V=$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')
    NGINX_T=$(nginx -T 2>/dev/null || true)
    NGINX_COMPILADO=$(nginx -V 2>&1 || true)
    NGINX_USUARIO=$(printf '%s\n' "$NGINX_T" | awk '$1 == "user" {gsub(";", "", $2); print $2; exit}')
    if [ -z "$NGINX_USUARIO" ]; then
        NGINX_USUARIO=$(id -un www-data 2>/dev/null || id -un nginx 2>/dev/null || echo nobody)
    fi
    NGINX_CONFD=/etc/nginx/conf.d
    NGINX_CONFD_OK=0
    if printf '%s\n' "$NGINX_T" | grep -E '^[[:space:]]*include[[:space:]]+/etc/nginx/conf\.d/\*\.conf' >/dev/null; then
        NGINX_CONFD_OK=1
    fi
    NGINX_NJS=0
    if printf '%s\n' "$NGINX_T" | grep 'ngx_http_js_module' >/dev/null || printf '%s' "$NGINX_COMPILADO" | grep 'njs' >/dev/null; then
        NGINX_NJS=1
    fi
    NGINX_REALIP=0
    NGINX_GUNZIP=0
    case "$NGINX_COMPILADO" in *with-http_realip_module*) NGINX_REALIP=1 ;; esac
    case "$NGINX_COMPILADO" in *with-http_gunzip_module*) NGINX_GUNZIP=1 ;; esac
    NGINX_LISTO=1
}

# Prueba si este Nginx acepta unas directivas (por ejemplo js_shared_dict_zone, que pide njs 0.8) sin tocar su
# configuración: un nginx.conf mínimo con los mismos load_module, comprobado con nginx -t aparte.
nginx_acepta() {
    local d r prefijo
    d=$(mktemp -d)
    # Los load_module relativos (Debian y Ubuntu: «modules/ngx_http_js_module.so») cuelgan del prefijo de Nginx, que
    # aquí se cambia con -p: se dejan absolutos.
    prefijo=$(printf '%s' "$NGINX_COMPILADO" | sed -n 's/.*--prefix=\([^ ]*\).*/\1/p')
    {
        printf '%s\n' "$NGINX_T" | grep -E '^[[:space:]]*load_module[[:space:]]' |
            sed -E "s#^([[:space:]]*load_module[[:space:]]+)([^/[:space:]])#\1${prefijo:-/etc/nginx}/\2#" || true
        printf 'pid %s/nginx.pid;\nerror_log %s/error.log;\nevents {}\nhttp {\n%s\n}\n' "$d" "$d" "$1"
    } > "$d/nginx.conf"
    # Sin -e, lo que la sonda no admite sale como [emerg] en el registro de errores de la Nginx en marcha (el error_log
    # de arriba aún no vale mientras se lee la configuración). -e existe desde 1.19.5.
    local registro=()
    case "$(nginx -h 2>&1)" in *'-e filename'*) registro=(-e "$d/error.log") ;; esac
    if nginx -t -q ${registro[@]+"${registro[@]}"} -c "$d/nginx.conf" -p "$d" >/dev/null 2>&1; then r=0; else r=1; fi
    rm -rf "$d"
    return $r
}

nginx_probar_y_recargar() {
    if ! nginx -t -q 2>/dev/null; then
        nginx -t 2>&1 | tail -n 5 >&2
        return 1
    fi
    systemctl reload nginx
}

preparar_sql() {
    if [ -n "${SQL_BIN:-}" ]; then
        return 0
    fi
    SQL_BIN=$(command -v mariadb || command -v mysql || true)
    if [ -z "$SQL_BIN" ]; then
        fallo "no hay cliente de MariaDB (mariadb o mysql)"
    fi
    SQL_ARGS=()
    if tiene mariadb-defaults; then
        SQL_ARGS=("--defaults-extra-file=$(op mariadb-defaults)")
    fi
}

sql() { "$SQL_BIN" "${SQL_ARGS[@]}" --batch --skip-column-names "$@"; }

puerto_de() { printf '%s' "${1##*:}"; }

# ¿Alguien escucha ya en host:puerto?
escuchando() {
    ss -ltnH "sport = :$(puerto_de "$1")" 2>/dev/null | grep . >/dev/null
}

direccion_valida() {
    [[ "$1" =~ ^(127\.0\.0\.1|\[::1\]|localhost|[0-9.]+):[0-9]{2,5}$ ]]
}

# ruta_de_root RUTA...: RUTA y cada carpeta que la contiene, hasta /, son de root y solo root puede escribir en ellas;
# lo mismo después de resolver los enlaces. Root ejecuta o carga lo que hay ahí: si otro usuario pudiera cambiarlo,
# ejecutaría lo suyo como root.
ruta_de_root() {
    local r p d u g m tipo
    for r in "$@"; do
        for p in "$r" "$(readlink -f -- "$r" 2>/dev/null)"; do
            [[ "$p" == /* ]] || return 1
            d=$p
            while :; do
                read -r u g m tipo < <(stat -c '%u %g %a %F' -- "$d" 2>/dev/null) || return 1
                [ "$u" = 0 ] && [[ "$m" =~ ^[0-7]+$ ]] || return 1
                if [ "$tipo" != 'symbolic link' ]; then
                    if (( 8#$m & 8#002 )) || { (( 8#$m & 8#020 )) && [ "$g" != 0 ]; }; then
                        return 1
                    fi
                fi
                [ "$d" = / ] && break
                d=$(dirname -- "$d")
            done
        done
    done
}

# --- Plantillas --------------------------------------------------------------------------------------------------------
# rellenar plantilla destino: cambia cada @CLAVE@ por SUST[CLAVE]; una línea que solo tiene @CLAVE@ (con sangría) se
# cambia entera por BLOQUE[CLAVE], que puede tener varias líneas. Si queda alguna marca sin rellenar, no escribe nada.
declare -A SUST=()
declare -A BLOQUE=()

rellenar() {
    local plantilla=$1 destino=$2 linea k tmp
    shopt -u patsub_replacement 2>/dev/null || true
    tmp=$(mktemp)
    while IFS= read -r linea || [ -n "$linea" ]; do
        if [[ "$linea" =~ ^[[:space:]]*@([A-Z_]+)@[[:space:]]*$ ]] && [ -n "${BLOQUE[${BASH_REMATCH[1]}]+x}" ]; then
            if [ -n "${BLOQUE[${BASH_REMATCH[1]}]}" ]; then
                printf '%s\n' "${BLOQUE[${BASH_REMATCH[1]}]}" >> "$tmp"
            fi
            continue
        fi
        for k in "${!SUST[@]}"; do
            linea=${linea//"@$k@"/"${SUST[$k]}"}
        done
        printf '%s\n' "$linea" >> "$tmp"
    done < "$plantilla"
    if grep -nE '@[A-Z_]+@' "$tmp" >&2; then
        rm -f "$tmp"
        fallo "quedan marcas sin rellenar en $destino (arriba)"
    fi
    install -m 644 "$tmp" "$destino"
    rm -f "$tmp"
}

hoy() { date '+%Y-%m-%d %H:%M'; }
