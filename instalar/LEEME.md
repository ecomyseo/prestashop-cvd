# optimizar.sh: las optimizaciones del banco, en cualquier servidor

Para un administrador de sistemas o una IA con permisos de root. Instala, comprueba y quita, pieza a pieza, lo que se
midió en este repositorio. Nada se cambia sin enseñar antes qué se va a hacer; todo fichero que se toca se copia antes
en `/var/lib/optimizar/copias/`, y `quitar` lo deja como estaba.

```sh
bash instalar/optimizar.sh comprobar                 # qué se puede instalar aquí y qué falta (no cambia nada)
bash instalar/optimizar.sh plan red ajustes cvd ...      # qué haría, fichero a fichero (no cambia nada)
bash instalar/optimizar.sh instalar red ajustes cvd ...  # lo instala; pide confirmación (--si para no preguntar)
bash instalar/optimizar.sh estado                    # qué hay puesto y cómo está
bash instalar/optimizar.sh quitar cvd ...            # lo quita y repone las copias
bash instalar/optimizar.sh --ayuda                   # todas las opciones
```

Copia el repositorio entero, no solo la carpeta `instalar/`: la pieza cvd usa `banco/vigilante.php`.

**Hace falta ser root en un VPS o en un servidor dedicado.** Toca Nginx, PHP-FPM, MariaDB y systemd, y deja servicios
propios en marcha (el vigilante, la reparación de disparadores, el calentador). En un alojamiento compartido, o en un
panel sin acceso root, no se puede instalar ninguna pieza: `comprobar` lo dice y no toca nada.

Funciona con systemd, Nginx y MariaDB (Debian, Ubuntu, RHEL y derivadas). Las rutas de PHP y del pool se detectan; si
el servidor no usa las de la distribución, se dan con `--php=X.Y`, `--php-confd`, `--php-pool`, `--php-servicio` y
`--php-cli`. Sin `--php-pool` se toma el pool cuyo usuario es el dueño de la tienda (`--raiz`), si es uno solo; si no,
`www.conf` o el único que haya. Para MariaDB entra como root por el socket; si no se puede,
`--mariadb-defaults=FICHERO` con un usuario administrador.

## Las piezas

| Pieza | Qué gana | Qué cuesta |
|---|---|---|
| `red` | Ventana TCP inicial de 48 paquetes: la página comprimida llega al visitante en una ida y vuelta, no en dos o tres. | Nada que mantener: un guion de 40 líneas y un servicio de systemd. No corta ninguna conexión. |
| `ajustes` | OPcache con memoria de sobra, caché de rutas de PHP, JIT y procesos fijos de PHP-FPM. Caché de consultas de MariaDB solo con `--con-query-cache`. | Nada: sigue todo con los paquetes de la distribución. |
| `zlib-ng` | Nginx comprime más deprisa (zlib-ng en lugar de zlib, solo dentro de Nginx). | **Compilado a mano: pierde las actualizaciones de seguridad de la distribución.** |
| `php-compilado` | PHP-FPM compilado a medida con PGO, entrenado con la propia tienda. | **Compilado a mano: pierde las actualizaciones de seguridad de la distribución.** |
| `cvd` | Caché versionada por datos delante de una tienda PrestaShop: las páginas de visitantes anónimos salen de Nginx y se renuevan en cuanto cambia un dato. | Una base de datos y un servicio más; tres disparadores por tabla. |
| `h3` | HTTP/3 (QUIC, UDP 443) para los dominios que se digan, sin cambiar la Nginx del sistema: la conexión se abre en una ida y vuelta menos. | **Una Nginx compilada aparte, solo para el UDP 443.** Se pone al día sola cada semana, pero no con `apt`. |

Se instalan en ese orden y se quitan al revés. Ninguna se instala por defecto: hay que nombrarlas.

## ⚠️ Compilar a medida es perder las actualizaciones de seguridad

`zlib-ng`, `php-compilado` y `h3` ponen programas compilados a mano junto a los de la distribución, o en su lugar. Esos
programas **no reciben las actualizaciones de seguridad** de `apt` ni de `dnf`: cada fallo de seguridad que se publique
en PHP, en zlib-ng o en Nginx **sigue abierto en este servidor** hasta que alguien vuelva a compilar y a instalar (en
`h3` lo hace un temporizador cada lunes; hasta ese lunes, sigue abierto). Por eso cada una exige su aceptación expresa
(`--acepto-php-compilado`, `--acepto-zlib-ng`, `--acepto-h3`), y por eso conviene:

- Suscribirse a los avisos de seguridad de PHP (php.net) y de zlib-ng (GitHub) y apuntar quién recompila y cuándo.
- Recompilar con cada versión de mantenimiento de PHP de la misma rama (8.3.x), no solo cuando haya un fallo grave.
- Saber volver: `optimizar.sh quitar php-compilado` devuelve el PHP-FPM de la distribución en segundos.

Si nadie va a mantenerlo, no se instala: `ajustes` y `cvd` dan casi toda la ganancia sin ese coste.

## red

Linux empieza cada conexión enviando como mucho 10 paquetes (unos 14 KB) y espera la confirmación del visitante antes
de mandar más. Una ficha de producto comprimida pesa 40-70 KB, así que llega en dos o tres idas y vueltas: con 40 ms
entre el servidor y el visitante, eso son 40-80 ms de espera antes de que el navegador tenga el HTML entero. Con una
ventana inicial de 48 paquetes cabe en una.

| Opción | Qué hace |
|---|---|
| `--ventana=48` | Paquetes de la ventana inicial, entre 10 y 100. Con 64 y con 80 la página no llega antes: un navegador de Windows acepta unos 64 KB de entrada, que son estos 48. |

Por qué 48: el HTML de la ficha del banco (44 KB en brotli) son 35 paquetes, contando los registros TLS de 4 KB y los
dos tickets de sesión que el servidor manda al principio; con 32 todavía hacían falta dos viajes.

Lo medido en el banco (Chrome con 41 ms de ida y vuelta, 10 vueltas intercaladas, mediana del LCP de la ficha):

| Visita | Ventana 10 | Ventana 48 |
|---|---|---|
| Primera (sin nada en el navegador) | 324 ms | 316 ms |
| Otra ficha (CSS y fuentes ya guardados) | 246 ms | 222 ms |
| Recarga | 192 ms | 168 ms |
| Tras aceptar las cookies | 188 ms | 184 ms |

La primera visita gana poco porque el navegador aún tiene que pedir el CSS y las fuentes; donde se nota es al pasar de
una página a otra (unos 25 ms por página).

Escribe `/usr/local/sbin/optimizar-ventana-inicial` y `optimizar-ventana-inicial.service`, que lo lanza al arrancar y
lo deshace al pararlo. Si existe networkd-dispatcher o NetworkManager, deja además un aviso para volver a ponerla
cuando la red se reconfigure (rehace las rutas sin la ventana). Ese aviso no siempre llega (el 10/12/2026 una
actualización de systemd reinició la red en dos servidores y la ventana se perdió sin que saltara), así que
`optimizar-ventana-vigilar.timer` mira cada 5 minutos y la repone solo donde falte. Lo que no toca:

- **Las rutas de varios caminos** (`nexthop`): `ip route change` sin ellos las borraría.
- **La ruta de IPv6 que anuncia el router** (`proto ra`, con caducidad): la rehace él solo cada pocos minutos. Los
  visitantes que lleguen por IPv6 en un servidor así no ganan nada; `comprobar` lo avisa.

`optimizar.sh estado` dice si alguna ruta ha perdido la ventana. `quitar red` para el servicio y las rutas vuelven a la
ventana de Linux sin cortar ninguna conexión.

## ajustes

| Opción | Qué hace |
|---|---|
| `--opcache-fijo` | OPcache no mira si cambian los ficheros. Más rápido, pero cada cambio de código (subir un módulo, actualizar) obliga a recargar PHP-FPM. |
| `--sin-jit` | Sin JIT. |
| `--php-procesos=N` | Procesos fijos de PHP-FPM. Por defecto, dos por CPU sin pasar del 40 % de la memoria a 80 MB por proceso, y nunca menos de 2. |
| `--con-query-cache`, `--query-cache-mb=64` | Caché de consultas de MariaDB (en MySQL no existe). |

Escribe `<conf.d de PHP>/99-optimizar.ini`, cambia dos líneas del pool y, con la caché de consultas,
`99-optimizar.cnf` en la carpeta de configuración de MariaDB.

## zlib-ng

| Opción | Qué hace |
|---|---|
| `--acepto-zlib-ng` | Obligatoria (ver el aviso). |
| `--usar-zlib-ng=DIR` | Usa uno ya compilado (con `--zlib-compat`) en lugar de compilarlo. `DIR`, las carpetas que lo contienen y lo que señalen sus enlaces tienen que ser de root y que solo root pueda escribir en ellas: Nginx carga esa biblioteca como root. |
| `--zlib-ng-version=X.Y.Z` | Versión que se compila; por defecto, la más nueva de la tabla de sumas. |
| `--zlib-ng-sin-comprobar` | Compila aunque la bajada no tenga suma apuntada o no cuadre. Avisa y la responsabilidad es tuya. |
| `--gzip-nivel=N` | Nivel de gzip de Nginx (1-9) donde la configuración no diga otro. Escribe `conf.d/optimizar-gzip.conf`. **Recomendado: 5.** |

Solo cambia Nginx (`LD_LIBRARY_PATH` en su servicio); el resto del sistema sigue con la zlib de siempre.
Antes de ponerla se prueba con un Nginx aparte: los Nginx que no conocen las zlib-ng nuevas dejan en el registro una
alerta por respuesta («gzip filter failed to use preallocated memory»); en ese caso se pone sola la 2.1 de la tabla.

Lo que se baja se compila como root y se carga dentro de Nginx, así que solo se compila si su sha256 es el apuntado en
`piezas/zlib-ng.sh` (tabla `ZNG_SUMAS`). Ya no se compila sola «la última publicada»: para una versión nueva hay que
bajarla, cotejarla y añadirla a la tabla.

**Pon `--gzip-nivel`.** Nginx comprime a nivel 1 si nadie le dice otro, y a nivel 1 zlib-ng usa un método rápido que
deja las páginas **un 20 % más grandes** que zlib. Medido con una ficha de PrestaShop de 121 KB (100 compresiones):

| Nivel | zlib | zlib-ng |
|---|---|---|
| 1 (el de Nginx) | 25.407 B · 1,29 ms | 30.560 B · 0,45 ms |
| 2 | 24.249 B · 1,36 ms | 24.044 B · 0,74 ms |
| 4 | 21.835 B · 2,18 ms | 21.255 B · 1,17 ms |
| **5** | 20.974 B · 2,50 ms | **20.698 B · 1,44 ms** |
| 6 | 20.633 B · 3,05 ms | 20.573 B · 1,69 ms |
| 9 | 20.459 B · 8,91 ms | 20.507 B · 3,81 ms |

zlib-ng a nivel 5 cuesta lo mismo que zlib a nivel 1 y la página sale un 18,5 % más pequeña. Si el bloque `http` de
`nginx.conf` (o un fichero de `conf.d`) ya tiene `gzip_comp_level`, se respeta: con el mismo nivel no se escribe nada y
con otro distinto el instalador para y lo dice. Los `gzip_comp_level` de un `server` o un `location` concretos mandan
sobre este. `comprobar` y `estado` avisan si se queda en 1.

