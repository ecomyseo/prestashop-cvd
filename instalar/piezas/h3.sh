# Pieza «h3»: HTTP/3 (QUIC, UDP 443) para los dominios que se digan, sin cambiar la Nginx del sistema.
#   La Nginx de las distribuciones (1.24 en Ubuntu 24.04, 1.22 en Debian 12) no trae HTTP/3. Esta pieza compila aparte la
#   última estable de nginx.org (con su firma comprobada) y la deja escuchando SOLO en UDP 443: cada petición que llega por
#   QUIC pasa por TLS, dentro de la máquina, a la Nginx del sistema, que la atiende igual que una que llega por TCP (sus
#   cabeceras, redirecciones, límites y registros valen igual). En el server de cada dominio se añaden tres líneas
#   marcadas: el anuncio Alt-Svc y las dos que recogen la IP del visitante (real_ip).
#   Medido en el banco (red de 20 ms, LCP en mediana de pasadas intercaladas): ficha 314 → 286 ms, portada 336 → 318 ms.
#   QUIC se ahorra la ida y vuelta del TCP, y aquí empieza con una ventana de 48 paquetes (--h3-ventana): con la de serie,
#   10, la ficha se quedaba en 270-300 ms según la pasada y la portada empeoraba.
#
# AVISO: esa Nginx compilada a mano NO recibe las actualizaciones de seguridad de la distribución. La pone al día
# optimizar-h3-actualizar.timer cada lunes (última estable de nginx.org, firma comprobada; si la nueva no arranca, vuelve la
# anterior), pero entre que nginx.org publica un arreglo y el lunes siguiente, el fallo sigue abierto en este servidor.
# Por eso hay que aceptarlo con --acepto-h3. Para volver: optimizar.sh quitar h3.
#
# Ficheros: /opt/optimizar/h3 (binario y su nginx.conf), /opt/optimizar/h3-fuentes, /var/lib/optimizar-h3,
# /var/log/optimizar-h3, /usr/local/sbin/optimizar-h3-compilar, /etc/systemd/system/optimizar-h3.service,
# optimizar-h3-actualizar.service y .timer, /etc/logrotate.d/optimizar-h3, el aviso de renovación de certbot (si hay
# certbot) y las líneas «# optimizar.sh h3» en el server de cada dominio.

h3_rutas() {
    H3_PREFIJO=$OPT_DIR/h3
    H3_FUENTES=$OPT_DIR/h3-fuentes
    H3_TMP=/var/lib/optimizar-h3
    H3_LOG=/var/log/optimizar-h3
    H3_PID=/run/optimizar-h3.pid
    H3_SOCK=/run/optimizar-h3-prueba.sock
    H3_CONF=$H3_PREFIJO/conf/optimizar-h3.conf
    H3_SBIN=/usr/local/sbin/optimizar-h3-compilar
    H3_UNIDAD=/etc/systemd/system/optimizar-h3.service
    H3_ACT=/etc/systemd/system/optimizar-h3-actualizar.service
    H3_TIMER=/etc/systemd/system/optimizar-h3-actualizar.timer
    H3_ROTAR=/etc/logrotate.d/optimizar-h3
    H3_GANCHO=/etc/letsencrypt/renewal-hooks/deploy/optimizar-h3
    H3_VENTANA=$(op h3-ventana 48)
    H3_MARCA='# optimizar.sh h3'
    H3_SEP=$'\037'
}

h3_aviso() {
    aviso "La Nginx de HTTP/3 se compila aparte y NO recibe las actualizaciones de seguridad de la distribución: la pone al"
    aviso "día cada lunes optimizar-h3-actualizar.timer con la última estable de nginx.org. Para volver: optimizar.sh quitar h3"
}

# Los ficheros de configuración que lee la Nginx del sistema, en el orden de nginx -T y sin repetir.
h3_ficheros() {
    printf '%s\n' "$NGINX_T" | sed -n 's/^# configuration file \(.*\):$/\1/p' | awk '!v[$0]++'
}

