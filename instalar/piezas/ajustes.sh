# Pieza «ajustes»: lo que se gana sin compilar nada y sin perder ninguna actualización de seguridad.
#   - PHP: OPcache con memoria de sobra, caché de rutas (realpath) grande y JIT; procesos de PHP-FPM fijos.
#   - MariaDB (solo con --con-query-cache): caché de consultas.
# Ficheros: <conf.d de PHP>/99-optimizar.ini (nuevo), el pool de PHP-FPM (dos líneas) y, con la caché de consultas,
# /etc/mysql/mariadb.conf.d/99-optimizar.cnf (o /etc/my.cnf.d/99-optimizar.cnf).

ajustes_rutas() {
    local puesto v confd pool antes
    # Puesto ya, se trabaja sobre el PHP, la carpeta y el pool con los que se puso, aunque el servidor tenga varios PHP-FPM.
    puesto=$(estado_leer ajustes && printf '%s|%s|%s' "${E_V:-}" "${E_CONFD:-}" "${E_POOL:-}")
    IFS='|' read -r v confd pool <<< "$puesto"
    if [ -n "$v" ]; then
        antes=("${OPT[php]:-}" "${OPT[php-confd]:-}" "${OPT[php-pool]:-}")
        OPT[php]=$v
        OPT[php-confd]=$confd
        OPT[php-pool]=$pool
        PHP_V=''
        detectar_php
        OPT[php]=${antes[0]}
        OPT[php-confd]=${antes[1]}
        OPT[php-pool]=${antes[2]}
    else
        detectar_php
    fi
    AJ_INI=$PHP_CONFD/99-optimizar.ini
    AJ_CNF=/etc/mysql/mariadb.conf.d/99-optimizar.cnf
    if [ ! -d /etc/mysql/mariadb.conf.d ] && [ -d /etc/my.cnf.d ]; then
        AJ_CNF=/etc/my.cnf.d/99-optimizar.cnf
    fi
}

# Procesos fijos: dos por CPU, sin pasar del 40 % de la memoria a 80 MB por proceso, y nunca menos de 2.
ajustes_procesos() {
    local cpu ram n m
    if tiene php-procesos; then
        op php-procesos
        return
    fi
    cpu=$(nproc)
    ram=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    n=$((cpu * 2))
    m=$((ram * 4 / 10 / 80))
    if [ "$m" -lt "$n" ]; then n=$m; fi
    if [ "$n" -lt 2 ]; then n=2; fi
    printf '%s' "$n"
}

# El PHP-FPM que está sirviendo: el compilado si esa pieza está puesta, si no el de la distribución.
php_servicio_activo() {
    if php_compilado_sirve "$PHP_SERVICIO"; then
        printf 'optimizar-php-fpm'
    else
        printf '%s' "$PHP_SERVICIO"
    fi
}

ajustes_ini() {
    local validar=1
    if tiene opcache-fijo; then validar=0; fi
    printf '; Generado por optimizar.sh (pieza ajustes) el %s. Para quitarlo: optimizar.sh quitar ajustes\n' "$(hoy)"
    printf 'opcache.enable=1\nopcache.memory_consumption=256\nopcache.interned_strings_buffer=32\n'
    printf 'opcache.max_accelerated_files=20000\nopcache.validate_timestamps=%s\nopcache.revalidate_freq=60\n' "$validar"
    printf 'realpath_cache_size=4096K\nrealpath_cache_ttl=600\n'
    if ! tiene sin-jit; then
        printf 'opcache.jit=tracing\nopcache.jit_buffer_size=128M\n'
    fi
}

