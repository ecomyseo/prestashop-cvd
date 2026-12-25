#!/bin/bash
# optimizar.sh: instala, comprueba y quita, pieza a pieza, las optimizaciones de servidor medidas en este repositorio.
# Pensado para que lo use un administrador de sistemas o una IA con permisos de root en un servidor cualquiera:
# no cambia nada sin enseñar antes qué va a hacer, guarda una copia de todo lo que toca y «quitar» lo deja como estaba.
#
#   optimizar.sh comprobar [piezas]       qué se puede instalar aquí y qué falta (no cambia nada)
#   optimizar.sh plan      [piezas]       qué haría exactamente, fichero a fichero (no cambia nada)
#   optimizar.sh instalar  piezas         lo instala (pide confirmación; --si para no preguntar)
#   optimizar.sh quitar    piezas         lo quita y repone las copias
#   optimizar.sh estado                   qué hay puesto
#   optimizar.sh reparar   cvd --nombre=N rehace los disparadores de cvd si el vigilante dice que falta alguno (lo lanza
#                                         solo, como root, cvd-disparadores-N.service al recibir el aviso del vigilante)
#   optimizar.sh revisar   cvd --nombre=N mira que PHP siga cargando la marca de cvd y la repone si un panel la ha
#                                         quitado (lo lanza solo, como root, cvd-revisar-N.timer cada 5 minutos)
#
# Piezas: red  ajustes  zlib-ng  php-compilado  cvd  h3    (optimizar.sh --ayuda para todas las opciones)
set -u -o pipefail
export LC_ALL=C
AQUI=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
REPO=$(dirname "$AQUI")
PLANTILLAS=$AQUI/plantillas
# shellcheck source=comun.sh
. "$AQUI/comun.sh"

PIEZAS=(red ajustes zlib-ng php-compilado cvd h3)
for p in "${PIEZAS[@]}"; do
    # shellcheck disable=SC1090
    . "$AQUI/piezas/$p.sh"
done

