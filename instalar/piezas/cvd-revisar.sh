# Revisión de una instalación de cvd ya puesta (la carga piezas/cvd.sh; no es una pieza que se instale aparte).
#   Un panel de alojamiento rehace los pools de PHP-FPM cuando quiere, y con ellos se va la marca (auto_prepend_file). La
#   portada sigue saliendo de la copia, pero las páginas con dirección propia dejan de guardarse y los visitantes con
#   cookie de PrestaShop van siempre directos. Pasó el 18/12/2026 al actualizarse HestiaCP en cuatro servidores y nada lo
#   dijo en cuatro días: mirar solo la portada daba todo por bueno.
#   cvd-revisar-N.timer lanza cada 5 minutos, como root, «optimizar.sh revisar cvd --nombre=N».

PHP_ETC=${PHP_ETC:-/etc/php}
PHP_SBIN=${PHP_SBIN:-/usr/sbin}
CVD_NAVEGADOR='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'

# Pide la portada como el borde cuando va a guardar una copia. Deja el código en REV_COD y en REV_MARCA:
#   si     la marca contesta: confirma la página o dice que esa va directa (418);
#   no     la tienda contesta 200 y la marca no dice nada: PHP no la está cargando;
#   duda   no se puede saber: la tienda no contesta, está en mantenimiento o manda a otra parte.
cvd_marca_mirar() {
    local ruta=/ destino i cab pedir=curl origen=$E_ORIGEN
    if [ -n "${E_ORIGEN_MARCA:-}" ]; then
        origen=$E_ORIGEN_MARCA pedir=cvd_curl
    elif [ "${E_ORIGEN_CREADO:-0}" = 1 ]; then
        pedir=cvd_curl
    fi
    REV_MARCA=duda REV_COD=''
    for i in 1 2 3; do
        # ecom_no_cache: una caché de páginas dentro de la tienda contestaría sin pasar por la marca.
        cab=$("$pedir" -s -o /dev/null -D - --max-time 60 -A "$CVD_NAVEGADOR" -H "Host: $E_HOST" \
            -H "X-Forwarded-Proto: ${E_PROTO:-https}" -H 'X-Real-IP: 127.0.0.1' -H 'X-Cvd-Copia: 1' \
            -H 'Cookie: ecom_no_cache=1' "http://$origen$ruta" 2>/dev/null | tr -d '\r')
        REV_COD=$(printf '%s\n' "$cab" | sed -n 's#^HTTP/[0-9.]* \([0-9][0-9]*\).*#\1#p' | tail -n 1)
        case $REV_COD in
        200)
            REV_MARCA=no
            if printf '%s\n' "$cab" | grep -i '^X-Cvd-Pagina: *publica' >/dev/null; then REV_MARCA=si; fi
            return 0
            ;;
        418)
            REV_MARCA=si
            return 0
            ;;
        301 | 302 | 303 | 307 | 308)
            # «/» manda a la portada de un idioma: se sigue solo dentro de la misma tienda.
            destino=$(printf '%s\n' "$cab" | sed -n 's/^Location: *//Ip' | tail -n 1)
            destino=${destino#http://"$E_HOST"}
            destino=${destino#https://"$E_HOST"}
            [[ "$destino" == /* ]] && [ "$destino" != "$ruta" ] || return 0
            ruta=$destino
            ;;
        *) return 0 ;;
        esac
    done
}

# Dónde tiene que ir la marca ahora: REV_POOL, REV_SERVICIO y REV_BIN (y REV_V, la versión de PHP, si se sabe). Es el
# fichero apuntado al instalar; si ya no está es que el panel ha pasado la tienda a otra versión de PHP: entonces, el único
# pool que se llame igual en otra.
cvd_marca_sitio() {
    local f otros=()
    REV_POOL=${E_POOL:-} REV_SERVICIO=${E_PHP_SERVICIO:-} REV_BIN=${E_FPM_BIN:-} REV_V=''
    [ -n "$REV_POOL" ] || return 1
    if cvd_es_apache "$REV_POOL"; then
        return 0
    fi
    if [ ! -f "$REV_POOL" ]; then
        for f in "$PHP_ETC"/*/fpm/pool.d/"${REV_POOL##*/}"; do
            if [ -f "$f" ]; then
                otros+=("$f")
            fi
        done
        [ "${#otros[@]}" = 1 ] || return 1
        REV_POOL=${otros[0]} REV_SERVICIO='' REV_BIN=''
    fi
    PHP_POOL=$REV_POOL
    if [[ "$REV_POOL" =~ ^"$PHP_ETC"/([0-9]+\.[0-9]+)/fpm/pool\.d/ ]]; then
        REV_V=${BASH_REMATCH[1]}
        REV_SERVICIO=${REV_SERVICIO:-php$REV_V-fpm} REV_BIN=${REV_BIN:-$PHP_SBIN/php-fpm$REV_V}
        PHP_INI_FPM=$PHP_ETC/$REV_V/fpm/php.ini PHP_CONFD=$PHP_ETC/$REV_V/fpm/conf.d
    fi
    [ -n "$REV_SERVICIO" ] && [ -x "$REV_BIN" ]
}

# Cada reposición recarga PHP-FPM, y eso puede cortar peticiones en curso: tras una que ha salido mal no se repite en 6
# horas, y si algo quita la marca una y otra vez se deja de insistir a la sexta. En $ESTADO_DIR/cvd-N.marca, «segundos
# bien|mal» de cada una.
cvd_marca_turno() { # NOMBRE
    local ahora t r n=0
    ahora=$(date +%s)
    [ -f "$ESTADO_DIR/cvd-$1.marca" ] || return 0
    while read -r t r; do
        [[ "$t" =~ ^[0-9]+$ ]] && [ $((ahora - t)) -lt 21600 ] || continue
        [ "$r" != mal ] || return 1
        n=$((n + 1))
    done <"$ESTADO_DIR/cvd-$1.marca"
    [ "$n" -lt 6 ]
}

cvd_marca_apuntar() { # NOMBRE bien|mal
    local f=$ESTADO_DIR/cvd-$1.marca
    { tail -n 20 "$f" 2>/dev/null; printf '%s %s\n' "$(date +%s)" "$2"; } >"$f.tmp" && mv -f "$f.tmp" "$f"
}

# PHP no carga la marca: se pone donde toca, se recarga y se vuelve a mirar. Si la tienda no queda contestando 200 con la
# marca cargada, se deja como estaba.
cvd_marca_reponer() { # NOMBRE
    local n=$1 otro habia=0 i
    if ! cvd_marca_sitio; then
        aviso "cvd «$n»: PHP no carga la marca y no encuentro dónde ponerla (${E_POOL:-sin pool apuntado}): repite «optimizar.sh instalar cvd» con las mismas opciones"
        return 1
    fi
    if [ ! -f "${E_MARCA_PHP:-}" ]; then
        aviso "cvd «$n»: falta el fichero de la marca (${E_MARCA_PHP:-?}): repite «optimizar.sh instalar cvd» con las mismas opciones"
        return 1
    fi
    if ! cvd_es_apache "$REV_POOL"; then
        otro=$(cvd_prepend_previo "$E_RAIZ")
        if [ -n "$otro" ]; then
            aviso "cvd «$n»: PHP carga ahora «$otro» con auto_prepend_file y la marca lo taparía: no se pone. Las páginas con dirección propia no se guardan"
            return 1
        fi
        # El panel puede estar a medio rehacer los pools: no es cosa de la marca y no cuenta como intento fallido.
        if ! cvd_fpm_acepta "$REV_BIN" "$REV_SERVICIO"; then
            aviso "cvd «$n»: PHP no carga la marca, pero no se toca nada mientras PHP-FPM no acepte su configuración: se mira otra vez en 5 minutos"
            return 1
        fi
    fi
    if ! cvd_marca_turno "$n"; then
        aviso "cvd «$n»: PHP no carga la marca y las últimas veces no se ha podido reponer, o algo la quita sin parar ($REV_POOL): hay que mirarlo a mano"
        return 1
    fi
    if grep -qsF "$E_MARCA_PHP" "$REV_POOL"; then
        habia=1
    fi
    if cvd_pool_poner "$REV_POOL" "$n" "$E_MARCA_PHP" && cvd_marca_activar "$REV_POOL" '' "$REV_BIN" "$REV_SERVICIO"; then
        for i in 1 2 3; do
            sleep 2
            cvd_marca_mirar
            if [ "$REV_MARCA" = si ]; then
                cvd_marca_apuntar "$n" bien
                if [ "$REV_POOL" != "${E_POOL:-}" ]; then
                    estado_poner "cvd-$n" POOL "$REV_POOL"
                    estado_poner "cvd-$n" PHP_SERVICIO "$REV_SERVICIO"
                    estado_poner "cvd-$n" FPM_BIN "$REV_BIN"
                    estado_poner "cvd-$n" PHP_V "$REV_V"
                fi
                bien "cvd «$n»: algo había quitado la marca de $REV_POOL y se ha repuesto (la portada del origen contesta $REV_COD con ella)"
                return 0
            fi
        done
    fi
    cvd_marca_apuntar "$n" mal
    if [ "$habia" = 1 ] && [ "${REV_COD:-}" = 200 ]; then
        aviso "cvd «$n»: la marca está en $REV_POOL y PHP no la carga ni después de recargar $REV_SERVICIO: ¿usa la tienda otro pool? Las páginas con dirección propia no se guardan"
    elif cvd_marca_fuera "$n" "$REV_POOL" "$REV_BIN" "$REV_SERVICIO" "$E_MARCA_PHP"; then
        aviso "cvd «$n»: al reponer la marca en $REV_POOL la portada del origen ha contestado ${REV_COD:-nada}: se ha quitado otra vez y la tienda sigue como estaba, sin guardar las páginas con dirección propia"
    else
        aviso "cvd «$n»: al reponer la marca en $REV_POOL la portada del origen ha contestado ${REV_COD:-nada} y no he podido quitarla: quita de ese fichero el bloque «optimizar.sh cvd $n» y recarga $REV_SERVICIO"
    fi
    return 1
}

cvd_marca_revisar() { # NOMBRE
    if [ "${E_MARCA_MODO:-origen}" = no ]; then
        return 0
    fi
    cvd_marca_mirar
    if [ "$REV_MARCA" = no ]; then
        # Una sola respuesta no basta para recargar PHP-FPM.
        sleep 3
        cvd_marca_mirar
    fi
    case $REV_MARCA in
    si) return 0 ;;
    duda)
        decir "  cvd «$1»: la portada del origen contesta ${REV_COD:-nada}: no se sabe si carga la marca y no se toca nada"
        return 0
        ;;
    esac
    if [ "${E_MARCA_MODO:-origen}" != pool ]; then
        aviso "cvd «$1»: PHP no carga la marca que pone el origen ${E_ORIGEN_MARCA:-$E_ORIGEN}: repite «optimizar.sh instalar cvd» con las mismas opciones"
        return 1
    fi
    cvd_marca_reponer "$1"
}

# Las páginas de la última hora servidas de la copia: «portada-copias portada-total resto-copias resto-total». La portada
# va aparte porque con la marca perdida seguía saliendo de la copia mientras las fichas no se guardaban. $1: el registro
# del que aprende el calentador.
cvd_copias_hora() {
    tail -c 8000000 "$1" 2>/dev/null | awk -F'[ ]' -v desde="$(($(date +%s) - 3600))" '
        $1 + 0 >= desde && $2 == 200 {
            copia = ($5 ~ /^(HIT|STALE|UPDATING|REVALIDATED)$/)
            if ($6 ~ /^\/([a-z][a-z](-[a-z][a-z])?\/?)?(\?.*)?$/) { pt++; pc += copia } else { rt++; rc += copia }
        }
        END { printf "%d %d %d %d\n", pc, pt, rc, rt }'
}

# optimizar.sh revisar cvd --nombre=N. Con todo bien no dice nada, salvo que se lance a mano en una terminal.
cvd_revisar() {
    local n mal=0 pc=0 pt=0 rc=0 rt=0
    n=$(op nombre)
    if [[ ! "$n" =~ ^[a-z][a-z0-9_]{0,15}$ ]]; then
        fallo "--nombre=${n:-} no es válido (optimizar.sh revisar cvd --nombre=NOMBRE)"
    fi
    mkdir -p "$ESTADO_DIR"
    chmod 700 "$ESTADO_DIR"
    exec 9>"$ESTADO_DIR/cvd-$n.cerrojo"
    if ! flock -n 9; then
        decir "  cvd «$n»: hay una instalación o una reparación en marcha: se mira la próxima vez"
        return 0
    fi
    if ! estado_leer "cvd-$n" || [ -z "${E_INSTALADA:-}" ]; then
        decir "  cvd «$n» no está instalado del todo: no hay nada que revisar"
        return 0
    fi
    CVD_N=$n
    cvd_marca_revisar "$n" || mal=1
    if [ -n "${E_LOG:-}" ] && [ -r "$E_LOG" ]; then
        read -r pc pt rc rt < <(cvd_copias_hora "$E_LOG")
        # Con muchas visitas y casi ninguna copia falla algo, aunque la marca esté.
        if [ "$rt" -ge 100 ] && [ $((rc * 20)) -lt "$rt" ]; then
            aviso "cvd «$n»: en la última hora solo $rc de $rt páginas (sin contar la portada) han salido de la copia"
            mal=1
        fi
    fi
    if [ "$mal" = 0 ] && [ -t 1 ]; then
        bien "cvd «$n»: marca ${E_MARCA_MODO:-origen}, portada del origen ${REV_COD:-sin mirar}; de la copia en la última hora: portada $pc de $pt, el resto $rc de $rt"
    fi
    return "$mal"
}

# La revisión periódica de una instancia ya instalada. Necesita la copia del instalador en $OPT_DIR/instalar.
cvd_revisar_poner() { # NOMBRE
    local u=$CVD_UNIDADES/cvd-revisar-$1.service t=$CVD_UNIDADES/cvd-revisar-$1.timer
    copia "$u"
    copia "$t"
    SUST=([N]="$1" [DOC]="$OPT_DIR/instalar/LEEME.md" [INSTALADOR]="$OPT_DIR/instalar")
    BLOQUE=()
    rellenar "$PLANTILLAS/cvd-revisar.service" "$u"
    rellenar "$PLANTILLAS/cvd-revisar.timer" "$t"
    systemctl daemon-reload
    systemctl enable --quiet "cvd-revisar-$1.timer" && systemctl restart "cvd-revisar-$1.timer"
}