# h3_bloques FICHERO...: lee la configuración carácter a carácter (comillas, comentarios, ${var}, llaves) y saca:
#   B␟fichero␟línea de la llave del server␟línea de su cierre␟sangría␟server_name␟direcciones del listen 443 cifrado (;)␟
#     ssl_certificate (;)␟ssl_certificate_key (;)␟real_ip_header␟set_real_ip_from (espacios)␟señales␟add_header dentro de
#     sus location (fichero:línea)
#   G␟fichero␟línea␟rih|rif|cert|key␟valor    (directivas de real_ip y certificado de fuera de los server)
# Las líneas que acaban en la marca de la pieza no se leen: tras instalar, el server se ve igual que antes.
# Solo awk POSIX: en Debian y Ubuntu el awk de serie es mawk (sin gensub, sin \s, sin length() de una tabla).
h3_bloques() {
    "${H3_AWK:-awk}" -v S="$H3_SEP" -v M="$H3_MARCA" -v Q1="'" '
function palabra() {
    if (w != "" || cit) {
        if (n == 0) ld = FNR
        pal[n++] = w
    }
    w = ""
    cit = 0
}
function lista(a, v, sep) {
    if (v == "" || index(sep a sep, sep v sep)) return a
    return a == "" ? v : a sep v
}
function escuchar(   k, a, h, p, j, r, ssl) {
    a = pal[1]
    ssl = 0
    for (k = 2; k < n; k++) {
        if (pal[k] == "ssl") ssl = 1
        else if (pal[k] == "quic") { s_sen = lista(s_sen, "quic", " "); return }
        else if (pal[k] == "proxy_protocol") s_sen = lista(s_sen, "proxy_protocol", " ")
    }
    if (a ~ /^unix:/) return
    if (a ~ /^[0-9]+$/) { h = "*"; p = a }
    else if (substr(a, 1, 1) == "[") {
        j = index(a, "]")
        h = substr(a, 1, j)
        r = substr(a, j + 1)
        p = (r ~ /^:[0-9]+$/) ? substr(r, 2) : "80"
    } else if (index(a, ":")) { j = index(a, ":"); h = substr(a, 1, j - 1); p = substr(a, j + 1) }
    else { h = a; p = "80" }
    if (h == "0.0.0.0") h = "*"
    if (p != "443") return
    if (ssl) s_l = lista(s_l, h, ";")
    else s_lp = lista(s_lp, h, ";")
}
function directiva(   d, k) {
    if (n == 0) return
    d = pal[0]
    if (srv && prof == srv) {
        if (d == "server_name") { for (k = 1; k < n; k++) s_nom = lista(s_nom, pal[k], " ") }
        else if (d == "listen" && n > 1) escuchar()
        else if (d == "ssl_certificate" && n > 1) s_cert = (s_cert == "" ? pal[1] : s_cert ";" pal[1])
        else if (d == "ssl_certificate_key" && n > 1) s_key = (s_key == "" ? pal[1] : s_key ";" pal[1])
        else if (d == "ssl" && pal[1] == "on") s_on = 1
        else if (d == "real_ip_header" && n > 1) s_rih = pal[1]
        else if (d == "set_real_ip_from" && n > 1) s_rif = lista(s_rif, pal[1], " ")
        else if (d == "add_header" && tolower(pal[1]) == "alt-svc") s_sen = lista(s_sen, "altsvc", " ")
        else if (d == "include") s_sen = lista(s_sen, "include", " ")
    } else if (srv) {
        if (d == "add_header") s_anid = lista(s_anid, FILENAME ":" ld, " ")
    } else if (!ens) {
        if (d == "real_ip_header" && n > 1) print "G" S FILENAME S ld S "rih" S pal[1]
        else if (d == "set_real_ip_from" && n > 1) print "G" S FILENAME S ld S "rif" S pal[1]
        else if (d == "ssl_certificate" && n > 1) print "G" S FILENAME S ld S "cert" S pal[1]
        else if (d == "ssl_certificate_key" && n > 1) print "G" S FILENAME S ld S "key" S pal[1]
    }
}
function abrir() {
    prof++
    if (n > 0 && pal[0] == "stream" && !ens) ens = prof
    if (!srv && !ens && n == 1 && pal[0] == "server") {
        srv = prof
        s_ini = FNR
        s_sang = sang[ld]
        s_nom = ""; s_l = ""; s_lp = ""; s_cert = ""; s_key = ""; s_rih = ""; s_rif = ""; s_sen = ""; s_anid = ""; s_on = 0
    }
    n = 0
}
function cerrar(   k, m, t) {
    if (srv && prof == srv) {
        if (s_on && s_lp != "") {
            m = split(s_lp, t, ";")
            for (k = 1; k <= m; k++) s_l = lista(s_l, t[k], ";")
        }
        if (s_l != "")
            print "B" S FILENAME S s_ini S FNR S s_sang S s_nom S s_l S s_cert S s_key S s_rih S s_rif S s_sen S s_anid
        srv = 0
    }
    if (ens == prof) ens = 0
    if (prof > 0) prof--
    n = 0
}
FNR == 1 { prof = 0; srv = 0; ens = 0; n = 0; w = ""; cit = 0; q = ""; esc = 0; vb = 0 }
{
    t = $0
    sub(/\r$/, "", t)
    match(t, /^[ \t]*/)
    sang[FNR] = substr(t, 1, RLENGTH)
    u = t
    sub(/[ \t]+$/, "", u)
    if (q == "" && !vb && length(u) >= length(M) && substr(u, length(u) - length(M) + 1) == M) next
    L = length(t)
    for (i = 1; i <= L; i++) {
        c = substr(t, i, 1)
        if (esc) { w = w c; esc = 0; continue }
        if (q != "") {
            if (c == "\\") esc = 1
            else if (c == q) q = ""
            else w = w c
            continue
        }
        if (vb) { w = w c; if (c == "}") vb = 0; continue }
        if (c == "\\") { esc = 1; continue }
        if (c == " " || c == "\t") { palabra(); continue }
        if (c == "#" && w == "" && !cit) break
        if ((c == "\"" || c == Q1) && w == "" && !cit) { q = c; cit = 1; continue }
        if (c == ";") { palabra(); directiva(); n = 0; continue }
        if (c == "{") {
            if (substr(w, length(w), 1) == "$") { vb = 1; w = w c; continue }
            palabra()
            abrir()
            continue
        }
        if (c == "}") { palabra(); cerrar(); continue }
        w = w c
    }
    if (q != "") w = w "\n"
    else palabra()
}' "$@"
}

# Lee toda la configuración: H3_REG (registros B) y lo que haya de real_ip y certificado fuera de los server (H3_G_*).
h3_leer() {
    local -a fich
    local r tipo f l k v
    H3_REG=()
    H3_G_RIH=
    H3_G_RIF=
    H3_G_CERT=
    H3_G_KEY=
    H3_G_DONDE=
    mapfile -t fich < <(h3_ficheros)
    if [ "${#fich[@]}" -eq 0 ]; then
        falta "nginx -T no enseña ningún fichero de configuración (¿tiene errores? nginx -t)"
        return 1
    fi
    while IFS= read -r r; do
        case $r in
        B"$H3_SEP"*) H3_REG+=("$r") ;;
        G"$H3_SEP"*)
            IFS=$H3_SEP read -r tipo f l k v <<< "$r"
            case $k in
            rih) if [ -z "$H3_G_RIH" ]; then H3_G_RIH=$v; H3_G_DONDE="$f:$l"; fi ;;
            rif) H3_G_RIF="${H3_G_RIF:+$H3_G_RIF }$v"; H3_G_DONDE=${H3_G_DONDE:-$f:$l} ;;
            cert) H3_G_CERT="${H3_G_CERT:+$H3_G_CERT;}$v" ;;
            key) H3_G_KEY="${H3_G_KEY:+$H3_G_KEY;}$v" ;;
            esac
            ;;
        esac
    done < <(h3_bloques "${fich[@]}")
    return 0
}