ajustes_comprobar() {
    local v
    v=$(estado_leer ajustes && printf '%s' "${E_V:-}")
    if [ -n "$v" ] && tiene php && [ "$(op php)" != "$v" ]; then
        falta "ajustes ya está puesto en PHP $v: para ponerlo en PHP $(op php), quítalo antes (optimizar.sh quitar ajustes)"
    fi
    ajustes_rutas
    if [ -d "$PHP_CONFD" ]; then bien "conf.d de PHP: $PHP_CONFD"; else falta "no existe $PHP_CONFD (--php-confd)"; fi
    if [ -f "$PHP_POOL" ]; then bien "pool de PHP-FPM: $PHP_POOL"; else falta "no existe $PHP_POOL (--php-pool)"; fi
    if [ -x "$PHP_FPM_BIN" ]; then
        if "$PHP_FPM_BIN" -m 2>/dev/null | grep -i '^zend opcache$' >/dev/null; then
            bien "OPcache disponible en PHP $PHP_V"
        else
            falta "PHP $PHP_V no tiene OPcache (paquete php$PHP_V-opcache o equivalente)"
        fi
    else
        falta "no encuentro $PHP_FPM_BIN"
    fi
    if [ -f "$PHP_POOL" ] && grep -qE '^[[:space:]]*\[' "$PHP_POOL" && [ "$(grep -cE '^[[:space:]]*\[' "$PHP_POOL")" -gt 1 ]; then
        aviso "$PHP_POOL tiene más de un pool: solo se cambia el primer pm/pm.max_children de cada uno"
    fi
    if tiene opcache-fijo; then
        aviso "--opcache-fijo: tras cada cambio de código (actualizar un módulo, subir un fichero) hay que recargar PHP-FPM"
    fi
    if tiene con-query-cache; then
        preparar_sql
        local v
        v=$(sql -e 'SELECT VERSION()' 2>/dev/null || true)
        if [ -z "$v" ]; then
            falta "no puedo entrar en MariaDB como administrador (--mariadb-defaults)"
        elif [[ "$v" != *MariaDB* ]]; then
            falta "la base de datos es MySQL $v: la caché de consultas solo existe en MariaDB (quita --con-query-cache)"
        else
            bien "MariaDB $v"
        fi
        if [ ! -d "$(dirname "$AJ_CNF")" ]; then
            falta "no encuentro la carpeta de configuración de MariaDB ($(dirname "$AJ_CNF"))"
        fi
    fi
}

ajustes_plan() {
    ajustes_rutas
    decir "  escribir $AJ_INI:"
    ajustes_ini | sed 's/^/      /'
    decir "  en $PHP_POOL: pm = static, pm.max_children = $(ajustes_procesos)"
    decir "  reiniciar $(php_servicio_activo) (un segundo sin PHP)"
    if tiene con-query-cache; then
        decir "  MariaDB: caché de consultas de $(op query-cache-mb 64) MB, en caliente y en $AJ_CNF"
    fi
}