## php-compilado

| Opción | Qué hace |
|---|---|
| `--acepto-php-compilado` | Obligatoria (ver el aviso). |
| `--usar-compilado=DIR` | Carpeta del PHP compilado: `DIR/sbin/php-fpm` y `DIR/bin/php`. Tiene que ser de root, igual que las carpetas que la contienen y lo que señalen sus enlaces, y que solo root pueda escribir en ellas: root ejecuta ese PHP. |

El instalador no compila: pone en marcha el que se le da con **la misma configuración** que el de la distribución
(`php.ini`, `conf.d` y pools), para y enmascara el servicio de la distribución y comprueba que el sitio sigue
respondiendo; si no, vuelve solo al de la distribución. La línea de órdenes (`php` en la consola, el cron) sigue siendo
la de la distribución. Si el compilado no tiene algún módulo que sí tiene el de la distribución, lo dice y no instala
(con `--forzar`, solo avisa).

### Compilar PHP

Los guiones del banco de pruebas con que se midió (opciones de `configure` y PGO, entrenado con el tráfico de otra
tienda) no se publican en este repositorio. En PrestaShop 9.2 el PHP con PGO
midió entre −1 % y +7 %: no compensa perder las actualizaciones de seguridad de la distribución. En resumen:

1. La **misma rama** que la de la distribución (si el servidor usa 8.3, el último 8.3.x de php.net) y las **mismas
   extensiones**: compara `php -m` con lo que se pasa a `./configure`.
2. `./configure --prefix=/opt/php-pgo ...` con `CFLAGS=-O2` (sin `-march=native` si el binario puede acabar en otra
   máquina).
3. `make prof-gen && make install`, arrancar ese PHP-FPM delante de la tienda y **entrenarlo con su tráfico real**
   (portada, categorías, fichas, búsqueda, carrito) unos minutos. Sin entrenamiento, PGO no gana nada.
4. `make prof-clean && make prof-use && make install`. Si GCC se cae con un `internal compiler error` en un fichero,
   ese fichero se compila sin perfil (`make PROF_FLAGS= fichero.lo`); `04-php-pgo.sh` lo hace solo.
5. `optimizar.sh instalar php-compilado --usar-compilado=/opt/php-pgo --acepto-php-compilado`.

Para actualizar: compilar la versión nueva en otra carpeta, `quitar php-compilado` e `instalar` con la carpeta nueva.

## cvd: caché versionada por datos (PrestaShop)

### Cómo funciona

Un servidor de Nginx nuevo, el **borde**, se pone entre el servidor público (el que tiene el certificado) y la tienda.
Guarda las páginas que no dependen del visitante y les pone una **versión** dentro de la clave. Tres disparadores en
cada tabla de la tienda suben un contador con cada alta, cambio o baja; un **vigilante** (PHP, servicio de systemd) lo
mira cada 50 ms y, cuando cambia, da a Nginx la versión nueva. Desde ese instante ninguna copia anterior se vuelve a
servir: un precio, un stock o un texto cambiados se ven en la siguiente visita.

Si el vigilante deja de latir 3 s, se para, falta un disparador o la tienda está en mantenimiento, **la caché se
apaga** y todo va directo a PrestaShop, como sin ella. Nunca sirve una página con datos viejos por un fallo suyo.

```
visitante ─▶ servidor público (443) ─▶ borde (127.0.0.1:8093) ─▶ origen: la tienda sin caché (127.0.0.1:8092) ─▶ PHP-FPM
                                          ▲
                       vigilante ─────────┘ versión, cada 50 ms (control 127.0.0.1:8094)
```

Alrededor del borde, para que la página entera (no solo el HTML) llegue antes:

- **Compresión**: las páginas se comprimen una sola vez al guardarlas, con brotli para los navegadores que lo admiten y
  gzip para el resto; CSS, JS, fuentes y SVG, con brotli al máximo. Dos servidores internos (`--compresor`,
  `--compresor-html`) lo hacen. Si Nginx no tiene el módulo brotli (el de nginx.org no lo trae), las páginas las comprime
  el optimizador con la biblioteca del sistema, la que usan curl y Apache: pesan entre un 17 y un 32 % menos que con gzip
  y no hay que instalar nada; CSS, JS y fuentes se quedan entonces en gzip. Sin optimizador ni módulo, todo sale con gzip.
- **WebP**: las fotos JPG y PNG se convierten una vez (servicio `cvd-webp-<nombre>`, con Pillow) y se guardan; el
  navegador que dice aceptar WebP las recibe así, el resto como estaban. La dirección de la imagen no cambia. Si la
  tienda ya tiene sus propias WebP y las sirve ella, se usan las suyas: al origen se le pide diciendo que se admiten.
- **Optimizador de páginas** (servicio `cvd-optimizador-<nombre>`, Python 3.7 sin paquetes): antes de que el borde
  guarde una página, le mete dentro solo los estilos que pueden pintarla (la hoja completa llega sin parar el primer
  pintado), los guiones pequeños de la tienda que bloquean desde `<head>` y, si pesa poco, la foto principal; quita los
  `preload` de fuentes que retrasan el primer pintado. A los guiones aplazados no les pone `preload`: competían con el
  HTML y el CSS por la misma conexión y quitarlos adelantó el primer pintado unos 20 ms en el banco. Fuentes con
  `font-display:optional` o sin los alfabetos cirílico, griego y vietnamita no cambiaron nada medible con red (10
  vueltas intercaladas), así que se dejan como las pone el tema; tampoco la foto principal metida a 540 px en vez de
  720 (decodificarla baja de 40 a 25 ms, pero va en otro hilo y el LCP no se mueve). Lo que queda en el banco, unos
  160 ms entre que llega el HTML y el primer pintado, es maquetar la página con 2 núcleos virtuales y sin tarjeta
  gráfica (en un ordenador con más núcleos y tarjeta gráfica debería costar menos; eso no está medido). El JavaScript de la tienda (el paquete del pie, lo que va
  detrás y los guiones `defer`) se ejecuta justo después del primer pintado, en el mismo orden. La hoja completa se
  queda en `<head>` con `media="print"`, que no para el pintado, y delante del primer guion del `<body>` que mira la
  página va una copia normal, la **barrera**: lo de encima se pinta con los estilos críticos, y ese guion,
  `DOMContentLoaded` y todo lo de detrás esperan a la hoja entera, como sin el optimizador. Entonces la de `<head>`
  recupera su `media` y la copia se quita. Sin esta espera el JavaScript de la tienda medía la página a medio vestir y
  los bloques saltaban (`pruebas_navegador.py` lo comprueba). Las hojas del `<body>` no se tocan. Si la foto principal (`<img fetchpriority="high">`) aún no ha llegado, antes se espera a
  tenerla descodificada, medio segundo como mucho: si no, llegaba con el hilo ocupado en el JavaScript y se pintaba
  después de él. En la portada del banco, primera visita, el LCP bajó de 396–416 a 324–336 ms (vueltas A/B
  intercaladas); en la ficha no cambió. Pedir la hoja completa después de la foto (iban las dos con prioridad alta y la
  hoja, de 66 KB, delante) no movió el LCP en dos tandas A/B y se descartó. Mientras tanto `document.readyState`
  sigue diciendo `loading`, así que `$(function…)`,
  `DOMContentLoaded`, `load` y `window.onload` llegan como antes. Si algún guion es de otro sitio o usa
  `document.write`, la página conserva su JavaScript tal cual (`--optimizador-tras-pintado=no` lo apaga en todas).
  Con la misma opción, los bloques que siempre quedan debajo de la primera pantalla (el pie, los productos
  relacionados y las pestañas de la ficha: `#footer`, `.ps-categoryproducts`, `.product__bottom`) llevan
  `content-visibility:auto`: el navegador no los maqueta hasta que se acercan. En la ficha del banco, que es corta, la
  diferencia queda dentro del ruido de la medida (12 vueltas intercaladas con y sin la regla); solo puede notarse
  en páginas con un pie grande o muchos productos relacionados (eso no está medido). Se ve igual con y sin la regla (comparado pantalla a
  pantalla, a 1366 y a 390 px) y no mueve nada al bajar (CLS 0). Los comentarios de producto se quedan fuera porque llevan ventanas fijas, y si
  un módulo mete algo fijo o un desplegable en uno de esos bloques, el cargador se lo quita a ese bloque.
  La foto principal solo va dentro si su `<img>` no lleva `srcset`: con él elige el navegador, y otra candidata puede
  ser otro recorte. Como la página se pinta antes, a las `<img>` de la tienda se les guarda el hueco
  con las medidas del fichero hasta que llegan (al cargar se quita y quedan como antes); sin esto, lo de debajo
  saltaba. Las de `srcset`, `<picture>` o carga perezosa por JavaScript se quedan como están.
  **Prioridad de las fotos**: la primera diapositiva del carrusel de portada de Panda (`st_swiper`), que su JavaScript
  carga al final y suele ser lo más grande de la página, sale ya con su `src` y `fetchpriority="high"`. A una foto con
  `fetchpriority="high"` se le quita `loading="lazy"` (juntas, el navegador la pide tarde igual). Las diapositivas de un
  carrusel de Bootstrap que no se ven llevan `fetchpriority="low"`, y las del pie y de los bloques de abajo,
  `loading="lazy"`; las de en medio de la página no se tocan. `X-Cvd-Optimizada` lo cuenta como `portada`,
  `alta N`, `baja N` y `perezosa N`. El cargador cede el turno con `scheduler.yield()` entre un guion y el siguiente
  (donde el navegador lo tiene), para que un toque del visitante no espere a que acaben todos.
  Una página con CSP sale tal cual. Solo trabaja cuando la página no está guardada; si se cae, las páginas salen del origen como antes. Cada página
  arreglada lleva la cabecera `X-Cvd-Optimizada`. Las páginas ya guardadas no se rehacen al cambiar el optimizador
  (hasta que caducan, según `--tope`): `optimizar.sh instalar cvd` cambia la marca `|o…` del final de la clave de la caché del borde, y si se
  toca `optimizador.py` a mano hay que cambiar esa marca también a mano en `/etc/nginx/conf.d/optimizar-cvd-<nombre>.conf`
  (un solo sitio) y recargar Nginx; si no, se siguen sirviendo las páginas hechas con la versión anterior.
- **Caché del navegador**: imágenes, CSS, JS y fuentes con `Cache-Control`: un año para lo que cambia de nombre cuando
  cambia (los ficheros combinados de PrestaShop, las fotos de producto, las fuentes) y una hora para el resto.