# Busca el server de cada dominio de --h3-dominio. Deja H3_N bloques distintos en H3_F, H3_INI... (índices 1..H3_N) y
# devuelve 1 si algún dominio no tiene exactamente un server con listen 443 cifrado (dicho con falta).
h3_buscar() {
    local d r tipo f ini fin sang nom lis cer key rih rif sen anid vreal= j k malo=0
    local -a doms hall
    H3_N=0
    H3_F=() H3_INI=() H3_FIN=() H3_SANG=() H3_NOM=() H3_LIS=() H3_CER=() H3_KEY=()
    H3_RIH=() H3_RIF=() H3_SEN=() H3_ANID=() H3_DOMS=()
    IFS=',' read -r -a doms <<< "$(op h3-dominio)"
    if tiene h3-vhost; then
        vreal=$(readlink -f "$(op h3-vhost)" 2>/dev/null || true)
        if [ -z "$vreal" ] || [ ! -f "$vreal" ]; then
            falta "--h3-vhost=$(op h3-vhost): no existe ese fichero"
            return 1
        fi
    fi
    for d in "${doms[@]}"; do
        d=${d,,}
        d=${d//[[:space:]]/}
        if [ -z "$d" ]; then
            continue
        fi
        if [[ ! "$d" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
            falta "--h3-dominio: «$d» no es un nombre de dominio"
            malo=1
            continue
        fi
        hall=()
        for r in "${H3_REG[@]}"; do
            IFS=$H3_SEP read -r tipo f ini fin sang nom lis cer key rih rif sen anid <<< "$r"
            case " ${nom,,} " in
            *" $d "* | *" .$d "*) ;;
            *) continue ;;
            esac
            if [ -n "$vreal" ] && [ "$(readlink -f "$f")" != "$vreal" ]; then
                continue
            fi
            hall+=("$r")
        done
        if [ "${#hall[@]}" -eq 0 ]; then
            falta "no encuentro ningún server con «server_name $d» y «listen 443 ssl»${vreal:+ en $vreal}"
            malo=1
            continue
        fi
        if [ "${#hall[@]}" -gt 1 ]; then
            k=
            for r in "${hall[@]}"; do
                IFS=$H3_SEP read -r tipo f ini fin <<< "$r"
                k="$k $f:$ini"
            done
            falta "$d está en ${#hall[@]} server con listen 443 ssl ($k ): di cuál con --h3-vhost=FICHERO"
            malo=1
            continue
        fi
        IFS=$H3_SEP read -r tipo f ini fin sang nom lis cer key rih rif sen anid <<< "${hall[0]}"
        k=0
        for ((j = 1; j <= H3_N; j++)); do
            if [ "${H3_F[$j]}" = "$f" ] && [ "${H3_INI[$j]}" = "$ini" ]; then
                k=$j
            fi
        done
        if [ "$k" != 0 ]; then
            H3_DOMS[$k]="${H3_DOMS[$k]} $d"
            continue
        fi
        H3_N=$((H3_N + 1))
        k=$H3_N
        H3_F[$k]=$f; H3_INI[$k]=$ini; H3_FIN[$k]=$fin; H3_SANG[$k]=$sang; H3_NOM[$k]=$nom; H3_LIS[$k]=$lis
        H3_CER[$k]=$cer; H3_KEY[$k]=$key; H3_RIH[$k]=$rih; H3_RIF[$k]=$rif; H3_SEN[$k]=$sen; H3_ANID[$k]=$anid
        H3_DOMS[$k]=$d
    done
    if [ "$H3_N" = 0 ] && [ "$malo" = 0 ]; then
        falta "--h3-dominio no trae ningún dominio"
        malo=1
    fi
    [ "$malo" = 0 ]
}

# A dónde manda la Nginx de HTTP/3 lo del bloque $1: a la dirección por la que su server escucha el 443 (cualquiera → la
# 127.0.0.1). Deja la IP en H3_IP (para set_real_ip_from) y H3_IPURL (con corchetes si es IPv6, para curl y upstream).
h3_destino() {
    local a ip=
    local -a todas
    IFS=';' read -r -a todas <<< "${H3_LIS[$1]}"
    for a in "${todas[@]}"; do
        if [ "$a" = '*' ]; then
            ip=127.0.0.1
        fi
    done
    if [ -z "$ip" ]; then
        for a in "${todas[@]}"; do
            if [ "$a" != '[::]' ]; then
                ip=$a
                break
            fi
        done
    fi
    ip=${ip:-[::1]}
    ip=${ip#[}
    ip=${ip%]}
    H3_IP[$1]=$ip
    case $ip in
    *:*) H3_IPURL[$1]="[$ip]" ;;
    *) H3_IPURL[$1]=$ip ;;
    esac
}

