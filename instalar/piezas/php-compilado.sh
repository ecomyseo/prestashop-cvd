# Pieza «php-compilado»: PHP-FPM compilado a medida (con PGO) en lugar del PHP-FPM de la distribución.
# El instalador no compila PHP: usa el que se le indique con --usar-compilado (ver LEEME.md, «Compilar PHP»). Lo que hace
# es ponerlo en marcha con la MISMA configuración que el de la distribución (php.ini, conf.d y pools), parar y enmascarar
# el servicio de la distribución y comprobar que el sitio sigue respondiendo; si no, vuelve solo al de la distribución.
#
# AVISO: un PHP compilado a mano NO recibe las actualizaciones de seguridad de la distribución. Cada fallo de seguridad
# que se publique en PHP sigue abierto en este servidor hasta que se recompile y se reinstale. Por eso hay que aceptarlo
# con --acepto-php-compilado. La línea de órdenes (php en la consola, cron) sigue siendo la de la distribución.

PCO_UNIDAD=optimizar-php-fpm
PCO_UNIT_FILE=/etc/systemd/system/optimizar-php-fpm.service
PCO_INI=$ETC_DIR/php-compilado.ini
PCO_CONF=$ETC_DIR/php-compilado-fpm.conf
PCO_GEN=$ETC_DIR/php-compilado-ini.sh

pco_aviso() {
    aviso "El PHP compilado a medida NO recibe las actualizaciones de seguridad de la distribución: cada fallo de"
    aviso "seguridad que se publique en PHP sigue abierto en este servidor hasta que lo recompiles y lo reinstales."
    aviso "La pieza «ajustes» da buena parte de la mejora sin ese riesgo. Para volver: optimizar.sh quitar php-compilado"
}

# Lo que decide si una extensión compilada para un PHP carga en otro: la API y el tipo de compilación.
pco_firma() {
    "$1" -n -i 2>/dev/null | awk -F' => ' '
        $1 == "PHP Extension" || $1 == "Zend Extension" || $1 == "PHP Extension Build" ||
        $1 == "Zend Extension Build" || $1 == "Thread Safety" || $1 == "Debug Build" {print $1 "=" $2}' | sort
}

# Lista de módulos de «php -m» en minúsculas, sin las cabeceras [..] ni líneas vacías.
pco_lista() {
    tr 'A-Z' 'a-z' | grep -v '^\[' | grep -v '^[[:space:]]*$' | sort -u
}

# Escribe el generador del php.ini ($1) que deja el resultado en $2.
pco_generador() {
    SUST=([V]="$PHP_V" [FECHA]="$(hoy)" [INI_DISTRO]="$PHP_INI_FPM" [CONFD]="$PHP_CONFD"
        [EXT_DISTRO]="$PCO_EXT_DISTRO" [DENTRO]="$PCO_DENTRO" [OPCACHE]="$PCO_OPCACHE" [SALIDA]="$2")
    BLOQUE=()
    rellenar "$PLANTILLAS/php-compilado-ini.sh" "$1"
}

