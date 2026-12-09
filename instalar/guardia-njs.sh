#!/bin/bash
# Guardián del módulo njs en un Nginx que se actualiza solo (Plesk: sw-nginx).
#
# Un módulo de Nginx solo sirve para la versión con la que se compiló. Si Nginx se actualiza y el módulo se queda
# cargado, Nginx no arranca. Este guion lo impide:
#   - antes de que apt instale un Nginx nuevo, el borde pasa a modo directo (sin caché, sin njs) y avisa;
#   - después, baja de nginx.org el módulo de esa versión, comprueba su firma, lo prueba aparte y solo entonces
#     reactiva la caché;
#   - antes de arrancar Nginx hace la misma comprobación, sin red, para que un módulo que no encaje nunca lo impida.
#
#   guardia-njs.sh instalar --correo=DIRECCIÓN [--nombre-servidor=TEXTO]
#   guardia-njs.sh estado | directo | activar | quitar
#   guardia-njs.sh antes | pedir | despues | arrancar      (las usan apt y systemd)
set -u
export LC_ALL=C

NGX=${GUARDIA_NGX:-/usr/sbin/nginx}
NGX_ETC=${GUARDIA_NGX_ETC:-/etc/nginx}
PAQUETE=${GUARDIA_PAQUETE:-sw-nginx}
ETC=${GUARDIA_ETC:-/etc/optimizar}
VAR=${GUARDIA_VAR:-/var/lib/optimizar-njs}
LIB=${GUARDIA_LIB:-/usr/local/lib/optimizar-njs}
UNIDADES=${GUARDIA_UNIDADES:-/etc/systemd/system}
APT_D=${GUARDIA_APT_D:-/etc/apt/apt.conf.d}
SENDMAIL=${GUARDIA_SENDMAIL:-/usr/sbin/sendmail}
BLOQUEO_APT=${GUARDIA_BLOQUEO_APT:-/var/lib/dpkg/lock-frontend}

CONFD=$NGX_ETC/conf.d
CARGA=$NGX_ETC/modules.conf.d/zz-optimizar-njs.conf
MARCA='# guardia-njs: modo directo'
CORREO=
NOMBRE=
REPO=
DIST=
# shellcheck disable=SC1091
[ -f "$ETC/njs.conf" ] && . "$ETC/njs.conf"

decir() {
    printf '%s\n' "guardia-njs: $*"
    if [ -d "$VAR" ]; then
        printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$VAR/diario.log" 2>/dev/null
    fi
}

# avisar CLAVE ASUNTO TEXTO: un correo por cada situación nueva (la misma no se repite hasta el día siguiente).
avisar() {
    local clave="$1 $(date +%F)"
    decir "$2"
    if [ -f "$VAR/aviso" ] && [ "$(cat "$VAR/aviso")" = "$clave" ]; then
        return 0
    fi
    printf '%s\n' "$clave" > "$VAR/aviso"
    if [ -z "$CORREO" ] || [ ! -x "$SENDMAIL" ]; then
        decir "sin correo configurado o sin $SENDMAIL: el aviso queda solo aquí"
        return 0
    fi
    printf 'To: %s\nSubject: [%s] %s\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n%s\n\nServidor: %s\nFecha: %s\nDiario: %s\n' \
        "$CORREO" "${NOMBRE:-$(hostname)}" "$2" "$3" "$(hostname)" "$(date '+%Y-%m-%d %H:%M:%S')" "$VAR/diario.log" |
        timeout 30 "$SENDMAIL" -t -oi || decir "el correo no ha salido (sendmail ha devuelto error)"
}

huella() { sha256sum "$(readlink -f "$NGX")" | cut -d' ' -f1; }
version_nginx() { "$NGX" -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1; }
modulo_de() { printf '%s' "$VAR/modulos/$1/ngx_http_js_module.so"; }

# Los ficheros del borde: los que tienen las reglas completas o el sustituto de modo directo.
bordes() {
    local f
    for f in "$CONFD"/optimizar-cvd-*.conf; do
        [ -f "$f" ] && printf '%s\n' "$f"
    done
}