# Mira un bloque: lo que impide ponerle HTTP/3 (falta) y lo que conviene saber (aviso). Rellena su certificado, su
# destino y si le hacen falta las líneas de real_ip (H3_REALIP 1) o ya recoge la IP de X-Real-IP (0).
h3_revisar_bloque() {
    local j=$1 donde="${H3_F[$1]}:${H3_INI[$1]}" cert key rih rif c
    local -a nc nk
    bien "${H3_DOMS[$j]# }: server de $donde (443 en ${H3_LIS[$j]//;/ y })"
    if [ "${H3_INI[$j]}" = "${H3_FIN[$j]}" ]; then
        falta "$donde: el server está escrito en una sola línea; pártelo para poder añadirle las líneas de HTTP/3"
    fi
    # Lo que se lee de los server acaba escrito, sin comillas, en ficheros de Nginx de root (la de HTTP/3 y set_real_ip_from).
    IFS=';' read -r -a nc <<< "${H3_LIS[$j]}"
    for c in "${nc[@]}"; do
        if [[ ! "$c" =~ ^(\*|[0-9.]+|\[[0-9a-fA-F:.]+\])$ ]]; then
            falta "$donde: no sé leer la dirección de su listen «${c//[[:cntrl:]]/?}»"
        fi
    done
    case " ${H3_SEN[$j]} " in *" quic "*) falta "$donde: ya escucha con quic (esta Nginx ya da HTTP/3)" ;; esac
    case " ${H3_SEN[$j]} " in *" altsvc "*) falta "$donde: ya tiene su propio add_header Alt-Svc; quítalo antes" ;; esac
    case " ${H3_SEN[$j]} " in
    *" proxy_protocol "*) falta "$donde: escucha con proxy_protocol (hay un balanceador delante: el HTTP/3 se pone en él)" ;;
    esac
    case " ${H3_SEN[$j]} " in
    *" include "*) aviso "$donde: incluye otros ficheros; si alguno trae add_header en una location, esas páginas no anunciarán HTTP/3" ;;
    esac
    cert=${H3_CER[$j]:-$H3_G_CERT}
    key=${H3_KEY[$j]:-$H3_G_KEY}
    IFS=';' read -r -a nc <<< "$cert"
    IFS=';' read -r -a nk <<< "$key"
    if [ "${#nc[@]}" = 0 ] || [ "${#nc[@]}" != "${#nk[@]}" ]; then
        falta "$donde: no encuentro sus ssl_certificate y ssl_certificate_key (o no van por parejas)"
    else
        for c in "${nc[@]}" "${nk[@]}"; do
            if [[ "$c" == *[\"\\]* || "$c" =~ [[:cntrl:]] ]]; then
                falta "$donde: la ruta «${c//[[:cntrl:]]/?}» lleva comillas, barras invertidas o caracteres de control"
            elif [[ "$c" != *'$'* ]] && [ ! -r "$c" ]; then
                falta "$donde: no puedo leer $c"
            fi
        done
    fi
    H3_CER[$j]=$cert
    H3_KEY[$j]=$key
    h3_destino "$j"
    rih=${H3_RIH[$j]:-$H3_G_RIH}
    rif=${H3_RIF[$j]:-$H3_G_RIF}
    if [ -z "$rih$rif" ]; then
        H3_REALIP[$j]=1
    elif [ "${rih,,}" = x-real-ip ] && [[ " $rif " == *" ${H3_IP[$j]} "* ]]; then
        H3_REALIP[$j]=0
        bien "$donde: ya toma la IP del visitante de X-Real-IP cuando llega de ${H3_IP[$j]}"
    else
        H3_REALIP[$j]=1
        falta "$donde: ya usa real_ip (real_ip_header ${rih:-de serie}; set_real_ip_from ${rif:-ninguno}${H3_G_DONDE:+; fuera del server en $H3_G_DONDE}). Ponerle el de HTTP/3 cambiaría de quién se cree la IP del visitante: LEEME.md, «HTTP/3»"
    fi
    if [ -n "${H3_ANID[$j]}" ]; then
        aviso "$donde: estas location tienen sus propios add_header y lo que sirvan no anunciará HTTP/3 (Nginx no hereda add_header en una location que tenga alguno): ${H3_ANID[$j]}"
    fi
    case "$(readlink -f "${H3_F[$j]}")" in
    /home/*/conf/web/* | /etc/nginx/conf.d/domains/* | /usr/local/hestia/* | /etc/nginx/plesk.conf.d/* | /var/www/vhosts/system/*)
        aviso "$donde: lo genera un panel (Hestia, Plesk...); si lo rehace, se pierden las líneas de HTTP/3 (optimizar.sh estado lo dice; se vuelven a poner con optimizar.sh instalar h3)"
        ;;
    esac
}

h3_hay_que_compilar() {
    [ ! -x "$H3_PREFIJO/sbin/nginx" ] || [ "$(cat "$H3_PREFIJO/ventana" 2>/dev/null)" != "$H3_VENTANA" ]
}

# Lo necesario para compilar (y para que el temporizador recompile cada versión nueva). Deja en H3_PAQUETES lo que
# instalará apt con --instalar-paquetes.
h3_herramientas() {
    local -a faltan=() paq=()
    command -v gcc >/dev/null || { faltan+=(gcc); paq+=(build-essential); }
    command -v make >/dev/null || { faltan+=(make); paq+=(build-essential); }
    command -v perl >/dev/null || { faltan+=(perl); paq+=(perl); }
    command -v curl >/dev/null || { faltan+=(curl); paq+=(curl); }
    command -v gpg >/dev/null || { faltan+=(gpg); paq+=(gnupg); }
    command -v tar >/dev/null || { faltan+=(tar); paq+=(tar); }
    [ -e /usr/include/pcre2.h ] || { faltan+=(pcre2.h); paq+=(libpcre2-dev); }
    [ -e /usr/include/openssl/ssl.h ] || { faltan+=(openssl/ssl.h); paq+=(libssl-dev); }
    H3_PAQUETES=
    if [ "${#faltan[@]}" = 0 ]; then
        bien "para compilar: gcc, make, perl, curl, gpg, tar, PCRE2 y OpenSSL"
        return 0
    fi
    H3_PAQUETES=$(printf '%s\n' "${paq[@]}" | sort -u | tr '\n' ' ')
    H3_PAQUETES=${H3_PAQUETES% }
    if tiene instalar-paquetes && command -v apt-get >/dev/null; then
        bien "faltan ${faltan[*]}: se instalarán con apt ($H3_PAQUETES)"
    else
        falta "para compilar faltan ${faltan[*]}: apt-get install $H3_PAQUETES (o --instalar-paquetes); en RHEL y derivadas, dnf install gcc make perl curl gnupg2 tar pcre2-devel openssl-devel"
    fi
}

h3_cortafuegos() {
    if command -v ufw >/dev/null && LC_ALL=C ufw status 2>/dev/null | grep -E '^Status: active' >/dev/null; then
        if LC_ALL=C ufw status 2>/dev/null | grep -E '^443(/udp)?[[:space:]].*ALLOW' >/dev/null; then
            bien "ufw deja pasar el UDP 443"
        else
            aviso "ufw no deja pasar el UDP 443: ufw allow 443/udp"
        fi
    fi
    if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
        if firewall-cmd --list-ports 2>/dev/null | grep -E '(^| )443/udp( |$)' >/dev/null; then
            bien "firewalld deja pasar el UDP 443"
        else
            aviso "firewalld no deja pasar el UDP 443: firewall-cmd --permanent --add-port=443/udp && firewall-cmd --reload"
        fi
    fi
}

h3_comprobar() {
    local j
    h3_rutas
    H3_LISTO=
    h3_aviso
    if [ "$ACCION" = instalar ] && ! tiene acepto-h3; then
        falta "para instalarlo hay que aceptar lo anterior con --acepto-h3"
    fi
    if [[ ! "$H3_VENTANA" =~ ^[0-9]+$ ]] || [ "$H3_VENTANA" -lt 10 ] || [ "$H3_VENTANA" -gt 100 ]; then
        falta "--h3-ventana=$H3_VENTANA: tiene que ser un número entre 10 y 100"
    elif [ "$H3_VENTANA" -gt 64 ]; then
        aviso "--h3-ventana=$H3_VENTANA: más de 64 no está medido"
    fi
    if ! tiene h3-dominio; then
        sin_opcion "di para qué dominios con --h3-dominio=dominio.es[,www.dominio.es] (los de un server con listen 443 ssl)"
        return 0
    fi
    command -v systemctl >/dev/null || { falta "sin systemd"; return 0; }
    command -v ss >/dev/null || { falta "no está la orden ss (paquete iproute2)"; return 0; }
    detectar_nginx
    if [ "$NGINX_REALIP" != 1 ]; then
        falta "la Nginx del sistema no trae el módulo realip: sin él, las visitas por HTTP/3 llegarían todas con la IP 127.0.0.1"
        return 0
    fi
    h3_leer || return 0
    h3_buscar || return 0
    for ((j = 1; j <= H3_N; j++)); do
        h3_revisar_bloque "$j"
    done
    if ss -lnuH 'sport = :443' 2>/dev/null | grep . >/dev/null && ! estado_leer h3; then
        falta "el UDP 443 ya lo usa otro programa ($(ss -lnupH 'sport = :443' 2>/dev/null | grep -o 'users:(("[^"]*"' | head -n 1 | cut -d'"' -f2))"
    fi
    h3_herramientas
    if h3_hay_que_compilar && command -v curl >/dev/null; then
        if curl -sf --max-time 15 -o /dev/null https://nginx.org/en/download.html; then
            bien "nginx.org responde (de allí sale la Nginx que se compila)"
        else
            falta "no llego a https://nginx.org: de allí sale la Nginx que se compila"
        fi
    fi
    h3_cortafuegos
    aviso "el cortafuegos del proveedor (Hetzner, OVH, AWS...) también tiene que dejar pasar el UDP 443: después, compruébalo desde fuera con instalar/comprobar_h3.py"
    H3_LISTO=1
}

h3_plan() {
    local j
    h3_rutas
    if h3_hay_que_compilar; then
        decir "  compilar la última estable de nginx.org con HTTP/3 y ventana inicial de $H3_VENTANA paquetes (firma comprobada; unos minutos) en $H3_PREFIJO"
    else
        decir "  usar la Nginx de HTTP/3 ya compilada en $H3_PREFIJO ($(cat "$H3_PREFIJO/version" 2>/dev/null))"
    fi
    if [ -n "${H3_PAQUETES:-}" ]; then
        decir "  instalar con apt: $H3_PAQUETES"
    fi
    decir "  escribir $H3_CONF, $H3_SBIN, $H3_UNIDAD, $H3_ACT, $H3_TIMER y $H3_ROTAR"
    if [ -d "$(dirname "$H3_GANCHO")" ]; then
        decir "  escribir $H3_GANCHO (recarga la de HTTP/3 al renovar certbot un certificado)"
    fi
    for ((j = 1; j <= H3_N; j++)); do
        decir "  ${H3_DOMS[$j]# }: QUIC en UDP 443 (${H3_LIS[$j]//;/ y }) → TLS a ${H3_IPURL[$j]}:443, la Nginx del sistema"
        if [ "${H3_REALIP[$j]}" = 1 ]; then
            decir "    en ${H3_F[$j]}, tras la línea ${H3_INI[$j]}: add_header Alt-Svc, set_real_ip_from ${H3_IP[$j]} y real_ip_header X-Real-IP («$H3_MARCA»)"
        else
            decir "    en ${H3_F[$j]}, tras la línea ${H3_INI[$j]}: add_header Alt-Svc («$H3_MARCA»)"
        fi
    done
    decir "  después, opcional, en el DNS de cada dominio: «DOMINIO. 3600 IN HTTPS 1 . alpn=\"h3,h2\"» (el navegador va por QUIC desde la primera visita)"
    decir "  al quitarlo, quien ya lo vio prueba QUIC durante un día como mucho y vuelve solo al TCP"
}

# Las líneas que se añaden al server del bloque $1.
h3_lineas() {
    local s="${H3_SANG[$1]}    "
    printf '%sadd_header Alt-Svc %s always; %s\n' "$s" "'h3=\":443\"; ma=86400'" "$H3_MARCA"
    if [ "${H3_REALIP[$1]}" = 1 ]; then
        printf '%sset_real_ip_from %s; %s\n' "$s" "${H3_IP[$1]}" "$H3_MARCA"
        printf '%sreal_ip_header X-Real-IP; %s\n' "$s" "$H3_MARCA"
    fi
}

# Quita de un fichero (el de verdad, no el enlace: sed -i convertiría el enlace en una copia) las líneas de la pieza.
h3_retirar() {
    local f
    f=$(readlink -f "$1" 2>/dev/null || true)
    if [ -n "$f" ] && [ -f "$f" ] && grep -F "$H3_MARCA" "$f" >/dev/null; then
        sed -i '/# optimizar\.sh h3[[:space:]]*$/d' "$f"
    fi
}

# Añade las líneas de cada bloque tras la llave de su server, de la última línea a la primera para que los números de
# los que quedan por poner sigan valiendo.
h3_poner_lineas() {
    local j tmp
    tmp=$(mktemp)
    for j in $(for ((j = 1; j <= H3_N; j++)); do printf '%s %s\n' "${H3_INI[$j]}" "$j"; done | sort -k1,1nr | awk '{print $2}'); do
        h3_lineas "$j" > "$tmp"
        if ! sed -i "${H3_INI[$j]}r $tmp" "$(readlink -f "${H3_F[$j]}")"; then
            rm -f "$tmp"
            return 1
        fi
    done
    rm -f "$tmp"
}

# Los map, upstream y server de la Nginx de HTTP/3 (BLOQUE[SERVIDORES] de optimizar-h3.conf).
h3_servidores() {
    local j a h vistos=' ' i unicos sn
    local -a nombres certs claves dirs
    for ((j = 1; j <= H3_N; j++)); do
        # read -a y no «for a in $lista»: un server_name *.dominio.es se expandiría con los ficheros de la carpeta.
        read -r -a nombres <<< "${H3_NOM[$j],,}"
        printf '    map $host $optimizar_h3_%s {\n        hostnames;\n        default 0;\n' "$j"
        unicos=' '
        sn=
        for a in "${nombres[@]}"; do
            if [[ "$a" == '~'* || "$a" == _ || "$a" == *'$'* || -z "$a" ]]; then
                continue
            fi
            # Va sin comillas en el map y en server_name: solo lo que puede ser un nombre de dominio.
            if [[ ! "$a" =~ ^[a-z0-9.*_-]+$ ]]; then
                continue
            fi
            # Con hostnames, «.a.es» ya es a.es y sus subdominios: repetir a.es o *.a.es lo rechaza Nginx (conflicting
            # parameter).
            if [[ " ${nombres[*]} " == *" .$a "* ]] || [[ "$unicos" == *" $a "* ]] ||
                [[ "$a" == '*.'* && " ${nombres[*]} " == *" ${a:1} "* ]]; then
                continue
            fi
            unicos="$unicos$a "
            sn="$sn $a"
            printf '        %s 1;\n' "$a"
        done
        printf '    }\n\n    upstream optimizar_h3_%s {\n        server %s:443;\n        keepalive 16;\n    }\n\n' "$j" "${H3_IPURL[$j]}"
        printf '    server {\n'
        IFS=';' read -r -a dirs <<< "${H3_LIS[$j]}"
        for a in "${dirs[@]}"; do
            if [ "$a" = '*' ]; then h=443; else h="$a:443"; fi
            if [[ "$vistos" == *" $h "* ]]; then
                printf '        listen %s quic;\n' "$h"
            else
                printf '        listen %s quic reuseport;\n' "$h"
                vistos="$vistos$h "
            fi
        done
        printf '        listen unix:%s ssl;\n' "$H3_SOCK"
        printf '        server_name%s;\n' "$sn"
        IFS=';' read -r -a certs <<< "${H3_CER[$j]}"
        IFS=';' read -r -a claves <<< "${H3_KEY[$j]}"
        for ((i = 0; i < ${#certs[@]}; i++)); do
            printf '        ssl_certificate "%s";\n        ssl_certificate_key "%s";\n' "${certs[$i]}" "${claves[$i]}"
        done
        printf '        if ($optimizar_h3_%s = 0) {\n            return 421;\n        }\n' "$j"
        printf '        location / {\n            proxy_pass https://optimizar_h3_%s;\n        }\n    }\n' "$j"
        if [ "$j" -lt "$H3_N" ]; then
            printf '\n'
        fi
    done
}

h3_instalar() {
    local j f d codigo directo cab nos0 viejos= lineas= vhosts= n
    local -a vh
    h3_rutas
    if estado_leer h3; then
        viejos=${E_VHOSTS:-}
    fi
    estado_poner h3 PUESTO 0
    estado_poner h3 DOMINIOS "$(op h3-dominio)"
    if [ -n "${H3_PAQUETES:-}" ]; then
        paso "instalar $H3_PAQUETES"
        # shellcheck disable=SC2086
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends $H3_PAQUETES >/dev/null; then
            apt-get update -q >/dev/null || true
            # shellcheck disable=SC2086
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends $H3_PAQUETES >/dev/null ||
                fallo "apt no ha podido instalar $H3_PAQUETES"
        fi
    fi
    mkdir -p "$H3_PREFIJO/conf" "$H3_FUENTES" "$H3_TMP" "$H3_LOG"
    for f in "$H3_UNIDAD" "$H3_ACT" "$H3_TIMER" "$H3_ROTAR" "$H3_SBIN" "$H3_GANCHO"; do
        if [ -d "$(dirname "$f")" ]; then copia "$f"; fi
    done
    SUST=([PREFIJO]="$H3_PREFIJO" [FUENTES]="$H3_FUENTES" [TMP]="$H3_TMP" [LOG]="$H3_LOG" [PID]="$H3_PID"
        [VENTANA]="$H3_VENTANA" [UNIDAD]=optimizar-h3.service)
    BLOQUE=()
    rellenar "$PLANTILLAS/optimizar-h3-compilar.sh" "$H3_SBIN"
    chmod 755 "$H3_SBIN"
    if h3_hay_que_compilar; then
        paso "compilar la Nginx de HTTP/3 (unos minutos)"
        if ! "$H3_SBIN" compilar 2>&1 | sed 's/^/      /'; then
            fallo "no he podido compilar la Nginx de HTTP/3 (arriba); optimizar.sh quitar h3 deshace lo hecho"
        fi
        if [ "$(cat "$H3_PREFIJO/ventana" 2>/dev/null)" != "$H3_VENTANA" ]; then
            aviso "el parche de la ventana no encaja en esta versión de nginx: va con la de serie (10 paquetes)"
        fi
    fi
    # Fuera las líneas de una instalación anterior, y se vuelve a leer la configuración: cambian los números de línea.
    IFS=';' read -r -a vh <<< "$viejos"
    for ((j = 1; j <= H3_N; j++)); do vh+=("${H3_F[$j]}"); done
    n=0
    for f in "${vh[@]}"; do
        if [ -n "$f" ] && grep -F "$H3_MARCA" "$(readlink -f "$f")" >/dev/null 2>&1; then
            h3_retirar "$f"
            n=1
        fi
    done
    if [ "$n" = 1 ]; then
        nginx_probar_y_recargar || fallo "la Nginx del sistema no acepta su configuración sin las líneas de HTTP/3 (arriba)"
    fi
    NGINX_LISTO=
    detectar_nginx
    nos0=$NOS
    { h3_leer && h3_buscar && for ((j = 1; j <= H3_N; j++)); do h3_revisar_bloque "$j"; done; } >/dev/null
    if [ "$NOS" != "$nos0" ] || [ "$H3_N" = 0 ]; then
        fallo "al volver a leer la configuración de Nginx algo ha cambiado: optimizar.sh comprobar h3 ..."
    fi
    SUST=([USUARIO]="$NGINX_USUARIO" [PID]="$H3_PID" [LOG]="$H3_LOG")
    BLOQUE=([SERVIDORES]="$(h3_servidores)")
    rellenar "$PLANTILLAS/optimizar-h3.conf" "$H3_CONF"
    if ! "$H3_PREFIJO/sbin/nginx" -t -q -c "$H3_CONF" 2>/dev/null; then
        "$H3_PREFIJO/sbin/nginx" -t -c "$H3_CONF" 2>&1 | tail -n 5
        fallo "la Nginx de HTTP/3 no acepta $H3_CONF (arriba)"
    fi
    SUST=([PREFIJO]="$H3_PREFIJO" [CONF]="$H3_CONF" [PID]="$H3_PID" [SOCK]="$H3_SOCK" [SBIN]="$H3_SBIN" [LOG]="$H3_LOG")
    BLOQUE=()
    rellenar "$PLANTILLAS/optimizar-h3.service" "$H3_UNIDAD"
    rellenar "$PLANTILLAS/optimizar-h3-actualizar.service" "$H3_ACT"
    rellenar "$PLANTILLAS/optimizar-h3-actualizar.timer" "$H3_TIMER"
    if [ -d "$(dirname "$H3_ROTAR")" ]; then
        rellenar "$PLANTILLAS/optimizar-h3.logrotate" "$H3_ROTAR"
    fi
    if [ -d "$(dirname "$H3_GANCHO")" ]; then
        printf '#!/bin/sh\n# Generado por optimizar.sh (pieza h3): el certificado renovado, también por HTTP/3.\nsystemctl reload optimizar-h3.service 2>/dev/null || true\n' > "$H3_GANCHO"
        chmod 755 "$H3_GANCHO"
    fi
    systemctl daemon-reload
    systemctl enable optimizar-h3.service >/dev/null 2>&1 || fallo "systemd no acepta $H3_UNIDAD"
    systemctl enable --now optimizar-h3-actualizar.timer >/dev/null 2>&1 || fallo "systemd no acepta $H3_TIMER"
    if ! systemctl restart optimizar-h3.service; then
        journalctl -u optimizar-h3 -n 10 --no-pager 2>/dev/null | tail -n 10
        fallo "la Nginx de HTTP/3 no arranca (arriba); optimizar.sh quitar h3 deshace lo hecho"
    fi
    if ! ss -lnuH 'sport = :443' 2>/dev/null | grep . >/dev/null; then
        fallo "la Nginx de HTTP/3 está en marcha pero nadie escucha en UDP 443 ($H3_LOG/error.log)"
    fi
    # La comprobación de todo el camino (map, upstream, TLS a la Nginx del sistema) por el enchufe de pruebas, antes de
    # anunciar nada: si falla, los navegadores ni se enteran.
    for ((j = 1; j <= H3_N; j++)); do
        read -r d _ <<< "${H3_DOMS[$j]}"
        codigo=$(curl -sk --max-time 15 --unix-socket "$H3_SOCK" -o /dev/null -w '%{http_code}' "https://$d/" 2>/dev/null || true)
        directo=$(curl -sk --max-time 15 --resolve "$d:443:${H3_IPURL[$j]}" -o /dev/null -w '%{http_code}' "https://$d/" 2>/dev/null || true)
        if [ -z "$codigo" ] || [ "$codigo" = 000 ] || [ "$codigo" != "$directo" ]; then
            tail -n 5 "$H3_LOG/error.log" 2>/dev/null
            fallo "https://$d/ por la Nginx de HTTP/3 da ${codigo:-nada} y directo ${directo:-nada}; optimizar.sh quitar h3 deshace lo hecho"
        fi
        bien "https://$d/ por la Nginx de HTTP/3: $codigo, igual que directo"
    done
    # Las líneas del server: el anuncio y la IP del visitante.
    for ((j = 1; j <= H3_N; j++)); do
        f=$(readlink -f "${H3_F[$j]}")
        if [[ ";$vhosts;" != *";$f;"* ]]; then
            vhosts="${vhosts:+$vhosts;}$f"
        fi
    done
    estado_poner h3 VHOSTS "$vhosts"
    if ! h3_poner_lineas; then
        IFS=';' read -r -a vh <<< "$vhosts"
        for f in "${vh[@]}"; do h3_retirar "$f"; done
        fallo "no he podido escribir en el server de los dominios"
    fi
    if ! nginx_probar_y_recargar; then
        IFS=';' read -r -a vh <<< "$vhosts"
        for f in "${vh[@]}"; do h3_retirar "$f"; done
        nginx_probar_y_recargar || true
        fallo "la Nginx del sistema no acepta las líneas de HTTP/3 (arriba); se han quitado"
    fi
    for ((j = 1; j <= H3_N; j++)); do
        for d in ${H3_DOMS[$j]}; do
            # La recarga cambia los procesos de Nginx poco a poco: unos segundos de margen.
            for n in 1 2 3 4 5; do
                sleep 1
                cab=$(curl -sk --max-time 15 --resolve "$d:443:${H3_IPURL[$j]}" -D - -o /dev/null "https://$d/" 2>/dev/null || true)
                if printf '%s\n' "$cab" | grep -iE '^alt-svc:.*h3=' >/dev/null; then
                    break
                fi
            done
            if ! printf '%s\n' "$cab" | grep -iE '^alt-svc:.*h3=' >/dev/null; then
                IFS=';' read -r -a vh <<< "$vhosts"
                for f in "${vh[@]}"; do h3_retirar "$f"; done
                nginx_probar_y_recargar || true
                fallo "https://$d/ no sale con Alt-Svc (¿un add_header en su location? lo dice optimizar.sh comprobar h3); se han quitado las líneas"
            fi
            bien "https://$d/ anuncia HTTP/3 (Alt-Svc)"
        done
    done
    for ((j = 1; j <= H3_N; j++)); do
        lineas="${lineas:+$lineas;}$(readlink -f "${H3_F[$j]}")=$(h3_lineas "$j" | grep -c .)"
    done
    estado_poner h3 LINEAS "$lineas"
    estado_poner h3 VENTANA "$(cat "$H3_PREFIJO/ventana" 2>/dev/null)"
    estado_poner h3 PUESTO 1
    bien "HTTP/3 en UDP 443 para$(for ((j = 1; j <= H3_N; j++)); do printf ' %s' ${H3_DOMS[$j]}; done) (nginx $(cat "$H3_PREFIJO/version" 2>/dev/null))"
    decir "  compruébalo desde fuera del servidor: python -I instalar/comprobar_h3.py https://DOMINIO/  (pip install aioquic)"
}

h3_quitar() {
    local f
    local -a vh
    h3_rutas
    if ! estado_leer h3; then
        bien "h3 no estaba puesto"
        return 0
    fi
    IFS=';' read -r -a vh <<< "${E_VHOSTS:-}"
    for f in "${vh[@]}"; do
        if [ -n "$f" ]; then h3_retirar "$f"; fi
    done
    nginx_probar_y_recargar || fallo "la Nginx del sistema no acepta su configuración (arriba); las líneas de HTTP/3 ya no están: arréglala y repite optimizar.sh quitar h3"
    systemctl disable --now optimizar-h3-actualizar.timer >/dev/null 2>&1 || true
    systemctl disable --now optimizar-h3.service >/dev/null 2>&1 || true
    reponer "$H3_GANCHO"
    reponer "$H3_ROTAR"
    reponer "$H3_TIMER"
    reponer "$H3_ACT"
    reponer "$H3_UNIDAD"
    reponer "$H3_SBIN"
    systemctl daemon-reload
    rm -rf "$H3_PREFIJO" "$H3_FUENTES" "$H3_TMP" "$H3_LOG"
    rm -f "$H3_SOCK"
    estado_borrar h3
    bien "sin HTTP/3: la Nginx compilada, su servicio y las líneas de los server, fuera"
}

h3_estado() {
    local x f n e
    local -a vh
    h3_rutas
    if ! estado_leer h3; then
        decir "  no puesto"
        return 0
    fi
    if [ "${E_PUESTO:-0}" != 1 ]; then
        decir "  OJO: la instalación no terminó: optimizar.sh instalar h3 (o quitar h3)"
    fi
    decir "  servicio optimizar-h3: $(systemctl is-active optimizar-h3 2>/dev/null); puesta al día semanal: $(systemctl is-active optimizar-h3-actualizar.timer 2>/dev/null)"
    decir "  nginx $(cat "$H3_PREFIJO/version" 2>/dev/null || echo '?'), ventana inicial de $(cat "$H3_PREFIJO/ventana" 2>/dev/null || echo '?') paquetes; dominios: ${E_DOMINIOS:-?}"
    IFS=';' read -r -a vh <<< "${E_LINEAS:-}"
    for x in "${vh[@]}"; do
        f=${x%=*}
        e=${x##*=}
        n=$(grep -cF "$H3_MARCA" "$f" 2>/dev/null || true)
        if [ "${n:-0}" -lt "$e" ]; then
            decir "  OJO: en $f hay ${n:-0} de $e líneas de HTTP/3 (lo ha rehecho un panel o alguien): optimizar.sh instalar h3 --acepto-h3 --h3-dominio=${E_DOMINIOS:-...}"
        else
            decir "  $f: sus $e líneas"
        fi
    done
    if ss -lnuH 'sport = :443' 2>/dev/null | grep . >/dev/null; then
        decir "  UDP 443: escuchando"
    else
        decir "  OJO: nadie escucha en UDP 443"
    fi
    if [ -s "$H3_LOG/compilar.log" ]; then
        decir "  última puesta al día: $(grep '^== ' "$H3_LOG/compilar.log" | tail -n 1 | cut -c4-), $(tail -n 1 "$H3_LOG/compilar.log")"
    fi
}