- **Precarga**: una cabecera `Speculation-Rules` le dice al navegador que **descargue** la página a la que va el
  visitante en cuanto apunta al enlace (`prefetch` con `eagerness: eager`; en Chrome, nada más ponerse encima con el
  ratón y, en el móvil, según lo que se ve en pantalla). Solo se precargan páginas aptas para la caché. Si falta una copia, la precarga puede consultar a la tienda. El resto (cerrar sesión, carrito) se
  rechaza sin llegar a PrestaShop. Las reglas se sirven como `application/speculationrules+json`: con otro tipo, Chrome
  las descarta sin avisar (hasta esta versión se servían como `application/json` y la precarga no llegó a funcionar
  nunca); la instalación comprueba el tipo y para si no es ese.
  Las reglas no precargan enlaces con `add`, `delete`, `update`, `op`, `token`, `mylogout`, `logout`,
  `SubmitCurrency`, `action`, `ajax` o `id_currency` en la dirección, ni los `rel="nofollow"` ni los que estén
  dentro de un `.no-prerender`: el borde ya rechazaba esas peticiones, y así el navegador ni las intenta. Al ponerlas
  en la configuración de Nginx el instalador duplica las barras invertidas (Nginx quita una al leerlas).
- **Sin `unload`**: el borde manda `Permissions-Policy: unload=()`. Un módulo que escuche `unload` impide que Chrome
  guarde la página para volver atrás al instante; con la cabecera, ese aviso no se registra.
- **Pintar por adelantado** (`--precarga=prerender`, por defecto): además de descargarla, si el visitante se detiene
  en el enlace o lo toca (`eagerness: moderate`), Chrome monta la página entera en segundo plano y al hacer clic la
  enseña ya hecha. Medido en el banco de pruebas (Chrome 159, 41 ms de ida y vuelta,
  ficha de producto entrando desde la portada): **6 de 6 entradas ya pintadas, LCP mediana 134 ms (108-155)**, frente a
  los 220-270 ms de la misma ficha pedida al hacer clic. Mientras se pinta por adelantado:
  - Una **guardia** (el primer `<script>` de la página) no deja entrar ningún `<script>` de otro sitio (Analytics, Tag
    Manager, píxeles) ni salir balizas (`sendBeacon`); los `<script async>` de otro sitio escritos en la página los pasa
    el optimizador a `text/cvd-fuera`. Al entrar el visitante (`prerenderingchange`) y tras el primer fotograma, los
    suelta en su orden. Medido: **0 peticiones de analítica antes de entrar** y la página de origen sin ninguna mientras
    el ratón está quieto. Una precarga que no se usa no cuenta como visita.
  - El JavaScript de la propia tienda que va tras el pintado espera también a que el visitante entre.
  - Las fotos, letras, hojas y guiones de esa página se sirven aunque no salgan de la caché (una foto con un nombre sin
    extensión); otra página que tuviera que ir a PrestaShop se rechaza, y el navegador la pide normal al pulsar.
  - Una respuesta directa que deja cookies (entrar en la cuenta, añadir al carrito) manda `Clear-Site-Data:
    "prefetchCache", "prerenderCache"`, para que no se enseñe una página precargada antes con la sesión anterior.
  - Solo Chrome, Edge y Opera la usan (Firefox y Safari no hacen nada con estas reglas). Chrome no pinta por adelantado
    con el ahorro de datos o de batería activado, ni más de unas pocas páginas a la vez.
  - **No se puede medir con Playwright ni con nada que se enganche a la página por DevTools**: Chrome lo detecta
    (`PrerenderingDisabledByDevTools`) y no pinta nada por adelantado. Para medirlo hay que conducir Chrome
    enganchándose a la pestaña, como Puppeteer, y así sí. A un visitante de verdad no le afecta.
- **Calentador** (servicio `cvd-calentador-<nombre>`): ver más abajo.

### Qué se guarda y qué va directo

Se guardan, en cada idioma activo y por separado para ordenador, tableta y móvil: portada, categorías, fichas de
producto, páginas CMS, marcas, proveedores y búsqueda, con sus parámetros de paginación, orden y búsqueda (`page`,
`order`, `q`, `s`, `resultsPerPage`).

Esos parámetros solo se guardan con valores que la tienda entiende (un número de página, un orden conocido…): con otro
valor la visita va directa y no ocupa sitio en la caché. El mismo listado con los parámetros en otro orden es una sola
copia. Las cabeceras reenviadas que traiga el visitante (`X-Forwarded-Host` y parecidas) no llegan a la tienda.

Cuando el borde pide una página para guardarla, quita también las cabeceras de IP de las CDN, `Authorization` y las de
dispositivo que la detección de móviles de PrestaShop mira además del User-Agent (`X-Wap-Profile`,
`X-OperaMini-Phone-UA`, `CloudFront-Is-Mobile-Viewer`…): con una de ellas, un visitante de ordenador haría que se
guardara la página de móvil en la copia de ordenador. Una dirección con `.php/` (`/modules/x/a.php/b.css`) va siempre
directa: la contesta PHP aunque acabe en `.css` o en `.jpg`, y no se guarda como si fuera un fichero.

Las imágenes, CSS, JS y fuentes se guardan **una sola vez por fichero y versión**: los parámetros de más que traiga la
dirección no crean otra copia. Lo que lleva el contenido en el nombre (los combinados de `/assets/cache/` y las fotos de
producto) vive un mes en el borde. **Si regeneras las miniaturas, vacía la carpeta de caché del borde** (`--cache-dir`),
porque las direcciones no cambian.

### Cuando cambia un fichero de un módulo o del tema

El vigilante mira los CSS, JS, fuentes e imágenes de `themes/`, `modules/` y `js/` y compara su contenido. Cuando uno
cambia, o cuando en PrestaShop se pulsa **Limpiar caché**, se renuevan las copias br, gzip y sin comprimir, y las
páginas enlazan esos CSS y JS con una marca nueva (`?v=f…`) para que el navegador los vuelva a pedir. No hace falta
tocar el módulo ni vaciar nada a mano. Se apaga con `CVD_FICHEROS=0` en la unidad del vigilante.

El «un año, immutable» que muchas tiendas ponen en su `.htaccess` no se respeta para lo que va sin versión en la
dirección: con él, una copia vieja duraba un año.

**Ficheros precomprimidos.** Muchas tiendas arrastran `.br` y `.gz` generados hace años junto a sus CSS y JS, que ya no
coinciden con el original. Lo que pasa por el borde no los usa: cvd pide siempre el original sin comprimir y lo comprime
él. Pero si el servidor público sigue sirviendo los ficheros desde el disco con `gzip_static` o `brotli_static`
encendido, el navegador **sí** recibe la versión vieja: hay que apagarlo en ese dominio (ver «El último paso es tuyo»).
cvd no borra esos ficheros.

### Límite de páginas nuevas por IP

Pedir direcciones sin copia es lo que cuesta PHP. `--limite-fallos=20` deja a cada IP 20 páginas **sin copia** por
segundo (ráfaga del triple; para ficheros, ráfaga de treinta veces) y a partir de ahí contesta `429`. Lo que ya está
guardado no cuenta, ni las peticiones de la propia máquina (el calentador). Lo que no resuelve: quien pida por debajo
del límite sigue llenando la caché, las visitas que van directas a PrestaShop no pasan por él, y en IPv6 cuenta cada
dirección por separado. Con Cloudflare delante queda apagado solo: sin `realip` en el servidor público, todos los
visitantes tendrían la misma dirección.

### Buscadores, agentes de IA y dispositivos

De serie, todo robot va directo a PrestaShop. Dos cosas distintas se pueden hacer con ellos:

- **Buscadores con la copia** (`--buscadores=si`): Googlebot, bingbot, Applebot y DuckDuckBot (la lista se cambia con
  `--buscadores-lista`) reciben la misma copia que una persona. Al terminar, el instalador pide la portada, una
  categoría y una ficha como navegador y como cada buscador de la lista, quita testigos, horas e identificadores de
  analítica y compara. El buscador al que algo le sale distinto, al que se le contesta otra cosa que un 200 o con el que
  no se puede comparar porque las páginas cambian solas se queda fuera y se dice; los demás siguen.
  `--buscadores=forzar` no pregunta. Mira solo esas tres páginas: un módulo que pinte distinto en otra no lo
  ve. El buscador solo **lee** copias: si la página no la tiene, la pinta PrestaShop sin pasar por el optimizador y no
  se guarda. Fabricar una copia para él costaba más del doble que atenderlo directo, y un rastreo pide casi cada página
  una sola vez. Las copias nacen de las visitas de personas y del calentador.
- **Tope a los agentes de IA** (`--limite-ia`, puesto a 1 página por segundo con ráfaga de cinco): cada familia
  (`meta-external`, `meta-webindexer`, `GPTBot`...; lista en `--limite-ia-agentes`) comparte un tope entre todas sus
  direcciones IP y, pasado, recibe `429`. Cuenta las páginas, guardadas o no; los ficheros no. Fuera quedan
  `facebookexternalhit` (la vista previa al compartir un enlace) y los asistentes que consultan porque alguien les ha
  preguntado (`ChatGPT-User`, `Claude-User`). Se reconocen por el agente que declaran: quien mienta no entra en el tope.
  `--limite-ia=0` lo quita.

Las dos cosas solo valen si **a la regla de la web pública que manda las peticiones al borde** le llegan los robots. Esa
regla se escribe a mano: no excluyas por el agente a `bot`, `crawl`, `spider`, `gpt` o `claude`, que el borde ya decide a
quién da la copia, a quién manda a PrestaShop y a quién pone tope. `estado cvd` avisa si el buscador no recibe la copia
que sí recibe una persona.

El calentador no aprende de lo que piden los robots. Y si la tienda pinta lo mismo en ordenador, móvil y tableta
(el instalador lo compara y lo dice), `--un-dispositivo` guarda una sola copia para los tres: un tercio de las páginas
que fabricar. No se aplica solo.

### La clave interna

El control, los compresores y el origen que crea la instalación solo contestan a quien manda la cabecera `X-Cvd-Clave`
con una clave de 32 bytes al azar (sin ella, `403`). Sin esa puerta, cualquier usuario de la máquina podía apagar la
caché o pedir al origen haciéndose pasar por otra IP. La clave está en `/etc/optimizar/cvd-<nombre>.clave` y en
`/etc/nginx/conf.d/optimizar-clave-<nombre>.conf`, las dos solo de root (600), y se conserva al reinstalar. PHP no la
recibe.

- Para preguntar al control a mano (como root):
  `. /etc/optimizar/cvd-<nombre>.clave; printf 'header = "X-Cvd-Clave: %s"\n' "$CVD_SECRETO" | curl -s -K - http://127.0.0.1:8094/estado`
- La misma orden con `/resumen` en vez de `/estado` devuelve en JSON si la caché está activa y, si no, por qué; las
  tablas sin disparadores; las diez últimas invalidaciones y lo que queda de la ventana de respaldo.
  `optimizar.sh estado` lo enseña en la línea «resumen».
- **Si otra configuración del servidor apunta al puerto del origen, la instalación se para** y la nombra: dejaría de
  contestarle. Que pida al borde, o se instala con otro `--origen`.
- Lo que no cubre: el borde sigue creyendo la `X-Real-IP` que llega desde `127.0.0.1` (es lo que le manda el servidor
  público); un origen que ya existía (`--origen` con algo respondiendo) no se toca; y si el vigilante corre con el mismo
  usuario que el PHP de la tienda, ese PHP puede leer la clave del entorno del proceso.
- La salida de `nginx -T` incluye la clave: no la pegues en un informe ni en un tique.

### Las cabeceras de depuración