php_compilado_comprobar() {
    local f t salida errores sobran unidad
    PCO_LISTO=
    pco_aviso
    if [ "$ACCION" = instalar ] && ! tiene acepto-php-compilado; then
        falta "para instalarlo hay que aceptar lo anterior con --acepto-php-compilado"
    fi
    if ! tiene usar-compilado; then
        sin_opcion "di dónde está el PHP compilado con --usar-compilado=DIR (DIR/sbin/php-fpm; cómo compilarlo: LEEME.md)"
        return 0
    fi
    PCO_DIR=$(op usar-compilado)
    PCO_DIR=${PCO_DIR%/}
    PCO_FPM=$PCO_DIR/sbin/php-fpm
    PCO_CLI=$PCO_DIR/bin/php
    if [ ! -x "$PCO_FPM" ] || [ ! -x "$PCO_CLI" ]; then
        falta "no hay $PCO_FPM y $PCO_CLI ejecutables (--usar-compilado)"
        return 0
    fi
    if ! ruta_de_root "$PCO_FPM" "$PCO_CLI"; then
        falta "$PCO_DIR y las carpetas que lo contienen tienen que ser de root y que nadie más pueda escribir en ellas: root ejecuta ese PHP"
        return 0
    fi
    command -v systemctl >/dev/null || { falta "sin systemd"; return 0; }
    detectar_php
    for f in "$PHP_INI_FPM" "$PHP_POOL" "$PHP_CLI"; do
        [ -e "$f" ] || { falta "no encuentro $f (--php-pool, --php-cli)"; return 0; }
    done
    if [ "$("$PCO_FPM" -n -v 2>/dev/null | sed -n '1s/^PHP \([0-9]*\.[0-9]*\).*/\1/p')" != "$PHP_V" ]; then
        falta "$PCO_FPM no es PHP $PHP_V: tiene que ser la misma versión que el de la distribución"
        return 0
    fi
    bien "$("$PCO_FPM" -n -v 2>/dev/null | head -n 1)"
    if [ "$(pco_firma "$PCO_CLI")" != "$(pco_firma "$PHP_CLI")" ]; then
        falta "el PHP compilado no tiene la misma API de extensiones que el de la distribución (hilos, depuración o versión)"
        decir "         compilado:     $(pco_firma "$PCO_CLI" | tr '\n' ' ')"
        decir "         distribución:  $(pco_firma "$PHP_CLI" | tr '\n' ' ')"
        return 0
    fi
    bien "misma API de extensiones que el de la distribución: las que no lleva dentro las carga de la distribución"
    PCO_EXT_COMP=$("$PCO_CLI" -n -r 'echo PHP_EXTENSION_DIR;' 2>/dev/null)
    PCO_EXT_DISTRO=$("$PHP_CLI" -r 'echo ini_get("extension_dir");' 2>/dev/null)
    if [ ! -d "$PCO_EXT_DISTRO" ]; then
        falta "no encuentro la carpeta de extensiones de la distribución ($PCO_EXT_DISTRO)"
        return 0
    fi
    PCO_DENTRO=$("$PCO_FPM" -n -m 2>/dev/null | pco_lista | grep -v ' ' | tr '\n' ' ')
    PCO_DENTRO=${PCO_DENTRO% }
    if "$PCO_FPM" -n -m 2>/dev/null | pco_lista | grep -x 'zend opcache' >/dev/null; then
        PCO_OPCACHE=
    elif [ -f "$PCO_EXT_COMP/opcache.so" ]; then
        PCO_OPCACHE="zend_extension=$PCO_EXT_COMP/opcache.so"
    else
        falta "el PHP compilado no tiene OPcache ($PCO_EXT_COMP/opcache.so)"
        return 0
    fi
    # El servicio de la distribución se enmascara: no puede ser un fichero propio de /etc/systemd/system.
    unidad=/etc/systemd/system/$PHP_SERVICIO.service
    if [ -L "$unidad" ] && [ "$(readlink "$unidad")" = /dev/null ]; then
        if [ ! -f "$ESTADO_DIR/php-compilado.estado" ]; then
            falta "$PHP_SERVICIO ya está enmascarado y no lo ha hecho optimizar.sh: mira quién lo ha parado antes de seguir"
        fi
    elif [ -e "$unidad" ]; then
        falta "$unidad es una unidad propia de este servidor: no la tapo (muévela a un .d/ o quítala antes)"
    fi
    if [ -e "$PCO_UNIT_FILE" ] && [ ! -f "$ESTADO_DIR/php-compilado.estado" ]; then
        falta "ya existe $PCO_UNIT_FILE sin que lo haya puesto optimizar.sh"
    fi
    if [ -f "$ESTADO_DIR/php-compilado.estado" ]; then
        bien "ya instalado: se vuelve a generar con lo de ahora"
    elif ! systemctl is-active --quiet "$PHP_SERVICIO"; then
        aviso "$PHP_SERVICIO no está en marcha ahora mismo"
    fi
    # Prueba de verdad: el php.ini que se generaría, cargado por el PHP compilado.
    t=$(mktemp -d)
    pco_generador "$t/gen.sh" "$t/php.ini"
    if ! bash "$t/gen.sh" 2>"$t/err" || [ -s "$t/err" ]; then
        falta "no se puede generar el php.ini: $(head -n 3 "$t/err" | tr '\n' ' ')"
        rm -rf "$t"
        return 0
    fi
    salida=$(PHP_INI_SCAN_DIR='' "$PCO_FPM" -c "$t/php.ini" -m 2>&1)
    errores=$(printf '%s\n' "$salida" | grep -iE 'warning|error|unable|failed|cannot|undefined' | head -n 5)
    if [ -n "$errores" ]; then
        falta "el PHP compilado no carga la configuración de la distribución sin avisos:"
        printf '         %s\n' "$errores"
    else
        bien "carga el php.ini y conf.d de la distribución sin avisos"
    fi
    sobran=$(comm -23 <("$PHP_FPM_BIN" -m 2>/dev/null | pco_lista) <(printf '%s\n' "$salida" | pco_lista) | tr '\n' ' ')
    if [ -n "$sobran" ]; then
        if tiene forzar; then
            aviso "módulos del PHP de la distribución que el compilado no tendría (--forzar): $sobran"
        else
            falta "módulos del PHP de la distribución que el compilado no tendría: $sobran (recompila o usa --forzar)"
        fi
    else
        bien "tiene todos los módulos que tiene el PHP-FPM de la distribución"
    fi
    rm -rf "$t"
    PCO_LISTO=1
}