es_directo() { head -n 1 "$1" | grep -F "$MARCA" >/dev/null; }
instancia() { local n=${1##*/optimizar-cvd-}; printf '%s' "${n%.conf}"; }

# La clave de la instancia $1, y curl con ella (por la entrada, para que no salga en la lista de procesos).
clave_de() { sed -n 's/.*default "\([0-9a-f]\{64\}\)".*/\1/p' "$CONFD/optimizar-clave-$1.conf" 2>/dev/null; }
curl_clave() {
    local n=$1
    shift
    printf 'header = "X-Cvd-Clave: %s"\n' "$(clave_de "$n")" | curl -K - "$@"
}

# ¿Está la caché puesta (módulo cargado)?
activa() { [ -f "$CARGA" ]; }

# El módulo cargado es el de este mismo binario de Nginx.
encaja() {
    activa || return 1
    local m
    m=$(sed -n 's/^load_module \(.*\);$/\1/p' "$CARGA")
    [ -f "$m" ] && [ "$m" = "$(modulo_de "$(huella)")" ]
}

nginx_t() { "$NGX" -t -q >"$VAR/nginx-t.txt" 2>&1; }

recargar() {
    local p
    systemctl is-active --quiet nginx || return 0
    p=$(systemctl show -p MainPID --value nginx)
    # Si el binario se cambió sin reiniciar, el proceso viejo no puede cargar un módulo del nuevo: hay que reiniciar.
    case $(readlink "/proc/$p/exe" 2>/dev/null) in
    *'(deleted)') systemctl restart nginx ;;
    *) systemctl reload nginx ;;
    esac
}

servicios() {
    local orden=$1 f n s
    for f in $(bordes); do
        n=$(instancia "$f")
        for s in "cvd-vigilante-$n.service" "cvd-calentador-$n.service"; do
            [ -f "$UNIDADES/$s" ] && systemctl "$orden" --no-block "$s" 2>/dev/null
        done
    done
}