`X-Nginx-Cache`, `X-Cvd` y `X-Ps-Borde` dicen si una página sale de la copia, con qué versión de los datos y si ha ido
directa. Solo se envían a las peticiones de la propia máquina (`127.0.0.1` o `::1`) y a las que traen la clave interna
en `X-Cvd-Clave`; desde fuera no salen. Para verlas desde otro equipo, la clave tiene que llegar hasta el borde: mejor
preguntar en el servidor.

`curl -sI -H 'Host: tienda.com' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8093/ | grep -i '^x-'`

Todos los visitantes sin sesión reciben **la misma copia**, tengan o no cookies (las del aviso de consentimiento, las
de analítica o la de PrestaShop). PrestaShop deja su cookie a cualquiera que haga una petición con PHP, así que el
origen de las visitas directas lleva delante una **marca** (`/opt/optimizar/cvd/marca-<nombre>.php`, cargada con
`auto_prepend_file` solo en ese servidor interno, sin tocar ningún fichero de la tienda): al responder mira quién es y
le deja la cookie `cvd_p`. Con la huella de su cookie de PrestaShop, es anónimo y comparte copia; con `1`, va directo.
Si PHP ya carga otro fichero con `auto_prepend_file` (un cortafuegos de PHP), la marca no se pone y los visitantes con
cookie de PrestaShop van siempre directos.

Los grupos de precios se vigilan solos: quien ha entrado en su cuenta va siempre directo, tenga el grupo que tenga. Si un
módulo pone a visitantes **sin cuenta** en un grupo que no es «Visitante», esas páginas no se guardan en la caché, y si
era una página que se iba a guardar, el
caso sale en `optimizar.sh estado` (línea «grupos»), en `/resumen` (`grupo_ajeno`) y en el registro del vigilante. Queda
apuntado en `var/logs/cvd-grupo.log` de la tienda: fecha y número de grupo, nada del visitante. No envía avisos.

Con «detectar el país» (`PS_DETECT_COUNTRY`), quien tiene el navegador en el idioma de otro país activo va directo en sus
dos primeras páginas. La primera se la pinta PrestaShop con ese país. En la segunda su cookie ya lleva moneda, PrestaShop
deja de mirar el navegador y pinta con el país de la tienda: la marca acaba en `p` y desde la tercera usa la copia.
Con `--pais-navegador=compartido` también esas dos salen de la copia, con los precios del país de la tienda: quien navega
desde un país al que se le enseñan sin IVA deja de verlos así en la primera página (en las demás ya los veía con él).
Mientras no tenga cookie de la tienda, a PrestaShop no le llega el idioma de su navegador, y así elegir talla o añadir al
carrito le contesta con el mismo precio que la página. Las direcciones sin idioma de una tienda con varios sí lo reciben.
Si la web pública no manda al borde todas las peticiones, a las que van directas a PrestaShop hay que ponerles la misma
cabecera en su `server`: `proxy_set_header Accept-Language $cvd_NOMBRE_idioma_php;` (repitiendo las demás que use).

Va siempre directo: quien ha entrado en su cuenta, tiene algo en el carrito, ha elegido otra moneda, está en un grupo de precios que no es el de «Visitante» o tiene un aviso
pendiente; las peticiones AJAX y JSON, todo lo que no sea GET o HEAD, cualquier otro parámetro
(`id_product_attribute`...; las etiquetas de campaña, solo con `--campanas=directas` o si las lee el PHP de la tienda), el carrito, el pedido, la cuenta y la administración. También los robots y asistentes de IA (salvo los de
`--buscadores`),
quien pide JSON o markdown en vez de una página, quien trae una cookie de `--cookie-directa` y las direcciones de los
módulos (`/module/...`) y los ficheros `.php`, por donde llegan las validaciones y avisos de las formas de pago. Una
respuesta que pide no indexarse (`X-Robots-Tag: noindex`) no se guarda.

**Cookie nueva para la política de cookies:** `cvd_p`, propia y técnica (`HttpOnly`, `SameSite=Lax`, `Path=/`, 7 días).
Dice si el visitante puede recibir la copia compartida; no identifica a nadie ni sirve para medir ni para publicidad.

Quien llega desde una copia no tiene todavía la cookie de PrestaShop, y PrestaShop 1.7 no toca el carrito sin ella: su
primer «añadir al carrito» se perdería. La marca lo detecta (envío al carrito sin cookie y sin nada apuntado) y contesta
`307` a la misma dirección con `cvd_r=1`: el navegador repite el envío, ya con la cookie. Comprobación tras instalar:
con el navegador sin cookies, abrir una ficha que salga de la copia y añadirla al carrito.

### Plesk

La marca no va en el pool (Plesk lo rehace) ni en un `.user.ini` (una carpeta compartida por dos dominios rompería el
otro): va en las directivas de Apache del dominio (`/var/www/vhosts/system/<dominio>/conf/vhost_ssl.conf`) y se aplica
con `plesk sbin httpdmng --reconfigure-domain`. El calentador necesita leer `/var/log/nginx` (lo abre su servicio con
`setfacl`). En esa máquina no se instala ningún paquete de nginx con `apt`: desinstala `sw-nginx`.

### Tablas y claves que no renuevan la caché

`plantillas/excluidas-prestashop.txt` y `CVD_CONFIG_SIEMPRE` (en `piezas/cvd.sh`) llevan las tablas y claves que los
módulos reescriben solos. Cada una nueva que aparezca en una tienda se añade ahí y se actualizan las instalaciones.
`CVD_COLUMNAS_SIEMPRE` (también en `piezas/cvd.sh`) lista las columnas sueltas (`tabla.columna`, contadores de visitas
o clics) cuyo cambio no renueva la caché aunque el resto de la tabla sí.

### Invitados con carrito (`--carrito-compartido=auto`, puesto por defecto)

Se pone solo si hay marca de visitantes y nginx trae el módulo `sub`. Con `--carrito-compartido=no`, quien tiene
algo en el carrito va directo a PrestaShop. Puesto, el invitado **sin dirección dada**, en
la moneda de la tienda y sin precios hechos para su carrito sigue recibiendo la copia compartida. La copia es la de un
visitante sin carrito: el compresor le mete un guion (`/opt/optimizar/cvd/carrito-<nombre>.js`) que, solo con la cookie
`cvd_c=1`, pide a la tienda el carrito de ese visitante y repinta la cabecera. Quien ha entrado en su cuenta, ha dado
una dirección o está en el carrito o el pedido sigue yendo directo.

Con él puesto, además, la copia compartida sale con `Cache-Control: no-cache` en lugar del `no-store` de PrestaShop:
navegando se sigue preguntando siempre, pero al pulsar **«atrás»** el navegador devuelve la página al instante desde su
memoria (banco, 08/12/2026: de 140-460 ms y una petición a 20-50 ms y ninguna), tal como se dejó; el guion vuelve a
pedir el carrito en ese momento. Las páginas directas (sesión, carrito, pedido) conservan sus cabeceras.

Hay que saber que:

- el HTML llega con la cabecera del carrito vacía hasta que contesta esa petición;
- lo que la tienda pinta en el servidor según el carrito (barra de envío gratis, datos para analítica, módulos propios)
  sale en esas páginas como si estuviera vacío;
- cada página vista cuesta una petición a PHP para el carrito, además de salir de la copia;
- el guion va dentro de la página: una política de contenido (CSP) tiene que admitir guiones en línea.
- si el tema no tiene dónde pintar el carrito, el guion lo dice en la consola (`cvd: el tema no tiene dónde…`) y,
  una sola vez por pestaña, vuelve a pedir la página con `cvd_sin=1`, que va directa a la tienda. En las demás
  páginas de esa pestaña la cabecera seguirá sin carrito: con ese aviso, instala con `--carrito-compartido=no`.

**Cookie nueva:** `cvd_c`, propia y técnica (`SameSite=Lax`, `Path=/`, 7 días, la lee el navegador). Solo vale `1`.

### Instalarla

```sh
bash instalar/optimizar.sh plan cvd --plataforma=prestashop --raiz=/var/www/tienda
bash instalar/optimizar.sh instalar cvd --plataforma=prestashop --raiz=/var/www/tienda
```