ajustes_instalar() {
    local n servicio
    ajustes_rutas
    n=$(ajustes_procesos)
    copia "$AJ_INI"
    copia "$PHP_POOL"
    ajustes_ini > "$AJ_INI"
    chmod 644 "$AJ_INI"
    if grep -qE '^pm[[:space:]]*=' "$PHP_POOL"; then
        sed -i -E 's/^pm[[:space:]]*=.*/pm = static/' "$PHP_POOL"
    else
        printf '\npm = static\n' >> "$PHP_POOL"
    fi
    if grep -qE '^pm\.max_children[[:space:]]*=' "$PHP_POOL"; then
        sed -i -E "s/^pm\.max_children[[:space:]]*=.*/pm.max_children = $n/" "$PHP_POOL"
    else
        printf 'pm.max_children = %s\n' "$n" >> "$PHP_POOL"
    fi
    if ! "$PHP_FPM_BIN" -t >/dev/null 2>&1; then
        "$PHP_FPM_BIN" -t 2>&1 | tail -n 3
        reponer "$AJ_INI"
        reponer "$PHP_POOL"
        fallo "PHP-FPM no acepta la configuración: repuesta la de antes"
    fi
    servicio=$(php_servicio_activo)
    if ! systemctl restart "$servicio" || ! systemctl is-active --quiet "$servicio"; then
        reponer "$AJ_INI"
        reponer "$PHP_POOL"
        systemctl restart "$servicio"
        fallo "$servicio no arranca con los ajustes: repuesta la configuración de antes"
    fi
    bien "PHP: $AJ_INI y pool estático de $n procesos; $servicio reiniciado"
    estado_poner ajustes PROCESOS "$n"
    estado_poner ajustes V "$PHP_V"
    estado_poner ajustes CONFD "$PHP_CONFD"
    estado_poner ajustes POOL "$PHP_POOL"
    if tiene con-query-cache; then
        local mb antes_t antes_s
        mb=$(op query-cache-mb 64)
        [[ "$mb" =~ ^[0-9]+$ ]] || fallo "--query-cache-mb debe ser un número"
        preparar_sql
        antes_t=$(sql -e 'SELECT @@GLOBAL.query_cache_type')
        antes_s=$(sql -e 'SELECT @@GLOBAL.query_cache_size')
        # Al reinstalar encima, lo de «antes» es lo que dejó la primera instalación: se guarda solo esa vez.
        if ! tiene_copia "$AJ_CNF"; then
            estado_poner ajustes QC_TIPO "$antes_t"
            estado_poner ajustes QC_TAM "$antes_s"
        fi
        copia "$AJ_CNF"
        printf '# Generado por optimizar.sh (pieza ajustes) el %s.\n[mariadb]\nquery_cache_type = 1\nquery_cache_size = %sM\nquery_cache_limit = 1M\n' \
            "$(hoy)" "$mb" > "$AJ_CNF"
        chmod 644 "$AJ_CNF"
        sql -e "SET GLOBAL query_cache_size = $((mb * 1024 * 1024)); SET GLOBAL query_cache_type = ON" ||
            fallo "MariaDB no acepta la caché de consultas en caliente (se aplicará al reiniciarla: $AJ_CNF)"
        estado_poner ajustes QC_CNF "$AJ_CNF"
        bien "MariaDB: caché de consultas de $mb MB (antes: $antes_t, $antes_s bytes)"
    fi
    estado_poner ajustes PUESTO 1
}

ajustes_quitar() {
    local servicio
    if ! estado_leer ajustes; then
        bien "ajustes no estaba puesto"
        return 0
    fi
    ajustes_rutas
    reponer "$AJ_INI"
    reponer "$PHP_POOL"
    servicio=$(php_servicio_activo)
    systemctl restart "$servicio" && systemctl is-active --quiet "$servicio" || fallo "$servicio no arranca tras reponer la configuración"
    bien "PHP: configuración original repuesta; $servicio reiniciado"
    if [ -n "${E_QC_CNF:-}" ]; then
        preparar_sql
        reponer "$E_QC_CNF"
        sql -e "SET GLOBAL query_cache_type = $E_QC_TIPO; SET GLOBAL query_cache_size = $E_QC_TAM" ||
            aviso "no he podido devolver la caché de consultas a $E_QC_TIPO en caliente (se quedará así hasta reiniciar MariaDB)"
        bien "MariaDB: caché de consultas como estaba ($E_QC_TIPO, $E_QC_TAM bytes)"
    fi
    estado_borrar ajustes
}

ajustes_estado() {
    if ! estado_leer ajustes; then
        decir "  no puesto"
        return 0
    fi
    ajustes_rutas
    decir "  $AJ_INI $([ -f "$AJ_INI" ] && echo presente || echo FALTA); pool $(awk -F'= *' '/^pm *=/{print $2}' "$PHP_POOL") de $(awk -F'= *' '/^pm\.max_children/{print $2}' "$PHP_POOL")"
    if [ -n "${E_QC_CNF:-}" ]; then
        preparar_sql
        decir "  caché de consultas: $(sql -e 'SELECT @@query_cache_type, @@query_cache_size' | tr '\t' ' ')"
    fi
}