# sustituto COMPLETO DESTINO: el borde sin njs ni caché. Escucha donde escuchaba y lo manda todo a la tienda, así el
# servidor público no nota el cambio.
sustituto() {
    local f=$1 n escucha origen directo host cuerpo c_origen c_directo
    n=$(instancia "$f")
    escucha=$(grep -E '^[[:space:]]*listen[[:space:]].*reuseport;' "$f" | head -n 1 | sed 's/^[[:space:]]*//')
    origen=$(servidor_de "$f" _origen)
    # Las visitas que no comparten copia van a «directo» (con la marca, un origen distinto): en modo directo, igual.
    directo=$(servidor_de "$f" _directo)
    # La clave que pide cada destino (vacía si no es de cvd, o en un borde de antes de que la hubiera).
    c_origen=$(sed -n 's/^#[[:space:]]*clave-origen //p' "$f")
    c_directo=$(sed -n 's/^#[[:space:]]*clave-directo //p' "$f")
    host=$(awk '$1 == "proxy_set_header" && $2 == "Host" { sub(/;$/, "", $3); print $3; exit }' "$f")
    cuerpo=$(awk '$1 == "client_max_body_size" { sub(/;$/, "", $2); print $2; exit }' "$f")
    if [ -z "$escucha" ] || [ -z "$origen" ] || [ -z "$host" ]; then
        return 1
    fi
    cat > "$2" <<FIN
$MARCA (la caché vuelve sola cuando haya módulo njs para este Nginx)
map \$http_x_forwarded_proto \$cvdg_${n}_proto {
    default http;
    https https;
}
map \$http_x_forwarded_for \$cvdg_${n}_xff {
    "" \$remote_addr;
    default \$http_x_forwarded_for;
}
map "\$remote_addr|\$http_x_forwarded_for" \$cvdg_${n}_borde {
    default "";
    "~^(?:127\.0\.0\.1|::1)\|(?:127\.0\.0\.1|::1)?\$" sin-modulo;
}
server {
    $escucha
    server_name _;
    set_real_ip_from 127.0.0.1;
    set_real_ip_from ::1;
    real_ip_header X-Real-IP;
    client_max_body_size ${cuerpo:-64m};

    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$cvdg_${n}_xff;
    proxy_set_header X-Forwarded-Proto \$cvdg_${n}_proto;
    proxy_set_header X-Cvd-Copia "";
    proxy_set_header X-Cvd-Clave \$cvdg_${n}_clave;
    proxy_read_timeout 300s;
    proxy_request_buffering off;
    proxy_buffers 16 32k;
    proxy_buffer_size 64k;
    proxy_busy_buffers_size 128k;
    add_header X-Ps-Borde \$cvdg_${n}_borde always;

    location / {
        set \$cvdg_${n}_clave ${c_directo:-\"\"};
        proxy_pass http://${directo:-$origen};
    }

    location ~* "^/((themes|modules|js|img|c|[0-9]+(-[A-Za-z0-9_-]+)?)/.*|[^/]+)\\.(css|js|mjs|svg|woff2?|ttf|otf|eot|ico|gif|webp|avif|jpe?g|png)\$" {
        set \$cvdg_${n}_clave ${c_origen:-\"\"};
        proxy_pass http://$origen;
    }
}
FIN
}

# El «server» del upstream de una instancia que acaba en _origen o _directo.
servidor_de() {
    awk -v fin="$2" '$1 == "upstream" { d = (substr($2, length($2) - length(fin) + 1) == fin); next } d && $1 == "server" { sub(/;$/, "", $2); print $2; exit }' "$1"
}

# a_directo [sin-recargar]: quita njs de Nginx. Devuelve 1 si Nginx no acepta la configuración ni así.
a_directo() {
    local f n
    mkdir -p "$VAR/completo"
    servicios stop
    for f in $(bordes); do
        es_directo "$f" && continue
        n=${f##*/}
        cp -p "$f" "$VAR/completo/$n"
        if sustituto "$f" "$VAR/sustituto.tmp"; then
            install -m 644 "$VAR/sustituto.tmp" "$f"
            rm -f "$VAR/sustituto.tmp"
        else
            decir "no entiendo $f: lo aparto, ese dominio se quedará sin borde"
            rm -f "$f"
        fi
    done
    rm -f "$CARGA"
    if ! nginx_t; then
        decir "Nginx no acepta la configuración ni en modo directo: $(tail -n 3 "$VAR/nginx-t.txt")"
        return 1
    fi
    [ "${1:-}" = sin-recargar ] || recargar
}

# bajar_modulo VERSIÓN CARPETA: el módulo oficial de nginx.org de esa versión, con la firma del repositorio comprobada.
bajar_modulo() {
    local v=$1 t=$2 base suma ver ruta sha arq
    arq=$(dpkg --print-architecture)
    base=$REPO
    curl -fsS --max-time 60 -o "$t/InRelease" "$base/dists/$DIST/InRelease" || { PORQUE='no puedo bajar el índice de nginx.org'; return 1; }
    gpgv --keyring "$VAR/clave.gpg" "$t/InRelease" >/dev/null 2>&1 || { PORQUE='la firma del repositorio de nginx.org no es válida'; return 1; }
    curl -fsS --max-time 120 -o "$t/Packages.gz" "$base/dists/$DIST/nginx/binary-$arq/Packages.gz" || { PORQUE='no puedo bajar la lista de paquetes'; return 1; }
    suma=$(sha256sum "$t/Packages.gz" | cut -d' ' -f1)
    tr -d '\r' < "$t/InRelease" | grep "^ $suma .* nginx/binary-$arq/Packages.gz\$" >/dev/null || { PORQUE='la lista de paquetes no coincide con la firmada'; return 1; }
    zcat "$t/Packages.gz" | awk -v v="$v" 'BEGIN { RS = ""; FS = "\n" } {
        p = ""; ver = ""; f = ""; s = ""
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^Package: /) p = substr($i, 10)
            if ($i ~ /^Version: /) ver = substr($i, 10)
            if ($i ~ /^Filename: /) f = substr($i, 11)
            if ($i ~ /^SHA256: /) s = substr($i, 9)
        }
        if (p == "nginx-module-njs" && index(ver, v "+") == 1) print ver, f, s
    }' | sort -V > "$t/candidatos"
    ver=
    read -r ver ruta sha < <(tail -n 1 "$t/candidatos")
    [ -n "$ver" ] || { PORQUE="nginx.org todavía no publica el módulo njs para Nginx $v"; return 1; }
    curl -fsS --max-time 180 -o "$t/m.deb" "$base/$ruta" || { PORQUE='no puedo bajar el módulo'; return 1; }
    echo "$sha  $t/m.deb" | sha256sum -c - >/dev/null 2>&1 || { PORQUE='el módulo bajado no coincide con su suma firmada'; return 1; }
    dpkg-deb -x "$t/m.deb" "$t/x" || { PORQUE='no puedo abrir el paquete del módulo'; return 1; }
    [ -f "$t/x/usr/lib/nginx/modules/ngx_http_js_module.so" ] || { PORQUE='el paquete no trae ngx_http_js_module.so'; return 1; }
    decir "módulo $ver bajado y comprobado"
}