php_compilado_plan() {
    if [ -z "${PCO_LISTO:-}" ]; then
        decir "  (sin plan: faltan las opciones de arriba)"
        return 0
    fi
    decir "  escribir $PCO_GEN: rehace $PCO_INI desde $PHP_INI_FPM y $PHP_CONFD en cada arranque"
    decir "  escribir $PCO_CONF: los mismos pools ($(dirname "$PHP_POOL")/*.conf)"
    decir "  escribir $PCO_UNIT_FILE (PHP-FPM de $PCO_DIR)"
    decir "  PARAR y enmascarar $PHP_SERVICIO y arrancar $PCO_UNIDAD (las peticiones de ese instante pueden fallar)"
    decir "  comprobar que el pool responde y que es el compilado; si no, vuelve solo a $PHP_SERVICIO"
}

pco_reponer_ficheros() {
    local f
    for f in "$PCO_GEN" "$PCO_INI" "$PCO_CONF" "$PCO_UNIT_FILE"; do
        reponer "$f"
    done
}

# Deshace los ficheros de un intento. Sin argumento, a como estaban antes de la primera instalación; con la carpeta de
# pco_guardar, a los de la instalación que había (el servicio de la distribución sigue enmascarado: sin ellos no habría
# PHP al reiniciar).
pco_deshacer_ficheros() {
    local f
    if [ -z "${1:-}" ]; then
        pco_reponer_ficheros
        return 0
    fi
    for f in "$PCO_GEN" "$PCO_INI" "$PCO_CONF" "$PCO_UNIT_FILE" "$ESTADO_DIR/php-compilado.estado"; do
        [ ! -e "$1$f" ] || cp -a "$1$f" "$f"
    done
    rm -rf "$1"
}

# Copia de los ficheros de la instalación que hay, antes de escribir encima. Escribe la carpeta.
pco_guardar() {
    local d f
    d=$(mktemp -d) || return 1
    for f in "$PCO_GEN" "$PCO_INI" "$PCO_CONF" "$PCO_UNIT_FILE" "$ESTADO_DIR/php-compilado.estado"; do
        if [ -e "$f" ]; then
            mkdir -p "$d$(dirname "$f")" && cp -a "$f" "$d$f" || return 1
        fi
    done
    printf '%s\n' "$d"
}