| Opción | Por defecto | Qué es |
|---|---|---|
| `--plataforma=prestashop` | (obligatoria) | Hoy solo hay montaje para PrestaShop. |
| `--raiz=DIR` | (obligatoria) | Carpeta de la tienda (la que tiene `app/config/parameters.php`). |
| `--nombre=tienda` | `tienda` | Nombre de la instalación; una por tienda. Base de datos y usuario `cvd_<nombre>`. |
| `--origen=IP:PUERTO` | `127.0.0.1:8092` | Dónde responde la tienda sin caché. Si ya responde ahí, se usa sin tocarla; si no hay nadie, se crea ese servidor. |
| `--fastcgi=...` | el del pool | PHP-FPM del origen que se crea: `unix:/run/php/php8.3-fpm.sock` o `127.0.0.1:9000`. |
| `--admin=CARPETA` | se detecta | Carpeta de administración de PrestaShop (solo para el origen que se crea). |
| `--borde=IP:PUERTO` | `127.0.0.1:8093` | Lo que tiene que pedir el servidor público. |
| `--control=IP:PUERTO` | `127.0.0.1:8094` | Solo para el vigilante. Pide la clave interna. |
| `--host=DOMINIO` | el de `shop_url` | Dominio de la tienda. |
| `--tienda=ID` | vacío (una sola tienda) | Multitienda: el `id_shop` de la tienda que sirve este borde (con su dominio en `--host`). Las demás tiendas de la base de datos siguen yendo directas a PrestaShop. Sin esta opción, una base de datos con varias tiendas activas no se instala. Un cambio de datos en cualquiera de las tiendas renueva también esta caché (más renovaciones, nunca una página vieja). |
| `--cache-dir=DIR` | `/var/cache/nginx/cvd-<nombre>` | Carpeta de la caché, para ella sola. |
| `--cache-tamano=2g` | `2g` | Tamaño máximo en disco. |
| `--sin-uso=1d` | `1d` | Tiempo sin accesos antes de retirar una copia del disco. Admite segundos, minutos, horas o días hasta 3650 días. Con 0, la copia queda disponible para su retirada en la siguiente limpieza tras el último acceso. |
| `--agrupar=60` | `0` | Segundos mínimos entre dos versiones por cambios de datos. Para tiendas con sincronizaciones que escriben a cada momento: durante la ráfaga un dato puede verse hasta ese tiempo atrás; un cambio suelto sigue saliendo al momento. |
| `--tope=1h` | `1h` | Lo más que vive una copia aunque no cambie nada (ver abajo). |
| `--cuerpo=64m` | `64m` | Tamaño máximo de lo que se envía a la tienda (subidas). |
| `--respaldo=180` | `180` | Segundos tras un cambio de datos en los que una página sin copia nueva sale de la copia anterior en vez de esperar a PrestaShop (ver «El respaldo»). |
| `--limite-fallos=20` | `20` | Páginas sin copia por segundo que puede pedir una IP antes de recibir un 429; `0`, apagado (ver «Límite de páginas nuevas por IP»). |
| `--buscadores=no\|si\|forzar` | `no` | Buscadores con la copia compartida (ver «Buscadores, agentes de IA y dispositivos»); `--buscadores-lista` dice cuáles. |
| `--limite-ia=1` | `1` | Páginas por segundo para cada familia de agentes de IA, entre todas sus direcciones; `0`, sin tope. `--limite-ia-agentes` dice cuáles. |
| `--un-dispositivo` | no | Una sola copia para ordenador, móvil y tableta. |
| `--campanas=compartidas\|directas` | `compartidas` | Visitas con `gclid`, `fbclid` o `utm_`: salen de la copia, salvo que las lea algún PHP de la tienda (núcleo, override, cualquier tema o módulo activo); entonces, `directas`. Si solo se lee la etiqueta de una plataforma (`ttclid` de TikTok, `epik` de Pinterest…), van directas las visitas que la traen. Se mira al instalar: si después se activa un módulo que las lea, hay que volver a instalar. |
| `--ruta-extra='~^/regex$'` | | Otra dirección que se puede guardar; se puede repetir. |
| `--cookie-directa=a,b` | se detecta la de Panda | Quien trae una de estas cookies va directo a PrestaShop: para las que cambian lo que pinta PHP en la misma dirección. La de lista o cuadrícula de los temas Panda (`st_list_grid`) se añade sola cuando el tema la usa. |
| `--carrito-compartido=auto\|si\|no` | `auto` | El invitado con carrito sigue recibiendo la copia compartida (ver «Invitados con carrito»). |
| `--excluir=tabla1,tabla2` | | Tablas (sin el prefijo) que un módulo escribe con cada visita y no deben renovar la caché. |
| `--ignorar-columnas=tabla.columna,…` | | Columnas (tabla sin el prefijo) que suben con cada visita, como el contador de lecturas de un blog: cambiarlas no renueva la caché; dar de alta o borrar la fila, sí. No admite `configuration` ni `stock_available`. |
| `--config-ignorar='REGEXP'` | | Nombres de configuración que se reescriben solos (marcas de tiempo, candados, testigos). Cada nombre entero y anclado: `^(NOMBRE_A$\|PREFIJO_B_)`. No se admite una expresión que case con configuración que pinta páginas. |
| `--marca=origen\|pool\|no` | `origen` | Dónde va la marca de visitantes anónimos. `pool`: en el PHP-FPM que sirve la tienda, para un origen Apache. |
| `--geo=auto\|no` | `auto` | Con la geolocalización activada: caché para las IP del país por defecto, o ninguna mientras lo esté. |
| `--pais-navegador=directo\|compartido` | `directo` | Con «detectar el país», la visita cuyo navegador pide otro país activo, mientras PrestaShop no haya decidido el suyo (las dos primeras páginas). |
| `--sin-idioma=directo\|compartido` | `directo` | Con varios idiomas, las direcciones sin idioma (la raíz incluida). |
| `--cubos=auto\|si\|no` | `auto` | Cada venta renueva solo las fichas de su grupo (`auto`: si la dirección lleva el número de producto). |
| `--compresor=IP:PUERTO` | `127.0.0.1:8095` | Servidor interno que comprime CSS, JS y fuentes. |
| `--compresor-html=IP:PUERTO` | `127.0.0.1:8096` | Servidor interno que comprime las páginas. |
| `--origen-marca=IP:PUERTO` | `127.0.0.1:8099` | Si ya había origen: el que se crea al lado, igual, con la marca delante. |
| `--webp=IP:PUERTO` o `no` | `127.0.0.1:8097` | Conversor de fotos a WebP. Necesita Python 3 con Pillow. Limita a seis las lecturas completas en memoria. Si las seis están ocupadas y falta la longitud, admite una reserva en un fichero temporal privado de hasta 16 MiB. Si no puede validar la respuesta, devuelve 502 sin almacenarla. |
| `--webp-calidad=82` | `82` | Calidad de esas fotos, de 1 a 100. |
| `--optimizador=IP:PUERTO` o `no` | `127.0.0.1:8098` | Optimizador de páginas (estilos críticos y guiones pequeños dentro). Necesita Python 3.7. |
| `--optimizador-imagen=10240` | `10240` | Bytes como máximo de la foto principal que viaja dentro de la página; `0`, ninguna. |
| `--optimizador-procesos=auto` | `auto` | Procesos que arreglan páginas a la vez. Un proceso de Python usa un solo núcleo, y una página de 700 KB cuesta unos 4 s de CPU. `auto` pone la mitad de los núcleos (hasta 8) y nunca más de los que caben en un cuarto de la memoria libre a 200 MB cada uno; en un servidor de 2 núcleos, uno. Un número fija la cantidad. Corren con prioridad baja (nice 10) para que la tienda gane siempre la CPU. |
| `--optimizador-tras-pintado=si` o `no` | `si` | El JavaScript del pie, justo después del primer pintado, y lo de debajo de la primera pantalla sin maquetar hasta que se acerca; `no`, como antes. |
| `--precarga=prerender\|prefetch\|no` | `prerender` | `prerender` descarga la página al apuntar al enlace y la pinta por adelantado si el visitante se detiene en él (gasta más en el navegador); `prefetch` solo la descarga; `no` quita las dos. |
| `--calentador=5000` o `no` | `5000` | Páginas más pedidas que se mantienen guardadas. |
| `--calentador-conexiones=2` | `2` | Peticiones a la vez del calentador al volver a pedir las más visitadas (de 1 a 8). |
| `--calentador-maximo=auto` | `auto` | Peticiones a la vez mientras sobran procesador y memoria (de 1 a 32). `auto`: la mitad de los núcleos, 8 como mucho y nunca menos que las conexiones. |
| `--instalar-paquetes` | | Instala con apt lo que falte: el módulo brotli de Nginx (si Nginx es el de la distribución), `python3` y `python3-pil`. `quitar` no los quita. |

Lo que pide al servidor: Nginx con **njs 0.8 o posterior** cargado (`libnginx-mod-http-js` en Debian y Ubuntu,
`nginx-module-njs` del repositorio de nginx.org), los módulos `realip` y `gunzip`, y que `nginx.conf` incluya
`/etc/nginx/conf.d/*.conf`; MariaDB (no MySQL: el vigilante lee el diccionario de InnoDB de MariaDB); PHP de línea de
órdenes con `pdo_mysql`; systemd 235 o posterior. Y de la tienda: una sola tienda activa, en la raíz del dominio, con
URL amigables. `comprobar` dice qué falta y cómo ponerlo.

- **Tienda en mantenimiento**: `127.0.0.1` tiene que estar en las direcciones permitidas; se instala con la caché apagada
  y se enciende sola al abrirla.
- **Reinstalar encima** apaga la caché mientras se cambia; la vuelve a encender el vigilante nuevo cuando lo ha
  comprobado todo. Si al instalar hay un motivo para no guardar páginas, queda instalada y apagada, y lo dice.
- **Varios PHP-FPM** en la máquina: se indica el de la tienda con `--php` y, con `--marca=pool`, su fichero con
  `--php-pool` (de una sola sección).
- **Rutas propias** (`PS_ROUTE_*`): se leen de la tienda y se guardan las que PrestaShop confirma como páginas públicas;
  hace falta la marca donde pide la caché (con un origen Apache, `--marca=pool`). Si después se crea una carpeta nueva en
  la raíz de la tienda, hay que reinstalar para que no se confunda con una categoría.

### El último paso es tuyo: el servidor público

La instalación **no toca el servidor público**. Al acabar enseña qué cambiar en él: lo que manda las páginas a PHP (o
al origen) pasa a mandarlas al borde.

```nginx
location / {
    proxy_pass http://127.0.0.1:8093;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_read_timeout 300s;
    proxy_buffer_size 64k;
    proxy_buffers 16 32k;
    proxy_busy_buffers_size 128k;
    proxy_temp_file_write_size 128k;
}
```

Ese bloque sustituye también a los que servían imágenes, CSS y JS desde el disco: todo pasa por el borde, que es quien
los comprime, los convierte a WebP y les pone la caché del navegador. Si se dejan saliendo del disco, la tienda funciona
igual, pero sin esas tres cosas, y en ese caso hay que poner en el dominio `gzip_static off;` (y `brotli_static off;`
si ese módulo está): con ellos encendidos Nginx entrega el `.gz` que encuentre junto al fichero aunque sea de hace un
año. Con `open_file_cache`, además, `open_file_cache_valid 1s;` evita que siga dando el fichero anterior tras un
cambio. `X-Forwarded-Proto` es imprescindible: sin él, una tienda con HTTPS contesta a todo con
una redirección. Los dos búferes también: sin ellos, entrar en una cuenta puede dar un 502 (`upstream sent too big
header` en el registro de errores), porque PrestaShop manda cabeceras grandes. `X-Real-IP $remote_addr` también: el
borde cree la `X-Real-IP` que le llega desde `127.0.0.1`, y sin esa línea pasaría la que haya escrito el visitante.

En ese mismo `server`, dos líneas más si no las tiene ya:

```nginx
http2 on;
keepalive_timeout 300s;
```

`http2 on;` es de Nginx 1.25.1 en adelante (`nginx -v` lo dice). Con uno anterior, como el 1.22 de Debian 12 o el 1.24 de
Ubuntu 24.04, `nginx -t` la rechaza: en su lugar se añade `http2` a los `listen` que ya hay, `listen 443 ssl http2;` y
`listen [::]:443 ssl http2;`.

La primera, para que la foto y los estilos vayan por la conexión que ya está abierta; con HTTP/1.1 el navegador abre
otras, y cada una cuesta tres viajes de red. La segunda, para la página siguiente: si la conexión se cierra a los 30
segundos, quien lee una ficha y pulsa otra tiene que abrirla de nuevo. Medido el 22/12/2026 desde España contra tiendas en
Alemania, primer byte de la página que se pulsa tras 40 segundos de lectura: 226 ms con la conexión cerrada y 45-49 ms con
ella abierta. Las conexiones paradas casi no gastan, y si Nginx se queda sin sitio cierra primero las más antiguas.

Un panel rehace el `server` cuando se actualiza: el cambio va en el fichero que el panel conserva. En HestiaCP,
`/home/USUARIO/conf/web/DOMINIO/nginx.ssl.conf_cvd`; en Plesk, las directivas adicionales de Nginx del dominio.

Dos avisos sobre `http2 on;`. En Plesk, si más tarde se activa HTTP/2 para todo el servidor, hay que quitar antes esa
línea: Nginx no admite la directiva dos veces en el mismo `server` y Plesk dejaría de aplicar cambios. Y si el Apache de la
tienda tiene `mod_http2`, hay que añadir `proxy_hide_header Upgrade;`: contesta con una cabecera `Upgrade: h2,h2c` que Safari
no admite dentro de HTTP/2, y la página no se abre.

Para comprobarlo, en el servidor y dos veces seguidas: `curl -sI -H 'Host: tienda.com' -H 'X-Forwarded-Proto: https'
http://127.0.0.1:8093/ | grep -i x-nginx-cache`; la segunda, `HIT` (desde fuera esa cabecera no se ve). Y en un
navegador sin cookies: añadir al carrito desde una ficha que salga de la copia, entrar en una cuenta, cambiar entre lista
y cuadrícula, y hacer un pedido completo con cada forma de pago (en su modo de pruebas), comprobando que la validación
llega y el pedido se crea.

