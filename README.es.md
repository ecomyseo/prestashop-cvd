# prestashop-cvd: caché de página para PrestaShop que sabe cuándo cambian los datos

[English](README.md) · **Español**

Una caché de página completa delante de PrestaShop que **sabe cuándo cambian los datos de la tienda**. La instala, la
comprueba y la quita un solo guion, **sin modificar ningún fichero de PrestaShop ni de sus módulos**.

- Hecha con piezas estándar: Nginx con el módulo njs, disparadores de MariaDB, servicios de systemd, PHP de línea de
  órdenes y Python 3.
- Una orden dice cómo está, otra la quita, y de todo fichero que toca guarda antes una copia.
- Si falla cualquiera de sus partes, la caché se apaga sola y la tienda contesta como si no estuviera.

> **Hace falta ser root en un VPS o en un servidor dedicado** con systemd, Nginx y MariaDB. No se puede instalar en un
> alojamiento compartido.

## Contenido

- [¿Sirve en tu servidor?](#sirve-en-tu-servidor)
- [Cómo funciona](#cómo-funciona)
- [Pruébala en tu servidor](#pruébala-en-tu-servidor)
- [Para empresas de alojamiento y soporte](#para-empresas-de-alojamiento-y-soporte)
- [Resultados medidos](#resultados-medidos)
- [Piezas opcionales](#piezas-opcionales)
- [Limitaciones](#limitaciones)
- [Seguridad](#seguridad)
- [Licencia](#licencia)

## ¿Sirve en tu servidor?

| Requisito | Detalle |
|---|---|
| Acceso | root |
| Sistema | Debian, Ubuntu, RHEL y derivadas, con systemd 235 o posterior |
| Servidor web | Nginx con njs 0.8 o posterior y los módulos `realip` y `gunzip` |
| Base de datos | MariaDB (**no** MySQL) |
| PHP | PHP-FPM, y PHP de línea de órdenes con `pdo_mysql` |
| Tienda | PrestaShop en la raíz del dominio, con URL amigables. Multitienda: una tienda por instalación de la caché |
| Opcional | Python 3.7 o posterior (optimizador de páginas), Pillow (imágenes WebP), módulo brotli de Nginx |

`optimizar.sh comprobar` lo revisa todo en tu servidor y dice qué falta. No cambia nada.

## Cómo funciona

```
visitante ─▶ servidor público (443) ─▶ borde (127.0.0.1:8093) ─▶ origen: la tienda sin caché (127.0.0.1:8092) ─▶ PHP-FPM
                                          ▲
                       vigilante ─────────┘ versión de los datos, cada 50 ms (control 127.0.0.1:8094)
```

1. Tres disparadores en cada tabla de la tienda suben un contador con cada alta, cambio o baja.
2. Un servicio, el **vigilante**, lee ese contador cada 50 ms y le da la versión nueva al **borde** de Nginx.
3. La versión forma parte de la clave de la caché. Un precio, un stock o un texto cambiados se ven en la siguiente
   visita. (De serie, durante 180 segundos tras un cambio, una página que todavía no tiene copia nueva puede salir de
   la anterior; con `--respaldo=0` se quita.)

Lo que **nunca** se guarda: clientes con la sesión iniciada, el proceso de compra, la cuenta, la administración, las
peticiones AJAX, todo lo que no sea `GET` o `HEAD` y las direcciones de los módulos (por donde avisan las pasarelas de
pago).

**Ante un fallo, se apaga:** si el vigilante se para, aparece una tabla nueva sin disparadores o la tienda está en
mantenimiento, la caché se desactiva sola. Las tablas nuevas se reparan automáticamente en segundos.

**Módulos y temas actualizados:** cuando cambia un CSS, un JS, una fuente o una imagen de `themes/`, `modules/` o `js/`,
o se pulsa **Limpiar caché** en PrestaShop, se renuevan las copias comprimidas y las páginas enlazan los CSS y JS con
una marca nueva, así que el navegador los vuelve a pedir. No se usan los `.br` ni `.gz` que ya hubiera en el disco.

## Pruébala en tu servidor

Empieza por un servidor de pruebas o una copia de tu tienda.

```sh
git clone https://github.com/ecomyseo/prestashop-cvd.git
cd prestashop-cvd

# 1. Comprobar: qué se puede instalar aquí y qué falta. No cambia nada.
sudo bash instalar/optimizar.sh comprobar cvd --plataforma=prestashop --raiz=/var/www/tienda

# 2. Plan: cada fichero que escribiría. No cambia nada.
sudo bash instalar/optimizar.sh plan cvd --plataforma=prestashop --raiz=/var/www/tienda

# 3. Instalar. Pide confirmación. La web pública todavía no se toca.
sudo bash instalar/optimizar.sh instalar cvd --plataforma=prestashop --raiz=/var/www/tienda --instalar-paquetes
```

| Orden | Qué hace | Cambia el servidor |
|---|---|---|
| `comprobar` | revisa los requisitos | no |
| `plan` | enseña lo que haría | no |
| `instalar` | instala | sí |
| `estado` | dice cómo está | no |
| `quitar` | desinstala | sí |

`--raiz` es la carpeta de la tienda (la que tiene `app/config/parameters.php`). `--instalar-paquetes` instala con `apt`
lo que falte; en RHEL y derivadas, no la pongas.

### Último paso: apuntar la web pública a la caché

El instalador nunca edita tu servidor público. En él, sustituye lo que manda las páginas a PHP por:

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

En ese mismo `server`, si no están, `http2 on;` y `keepalive_timeout 300s;`: con la conexión abierta, la página siguiente
empieza a llegar en un viaje de red en vez de en tres (medido: 45-49 ms en vez de 226). `http2 on;` es de Nginx 1.25.1 en
adelante (`nginx -v`). Con uno anterior, como el 1.22 de Debian 12 o el 1.24 de Ubuntu 24.04, se añade `http2` a los `listen`
que ya hay: `listen 443 ssl http2;`.

Después, `sudo nginx -t && sudo systemctl reload nginx`.

### Comprobar que funciona

Dos veces seguidas en el servidor; la segunda tiene que decir `HIT`:

```sh
curl -sI -H 'Host: tienda.example' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8093/ | grep -i x-nginx-cache
```

Y en un navegador sin cookies: añade un producto al carrito, entra en una cuenta y haz un pedido de prueba con cada
forma de pago.

### Quitarla

Primero deja tu servidor público como estaba y recarga Nginx. Después:

```sh
sudo bash instalar/optimizar.sh quitar cvd
```

## Para empresas de alojamiento y soporte

Todo tiene un nombre fijo y un sitio fijo, para que cualquier compañero pueda revisar un servidor que no ha visto nunca.
La **[guía de soporte](docs/SOPORTE.es.md)** lo detalla; lo esencial:

| Pregunta | Respuesta |
|---|---|
| ¿Está instalada y está bien? | `sudo bash /opt/optimizar/instalar/optimizar.sh estado` |
| ¿Qué servicios tiene? | `systemctl list-units 'cvd-*'` |
| ¿Dónde están los registros? | `journalctl -u 'cvd-*'` |
| La tienda falla: apagar la caché **ya** | `sudo systemctl stop cvd-vigilante-tienda` |
| Volver a encenderla | `sudo systemctl start cvd-vigilante-tienda` |
| Quitarla del todo | Dejar el servidor público como estaba y `optimizar.sh quitar cvd` |

(`tienda` es el nombre de instalación por defecto; se cambia con `--nombre`.)

## Resultados medidos

Ficha de producto, navegador real, tienda PrestaShop 9.2 de prueba con 35.000 productos; sin caché → con caché:

| | Fibra: primera visita | Fibra: ficha siguiente | Móvil: primera visita | Móvil: ficha siguiente |
|---|---|---|---|---|
| Primera respuesta del servidor | 0,26 → **0,10 s** | 0,20 → **0,05 s** | 0,71 → **0,43 s** | 0,38 → **0,21 s** |
| La página empieza a verse | 0,53 → **0,38 s** | 0,33 → **0,24 s** | 1,62 → **0,97 s** | 0,50 → **0,34 s** |
| La página terminada | 0,75 → **0,51 s** | 0,45 → **0,36 s** | 2,19 → **1,26 s** | 1,22 → **0,73 s** |
| Lo que se descarga | 1,2 → **0,44 MB** | 0,56 → **0,17 MB** | 1,2 → **0,44 MB** | 0,56 → **0,17 MB** |

En una máquina de 2 núcleos, recorriendo todo el catálogo, pasó de 8,6 a 16–19 páginas por segundo. Tus cifras
dependerán de la tienda, la plantilla y el servidor.

## Piezas opcionales

Cada pieza se instala por separado. Ninguna se instala si no la nombras.

| Pieza | Qué hace | Solo paquetes de la distribución |
|---|---|---|
| `cvd` | La caché descrita arriba | sí |
| `red` | Ventana TCP inicial mayor: la página llega en menos idas y vueltas | sí |
| `ajustes` | Ajustes de OPcache, JIT y PHP-FPM | sí |
| `zlib-ng` | Compresión más rápida en Nginx | **no**, compilada |
| `php-compilado` | PHP-FPM compilado con PGO | **no**, compilado |
| `h3` | HTTP/3 con una Nginx aparte | **no**, compilada |

**Las piezas compiladas dejan de recibir las actualizaciones de seguridad de la distribución.** Exigen una opción
`--acepto-…` y no se recomiendan en servidores a los que tenga que dar soporte otra persona.

## Limitaciones

- Solo con root. No vale en alojamiento compartido.
- Solo MariaDB.
- Las visitas que salen de la caché no llegan a PHP: no cuentan en las estadísticas internas de PrestaShop. La
  analítica por JavaScript sí las cuenta.
- No es compatible con un módulo que cambie la página según la IP o el país del visitante sin poner una cookie.
- **Plesk:** admitido; el último paso va en «Directivas nginx adicionales».
- **cPanel:** necesita PHP-FPM activado en el dominio (no `lsapi`) y ea-nginx. Borra tu fichero de ea-nginx **antes** de
  desinstalar o la web dará un 502. La renovación de certificados, `upcp` y Cloudflare delante no se han probado ahí.
- Pruébala antes en un entorno de pruebas. Se ofrece sin garantía (ver la licencia).

## Seguridad

El instalador se ejecuta como root. En [SECURITY.es.md](SECURITY.es.md) está lo que cambia y cómo avisar de una
vulnerabilidad.

## Documentación

- [Guía de soporte](docs/SOPORTE.es.md) · [Support guide](docs/SUPPORT.md)
- [Referencia completa: todas las opciones y comportamientos](instalar/LEEME.md)

## Licencia

[MIT](LICENSE)
