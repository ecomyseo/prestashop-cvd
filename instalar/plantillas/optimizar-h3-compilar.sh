#!/bin/bash
# Generado por optimizar.sh (pieza h3). Compila y pone al día la Nginx de HTTP/3, la que solo escucha en UDP 443.
#
#   optimizar-h3-compilar compilar          baja la última estable de nginx.org, comprueba su firma, le pone la ventana
#                                           inicial, la compila y deja el binario en @PREFIJO@/sbin (no reinicia nada)
#   optimizar-h3-compilar actualizar        lo lanza cada semana optimizar-h3-actualizar.timer: si nginx.org tiene una
#                                           estable nueva, la compila, la prueba y reinicia; si no arranca, vuelve la
#                                           anterior. Siempre acaba recargando (así lee el certificado renovado)
#   optimizar-h3-compilar claves            vuelve a traer las claves de firma de nginx.org (si cambian de firmante)
#   optimizar-h3-compilar parche FICHERO N  pone en ngx_event_quic.c la ventana inicial de N paquetes de 1200 bytes
#
# La firma se comprueba con las claves que se trajeron la primera vez (no se bajan otras en cada actualización: si
# nginx.org firma con una clave nueva, la versión nueva no se usa y queda dicho en @LOG@/compilar.log).
set -u -o pipefail
export LC_ALL=C
PREFIJO=@PREFIJO@
FUENTES=@FUENTES@
TEMPORALES=@TMP@
LOG=@LOG@
PID=@PID@
VENTANA=@VENTANA@
UNIDAD=@UNIDAD@
CONF=$PREFIJO/conf/optimizar-h3.conf
export GNUPGHOME=$FUENTES/gpg

# parche FICHERO N: la ventana con la que empieza cada conexión QUIC. Nginx trae la de RFC 9002, 10 paquetes como mucho
# (12.000 bytes): una página de 40-70 KB comprimida necesita dos o tres idas y vueltas. Con 48, una. 10 = no se toca.
parche() {
    local f=$1 n=$2
    if [ "$n" = 10 ]; then
        return 0
    fi
    perl -0pi -e 's/(congestion\.window = ngx_min\()10( \* NGX_QUIC_MIN_INITIAL_SIZE,\s+ngx_max\(2 \* NGX_QUIC_MIN_INITIAL_SIZE,\s+)14720\)\)/${1}'"$n"'${2}'"$((n * 1200))"'))/' "$f" || return 1
    grep -F "ngx_min($n * NGX_QUIC_MIN_INITIAL_SIZE," "$f" >/dev/null && grep -F "$((n * 1200))));" "$f" >/dev/null
}

ultima() {
    curl -sf https://nginx.org/en/download.html | grep -oE 'nginx-1\.[0-9]*[02468]\.[0-9]+\.tar\.gz' |
        sed 's/^nginx-//; s/\.tar\.gz$//' | sort -uV | tail -n 1
}