ayuda() {
    cat <<'AYUDA'
Uso: optimizar.sh ACCIÓN [PIEZAS...] [OPCIONES]

Acciones
  comprobar [piezas]   mira si cada pieza se puede instalar en este servidor y explica lo que falte
  plan [piezas]        enseña lo que haría, sin tocar nada
  instalar piezas      instala (antes comprueba y enseña el plan; pide confirmación)
  quitar piezas        deshace la instalación y repone los ficheros originales
  estado [piezas]      qué piezas hay puestas y cómo están (sin piezas, todas)
  reparar cvd          rehace los disparadores de una instalación de cvd si su vigilante dice que falta alguno (un
                       módulo que crea tablas o columnas). No hace falta lanzarlo: lo hace solo, como root, el servicio
                       cvd-disparadores-NOMBRE en cuanto el vigilante lo pide. Con --nombre=NOMBRE
  revisar cvd          mira que PHP siga cargando la marca de una instalación de cvd, y la repone si un panel ha
                       rehecho el pool de PHP-FPM y se la ha llevado; avisa si casi ninguna página sale de la copia.
                       No hace falta lanzarlo: lo hace solo cvd-revisar-NOMBRE cada 5 minutos. Con --nombre=NOMBRE

Piezas (se instalan en este orden y se quitan al revés)
  red             ventana TCP inicial de 48 paquetes: la página comprimida llega en una ida y vuelta, no en dos o
                  tres. Sin compilar nada; no corta ninguna conexión.
  ajustes         OPcache, JIT y caché de rutas de PHP, procesos fijos de PHP-FPM; caché de consultas de MariaDB si
                  se pide. Sin compilar nada: conserva todas las actualizaciones de seguridad de la distribución.
  zlib-ng         Nginx comprime con zlib-ng en lugar de zlib. COMPILADO A MEDIDA: pide --acepto-zlib-ng.
  php-compilado   PHP-FPM compilado a medida (PGO) en lugar del de la distribución. Pide --acepto-php-compilado.
  cvd             caché versionada por datos delante de la tienda (PrestaShop). Ver LEEME.md.
  h3              HTTP/3 (QUIC, UDP 443) para los dominios que se digan: una Nginx aparte, la última estable de
                  nginx.org, que pasa cada petición a la del sistema. COMPILADO A MEDIDA: pide --acepto-h3.

Comunes
  --si                         no preguntar (obligatorio sin terminal)
  --forzar                     seguir aunque falte algo que no es imprescindible (se dice qué)
  --php=X.Y                    versión de PHP-FPM si hay más de una en marcha
  --php-confd=DIR --php-pool=FICHERO --php-servicio=NOMBRE --php-cli=RUTA   si no son los de la distribución
  --php-fpm-bin=RUTA --php-ini=FICHERO   el binario y el php.ini de PHP-FPM, si no son los de la distribución ni los del panel
  --panel=no                   no tratar la tienda como de Plesk o cPanel (por defecto se detectan: raíz de la web en
                               /var/www/vhosts/DOMINIO o /home/USUARIO con el panel instalado)
  --mariadb-defaults=FICHERO   credenciales de MariaDB con permisos de administración (por defecto, las de root
                               por el socket)

red
  --ventana=48                 paquetes de la ventana inicial (10-100; Linux trae 10). Con más de 48 no mejora

ajustes
  --opcache-fijo               OPcache no mira si cambian los ficheros (más rápido; cada cambio de código obliga a
                               recargar PHP-FPM)
  --sin-jit                    sin JIT
  --php-procesos=N             procesos fijos de PHP-FPM (por defecto: mín(2 x CPU, 40 % de la RAM / 80 MB))
  --con-query-cache            activa la caché de consultas de MariaDB (no existe en MySQL)
  --query-cache-mb=64          su tamaño

zlib-ng
  --acepto-zlib-ng             obligatorio: se pierden las actualizaciones de seguridad de la distribución para zlib
                               dentro de Nginx
  --usar-zlib-ng=DIR           usar uno ya compilado (con --zlib-compat) en lugar de compilarlo
  --zlib-ng-version=X.Y.Z      versión que se compila (por defecto, la más nueva de las que tienen suma apuntada)
  --zlib-ng-sin-comprobar      compilar aunque la bajada no tenga suma apuntada o no cuadre (bajo tu responsabilidad)
  --gzip-nivel=5               nivel de gzip de Nginx donde no se diga otro (conf.d/optimizar-gzip.conf). Recomendado:
                               con zlib-ng, el nivel 1 que Nginx usa por defecto deja las páginas un 20 % más grandes

php-compilado
  --acepto-php-compilado       obligatorio: el PHP compilado NO recibe las actualizaciones de seguridad de la
                               distribución; cada fallo que se publique sigue abierto hasta que se recompile
  --usar-compilado=DIR         carpeta del PHP compilado (DIR/sbin/php-fpm). El instalador no compila: ver LEEME.md

cvd
  --plataforma=prestashop
  --raiz=DIR                   carpeta de la tienda
  --nombre=tienda              nombre de la instalación (minúsculas, cifras y _; hasta 16)
  --reiniciar-nginx            con «quitar»: si Nginx conserva puertos de la instancia (ea-nginx), lo reinicia y comprueba
                               que las demás direcciones siguen escuchando. Corta un momento todas las webs
  --origen=127.0.0.1:8092      dónde responde la tienda sin caché; si no responde nadie, se crea el servidor
  --fastcgi=unix:/run/...      PHP-FPM del origen que se crea (por defecto, el del pool)
  --admin=CARPETA              carpeta de administración de PrestaShop (se detecta sola)
  --borde=127.0.0.1:8093       lo que tiene que pedir el servidor público
  --control=127.0.0.1:8094     puerto del vigilante
  --host=DOMINIO               dominio de la tienda (por defecto, el de la tabla shop_url)
  --tienda=ID                  multitienda: id_shop de la tienda que sirve este borde (con --host=su dominio); las demás
                               tiendas de la base de datos siguen yendo directas, sin caché
  --compresor=127.0.0.1:8095 --compresor-html=127.0.0.1:8096   servidores internos que comprimen ficheros y páginas
  --origen-marca=127.0.0.1:8099  si ya había origen: el que se crea al lado con la marca de visitantes
  --cache-dir=DIR --cache-tamano=2g --cuerpo=64m
  --sin-uso=1d                 lo que aguanta en disco una copia que nadie pide
  --agrupar=0                  segundos mínimos entre versiones por cambios de datos
  --tope=1h                    vida máxima de una copia; antes la renueva cualquier cambio de datos que la pinte
  --respaldo=180               segundos que, tras un cambio de datos, puede salir la copia anterior de una página que aún
                               no tiene la nueva (en vez de esperar 2-4 s a PrestaShop); 0 = apagado (hasta 3600)
  --limite-fallos=20           páginas nuevas (sin copia) por segundo que puede pedir una IP antes de recibir un 429,
                               con ráfaga del triple (ficheros: ráfaga de treinta veces); 0 = apagado. Lo guardado
                               no cuenta, ni la propia máquina. Apagado solo si hay Cloudflare delante
  --buscadores=no|si|forzar    los buscadores salen de la copia compartida como una persona (por defecto no: van a
                               PrestaShop). «si» lo activa solo si la tienda les pinta lo mismo; «forzar», sin mirarlo
  --buscadores-lista=a,b       cuáles (por defecto Googlebot,bingbot,Applebot,DuckDuckBot)
  --limite-ia=1                páginas por segundo que puede pedir cada familia de agentes de IA (Meta, GPTBot,
                               ClaudeBot...) entre todas sus direcciones, con ráfaga de cinco; 0 = sin tope
  --limite-ia-agentes=a,b      qué agentes se limitan
  --un-dispositivo             una sola copia para ordenador, móvil y tableta (solo si la tienda pinta lo mismo)
  --ruta-extra='~^/regex$'     otra ruta que se puede guardar (se puede repetir)
  --cookie-directa=a,b         quien trae una de estas cookies va directo a PrestaShop: para las que cambian lo que
                               pinta PHP (la de lista o cuadrícula de los temas Panda se reconoce sola)
  --carrito-compartido=auto|si|no   el invitado con carrito y sin dirección sigue en la copia compartida y un guion
                               le repinta la cabecera (auto, por defecto: sí si hay marca y nginx trae el módulo sub)
  --excluir=tabla1,tabla2      tablas (sin el prefijo) que un módulo escribe con cada visita y no renuevan la caché
  --ignorar-columnas=tabla.columna,…  columnas (tabla sin el prefijo) que suben con cada visita, como un contador de lecturas
  --campanas=compartidas|directas  visitas de anuncios (gclid, fbclid, utm_…): por defecto salen de la copia, salvo que
                               las lea un PHP de la tienda (núcleo, override, cualquier tema o módulo activo)
  --config-ignorar='REGEXP'    nombres de configuración que se reescriben solos (marcas de tiempo, candados, tokens)
  --cubos=auto|si|no           cada venta renueva solo las fichas de su grupo (auto: si la dirección lleva el número)
  --marca=origen|pool|no       dónde va la marca de visitantes anónimos (pool: en PHP-FPM, para un origen Apache)
  --geo=auto|no                con la geolocalización activada: caché para las IP del país por defecto, o ninguna
  --pais-navegador=directo|compartido
                               con «detectar el país», la visita cuyo navegador pide otro país activo: a PrestaShop,
                               o la copia común con los precios del país de la tienda
  --sin-idioma=directo|compartido
                               con varios idiomas, las direcciones sin idioma (la raíz incluida)
  --webp=127.0.0.1:8097|no     fotos JPG y PNG en WebP para los navegadores que lo piden (necesita python3-pil)
  --webp-calidad=82            calidad de esas fotos (1-100)
  --optimizador=127.0.0.1:8098|no   páginas con sus estilos críticos y los guiones pequeños de <head> dentro (Python 3.7)
  --optimizador-imagen=10240   bytes como máximo de la foto principal que va dentro de la página (0 = ninguna)
  --optimizador-procesos=auto  procesos que arreglan páginas a la vez (auto: la mitad de los núcleos, hasta 8 y lo que
                               cabe en la memoria libre; 1 = uno solo; corren con prioridad baja)
  --optimizador-tras-pintado=si|no   el JavaScript del pie, la hoja completa y lo que queda debajo de la
                                     primera pantalla, después del primer pintado
  --precarga=prerender|prefetch|no   al apuntar a un enlace el navegador descarga la página y, con prerender
                               (por defecto), si se detiene en él la deja ya pintada
  --calentador=5000|no         páginas más pedidas que se mantienen guardadas (el resto del catálogo, con la máquina parada)
  --calentador-conexiones=2    peticiones a la vez del calentador (1-8)
  --calentador-maximo=auto     peticiones a la vez mientras sobran procesador y memoria (1-32; auto: la mitad de los
                               núcleos, 8 como mucho)
  --instalar-paquetes          instala con apt lo que falte: brotli de Nginx, python3, python3-pil (no se quitan)

h3
  --acepto-h3                  obligatorio: esa Nginx NO recibe las actualizaciones de seguridad de la distribución
                               (la pone al día cada lunes optimizar-h3-actualizar.timer, desde nginx.org)
  --h3-dominio=a.es,www.a.es   dominios que dan HTTP/3: los de un server de la Nginx del sistema con listen 443 ssl
  --h3-vhost=FICHERO           si un dominio está en más de un server, el fichero del que vale
  --h3-ventana=48              paquetes con los que empieza cada conexión QUIC (10-100; Nginx trae 10)
  --instalar-paquetes          instala con apt lo que falte para compilar (build-essential, libpcre2-dev, libssl-dev...)
AYUDA
}

