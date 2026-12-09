# Pieza «zlib-ng»: Nginx comprime con zlib-ng (modo compatible con zlib) en lugar de la zlib de la distribución.
# Solo cambia Nginx (LD_LIBRARY_PATH en su servicio); el resto del sistema sigue con la zlib de siempre.
#
# AVISO: zlib-ng compilado a mano NO recibe las actualizaciones de seguridad de la distribución. Si se publica un fallo
# de seguridad en zlib-ng, sigue abierto en Nginx hasta que se recompile (optimizar.sh quitar zlib-ng; instalar zlib-ng)
# y se reinicie Nginx. Por eso hay que aceptarlo con --acepto-zlib-ng.

ZNG_DROPIN=/etc/systemd/system/nginx.service.d/optimizar-zlib-ng.conf
NGINX_CONF=${NGINX_CONF:-/etc/nginx/nginx.conf}
NGINX_CONFD=${NGINX_CONFD:-/etc/nginx/conf.d}
ZNG_GZIP=$NGINX_CONFD/optimizar-gzip.conf

# El nivel de gzip importa más con zlib-ng: en el 1, el que Nginx usa si no se le dice otro, zlib-ng cambia a un método
# rapidísimo que comprime peor, y las páginas salen un 20 % más grandes que con zlib (medido en PrestaShop 9.2:
# 30.532 bytes frente a 25.292). Del 2 en adelante pesan lo mismo que con zlib y se comprimen antes.