### Permisos de MariaDB

El usuario `cvd_<nombre>` solo puede leer (`SHOW GRANTS FOR 'cvd_<nombre>'@'localhost'`):

| Permiso | Para qué |
|---|---|
| `SELECT` en su base de datos `cvd_<nombre>` | La versión de los datos, las listas y las cuatro vistas `ver_*` |
| `SELECT` en `configuration` | Mantenimiento, geolocalización y zona horaria |
| `SELECT` en `specific_price` | Saber a qué hora empieza o acaba un precio especial |
| `SELECT` en `country`, `lang`, `lang_shop`, `shop` | La condición de apagado (países e idiomas activos) |

La lista de tablas de la tienda, sus disparadores y el diccionario de InnoDB (que dice si una tabla se ha rehecho) los
lee por las vistas `ver_*`, que se ejecutan con los permisos de quien instaló y solo enseñan lo de esa base de datos:
nombres, no datos. No tiene `TRIGGER` (con él podría crear o borrar disparadores en la tienda) ni `PROCESS` (con él
vería las consultas de todo el servidor). Las instalaciones hechas antes de este cambio los tienen hasta que se repite
`optimizar.sh instalar cvd`, que se los quita; a ese usuario se le retira cualquier permiso añadido a mano.

Su clave se genera al azar y solo está en `/etc/optimizar/cvd-<nombre>.env` (permisos 600); no se imprime nunca.

Los disparadores no se ejecutan como `root`: su `DEFINER` es una segunda cuenta, `cvd_<nombre>.def`@`localhost`,
**bloqueada** (`ACCOUNT LOCK`, no puede iniciar sesión) y cuya clave al azar no se guarda en ningún sitio. Solo tiene
lo que necesitan los cuerpos de los disparadores:

| Permiso | Para qué |
|---|---|
| `SELECT`, `TRIGGER` en la base de datos de la tienda | Leer `configuration`, `product_shop`, `product_attribute_shop` y `pack` en el disparador del stock |
| `SELECT`, `UPDATE` en su base de datos `cvd_<nombre>` | Subir el contador de la versión y de los cubos |

Así, quien controle la base de datos de la tienda (un módulo, el usuario de la tienda) no puede aprovechar un
disparador para ejecutar nada con permisos de administrador de MariaDB. Las tablas de la tienda nunca se leen con
`root`: al reparar, con la cuenta del vigilante; al comprobar e instalar, con el usuario de la base de datos que figura
en `app/config/parameters.php` (como el usuario del sistema dueño de ese fichero). Y la instalación se niega si una
tabla que lee cvd es una vista.

### Cookies que pone cvd (para la política de cookies de la tienda)

Las tres son propias, técnicas y no identifican a nadie; no llevan datos personales ni del carrito.

| Cookie | Para qué | Duración |
| --- | --- | --- |
| `cvd_p` | Saber si a ese visitante se le puede servir la página guardada o hay que pintársela | 7 días desde la última página que pinta PrestaShop |
| `cvd_c` | Que la página guardada pida el carrito de ese visitante y pinte su número de artículos (solo con carrito) | 7 días |
| `cvd_a` | Que quien usa el back-office vea siempre la página nueva | 7 días desde el último uso del back-office |

Las páginas que salen de la caché no renuevan `cvd_p`: pasados 7 días, la siguiente página de quien conserve la cookie
de PrestaShop la pinta PrestaShop y la vuelve a poner.

### Disparadores y copias de la base de datos (error 1449)

Los disparadores se crean con `DEFINER` = `cvd_<nombre>.def`@`localhost`. Si la base de datos de la tienda se copia
con ellos (`mysqldump` los incluye por defecto) a un servidor o a un clon donde esa cuenta no existe, **cada alta,
cambio o baja de la tienda falla** con el error 1449 («The user specified as a definer does not exist»). Por eso:

- Para copiar la base de datos a otro servidor o a un clon: `mysqldump --skip-triggers`, o `optimizar.sh quitar cvd`
  antes.
- Si ya ha pasado, en el servidor de destino: borrar los disparadores `cvd_*` de la tienda
  (`SELECT TRIGGER_NAME FROM information_schema.TRIGGERS WHERE TRIGGER_NAME LIKE 'cvd\_%'`), o instalar cvd en ese
  servidor, que crea la cuenta.

Si la base de datos `cvd_<nombre>` no existe (una copia sin ella), los disparadores no fallan: no hacen nada.

### Cuando un panel rehace PHP-FPM: la revisión cada 5 minutos

Con `--marca=pool` la marca de visitantes es una línea en el pool de PHP-FPM de la tienda, y un panel de alojamiento
reescribe ese fichero entero cuando quiere: al actualizarse, al reconstruir el dominio o al cambiar la versión de PHP. Sin
la marca **la portada sigue saliendo de la copia**, así que a primera vista todo va bien, pero las páginas con dirección
propia no se guardan nunca (cada visita espera a PrestaShop y el calentador las pide sin parar) y los visitantes con cookie
de PrestaShop van siempre directos. Pasó el 18/12/2026 en cuatro tiendas al actualizarse HestiaCP: las fichas servidas de
la copia bajaron del 90 % a cero.

`cvd-revisar-<nombre>.timer` lanza cada 5 minutos, como root, `optimizar.sh revisar cvd --nombre=<nombre>`:

1. Pide la portada al origen como el borde cuando va a guardar una copia. Si la marca contesta, no hace nada más.
2. Si la tienda contesta 200 dos veces y la marca no, la vuelve a poner en su pool (o en el de la versión de PHP a la que el
   panel haya pasado la tienda), recarga PHP-FPM solo si acepta la configuración y mira otra vez. Si la tienda no queda
   contestando 200 con la marca cargada, la quita y lo deja como estaba.
3. No insiste: tras un intento fallido espera 6 horas, porque cada recarga puede cortar peticiones en curso. No tapa el
   `auto_prepend_file` de otro programa, y con la tienda caída o en mantenimiento no toca nada.
4. Avisa si en la última hora ha habido más de 100 visitas a páginas que no son la portada y menos del 5 % ha salido de la
   copia, sea cual sea la causa.

Lo que hace queda en `journalctl -u cvd-revisar-<nombre>`; si algo necesita que lo mire una persona, la unidad queda en
fallo (`systemctl --failed`). `optimizar.sh estado` dice si PHP carga la marca y cuántas páginas de la última hora han
salido de la copia, la portada por un lado y el resto por otro.

### Módulos nuevos y tablas nuevas

Un módulo que crea tablas o columnas al instalarse las deja sin disparadores. El vigilante lo detecta en un segundo y
**apaga la caché** (la tienda sigue bien, solo que sin caché: nunca se sirve una página que pueda estar rancia). **Se
arregla sola, sin hacer nada**:

1. El vigilante no puede crear disparadores (su usuario de MariaDB solo lee), así que deja un aviso en
   `/run/cvd-vigilante-<nombre>/reparar`.
2. `cvd-disparadores-<nombre>.path` (systemd) ve el aviso y lanza, como root, `cvd-disparadores-<nombre>.service`.
3. Ese servicio ejecuta `optimizar.sh reparar cvd --nombre=<nombre>` desde la copia de root del instalador
   (`/opt/optimizar/instalar`, que no puede escribir nadie más). Antes de tocar nada pregunta al vigilante, con su
   mismo usuario y su mismo entorno, qué falta; **solo si de verdad falta algo** pone los disparadores que falten, sin
   tocar el resto, y vuelve a preguntar (hasta tres veces).
4. En cuanto el vigilante ve todas las tablas vigiladas, **vuelve a encender la caché él solo**.

Tarda unos segundos. Si una tabla nueva aparece mientras se repara, el vigilante deja otro aviso y se repite; si la
reparación no lo consigue, la caché se queda apagada (la tienda sigue bien) y el vigilante lo vuelve a pedir cada 5
minutos. Lo que ha pasado se ve en `journalctl -u cvd-vigilante-<nombre> -u cvd-disparadores-<nombre>`, y a mano se
puede lanzar igual: `bash instalar/optimizar.sh reparar cvd --nombre=<nombre>`. `optimizar.sh estado` enseña si el
vigilante tiene la caché encendida y si la reparación automática está activa.

El aviso del vigilante en `journalctl` nombra cada tabla y dice a qué se parece por su nombre: de registro o visitas
(candidata a `--excluir`, para que no renueve la caché con cada visita) o de contenido (debe llevar disparadores). Es
orientativo y no excluye nada solo: antes de excluir una tabla, comprobar que la tienda no la pinta.

**Seguridad de la reparación.** El vigilante corre como el usuario de la tienda (el dueño de `var/cache`), así que
cualquier PHP de la web puede escribir el aviso. Por eso:

- El aviso es solo una señal: root lo borra sin leerlo.
- Root solo borra disparadores de nombre `cvd_` con letras, cifras y `_`. Un disparador que la tienda llame de otra
  forma se queda donde está y no llega a ninguna orden.
- Las repeticiones tienen freno: las 3 primeras de cada 10 minutos van al momento y después, una cada 2 minutos (quedan
  anotadas en `/var/lib/optimizar/cvd-<nombre>.reparaciones`). Quien abuse del aviso solo retrasa la reparación. A mano
  (`optimizar.sh reparar cvd`) no se espera.