# probar_modulo FICHERO CARPETA: arranca un Nginx aparte (solo un socket en la carpeta temporal) con ese módulo y el
# JavaScript del borde, le pide una página y lo para. El Nginx en marcha no se toca.
probar_modulo() {
    local m=$1 t=$2 r=1 i
    cp "$LIB/prueba.js" "$t/cvd.js"
    cat > "$t/prueba.conf" <<FIN
load_module $m;
user root;
worker_processes 1;
pid $t/n.pid;
error_log $t/error.log;
events {}
http {
    access_log off;
    js_shared_dict_zone zone=cvd_1:8m;
    js_import cvd_1 from $t/cvd.js;
    js_set \$cvd_1_ver cvd_1.version;
    js_set \$cvd_1_cubo cvd_1.cubo;
    js_set \$cvd_1_cookie cvd_1.personal;
    js_set \$cvd_1_guion cvd_1.guion;
    server {
        listen unix:$t/s.sock;
        location = /estado { js_content cvd_1.estado; }
        location = /v {
            add_header X-Prueba "a\$cvd_1_ver\$cvd_1_cubo\$cvd_1_cookie\$cvd_1_guion" always;
            return 200 bien;
        }
    }
}
FIN
    if ! "$NGX" -t -q -e "$t/error.log" -c "$t/prueba.conf" >"$t/t.txt" 2>&1; then
        PORQUE="este Nginx no carga el módulo: $(tail -n 2 "$t/t.txt")"
        return 1
    fi
    if ! "$NGX" -e "$t/error.log" -c "$t/prueba.conf" >"$t/t.txt" 2>&1; then
        PORQUE="el Nginx de prueba no arranca: $(tail -n 2 "$t/t.txt")"
        return 1
    fi
    for i in 1 2 3 4 5 6 7 8 9 10; do
        [ -S "$t/s.sock" ] && break
        sleep 0.5
    done
    if curl -fsS --max-time 10 --unix-socket "$t/s.sock" -o "$t/estado" http://prueba/estado &&
        [ "$(curl -fsS --max-time 10 --unix-socket "$t/s.sock" http://prueba/v)" = bien ] &&
        ! grep -qiE 'js exception|signal [0-9]+|TypeError|ReferenceError' "$t/error.log"; then
        r=0
    else
        PORQUE="el módulo carga pero falla al ejecutar: $(tail -n 3 "$t/error.log")"
    fi
    kill "$(cat "$t/n.pid" 2>/dev/null)" 2>/dev/null
    return $r
}

# Deja en $VAR/modulos/<huella> un módulo probado para el Nginx que hay. Con PORQUE si no puede.
preparar_modulo() {
    local h v t m r=1
    h=$(huella)
    m=$(modulo_de "$h")
    PORQUE=
    # El que ya está guardado vale mientras siga entero; si no, se tira y se baja otra vez.
    [ -f "$m" ] && sha256sum -c --status "$m.sha256" 2>/dev/null && return 0
    rm -rf "$VAR/modulos/$h"
    v=$(version_nginx)
    t=$(mktemp -d /tmp/guardia-njs.XXXXXX) || { PORQUE='no puedo crear una carpeta temporal'; return 1; }
    chmod 700 "$t"
    if bajar_modulo "$v" "$t" && probar_modulo "$t/x/usr/lib/nginx/modules/ngx_http_js_module.so" "$t"; then
        mkdir -p "$VAR/modulos/$h"
        install -m 644 "$t/x/usr/lib/nginx/modules/ngx_http_js_module.so" "$m" && sha256sum "$m" > "$m.sha256" && r=0
    fi
    rm -rf "$t"
    return $r
}

