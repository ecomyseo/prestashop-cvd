#!/bin/bash
# Rehace el php.ini del PHP compilado a medida a partir de la configuración de PHP @V@ de la distribución, para que los
# dos lean lo mismo. Generado por optimizar.sh el @FECHA@; lo lanza optimizar-php-fpm.service antes de cada arranque, así
# que un cambio en el php.ini o en conf.d de la distribución vale también para el compilado.
#   - php.ini y conf.d/*.ini de la distribución, en el mismo orden;
#   - las extensiones que el compilado lleva dentro se quitan; las que no lleva se cargan de la distribución (misma API
#     de PHP, sin hilos);
#   - OPcache, el del propio compilado.
set -u
INI_DISTRO='@INI_DISTRO@'
CONFD='@CONFD@'
EXT_DISTRO='@EXT_DISTRO@'
DENTRO=' @DENTRO@ '
OPCACHE='@OPCACHE@'
SALIDA='@SALIDA@'

# extension=X o zend_extension=X: la línea que le toca al compilado, o ninguna.
linea() {
    local tipo=$1 valor=$2 nombre
    valor=${valor%%;*}
    valor=${valor//\"/}
    valor=${valor//\'/}
    valor=${valor//[[:space:]]/}
    nombre=${valor##*/}
    nombre=${nombre%.so}
    nombre=${nombre,,}
    if [ -z "$nombre" ] || [ "$nombre" = opcache ]; then
        return
    fi
    case "$DENTRO" in *" $nombre "*) return ;; esac
    if [[ "$valor" == /* ]]; then
        printf '%s=%s\n' "$tipo" "$valor"
    else
        printf '%s=%s/%s.so\n' "$tipo" "$EXT_DISTRO" "$nombre"
    fi
}

filtrar() {
    local l
    while IFS= read -r l || [ -n "$l" ]; do
        if [[ "$l" =~ ^[[:space:]]*(zend_extension|extension)[[:space:]]*=(.*)$ ]]; then
            linea "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        else
            printf '%s\n' "$l"
        fi
    done < "$1"
}

{
    printf '; Generado desde %s y %s por %s. No lo edites: se rehace en cada arranque.\n' "$INI_DISTRO" "$CONFD" "$0"
    filtrar "$INI_DISTRO"
    if [ -n "$OPCACHE" ]; then
        printf '%s\n' "$OPCACHE"
    fi
    for f in "$CONFD"/*.ini; do
        [ -e "$f" ] || continue
        printf '\n; --- %s\n' "$f"
        filtrar "$f"
    done
} > "$SALIDA.tmp" && mv -f "$SALIDA.tmp" "$SALIDA"