Si `--mariadb-defaults` apunta a un fichero cuya ruta lleva `%`, `$`, `"` o `\`, la reparación automática no se
instala (systemd interpretaría esos caracteres): se avisa al instalar y hay que reparar a mano o mover el fichero.

Las tablas que no cambian lo que se ve (estadísticas, conexiones, registros, carritos) están en
`plantillas/excluidas-prestashop.txt`: las escrituras en ellas mantienen la caché vigente.

Esa lista y la de claves de configuración crecen con cada versión del instalador, porque los módulos estrenan tablas de
registro. Para ponerlas al día en una tienda ya instalada basta con sustituir `/opt/optimizar/instalar` por la versión
nueva y lanzar `bash /opt/optimizar/instalar/optimizar.sh reparar cvd --nombre=<nombre>`: entran las tablas nuevas, se
cambian solo los disparadores que llevan dentro una lista distinta y la caché sigue como estaba. No hace falta repetir
la instalación. Si una tabla sale de la lista, sí se rehacen todos los disparadores y se vacía la caché.

Al instalar o actualizar los disparadores, el instalador añade el contador de precios a las mismas 16 filas de versiones.
El vigilante revisa el calendario de precios especiales cada 30 segundos y cuando cambia ese contador. En instalaciones
anteriores o durante una reparación incompleta mantiene la comprobación por cada cambio general. Para activar el ahorro
hay que actualizar también los disparadores y reiniciar el vigilante tras la actualización.

### El tope

Una copia se renueva en cuanto **cambia un dato que la pinta** y, aunque no cambie nada, cuando cumple `--tope`
(1 hora por defecto). El plazo está para lo que algún módulo mete en la página y caduca solo: un testigo de formulario
con fecha, una cuenta atrás, un bloque de productos al azar. Si en la tienda no hay nada de eso, un tope largo
(`--tope=30d`) acierta más en las páginas poco visitadas. El tope tiene que ser menor que lo que dure el valor con
caducidad más corto de la tienda.

Lo que cambia sin escribir en la base de datos también se cubre: el vigilante da una versión nueva cuando empieza o
acaba un precio especial (y un minuto después, porque PrestaShop redondea al minuto) y a medianoche de la tienda (la
lista de más vendidos, las novedades). Vaciar la caché de PrestaShop (borrar `var/cache/prod`) cambia la versión al
momento. Lo único que no se ve es un fichero de plantilla editado a mano: después, vacía la caché de PrestaShop.

Un pedido que solo resta unidades, sin agotar el producto ni cruzar el umbral de «últimas unidades», renueva solo las
fichas de ese producto (las de su grupo, uno de 16.384); el resto de la tienda sigue saliendo de la copia.

### Plesk y cPanel

Si la tienda cuelga de la carpeta de webs de **Plesk** (`/var/www/vhosts/DOMINIO/`) o **cPanel** (`/home/USUARIO/`) y el
panel está instalado, el instalador lo detecta (`--panel=no` lo ignora) y deja de usar el PHP-FPM de la distribución:

- Busca el pool cuyo `user =` es el dueño de la tienda en las carpetas del panel (`/opt/plesk/php/X.Y/etc/php-fpm.d/`,
  `/opt/cpanel/ea-phpXY/root/etc/php-fpm.d/`) y de él saca la versión, el servicio (`plesk-phpXY-fpm`,
  `ea-phpXY-php-fpm`), el binario, el `php.ini` y el `php.d`. Si hay dos pools del mismo usuario o ninguno, se para y
  pide `--php-pool=FICHERO` y `--php=X.Y`; `--php-servicio`, `--php-fpm-bin`, `--php-cli`, `--php-ini` y `--php-confd`
  mandan sobre lo que encuentre.
- **El panel rehace los pools**, así que no se toca ninguno: `--marca=pool` se rechaza y la marca va por
  `--marca=origen` (en un Plesk con Apache como origen, por las directivas del dominio: ver «Plesk»).
- Si el pool tiene `open_basedir` y no deja leer `/opt/optimizar/cvd`, la marca se guarda en
  `RAÍZ/../.optimizar-cvd/` (la carpeta de la web) y `quitar` la borra. Si tampoco ahí, se pide añadir la carpeta al
  `open_basedir` o usar `--marca=no`.
- Con el borde por el socket de PHP-FPM, se comprueba que Nginx puede escribirlo.
- El `server` público lo genera el panel: el último mensaje de la instalación dice dónde poner el cambio (en Plesk,
  «Directivas nginx adicionales» del dominio; en cPanel con ea-nginx, un fichero en
  `/etc/nginx/conf.d/users/USUARIO/DOMINIO/`; con cPanel solo con Apache el borde no se puede poner delante sin cambiar
  el proxy del dominio).

**Qué está medido y qué no:** se probó en un servidor de pruebas con las rutas, los nombres, los usuarios y los pools de
Plesk y cPanel reproducidos (carpetas, servicios, `open_basedir`, un Apache de origen detrás de Nginx), no en un Plesk ni
un cPanel con licencia. Cómo reacciona un panel real (regenerar un pool, sus plantillas de Nginx) no está comprobado:
pruébese primero en un dominio de pruebas.

### El respaldo

Quien usa el back-office lleva la cookie `cvd_a` (la pone la marca de visitantes) y **nunca** recibe la copia anterior: si
no hay copia de la versión nueva, su página se genera en el momento. Con `--marca=no` no hay marca y la cookie no se pone.

Cuando el catálogo se sincroniza (un ERP, un proveedor) cada lote cambia la versión de los datos y **todas** las copias
dejan de valer a la vez. Las páginas que el calentador aún no ha vuelto a pedir tardan entonces 2-4 s en salir (las
guardadas, menos de 1 ms). `--respaldo=SEGUNDOS` da una ventana desde el primer cambio de una racha: durante ella, una
página sin copia nueva sale de la **copia de la versión anterior** (cabecera `X-Cvd-Respaldo: 1`) y no espera a
PrestaShop. La copia vieja no se guarda con la clave nueva: en cuanto el calentador o un visitante sin copia vieja pida la
página, se renueva como siempre. Pasada la ventana, o sin latido del vigilante, todo vuelve a ser estricto.

- **Encendido por defecto con 180 s para cambios ordinarios.** Los cambios comerciales detectados en el catálogo, el
  stock que cambia disponibilidad y los límites horarios de precios especiales publican al momento y cierran el respaldo.
- Las fichas con cambios de **stock** que conservan disponibilidad llevan la versión de su grupo en la clave. Los textos
  de producto, categoría, fabricante, proveedor y CMS usan el contador del idioma si se edita la misma traducción y su
  enlace se conserva. Las rutas sin prefijo incluyen los contadores de todos los idiomas. Altas, borrados y cambios de
  enlace siguen invalidando la versión general.
- Las páginas de una misma versión comparten la generación durante hasta tres segundos. Una petición que supera esa
  espera puede continuar hacia el origen.
- Las peticiones del calentador se saltan el respaldo: siempre piden la versión nueva.
- Una racha más larga que la ventana pierde el beneficio pasados esos segundos; no se renueva sola en segundo plano.
- Se cambia volviendo a instalar con la opción (`--respaldo=180`) y se quita con `--respaldo=0`.

### El calentador

La primera visita a una página que no está guardada la pinta PrestaShop. Para que eso casi no le pase a nadie:

- **Aprende** del registro del borde (`/var/log/nginx/optimizar-cvd-<nombre>.log`, solo la dirección y si salió de la
  copia) qué páginas se piden, y mantiene guardadas las `--calentador` más pedidas: cuando cambia la versión, las
  vuelve a pedir enseguida, de más a menos visitada.
- **Recorre el catálogo entero** mientras sobran recursos, con la lista de `cvd-urls-<nombre>` (portadas, categorías,
  marcas, CMS y fichas por ventas, rehecha cada noche hacia las 4:20). Cada 2 segundos mira el procesador, la carga y la
  memoria libre: con el procesador por debajo del 55 %, la carga por debajo de 0,7 por núcleo y al menos un 15 % de
  memoria disponible sube una petición a la vez, hasta `--calentador-maximo`; con el procesador por encima del 75 %, la
  carga por encima de los núcleos o menos de un 10 % de memoria baja a la mitad, hasta pararse. Con una sola petición a
  la vez descansa entre página y página. Hace una pasada por versión (o cuando cambia la lista) y después vuelve a
  pedir cada copia en cuanto caduca (`--tope`), también las más visitadas. Con un tope corto y un catálogo grande el
  recorrido es casi continuo.
- Tras un pedido, vuelve a pedir solo las fichas del grupo que se ha renovado.
- Si el borde se apaga unos segundos porque el vigilante no ha podido latir y vuelve con la misma versión, sigue por donde
  iba: las copias siguen valiendo. Las páginas que pidió con el borde apagado no quedaron guardadas, así que las repite.
- No aprende de los robots: una dirección que solo recorre un buscador no se vuelve a fabricar.

Va con `nice` y prioridad de disco más baja, y para en cuanto la carga sube. `optimizar.sh estado` enseña qué tiene
guardado y por dónde va.

### Lo que se pierde

- Las visitas servidas desde la copia no llegan a PHP: **no cuentan en las estadísticas de PrestaShop** (`connections`,
  `guest`, módulos de estadísticas) ni en las búsquedas guardadas. Lo que se mide por JavaScript (Google Analytics,
  etiquetas) sí, porque va en la página.
- Los módulos de seguridad, cortafuegos o estadísticas que registran cada visita desde PHP no ven las que salen de la
  copia.
- Con la geolocalización de PrestaShop activada solo comparten copia las IP del país por defecto; las demás van directas.
  Con una base de IP antigua, parte de los clientes del propio país cuentan como de fuera: conviene ponerla al día (la lista
  se rehace sola) o apagar la geolocalización si no se vende fuera. Al apagarla hay que repetir `instalar cvd` con las
  mismas opciones: hasta entonces las visitas de fuera siguen yendo directas.
  Un módulo de terceros que cambie la página según la IP o el país sin cookie vería la copia de otro: con uno así no se
  instala cvd.
- Una ruta propia que no se puede convertir (`comprobar` la nombra) va directa, o se añade con `--ruta-extra`.

### Si no guarda nada

`curl -sI -H 'X-Forwarded-Proto: https' http://127.0.0.1:8093/` (con el borde por defecto):

- `X-Ps-Borde: directa` → esa petición no se puede guardar: un parámetro que no está en la lista, la dirección no
  coincide con ninguna ruta, o lleva la cookie de PrestaShop sin `cvd_p` (o con `cvd_p=1`). Si a un visitante anónimo
  no le llega `cvd_p`, la marca no está puesta: `optimizar.sh comprobar` dice si PHP ya cargaba otro
  `auto_prepend_file`, y el registro de errores de PHP-FPM, si la marca ha fallado (`cvd marca: ...`).
- `X-Nginx-Cache: MISS` siempre → la tienda responde con algo que no es 200 (una redirección por falta de
  `X-Forwarded-Proto` o por otro dominio: `--host`).
- Sin `X-Cvd` → el vigilante no da versión: `journalctl -u cvd-vigilante-<nombre>` y
  el `/estado` del control (con la clave: ver «La clave interna»).

### Quitarla

Primero se devuelve el servidor público a como estaba; después:

```sh
bash instalar/optimizar.sh quitar cvd --nombre=tienda
```

En cPanel, Nginx puede quedarse escuchando en los puertos retirados hasta que se reinicie. `quitar` lo avisa y solo
reinicia Nginx si se le añade `--reiniciar-nginx` (un corte breve para todas las webs del servidor).
Se comprueban los puertos y su titularidad antes del reinicio. Si falta el inventario previo se cancela el reinicio.
Después se comparan las direcciones de escucha. La respuesta HTTP de cada tienda se comprueba por separado.

Si el servidor público sigue apuntando al borde, `quitar` se niega (la tienda daría error 502); `--forzar` lo hace de
todas formas. Quita la reparación automática, el calentador, el conversor WebP, el optimizador, el vigilante y el borde, recarga PHP-FPM antes de borrar la
marca, y después los disparadores y solo entonces la base de datos y el usuario: si un disparador no se deja quitar
(una tabla bloqueada), se para ahí y la tienda sigue funcionando. Los paquetes que puso `--instalar-paquetes` se
quedan.

## h3: HTTP/3

La Nginx de las distribuciones (1.24 en Ubuntu 24.04, 1.22 en Debian 12) no trae HTTP/3, y cambiarla por otra es
cambiar lo que sostiene todas las webs del servidor. Esta pieza no la toca: compila aparte la última versión estable de
nginx.org (con su firma comprobada) y la deja escuchando **solo en el UDP 443**. Cada petición que llega por QUIC la
pasa por TLS, dentro de la máquina, a la Nginx del sistema, que la atiende igual que una que llega por TCP: sus
cabeceras, redirecciones, límites, la cvd y sus registros valen igual.