# El borde contesta de verdad: el control (que es njs) y la página de la tienda sin error del servidor.
comprobar_borde() {
    local f control borde host i cod tienda
    for f in $(bordes); do
        control=$(awk '$1 == "listen" { sub(/;$/, "", $2); l = $2 } $1 == "location" && $3 == "/estado" { print l; exit }' "$f")
        borde=$(awk '$1 == "listen" && /reuseport;/ { sub(/;$/, "", $2); print $2; exit }' "$f")
        host=$(awk '$1 == "proxy_set_header" && $2 == "Host" { sub(/;$/, "", $3); print $3; exit }' "$f")
        [ -n "$control" ] || continue
        cod=000
        for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
            curl_clave "$(instancia "$f")" -fsS --max-time 5 -o /dev/null "http://$control/estado" 2>/dev/null && break
            sleep 1
        done
        curl_clave "$(instancia "$f")" -fsS --max-time 5 -o /dev/null "http://$control/estado" 2>/dev/null || { PORQUE="el control del borde $control no contesta"; return 1; }
        cod=$(curl -s --max-time 60 -o /dev/null -w '%{http_code}' -H "Host: $host" -H 'X-Forwarded-Proto: https' "http://$borde/")
        case $cod in
        2?? | 3??) ;;
        *)
            # Si la tienda contesta lo mismo sin pasar por el borde (mantenimiento), el borde no tiene la culpa.
            tienda=$(curl_clave "$(instancia "$f")" -s --max-time 60 -o /dev/null -w '%{http_code}' -H "Host: $host" -H 'X-Forwarded-Proto: https' "http://$(servidor_de "$f" _directo)/")
            [ "$cod" = "$tienda" ] || { PORQUE="la portada de $host contesta $cod por el borde y $tienda sin él"; return 1; }
            ;;
        esac
    done
}