# Las opciones que entiende cada pieza; cualquier otra corta la ejecución.
for k in si ayuda forzar php php-confd php-pool php-servicio php-cli php-fpm-bin php-ini panel mariadb-defaults \
    opcache-fijo sin-jit php-procesos con-query-cache query-cache-mb \
    ventana \
    acepto-zlib-ng usar-zlib-ng zlib-ng-version zlib-ng-sin-comprobar gzip-nivel \
    acepto-php-compilado usar-compilado \
    plataforma raiz nombre origen fastcgi admin borde control host tienda cache-dir cache-tamano tope sin-uso agrupar respaldo limite-fallos buscadores buscadores-lista limite-ia limite-ia-agentes un-dispositivo cuerpo ruta-extra cookie-directa carrito-compartido \
    compresor compresor-html origen-marca webp webp-calidad optimizador optimizador-imagen optimizador-procesos optimizador-tras-pintado \
    marca geo cubos excluir ignorar-columnas config-ignorar campanas pais-navegador sin-idioma \
    precarga calentador calentador-conexiones calentador-maximo \
    acepto-h3 h3-dominio h3-vhost h3-ventana \
    instalar-paquetes reiniciar-nginx; do
    CONOCIDAS[$k]=1
done

leer_opciones "$@"
if tiene ayuda || [ ${#POSICIONALES[@]} -eq 0 ]; then
    ayuda
    exit 0
fi
ACCION=${POSICIONALES[0]}
PEDIDAS=("${POSICIONALES[@]:1}")
# 1 si se miran todas las piezas sin haberlas pedido: lo que les falte de opciones es solo un aviso.
TODAS=0

funcion() {
    local p=${1//-/_}
    printf '%s_%s' "$p" "$2"
}

# Las piezas pedidas, en el orden de instalación y sin repetir.
ordenar() {
    local p q
    ELEGIDAS=()
    for p in "${PEDIDAS[@]}"; do
        if [[ ! " ${PIEZAS[*]} " =~ \ $p\  ]]; then
            fallo "pieza desconocida: $p (piezas: ${PIEZAS[*]})"
        fi
    done
    for q in "${PIEZAS[@]}"; do
        for p in "${PEDIDAS[@]}"; do
            if [ "$p" = "$q" ]; then
                ELEGIDAS+=("$q")
                break
            fi
        done
    done
}

comprobar_todas() {
    local p
    NOS=0
    for p in "${ELEGIDAS[@]}"; do
        paso "comprobar $p"
        "$(funcion "$p" comprobar)"
    done
}

case "$ACCION" in
comprobar | plan)
    requiere_root
    if [ ${#PEDIDAS[@]} -eq 0 ]; then
        PEDIDAS=("${PIEZAS[@]}")
        TODAS=1
    fi
    ordenar
    comprobar_todas
    if [ "$ACCION" = plan ]; then
        for p in "${ELEGIDAS[@]}"; do
            paso "plan $p"
            "$(funcion "$p" plan)"
        done
    fi
    echo
    if [ "$NOS" -gt 0 ]; then
        decir "$NOS cosa(s) impiden instalar (las marcadas NO)."
        exit 1
    fi
    decir "Nada lo impide."
    ;;
instalar)
    requiere_root
    if [ ${#PEDIDAS[@]} -eq 0 ]; then
        fallo "di qué piezas: optimizar.sh instalar red ajustes zlib-ng php-compilado cvd h3 (ninguna se instala por defecto)"
    fi
    ordenar
    comprobar_todas
    if [ "$NOS" -gt 0 ]; then
        fallo "$NOS cosa(s) impiden instalar: no se ha tocado nada"
    fi
    for p in "${ELEGIDAS[@]}"; do
        paso "plan $p"
        "$(funcion "$p" plan)"
    done
    echo
    confirmar "¿Instalar ${ELEGIDAS[*]}?" || fallo "cancelado: no se ha tocado nada"
    for p in "${ELEGIDAS[@]}"; do
        paso "instalar $p"
        "$(funcion "$p" instalar)" || fallo "$p no se ha podido instalar (lo de arriba); lo ya instalado sigue puesto"
    done
    echo
    decir "Instalado: ${ELEGIDAS[*]}. Para deshacerlo: optimizar.sh quitar ${ELEGIDAS[*]}"
    ;;
quitar)
    requiere_root
    if [ ${#PEDIDAS[@]} -eq 0 ]; then
        fallo "di qué piezas: optimizar.sh quitar h3 cvd php-compilado zlib-ng ajustes red"
    fi
    ordenar
    for ((i = ${#ELEGIDAS[@]} - 1; i >= 0; i--)); do
        paso "quitar ${ELEGIDAS[$i]}"
        "$(funcion "${ELEGIDAS[$i]}" quitar)" || fallo "no se ha podido quitar ${ELEGIDAS[$i]} (lo de arriba)"
    done
    ;;
estado)
    requiere_root
    if [ ${#PEDIDAS[@]} -eq 0 ]; then
        PEDIDAS=("${PIEZAS[@]}")
    fi
    ordenar
    MAL=0
    for p in "${ELEGIDAS[@]}"; do
        paso "$p"
        # En un subshell: que una pieza no se pueda mirar no deja sin ver las demás.
        ("$(funcion "$p" estado)") || MAL=1
    done
    exit "$MAL"
    ;;
reparar)
    requiere_root
    if [ "${PEDIDAS[*]}" != cvd ]; then
        fallo "solo se repara cvd: optimizar.sh reparar cvd --nombre=NOMBRE"
    fi
    cvd_reparar
    ;;
revisar)
    requiere_root
    if [ "${PEDIDAS[*]}" != cvd ]; then
        fallo "solo se revisa cvd: optimizar.sh revisar cvd --nombre=NOMBRE"
    fi
    cvd_revisar
    ;;
*)
    fallo "acción desconocida: $ACCION (comprobar, plan, instalar, quitar, estado, reparar, revisar)"
    ;;
esac