```
navegador ─UDP 443 (QUIC)─▶ Nginx de HTTP/3 ─TLS por 127.0.0.1:443─▶ Nginx del sistema ─▶ lo de siempre
navegador ─TCP 443 (HTTP/2)──────────────────────────────────────▶ Nginx del sistema ─▶ lo de siempre
```

**Qué gana.** Con TCP, el navegador gasta una ida y vuelta en abrir la conexión y otra en el cifrado antes de pedir la
página; QUIC las junta en una. Además, la de HTTP/3 empieza con una ventana de 48 paquetes, como la pieza `red`. Medido
en el banco de pruebas (Chrome, 41 ms de ida y vuelta, primera visita, LCP en mediana de pasadas
intercaladas):

| Página | HTTP/2 por TCP | HTTP/3, ventana de serie (10) | HTTP/3, ventana de 48 |
|---|---|---|---|
| Ficha de producto | 314 ms | 270-300 ms según la pasada | 286 ms |
| Portada | 336 ms | 360 ms | 318 ms |

La portada, que pesa más, empeoraba con la ventana de serie: por eso la pieza parchea la ventana inicial de QUIC al
compilar. Las visitas siguientes reutilizan la conexión y ganan menos.

| Opción | Qué hace |
|---|---|
| `--acepto-h3` | Obligatoria: acepta que esa Nginx no recibe las actualizaciones de la distribución (abajo). |
| `--h3-dominio=a.es,www.a.es` | Los dominios, separados por comas. Cada uno tiene que estar en un `server` de la Nginx del sistema con `listen 443 ssl`; los que comparten `server` van juntos. |
| `--h3-vhost=FICHERO` | Si un dominio está en más de un `server` con el 443, en cuál. |
| `--h3-ventana=48` | Ventana inicial de QUIC, entre 10 y 100 paquetes; con 10 no se parchea nada. Más de 64 no está medido. |
| `--instalar-paquetes` | Instala con `apt` lo que falte para compilar (de entre `build-essential`, `perl`, `curl`, `gnupg`, `tar`, `libpcre2-dev` y `libssl-dev`). En RHEL y derivadas, `comprobar` dice qué instalar con `dnf`. |

```sh
bash instalar/optimizar.sh comprobar h3 --h3-dominio=tienda.es,www.tienda.es
bash instalar/optimizar.sh plan h3 --h3-dominio=tienda.es,www.tienda.es
bash instalar/optimizar.sh instalar h3 --acepto-h3 --h3-dominio=tienda.es,www.tienda.es
```

### Qué escribe en el server de cada dominio

Tres líneas justo tras la llave del `server`, marcadas para poder quitarlas:

```nginx
    add_header Alt-Svc 'h3=":443"; ma=86400' always; # optimizar.sh h3
    set_real_ip_from 127.0.0.1; # optimizar.sh h3
    real_ip_header X-Real-IP; # optimizar.sh h3
```

- **`Alt-Svc`** le dice al navegador que hay HTTP/3; la primera visita va por TCP y las siguientes, durante un día,
  por QUIC. Nginx **no hereda** un `add_header` en una `location` que tenga los suyos: lo que sirvan esas `location` no
  lo anuncia. `comprobar` dice cuáles son.
- **Las dos de `real_ip`**: a la Nginx del sistema, todas las visitas por QUIC le llegan desde la dirección local; con
  estas dos líneas toma la del visitante de la cabecera `X-Real-IP` que pone la de HTTP/3, y **solo** cuando la petición
  viene de esa dirección local, así que nadie de fuera la puede falsificar. Sin ellas, los registros, los límites por IP,
  el país del visitante y los bloqueos verían a todos con la misma IP.
- **Si el server ya usa `real_ip`** (un CDN, un balanceador o un proxy delante), `comprobar` se para: añadir otro
  `real_ip_header` cambiaría de quién se cree la IP del visitante. Con un CDN delante, el HTTP/3 lo da el CDN y esta
  pieza sobra. Si el `real_ip` es por otra cosa, se ajusta a mano para que crea también a la dirección local y se
  vuelve a lanzar `comprobar`.
- El dominio no puede estar detrás de `proxy_protocol` (lo da el balanceador), ni escuchar ya con `quic`, ni tener su
  propio `Alt-Svc`, ni estar escrito en una sola línea: `comprobar` lo dice.

Antes de escribir, la instalación arranca la Nginx de HTTP/3, pide la portada de cada dominio a través de ella (por un
enchufe de pruebas, sin anunciar nada) y compara el código de respuesta con el que da la del sistema directamente; si
no coinciden, se para sin tocar el `server`. Después de escribir, comprueba que la portada sale con `Alt-Svc`; si no,
quita las líneas.

### Lo que hay que hacer fuera del servidor

- **Cortafuegos**: el UDP 443 tiene que entrar. En el servidor, `ufw allow 443/udp` o `firewall-cmd --permanent
  --add-port=443/udp && firewall-cmd --reload` (`comprobar` lo avisa). En el del proveedor (Hetzner, OVH, AWS...),
  desde su panel: el servidor no lo ve.
- **Comprobarlo desde otra máquina** (desde el propio servidor, el UDP no pasa por el cortafuegos del proveedor):

  ```sh
  pip install aioquic
  python -I instalar/comprobar_h3.py https://tienda.es/ 3
  ```

  Enseña el `Alt-Svc` que ve un navegador, pide la página por QUIC y compara el estado. Sale con 1 si algo falla.
- **DNS, opcional**: un registro `tienda.es. 3600 IN HTTPS 1 . alpn="h3,h2"` en cada dominio. El navegador que consulta
  ese registro va por QUIC desde la primera visita; el que no, desde la segunda, por el `Alt-Svc`. Se añade en el panel
  del proveedor del DNS.

### Certificados, paneles y puesta al día

- La de HTTP/3 lee los mismos ficheros de certificado que el `server` del dominio. Si hay certbot, deja un aviso en
  `renewal-hooks/deploy/` que la recarga al renovar; con otro sistema (acme.sh, un panel), la recarga el temporizador
  de cada lunes, o a mano: `systemctl reload optimizar-h3`.
- **Paneles** (Hestia, Plesk...): si el `server` lo genera un panel, al rehacerlo se pierden las tres líneas y el
  dominio deja de anunciar HTTP/3 (sin romper nada). `optimizar.sh estado` lo dice; se vuelven a poner con
  `optimizar.sh instalar h3 ...`.
- **Puesta al día**: `optimizar-h3-actualizar.timer`, cada lunes a las 04:20, baja la última estable de nginx.org,
  comprueba la firma, la compila con el mismo parche, la prueba y la pone; si no arranca, vuelve la anterior. Lo que
  hizo queda en `/var/log/optimizar-h3/compilar.log`, y `estado` enseña la última línea.
- Con el OpenSSL de la distribución (3.0 en Ubuntu 24.04 y Debian 12), Nginx usa su capa de compatibilidad para QUIC:
  funciona, pero sin 0-RTT.

### Quitarla

```sh
bash instalar/optimizar.sh quitar h3
```

Quita las líneas marcadas, recarga la Nginx del sistema, para y borra la de HTTP/3, el temporizador y sus ficheros.
Quien ya vio el `Alt-Svc` prueba QUIC durante un día como mucho, no obtiene respuesta y vuelve solo al TCP. Si se puso
el registro HTTPS en el DNS, conviene quitarlo también.

## Dónde queda cada cosa

| Ruta | Qué es |
|---|---|
| `/var/lib/optimizar/*.estado` | Qué ha instalado cada pieza (lo lee `quitar`). |
| `/var/lib/optimizar/copias/` | El original de cada fichero tocado (`.no-existia` si no existía). |
| `/etc/optimizar/` | Configuración propia (con la clave de MariaDB del vigilante y la clave interna, solo root). |
| `/etc/nginx/conf.d/optimizar-clave-<nombre>.conf` | La clave interna, para Nginx (solo root). |
| `/opt/optimizar/` | Programas propios (vigilante, njs, marca, conversor WebP, optimizador, calentador, lista del catálogo). |
| `/opt/optimizar/instalar/` | Copia de root del instalador, la que usan la reparación automática de disparadores y la revisión cada 5 minutos. |
| `/run/cvd-vigilante-<nombre>/reparar` | El aviso del vigilante para que root rehaga los disparadores (existe solo mientras falta alguno). |
| `/etc/nginx/conf.d/optimizar-*.conf` | Borde y origen (y el origen con marca) de cada instancia de cvd. |
| `/etc/nginx/conf.d/optimizar-gzip.conf` | Nivel de gzip de Nginx (`zlib-ng --gzip-nivel`). |
| `/usr/local/sbin/optimizar-ventana-inicial`, `optimizar-ventana-inicial.service`, `optimizar-ventana-vigilar.{timer,service}`, `50-optimizar-ventana-inicial` en `networkd-dispatcher/routable.d/` o `NetworkManager/dispatcher.d/` | Ventana TCP inicial (`red`). |
| `/etc/systemd/system/cvd-{vigilante,disparadores,webp,optimizador,calentador,urls}-<nombre>.service`, `cvd-disparadores-<nombre>.path`, `cvd-urls-<nombre>.timer`, `cvd-revisar-<nombre>.{timer,service}`, `optimizar-php-fpm.service` | Servicios. |
| `/var/log/nginx/optimizar-cvd-<nombre>.log` | Lo que aprende el calentador (dirección y si salió de la copia, sin IP). |
| `/var/lib/cvd-urls-<nombre>/`, `/var/lib/private/cvd-calentador-<nombre>/` | Lista del catálogo y estado del calentador. |
| `/opt/optimizar/h3/` (binario, `conf/optimizar-h3.conf`, `version`, `ventana`), `/opt/optimizar/h3-fuentes/`, `/var/lib/optimizar-h3/` | La Nginx de HTTP/3, sus fuentes (con la clave de firma de nginx.org) y sus temporales (`h3`). |
| `/usr/local/sbin/optimizar-h3-compilar`, `optimizar-h3.service`, `optimizar-h3-actualizar.service` y `.timer`, `/etc/logrotate.d/optimizar-h3`, `/etc/letsencrypt/renewal-hooks/deploy/optimizar-h3` | Compilación, servicio, puesta al día de cada lunes, registros y recarga al renovar el certificado (`h3`). |
| `/var/log/optimizar-h3/` | `error.log` de la Nginx de HTTP/3 y `compilar.log` de cada puesta al día. |
| Líneas `# optimizar.sh h3` en el `server` de cada dominio | `Alt-Svc` y `real_ip` (`h3`); `quitar h3` las borra. |

## Para una IA que lo instale

- Lanza siempre `comprobar` y `plan` antes de `instalar`, y enseña el plan a la persona responsable.
- No pases `--acepto-php-compilado`, `--acepto-zlib-ng` ni `--acepto-h3` sin que esa persona haya leído el aviso de
  seguridad y lo haya aceptado por escrito.
- En `h3`, el cortafuegos del proveedor y el registro HTTPS del DNS no los ves desde el servidor: díselo a la persona
  responsable y compruébalo con `instalar/comprobar_h3.py` desde otra máquina.
- El servidor público lo cambia la persona responsable, o tú solo con su permiso expreso: es lo único que corta la
  tienda si sale mal.
- Ante cualquier `NO`, no fuerces: `--forzar` solo vale para lo que el propio mensaje dice que no es imprescindible.