# Pone el módulo y las reglas completas. Si algo no sale bien vuelve a modo directo.
a_activo() {
    local f n h
    h=$(huella)
    [ -f "$(modulo_de "$h")" ] || { PORQUE='no hay módulo probado para este Nginx'; return 1; }
    mkdir -p "${CARGA%/*}"
    printf 'load_module %s;\n' "$(modulo_de "$h")" > "$CARGA"
    for f in $(bordes); do
        es_directo "$f" || continue
        n=${f##*/}
        [ -f "$VAR/completo/$n" ] && cp -p "$VAR/completo/$n" "$f"
    done
    if ! nginx_t; then
        PORQUE="Nginx no acepta las reglas completas: $(tail -n 3 "$VAR/nginx-t.txt")"
        a_directo sin-recargar
        return 1
    fi
    recargar
    if systemctl is-active --quiet nginx && ! comprobar_borde; then
        a_directo
        return 1
    fi
    servicios start
}

# Hay algún dominio sin sus reglas completas.
en_directo() {
    local f
    for f in $(bordes); do
        es_directo "$f" && return 0
    done
    return 1
}

esperar_apt() {
    local i
    for i in $(seq 1 360); do
        lslocks -n -o PATH 2>/dev/null | grep -x "$BLOQUEO_APT" >/dev/null || return 0
        sleep 5
    done
    return 1
}

cerrojo() {
    exec 9> "$VAR/cerrojo"
    flock -w "${1:-600}" 9
}

o_antes() {
    local lista
    lista=$(cat 2>/dev/null)
    printf '%s\n' "$lista" | grep -E "(^|/)${PAQUETE}_[^/]*\.deb\$" >/dev/null || return 0
    cerrojo 120 || return 0
    activa || return 0
    if a_directo; then
        avisar "antes $(huella)" "Nginx se va a actualizar: caché en modo directo" \
            "apt va a instalar un $PAQUETE nuevo. La caché se ha apagado antes de tocarlo: las webs siguen funcionando, sin caché. Se reactivará sola cuando haya un módulo probado para la versión nueva."
    else
        avisar "antes-mal $(huella)" "ATENCIÓN: no he podido pasar a modo directo antes de actualizar" "$(tail -n 5 "$VAR/nginx-t.txt")"
    fi
}

o_despues() {
    esperar_apt || { decir 'apt sigue ocupado: lo intento luego'; return 0; }
    cerrojo || return 0
    [ -f "$VAR/manual" ] && return 0
    encaja && ! en_directo && return 0
    local h v
    h=$(huella)
    v=$(version_nginx)
    # El módulo cargado no es de este Nginx (se actualizó sin pasar por apt): primero fuera.
    if activa && ! encaja; then
        a_directo
        decir 'el módulo cargado no era de este Nginx: modo directo'
    fi
    if preparar_modulo && a_activo; then
        avisar "activa $h" "Caché reactivada con Nginx $v" \
            "Hay un módulo njs probado para Nginx $v y la caché vuelve a estar puesta. No hay que hacer nada."
    else
        avisar "pendiente $h" "Caché en modo directo: Nginx $v sin módulo válido" \
            "Las webs funcionan, sin caché. Motivo: $PORQUE
Se vuelve a intentar cada 10 minutos."
    fi
}

# ExecStart de optimizar-njs-arranque.service, antes de cada arranque de Nginx. Sin red y sin fallar nunca.
o_arrancar() {
    cerrojo 60 || return 0
    activa || return 0
    if encaja && nginx_t; then
        return 0
    fi
    a_directo sin-recargar
    avisar "arranque $(huella)" "Nginx arranca en modo directo (sin caché)" \
        "El módulo njs no era de este Nginx. Se ha quitado antes de arrancar, para que Nginx arranque. La caché volverá sola cuando haya un módulo válido."
    systemctl start --no-block optimizar-njs-despues.service 2>/dev/null
}

o_estado() {
    echo "Nginx $(version_nginx) ($(huella | cut -c1-12))"
    if activa; then
        echo "módulo: $(sed -n 's/^load_module \(.*\);$/\1/p' "$CARGA") $(encaja && echo '(encaja)' || echo '(NO es de este Nginx)')"
    else
        echo 'módulo: sin cargar'
    fi
    local f
    for f in $(bordes); do
        echo "$(instancia "$f"): $(es_directo "$f" && echo 'modo directo' || echo 'caché')"
    done
    [ -f "$VAR/manual" ] && echo 'modo directo puesto a mano (se quita con «activar»)'
    echo "correo: ${CORREO:-sin configurar}"
    tail -n 8 "$VAR/diario.log" 2>/dev/null
}

o_instalar() {
    local a aqui origen_js id t ya=0
    [ -f "$ETC/njs.conf" ] && [ -f "$LIB/guardia.sh" ] && ya=1
    aqui=$(cd "$(dirname "$0")" && pwd)
    NOMBRE=${NOMBRE:-$(hostname)}
    for a in "$@"; do
        case $a in
        --correo=*) CORREO=${a#*=} ;;
        --nombre-servidor=*) NOMBRE=${a#*=} ;;
        *) echo "opción desconocida: $a" >&2; return 2 ;;
        esac
    done
    [[ "$CORREO" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || { echo 'falta --correo=DIRECCIÓN' >&2; return 2; }
    [[ "$NOMBRE" =~ ^[A-Za-z0-9._-]+$ ]] || { echo '--nombre-servidor solo admite letras, números, puntos y guiones' >&2; return 2; }
    for a in curl gpg gpgv dpkg-deb zcat flock lslocks sha256sum systemctl "$NGX"; do
        command -v "$a" >/dev/null || { echo "falta $a" >&2; return 1; }
    done
    origen_js=$aqui/plantillas/cvd.js
    [ -f "$origen_js" ] || origen_js=$aqui/cvd.js
    [ -f "$origen_js" ] || { echo 'no encuentro cvd.js junto a este guion' >&2; return 1; }
    grep -qE '^[[:space:]]*include[[:space:]]+(/etc/nginx/)?modules\.conf\.d/\*\.conf' "$NGX_ETC/nginx.conf" ||
        { echo "$NGX_ETC/nginx.conf no incluye modules.conf.d/*.conf" >&2; return 1; }
    # shellcheck disable=SC1091
    id=$(. /etc/os-release && echo "$ID")
    # shellcheck disable=SC1091
    DIST=$(. /etc/os-release && echo "$VERSION_CODENAME")
    REPO=${GUARDIA_REPO:-https://nginx.org/packages/$id}
    install -d -m 755 "$ETC" "$VAR" "$VAR/modulos" "$LIB" "$UNIDADES/nginx.service.d"
    t=$(mktemp -d)
    curl -fsS --max-time 60 -o "$t/clave.asc" https://nginx.org/keys/nginx_signing.key &&
        gpg --homedir "$t" --dearmor -o "$t/clave.gpg" "$t/clave.asc" 2>/dev/null &&
        install -m 644 "$t/clave.gpg" "$VAR/clave.gpg" || { rm -rf "$t"; echo 'no puedo bajar la clave de nginx.org' >&2; return 1; }
    rm -rf "$t"
    printf 'CORREO=%s\nNOMBRE=%s\nREPO=%s\nDIST=%s\n' "$CORREO" "$NOMBRE" "$REPO" "$DIST" > "$ETC/njs.conf"
    chmod 644 "$ETC/njs.conf"
    sed 's/\r$//; s/@[A-Z_][A-Z_]*@/1/g' "$origen_js" > "$LIB/prueba.js"
    sed 's/\r$//' "$0" > "$LIB/guardia.sh"
    chmod 755 "$LIB/guardia.sh"

    # El módulo se consigue y se prueba antes de enganchar nada: si no se puede, no queda nada puesto en Nginx ni en apt.
    cerrojo 60 || return 1
    if ! preparar_modulo; then
        echo "no se instala: $PORQUE" >&2
        [ "$ya" = 1 ] || rm -rf "$LIB" "$VAR" "$ETC/njs.conf"
        return 1
    fi
    rm -f "$VAR/manual"
    if ! a_activo; then
        echo "no se instala: $PORQUE" >&2
        if [ "$ya" = 0 ]; then
            rm -f "$CARGA"
            rm -rf "$LIB" "$VAR" "$ETC/njs.conf"
        fi
        return 1
    fi

    cat > "$UNIDADES/optimizar-njs-arranque.service" <<FIN
[Unit]
Description=Quita el módulo njs si no es de este Nginx, antes de arrancarlo
Before=nginx.service

[Service]
Type=oneshot
ExecStart=$LIB/guardia.sh arrancar
TimeoutStartSec=120
FIN
    cat > "$UNIDADES/nginx.service.d/optimizar-njs.conf" <<FIN
[Unit]
Wants=optimizar-njs-arranque.service
After=optimizar-njs-arranque.service
FIN
    cat > "$UNIDADES/optimizar-njs-despues.service" <<FIN
[Unit]
Description=Reactiva la caché cuando hay módulo njs para el Nginx instalado
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$LIB/guardia.sh despues
TimeoutStartSec=2400
FIN
    cat > "$UNIDADES/optimizar-njs-despues.timer" <<FIN
[Unit]
Description=Comprueba cada 10 minutos el módulo njs

[Timer]
OnBootSec=2min
OnUnitInactiveSec=10min

[Install]
WantedBy=timers.target
FIN
    cat > "$APT_D/99optimizar-njs" <<FIN
// guardia-njs: antes de instalar un Nginx nuevo, la caché pasa a modo directo; después, se intenta reactivar.
DPkg::Pre-Install-Pkgs:: "if [ -x $LIB/guardia.sh ]; then $LIB/guardia.sh antes || true; fi";
DPkg::Post-Invoke:: "if [ -x $LIB/guardia.sh ]; then $LIB/guardia.sh pedir || true; fi";
FIN
    systemctl daemon-reload
    systemctl enable --now optimizar-njs-despues.timer >/dev/null 2>&1
    avisar "instalado $(huella)" "Guardián de la caché instalado (Nginx $(version_nginx))" \
        "A partir de ahora recibirás un correo cuando Nginx se actualice y la caché pase a modo directo, y otro cuando vuelva."
}

o_quitar() {
    if [ -n "$(bordes)" ]; then
        echo 'hay bordes de caché puestos: quítalos antes (optimizar.sh quitar cvd --nombre=...)' >&2
        return 1
    fi
    systemctl disable --now optimizar-njs-despues.timer >/dev/null 2>&1
    rm -f "$APT_D/99optimizar-njs" "$CARGA" "$UNIDADES/optimizar-njs-arranque.service" \
        "$UNIDADES/nginx.service.d/optimizar-njs.conf" "$UNIDADES/optimizar-njs-despues.service" \
        "$UNIDADES/optimizar-njs-despues.timer"
    systemctl daemon-reload
    if nginx_t; then
        recargar
    fi
    rm -rf "$LIB" "$VAR" "$ETC/njs.conf"
    echo 'guardia-njs quitado'
}

orden=${1:-estado}
[ $# -gt 0 ] && shift
case $orden in
instalar) o_instalar "$@" ;;
quitar) o_quitar ;;
antes) o_antes; exit 0 ;;
pedir) systemctl start --no-block optimizar-njs-despues.service 2>/dev/null; exit 0 ;;
despues) o_despues ;;
arrancar) o_arrancar; exit 0 ;;
directo) cerrojo && { : > "$VAR/manual"; a_directo; } ;;
activar) cerrojo && { rm -f "$VAR/manual"; preparar_modulo && a_activo || { echo "$PORQUE" >&2; exit 1; }; } ;;
estado) o_estado ;;
*) echo "orden desconocida: $orden" >&2; exit 2 ;;
esac