claves() {
    local k n=0
    mkdir -p "$GNUPGHOME"
    chmod 700 "$GNUPGHOME"
    for k in $(curl -sf https://nginx.org/en/pgp_keys.html | grep -oE '/keys/[a-z0-9_.-]+\.key' | sort -u); do
        if curl -sf "https://nginx.org$k" | gpg --batch --quiet --import 2>/dev/null; then
            n=$((n + 1))
        fi
    done
    if [ "$n" -eq 0 ]; then
        echo "no he podido traer ninguna clave de https://nginx.org/en/pgp_keys.html"
        return 1
    fi
    echo "claves de nginx.org: $n"
}

# compilar VERSIÓN: deja el binario en $FUENTES/nginx-VERSIÓN/objs/nginx y la ventana que lleva en $FUENTES/ventana.
compilar() {
    local v=$1 d=$FUENTES/nginx-$1 n=$VENTANA
    mkdir -p "$FUENTES"
    cd "$FUENTES" || return 1
    if ! curl -sf -o "nginx-$v.tar.gz" "https://nginx.org/download/nginx-$v.tar.gz" ||
        ! curl -sf -o "nginx-$v.tar.gz.asc" "https://nginx.org/download/nginx-$v.tar.gz.asc"; then
        echo "no he podido bajar nginx $v de nginx.org"
        return 1
    fi
    if [ ! -s "$GNUPGHOME/pubring.kbx" ] && [ ! -s "$GNUPGHOME/pubring.gpg" ]; then
        claves || return 1
    fi
    if ! gpg --batch --verify "nginx-$v.tar.gz.asc" "nginx-$v.tar.gz" 2>/dev/null; then
        echo "FIRMA NO VÁLIDA, o de una clave que no está entre las de nginx.org que se trajeron: nginx $v no se usa"
        echo "(si nginx.org ha cambiado de firmante: optimizar-h3-compilar claves, y comprueba la nueva en nginx.org)"
        return 1
    fi
    rm -rf "$d"
    tar xzf "nginx-$v.tar.gz" || return 1
    if parche "$d/src/event/quic/ngx_event_quic.c" "$n"; then
        echo "ventana inicial de QUIC: $n paquetes"
    else
        echo "AVISO: el parche de la ventana no encaja en nginx $v: se compila con la de serie (10 paquetes)"
        n=10
    fi
    printf '%s\n' "$n" > "$FUENTES/ventana"
    echo "compilando nginx $v (unos minutos)"
    if ! (cd "$d" && ./configure --prefix="$PREFIJO" --conf-path="$CONF" --pid-path="$PID" \
        --error-log-path="$LOG/error.log" --http-log-path="$LOG/access.log" \
        --http-client-body-temp-path="$TEMPORALES/cuerpo" --http-proxy-temp-path="$TEMPORALES/proxy" \
        --without-http_fastcgi_module --without-http_uwsgi_module --without-http_scgi_module \
        --without-http_memcached_module --without-http_gzip_module \
        --with-threads --with-http_ssl_module --with-http_v2_module --with-http_v3_module \
        --with-cc-opt='-O2 -fstack-protector-strong' --with-ld-opt='-Wl,-z,relro -Wl,-z,now' &&
        make -j"$(nproc)") > "$FUENTES/compilar-$v.log" 2>&1; then
        tail -n 15 "$FUENTES/compilar-$v.log"
        echo "nginx $v no compila (registro entero: $FUENTES/compilar-$v.log)"
        return 1
    fi
    "$d/objs/nginx" -V 2>&1 | grep -F -- '--with-http_v3_module' >/dev/null || { echo "nginx $v ha salido sin HTTP/3"; return 1; }
}

# poner VERSIÓN: el binario compilado pasa a ser el de la unidad (el anterior queda como nginx.anterior).
poner() {
    local v=$1 nuevo=$FUENTES/nginx-$1/objs/nginx
    mkdir -p "$PREFIJO/sbin" "$TEMPORALES" "$LOG"
    if [ -f "$CONF" ] && ! "$nuevo" -t -q -c "$CONF"; then
        echo "nginx $v no acepta $CONF"
        return 1
    fi
    if [ -x "$PREFIJO/sbin/nginx" ]; then
        cp -p "$PREFIJO/sbin/nginx" "$PREFIJO/sbin/nginx.anterior"
        cp -p "$PREFIJO/version" "$PREFIJO/version.anterior" 2>/dev/null || true
        cp -p "$PREFIJO/ventana" "$PREFIJO/ventana.anterior" 2>/dev/null || true
    fi
    install -m 755 "$nuevo" "$PREFIJO/sbin/nginx.nuevo" && mv -f "$PREFIJO/sbin/nginx.nuevo" "$PREFIJO/sbin/nginx" || return 1
    printf '%s\n' "$v" > "$PREFIJO/version"
    cp "$FUENTES/ventana" "$PREFIJO/ventana"
    rm -rf "$FUENTES/nginx-$v" "$FUENTES/nginx-$v.tar.gz" "$FUENTES/nginx-$v.tar.gz.asc"
}

recargar() {
    systemctl reload "$UNIDAD" 2>/dev/null || true
}

actualizar() {
    local v
    mkdir -p "$LOG"
    exec >> "$LOG/compilar.log" 2>&1
    echo "== $(date '+%Y-%m-%d %H:%M:%S')"
    v=$(ultima)
    if [ -z "$v" ]; then
        echo "no he podido leer la última versión en nginx.org"
        recargar
        return 0
    fi
    if [ "$v" = "$(cat "$PREFIJO/version" 2>/dev/null)" ]; then
        echo "al día: nginx $v"
        recargar
        return 0
    fi
    if ! compilar "$v" || ! poner "$v"; then
        rm -rf "$FUENTES/nginx-$v"
        recargar
        return 1
    fi
    systemctl restart "$UNIDAD"
    sleep 2
    if systemctl is-active --quiet "$UNIDAD"; then
        echo "puesta nginx $v"
        return 0
    fi
    echo "nginx $v no arranca: vuelve la anterior"
    install -m 755 "$PREFIJO/sbin/nginx.anterior" "$PREFIJO/sbin/nginx"
    cp -p "$PREFIJO/version.anterior" "$PREFIJO/version" 2>/dev/null || true
    cp -p "$PREFIJO/ventana.anterior" "$PREFIJO/ventana" 2>/dev/null || true
    systemctl restart "$UNIDAD"
    return 1
}

case "${1:-}" in
compilar)
    v=$(ultima)
    [ -n "$v" ] || { echo "no he podido leer la última versión en https://nginx.org/en/download.html"; exit 1; }
    compilar "$v" && poner "$v"
    ;;
actualizar) actualizar ;;
claves) claves ;;
parche) parche "$2" "$3" ;;
*)
    echo "uso: $0 compilar|actualizar|claves|parche FICHERO N" >&2
    exit 2
    ;;
esac