# Vuelve al PHP-FPM de la distribución tal como estaba (E_* del estado).
pco_volver() {
    systemctl disable --now "$PCO_UNIDAD" >/dev/null 2>&1 || true
    systemctl unmask "$E_SERVICIO" >/dev/null 2>&1 || true
    systemctl daemon-reload
    if [ "${E_HABILITADO:-}" = enabled ]; then
        systemctl enable "$E_SERVICIO" >/dev/null 2>&1 || true
    fi
    if [ "${E_ACTIVO:-active}" = active ]; then
        systemctl start "$E_SERVICIO" || true
    fi
}

# ¿Está en marcha el compilado y es él quien escucha en el pool?
pco_sano() {
    local escucha pid exe
    systemctl is-active --quiet "$PCO_UNIDAD" || return 1
    pid=$(systemctl show -p MainPID --value "$PCO_UNIDAD")
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
    [ -n "$pid" ] && [ "$pid" != 0 ] && [ "$exe" = "$(readlink -f "$PCO_FPM")" ] || return 1
    escucha=$(pool_escucha "$PHP_POOL")
    if [[ "$escucha" == /* ]]; then
        [ -S "$escucha" ] && ss -xlpH 2>/dev/null | grep -F "$escucha" | grep "pid=$pid," >/dev/null
    else
        ss -ltnpH "sport = :$(puerto_de "$escucha")" 2>/dev/null | grep "pid=$pid," >/dev/null
    fi
}

php_compilado_instalar() {
    local post previo=0 antes=''
    if estado_leer php-compilado; then
        previo=1
        antes=$(pco_guardar) || fallo "no se puede guardar la instalación que hay: no se ha cambiado nada"
    fi
    mkdir -p "$ETC_DIR"
    chmod 755 "$ETC_DIR"
    copia "$PCO_GEN"
    copia "$PCO_INI"
    copia "$PCO_CONF"
    copia "$PCO_UNIT_FILE"
    pco_generador "$PCO_GEN" "$PCO_INI"
    if ! bash "$PCO_GEN"; then
        pco_deshacer_ficheros "$antes"
        fallo "no se ha podido generar $PCO_INI: no se ha cambiado nada"
    fi
    printf '; Generado por optimizar.sh (pieza php-compilado) el %s. Los mismos pools que %s.\n[global]\npid = /run/%s.pid\nerror_log = /var/log/%s.log\ninclude = %s/*.conf\n' \
        "$(hoy)" "$PHP_SERVICIO" "$PCO_UNIDAD" "$PCO_UNIDAD" "$(dirname "$PHP_POOL")" > "$PCO_CONF"
    if ! PHP_INI_SCAN_DIR='' "$PCO_FPM" -t -c "$PCO_INI" -y "$PCO_CONF" >/dev/null 2>&1; then
        PHP_INI_SCAN_DIR='' "$PCO_FPM" -t -c "$PCO_INI" -y "$PCO_CONF" 2>&1 | tail -n 5 >&2
        pco_deshacer_ficheros "$antes"
        fallo "la configuración no pasa la prueba del PHP-FPM compilado: no se ha cambiado nada"
    fi
    # Lo que la distribución hace al arrancar y parar (en Debian y Ubuntu, el enlace /run/php/php-fpm.sock).
    post=$(systemctl cat "$PHP_SERVICIO" 2>/dev/null | grep -E '^Exec(StartPost|StopPost)=' || true)
    SUST=([V]="$PHP_V" [SERVICIO]="$PHP_SERVICIO" [DOC]="$AQUI/LEEME.md" [GENERADOR]="$PCO_GEN" [FPM]="$PCO_FPM"
        [INI]="$PCO_INI" [CONF]="$PCO_CONF")
    BLOQUE=([POST]="$post")
    rellenar "$PLANTILLAS/optimizar-php-fpm.service" "$PCO_UNIT_FILE"
    if [ "$previo" = 0 ]; then
        estado_poner php-compilado HABILITADO "$(systemctl is-enabled "$PHP_SERVICIO" 2>/dev/null || true)"
        estado_poner php-compilado ACTIVO "$(systemctl is-active "$PHP_SERVICIO" 2>/dev/null || true)"
    fi
    estado_poner php-compilado SERVICIO "$PHP_SERVICIO"
    estado_poner php-compilado V "$PHP_V"
    estado_poner php-compilado RHEL "${PHP_RHEL:-0}"
    estado_poner php-compilado DIR "$PCO_DIR"
    estado_leer php-compilado
    systemctl daemon-reload
    systemctl stop "$PHP_SERVICIO" 2>/dev/null || true
    systemctl mask "$PHP_SERVICIO" >/dev/null 2>&1 || true
    if [ "$previo" = 1 ]; then
        systemctl restart "$PCO_UNIDAD" || true
    else
        systemctl enable --now "$PCO_UNIDAD" >/dev/null 2>&1 || true
    fi
    sleep 3
    if ! pco_sano; then
        journalctl -u "$PCO_UNIDAD" -n 10 --no-pager >&2 2>/dev/null || true
        if [ "$previo" = 1 ]; then
            pco_deshacer_ficheros "$antes"
            estado_leer php-compilado
            PCO_FPM=$E_DIR/sbin/php-fpm
            systemctl daemon-reload
            systemctl restart "$PCO_UNIDAD" || true
            sleep 3
            if pco_sano; then
                fallo "el PHP compilado nuevo no se queda escuchando: se ha dejado la instalación que había"
            fi
        fi
        pco_volver
        pco_reponer_ficheros
        systemctl daemon-reload
        estado_borrar php-compilado
        fallo "el PHP compilado no se queda escuchando en el pool: se ha vuelto a $PHP_SERVICIO"
    fi
    [ -z "$antes" ] || rm -rf "$antes"
    bien "$PCO_UNIDAD en marcha con $PCO_FPM; $PHP_SERVICIO parado y enmascarado"
    aviso "Abre la tienda y su administración ahora: si algo no va, «optimizar.sh quitar php-compilado» lo deja como estaba"
}

php_compilado_quitar() {
    if ! estado_leer php-compilado; then
        bien "php-compilado no estaba puesto"
        return 0
    fi
    pco_volver
    pco_reponer_ficheros
    systemctl daemon-reload
    if [ "${E_ACTIVO:-active}" = active ] && ! systemctl is-active --quiet "$E_SERVICIO"; then
        fallo "$E_SERVICIO no arranca tras quitar el PHP compilado (journalctl -u $E_SERVICIO)"
    fi
    bien "vuelve el PHP-FPM de la distribución ($E_SERVICIO), con sus actualizaciones de seguridad"
    estado_borrar php-compilado
}

php_compilado_estado() {
    local pid
    if ! estado_leer php-compilado; then
        decir "  no puesto"
        return 0
    fi
    pid=$(systemctl show -p MainPID --value "$PCO_UNIDAD" 2>/dev/null || true)
    decir "  $PCO_UNIDAD: $(systemctl is-active "$PCO_UNIDAD" 2>/dev/null) ($(readlink -f "/proc/$pid/exe" 2>/dev/null || echo 'sin proceso'))"
    decir "  $("$E_DIR/sbin/php-fpm" -n -v 2>/dev/null | head -n 1)"
    decir "  $E_SERVICIO: $(systemctl is-enabled "$E_SERVICIO" 2>/dev/null)"
    aviso "sin las actualizaciones de seguridad de la distribución: recompílalo con cada versión nueva de PHP $E_V"
}