# zng_nivel_en FICHERO PROFUNDIDAD: los gzip_comp_level que hay a esa profundidad de llaves (comentarios fuera).
zng_nivel_en() {
    awk -v base="$2" '{ sub(/#.*/, "") }
        prof == base && match($0, /^[[:space:]]*gzip_comp_level[[:space:]]+[0-9]+/) {
            n = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", n); print n }
        { a = gsub(/\{/, "{"); c = gsub(/\}/, "}"); prof += a - c }' "$1"
}

# El nivel que vale para todos los servidores que no digan otro (el del bloque http): el de nginx.conf dentro de http{}
# o el de un fichero de conf.d fuera de cualquier bloque. Vacío si no se dice (Nginx usa el 1). No cuenta el nuestro.
zng_nivel_http() {
    local f
    {
        if [ -f "$NGINX_CONF" ]; then zng_nivel_en "$NGINX_CONF" 1; fi
        for f in "$NGINX_CONFD"/*.conf; do
            if [ -f "$f" ] && [ "$f" != "$ZNG_GZIP" ]; then zng_nivel_en "$f" 0; fi
        done
    } | tail -n 1
}

zng_gzip_poner() {
    local n=$1 hay
    hay=$(zng_nivel_http)
    if [ -n "$hay" ]; then
        if [ "$hay" = "$n" ]; then
            bien "Nginx ya comprime a nivel $n en su bloque http"
            return 0
        fi
        fallo "el bloque http de Nginx ya dice gzip_comp_level $hay: cámbialo allí (--gzip-nivel no lo pisa)"
    fi
    copia "$ZNG_GZIP"
    printf '# Generado por optimizar.sh (pieza zlib-ng) el %s. Para quitarlo: optimizar.sh quitar zlib-ng\n# Con zlib-ng, el nivel 1 deja las páginas un 20 %% más grandes; desde el 2 pesan como con zlib.\n# Vale para los servidores que no digan otro nivel.\ngzip_comp_level %s;\n' \
        "$(hoy)" "$n" > "$ZNG_GZIP"
    if ! nginx -t > /dev/null 2>&1 || ! nginx -T 2>/dev/null | grep -F "# configuration file $ZNG_GZIP:" > /dev/null; then
        reponer "$ZNG_GZIP"
        fallo "Nginx no acepta $ZNG_GZIP o no lo lee (¿no incluye $NGINX_CONFD en el bloque http?): pon «gzip_comp_level $n;» en su bloque http a mano"
    fi
    systemctl reload nginx
    estado_poner zlib-ng GZIP "$n"
    bien "Nginx comprime a nivel $n en los servidores que no dicen otro"
}

zng_dir() {
    if tiene usar-zlib-ng; then
        op usar-zlib-ng
    elif ! tiene zlib-ng-version && [ -f "$OPT_DIR/zlib-ng-2.1/lib/libz.so.1" ]; then
        printf '%s/zlib-ng-2.1' "$OPT_DIR"
    else
        printf '%s/zlib-ng' "$OPT_DIR"
    fi
}

# Los procesos del servicio nginx: el principal y sus hijos. Otro Nginx de la máquina (h3, un panel) no cuenta.
zng_procesos() {
    local principal
    principal=$(systemctl show -p MainPID --value nginx 2>/dev/null || true)
    [[ "$principal" =~ ^[1-9][0-9]*$ ]] || return 0
    printf '%s\n' "$principal"
    pgrep -P "$principal" || true
}

# zng_volver PREVIO: deja el servicio como estaba antes de este intento (sin nada, o con la biblioteca que ya tenía).
zng_volver() {
    if [ -n "$1" ]; then
        printf '%s\n' "$1" > "$ZNG_DROPIN"
    else
        reponer "$ZNG_DROPIN"
    fi
}

# Las zlib-ng que se compilan, con la suma sha256 del paquete de su etiqueta en GitHub: lo que se baja se compila y se
# carga dentro de Nginx, así que sin suma que cuadre no se toca. Calculadas el 08/12/2026 y cotejadas fichero a fichero
# con la etiqueta bajada con git. Para admitir otra versión: bajarla, cotejarla y añadirla aquí.
ZNG_SUMAS='2.1.8 e5c57916998604ae5eebcf7008a1024dbb05780a19e672ab50b43c00c1874c84
2.3.2 6a0561b50b8f5f6434a6a9e667a67026f2b2064a1ffa959c6b2dae320161c2a8
2.3.3 f9c65aa9c852eb8255b636fd9f07ce1c406f061ec19a2e7d508b318ca0c907d1'

# zng_ultima PATRÓN: la versión más nueva de la tabla que lo cumple.
zng_ultima() {
    printf '%s\n' "$ZNG_SUMAS" | cut -d' ' -f1 | grep -x "$1" | sort -V | tail -1
}

# zng_suma VERSIÓN: la suma apuntada de esa versión; nada si no está en la tabla.
zng_suma() {
    printf '%s\n' "$ZNG_SUMAS" | awk -v v="$1" '$1 == v { print $2 }'
}

# zng_version_pedida: corta antes de instalar nada si se pide una versión de la que no hay suma.
zng_version_pedida() {
    local v
    v=$(op zlib-ng-version)
    [ -z "$v" ] || [ -n "$(zng_suma "$v")" ] || tiene zlib-ng-sin-comprobar
}

# Nginx reserva de antemano la memoria de gzip, y las versiones anteriores a la que conoce las zlib-ng nuevas se quedan
# cortas: comprimen igual, pero dejan una alerta en el registro por cada respuesta (05/12/2026: 23.744 con Nginx 1.24).
# zng_alertas DIR: cuántas deja un Nginx aparte, con sus propios ficheros y sin tocar el que está en marcha.
zng_alertas() {
    local dir=$1 t nivel n total=0 u=()
    t=$(mktemp -d) || return 1
    chmod 755 "$t"
    head -c 200000 /dev/urandom | base64 > "$t/a.txt"
    chmod 644 "$t/a.txt"
    for n in 1 2 3 4 5 6; do u+=("http://zng/a.txt"); done
    for nivel in 1 6; do
        {
            printf 'pid %s/%s.pid;\nerror_log %s/%s.log;\nworker_processes 1;\nevents {}\n' "$t" "$nivel" "$t" "$nivel"
            printf 'http {\n    access_log off;\n    gzip on;\n    gzip_types text/plain;\n    gzip_comp_level %s;\n' "$nivel"
            for n in client_body proxy fastcgi uwsgi scgi; do printf '    %s_temp_path %s/%s;\n' "$n" "$t" "$n"; done
            printf '    server {\n        listen unix:%s/%s.sock;\n        root %s;\n        default_type text/plain;\n    }\n}\n' "$t" "$nivel" "$t"
        } > "$t/$nivel.conf"
        if ! LD_LIBRARY_PATH="$dir/lib" nginx -p "$t/" -c "$t/$nivel.conf" > "$t/arranque.log" 2>&1; then
            tail -n 3 "$t/arranque.log" >&2
            rm -rf "$t"
            return 1
        fi
        # Seis respuestas por la misma conexión: con la primera Nginx se entera de que es zlib-ng.
        n=$(curl -s --max-time 20 --unix-socket "$t/$nivel.sock" -H 'Accept-Encoding: gzip' -D - "${u[@]}" 2>/dev/null |
            grep -a -i -c 'content-encoding: gzip' || true)
        nginx -p "$t/" -c "$t/$nivel.conf" -s stop > /dev/null 2>&1 || true
        sleep 0.5
        if [ "$n" -ne 6 ]; then
            echo "el Nginx de prueba ha comprimido $n de 6 respuestas" >&2
            rm -rf "$t"
            return 1
        fi
        n=$(grep -c 'failed to use preallocated memory' "$t/$nivel.log" || true)
        total=$((total + n))
    done
    rm -rf "$t"
    printf '%s' "$total"
}

# zng_elegir DIR: deja en ZNG_USAR la zlib-ng que se pondrá. Si la de DIR no cuadra con este Nginx, la última 2.1.
zng_elegir() {
    local dir=$1 a v
    ZNG_USAR=$dir
    a=$(zng_alertas "$dir") || fallo "no he podido probar zlib-ng con un Nginx aparte: no se pone"
    [ "$a" -gt 0 ] || return 0
    if tiene zlib-ng-version || tiene usar-zlib-ng; then
        fallo "con esa zlib-ng este Nginx deja una alerta por cada respuesta comprimida: usa una 2.1 (--zlib-ng-version=2.1.X) o actualiza Nginx"
    fi
    ZNG_USAR=$OPT_DIR/zlib-ng-2.1
    [ "$ZNG_USAR" != "$dir" ] || fallo "tampoco la zlib-ng 2.1 cuadra con este Nginx: no se pone"
    v=$(zng_ultima '2\.1\.[0-9]*')
    [ -n "$v" ] || fallo "este Nginx necesita zlib-ng 2.1 y no sé cuál es la última: dila con --zlib-ng-version"
    aviso "este Nginx no calcula bien la memoria de las zlib-ng nuevas (una alerta por respuesta): se pone la $v"
    [ -f "$ZNG_USAR/lib/libz.so.1" ] || zlib_ng_compilar "$ZNG_USAR" "$v"
    zng_probar "$ZNG_USAR" || fallo "zlib-ng de $ZNG_USAR no comprime bien: no se usa"
    a=$(zng_alertas "$ZNG_USAR") || fallo "no he podido probar zlib-ng $v con un Nginx aparte: no se pone"
    [ "$a" -eq 0 ] || fallo "tampoco la zlib-ng $v cuadra con este Nginx ($a alertas): no se pone"
}

zng_aviso() {
    aviso "zlib-ng se compila a mano: NO recibe las actualizaciones de seguridad de la distribución. Un fallo que se"
    aviso "publique en zlib-ng sigue abierto en Nginx hasta que lo recompiles. Afecta solo a Nginx."
}

# Lo que comprime esta biblioteca lo descomprime la zlib del sistema, byte a byte.
zng_probar() {
    python3 - "$1/lib/libz.so.1" <<'PY'
import ctypes, sys, zlib
ng = ctypes.CDLL(sys.argv[1])
ng.compressBound.restype = ctypes.c_ulong
datos = (b'<div class="producto">Camiseta tecnica 42</div>\n' * 2000) + bytes(range(256)) * 40
for nivel in (1, 6, 9):
    tam = ctypes.c_ulong(ng.compressBound(ctypes.c_ulong(len(datos))))
    sal = ctypes.create_string_buffer(tam.value)
    if ng.compress2(sal, ctypes.byref(tam), datos, ctypes.c_ulong(len(datos)), nivel) != 0:
        sys.exit('compress2 falla en el nivel %d' % nivel)
    if zlib.decompress(sal.raw[:tam.value]) != datos:
        sys.exit('lo comprimido en el nivel %d no se descomprime igual' % nivel)
PY
}

zlib_ng_comprobar() {
    local dir
    dir=$(zng_dir)
    zng_aviso
    if [ "$ACCION" = instalar ] && ! tiene acepto-zlib-ng; then
        falta "para instalarlo hay que aceptar lo anterior con --acepto-zlib-ng"
    fi
    detectar_nginx
    if ldd "$(command -v nginx)" 2>/dev/null | grep 'libz\.so\.1' >/dev/null; then
        bien "Nginx $NGINX_V usa zlib como biblioteca compartida"
    else
        falta "Nginx no enlaza libz.so.1 como biblioteca compartida (la lleva dentro): zlib-ng no puede cambiarla"
    fi
    command -v systemctl >/dev/null || falta "sin systemd"
    command -v python3 >/dev/null || falta "falta python3 (para comprobar la compresión antes de usarla)"
    if tiene usar-zlib-ng; then
        if [ ! -f "$dir/lib/libz.so.1" ]; then
            falta "no hay $dir/lib/libz.so.1 (--usar-zlib-ng)"
        elif ruta_de_root "$dir/lib/libz.so.1"; then
            bien "zlib-ng ya compilado en $dir"
        else
            falta "$dir y las carpetas que lo contienen tienen que ser de root y que nadie más pueda escribir en ellas: Nginx lo carga como root"
        fi
    elif [ -f "$dir/lib/libz.so.1" ]; then
        bien "zlib-ng ya compilado en $dir (de una instalación anterior)"
    else
        local h
        for h in gcc make curl tar sha256sum; do
            command -v "$h" >/dev/null || falta "para compilar zlib-ng falta $h (o usa --usar-zlib-ng=DIR)"
        done
        zng_version_pedida || falta "no tengo la suma de zlib-ng $(op zlib-ng-version): usa una de la tabla ($(printf '%s\n' "$ZNG_SUMAS" | cut -d' ' -f1 | paste -sd' ')) o, bajo tu responsabilidad, --zlib-ng-sin-comprobar"
    fi
    local hay
    hay=$(zng_nivel_http)
    if tiene gzip-nivel; then
        if [[ ! "$(op gzip-nivel)" =~ ^[1-9]$ ]]; then
            falta "--gzip-nivel va del 1 al 9"
        elif [ -n "$hay" ] && [ "$hay" != "$(op gzip-nivel)" ]; then
            falta "el bloque http de Nginx ya dice gzip_comp_level $hay: cámbialo allí o quita --gzip-nivel"
        elif [ -z "$hay" ] && [ ! -d "$NGINX_CONFD" ]; then
            falta "no hay $NGINX_CONFD para poner el nivel de gzip: ponlo a mano en el bloque http y quita --gzip-nivel"
        else
            bien "nivel de gzip: $(op gzip-nivel)"
        fi
    elif [ "${hay:-1}" = 1 ] && [ ! -f "$ZNG_GZIP" ]; then
        aviso "Nginx comprime a nivel 1${hay:+ (lo dice su bloque http)}${hay:- (el que usa si no se le dice otro)}. Con zlib-ng ese nivel deja"
        aviso "las páginas un 20 % más grandes que con zlib; añade --gzip-nivel=5 y pesarán como antes (o menos)."
    fi
}

zlib_ng_plan() {
    local dir
    dir=$(zng_dir)
    if [ ! -f "$dir/lib/libz.so.1" ]; then
        decir "  compilar zlib-ng $(op zlib-ng-version "$(zng_ultima '[0-9]*\.[0-9]*\.[0-9]*')") (--zlib-compat) en $dir"
    fi
    decir "  comprobar que lo que comprime lo descomprime la zlib del sistema"
    decir "  probar con un Nginx aparte que no deja alertas de memoria; si las deja, compilar y usar la zlib-ng 2.1"
    decir "  escribir $ZNG_DROPIN (LD_LIBRARY_PATH=$dir/lib, solo para Nginx)"
    decir "  REINICIAR Nginx (corta las conexiones abiertas un instante) y comprobar que sus procesos cargan zlib-ng"
    if tiene gzip-nivel; then
        decir "  escribir $ZNG_GZIP (gzip_comp_level $(op gzip-nivel) donde no se diga otro) y recargar Nginx"
    fi
}

zlib_ng_compilar() {
    local dir=$1 v src suma esperada
    v=${2:-$(op zlib-ng-version)}
    if [ -z "$v" ]; then
        v=$(zng_ultima '[0-9]*\.[0-9]*\.[0-9]*')
    fi
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fallo "no sé qué versión de zlib-ng compilar (--zlib-ng-version)"
    esperada=$(zng_suma "$v")
    [ -n "$esperada" ] || tiene zlib-ng-sin-comprobar ||
        fallo "no tengo la suma de zlib-ng $v: no se compila (--zlib-ng-sin-comprobar para saltárselo)"
    src=$(mktemp -d)
    paso "compilando zlib-ng $v en $dir"
    curl -sfL -o "$src/z.tar.gz" "https://github.com/zlib-ng/zlib-ng/archive/refs/tags/$v.tar.gz" ||
        fallo "no he podido bajar zlib-ng $v"
    suma=$(sha256sum "$src/z.tar.gz" | cut -c1-64)
    if [ "$suma" = "$esperada" ]; then
        decir "  sha256 comprobado: $suma"
    elif tiene zlib-ng-sin-comprobar; then
        aviso "zlib-ng $v se compila SIN COMPROBAR (--zlib-ng-sin-comprobar): la bajada tiene sha256 $suma y ${esperada:-no hay ninguna apuntada}"
    else
        rm -rf "$src"
        fallo "la bajada de zlib-ng $v no es la esperada (sha256 $suma, tenía que ser $esperada): no se compila"
    fi
    tar xzf "$src/z.tar.gz" -C "$src" || fallo "el paquete de zlib-ng no se abre"
    (cd "$src/zlib-ng-$v" && ./configure --zlib-compat --prefix="$dir" && make -j"$(nproc)" && make install) \
        > "$src/compilar.log" 2>&1 || { tail -n 5 "$src/compilar.log"; fallo "zlib-ng no compila (registro: $src/compilar.log)"; }
    rm -rf "$src"
    estado_poner zlib-ng COMPILADO "$dir"
    estado_poner zlib-ng VERSION "$v"
}

zlib_ng_instalar() {
    local dir p n=0 m=0
    dir=$(zng_dir)
    if [ ! -f "$dir/lib/libz.so.1" ]; then
        zlib_ng_compilar "$dir"
    fi
    ruta_de_root "$dir/lib/libz.so.1" || fallo "$dir no es solo de root: no se usa"
    zng_probar "$dir" || fallo "zlib-ng de $dir no comprime bien: no se usa"
    bien "zlib-ng comprime y la zlib del sistema lo descomprime igual"
    zng_elegir "$dir"
    local primero=$dir
    dir=$ZNG_USAR
    ruta_de_root "$dir/lib/libz.so.1" || fallo "$dir no es solo de root: no se usa"
    bien "un Nginx aparte con $dir no deja alertas de memoria"
    local previo=''
    if [ -f "$ZNG_DROPIN" ]; then previo=$(cat "$ZNG_DROPIN"); fi
    copia "$ZNG_DROPIN"
    mkdir -p "$(dirname "$ZNG_DROPIN")"
    printf '# Generado por optimizar.sh (pieza zlib-ng) el %s. Para quitarlo: optimizar.sh quitar zlib-ng\n[Service]\nEnvironment=LD_LIBRARY_PATH=%s/lib\n' \
        "$(hoy)" "$dir" > "$ZNG_DROPIN"
    systemctl daemon-reload
    systemctl restart nginx
    sleep 1
    for p in $(zng_procesos); do
        n=$((n + 1))
        if grep -q "$dir/lib/libz" "/proc/$p/maps" 2>/dev/null; then m=$((m + 1)); fi
    done
    if ! systemctl is-active --quiet nginx || [ "$n" -eq 0 ] || [ "$m" -ne "$n" ]; then
        zng_volver "$previo"
        systemctl daemon-reload
        systemctl restart nginx
        fallo "Nginx no carga zlib-ng ($m de $n procesos): quitado y Nginx reiniciado como estaba"
    fi
    estado_poner zlib-ng DIR "$dir"
    bien "Nginx comprime con zlib-ng ($m de $n procesos)"
    if [ "$primero" != "$dir" ] && [ "$primero" = "$OPT_DIR/zlib-ng" ] && [ -d "$primero" ]; then
        rm -rf "$primero"
        bien "borrada $primero, que con este Nginx no vale"
    fi
    if tiene gzip-nivel; then
        zng_gzip_poner "$(op gzip-nivel)"
    fi
}

zlib_ng_quitar() {
    if ! estado_leer zlib-ng; then
        bien "zlib-ng no estaba puesto"
        return 0
    fi
    reponer "$ZNG_DROPIN"
    reponer "$ZNG_GZIP"
    systemctl daemon-reload
    systemctl restart nginx
    systemctl is-active --quiet nginx || fallo "Nginx no arranca tras quitar zlib-ng"
    bien "Nginx vuelve a la zlib de la distribución"
    if [ -n "${E_COMPILADO:-}" ] && [ -d "$E_COMPILADO" ]; then
        rm -rf "$E_COMPILADO"
        bien "borrado $E_COMPILADO (lo había compilado el instalador)"
    fi
    estado_borrar zlib-ng
}

zlib_ng_estado() {
    local p n=0 m=0
    if ! estado_leer zlib-ng; then
        decir "  no puesto"
        return 0
    fi
    for p in $(zng_procesos); do
        n=$((n + 1))
        if grep -q "$E_DIR/lib/libz" "/proc/$p/maps" 2>/dev/null; then m=$((m + 1)); fi
    done
    local g
    g=$(zng_nivel_http)
    if [ -f "$ZNG_GZIP" ]; then g=$(zng_nivel_en "$ZNG_GZIP" 0 | tail -n 1); fi
    decir "  $E_DIR${E_VERSION:+ (versión $E_VERSION)}: $m de $n procesos de Nginx lo usan; gzip a nivel ${g:-1 (el de Nginx si no se dice)}"
    if [ "${g:-1}" = 1 ]; then
        aviso "con zlib-ng, el nivel 1 deja las páginas un 20 % más grandes: reinstala con --gzip-nivel=5"
    fi
}
