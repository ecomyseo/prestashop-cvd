# Seguridad

[English](SECURITY.md) · **Español**

## Cómo avisar de una vulnerabilidad

Avísanos en privado desde GitHub: **Security → Report a vulnerability** en este repositorio. No abras una incidencia
pública. Indica el fichero afectado, los pasos para reproducirlo y lo que consigue quien lo aproveche.

Solo se corrige la última versión de la rama `main`.

## Qué hace el instalador como root

`optimizar.sh` tiene que ejecutarse como root. `comprobar`, `plan` y `estado` no cambian nada. `instalar cvd` solo
escribe en estos sitios, y antes guarda una copia de cada fichero que sustituye (en `/var/lib/optimizar/copias`):

| Dónde | Qué |
|---|---|
| `/opt/optimizar/` | el propio instalador, el vigilante (`vigilante.php`) y los guiones auxiliares |
| `/etc/optimizar/cvd-<nombre>.env` | la cuenta de MariaDB del vigilante (permisos 600, de root); systemd se la pasa al vigilante |
| `/etc/nginx/conf.d/optimizar-cvd-<nombre>.conf` | el borde (`127.0.0.1:8093`) y el origen sin caché (`127.0.0.1:8092`) |
| `/etc/systemd/system/cvd-*-<nombre>.*` | el vigilante, la unidad que repara los disparadores y los auxiliares opcionales |
| MariaDB | una base de datos `cvd_<nombre>`, dos cuentas y tres disparadores por tabla de la tienda (más abajo) |
| `/var/lib/optimizar/` | el estado de la instalación y las copias |

No modifica nunca los ficheros de PrestaShop, sus módulos ni tu bloque `server` público. `quitar cvd` borra todo lo
anterior y repone las copias.

## Modelo de privilegios

- **El vigilante** se ejecuta con el usuario Unix de la tienda, nunca como root. Su cuenta de MariaDB `cvd_<nombre>`
  solo puede leer la base de datos `cvd_<nombre>` y seis tablas de la tienda (`configuration`, `specific_price`,
  `country`, `lang`, `lang_shop`, `shop`).
- **Los disparadores** pertenecen a otra cuenta, bloqueada, `cvd_<nombre>.def`@`localhost`, que no puede iniciar
  sesión. Tiene `SELECT, TRIGGER` sobre la base de datos de la tienda y `SELECT, UPDATE` sobre `cvd_<nombre>`. Un
  disparador nunca se ejecuta con los permisos de root.
- **Reparación.** Cuando un módulo crea una tabla nueva, el vigilante deja una marca y una unidad de root añade los
  disparadores que faltan. Esa unidad lee las tablas de la tienda solo con la cuenta del vigilante, nunca como root.
- **Las comprobaciones de `comprobar` e `instalar`** leen las tablas de la tienda con el usuario de base de datos de la
  propia tienda, el de `app/config/parameters.php`, y ejecutan el cliente de MariaDB como el dueño de los ficheros de
  la tienda. Root solo lee `information_schema` y la base de datos `cvd_<nombre>`. El cliente se ejecuta siempre con
  `--no-defaults --local-infile=0`.
- El instalador se detiene si alguna tabla que tiene que leer se ha sustituido por una vista.
- **Al llenar la caché compartida** se le pide la página a la tienda sin las cookies del visitante, sin cuerpo y sin
  `Authorization`, `Referer`, `Accept-Language`, cabeceras de host reenviado, cabeceras de IP de cliente de las CDN ni
  las cabeceras de dispositivo que la detección de móviles de PrestaShop mira además del User-Agent (`X-Wap-Profile`,
  `X-OperaMini-Phone-UA`, `CloudFront-Is-Mobile-Viewer`…). Los clientes con sesión iniciada, el carrito, la compra, las
  URL de los módulos, el back-office, cualquier dirección que lleve `.php/` (la contesta PHP aunque acabe en `.css` o
  `.jpg`) y cualquier petición que no sea `GET`/`HEAD` van siempre directos a PHP.

## Antes de restaurar una copia de la base de datos en otro servidor

Las tablas de la tienda llevan disparadores cuyo definidor es `cvd_<nombre>.def`@`localhost`. Si restauras una copia
en un servidor donde esa cuenta no existe, cualquier escritura en esas tablas falla con el **error 1449** («The user
specified as a definer does not exist»). O haces la copia sin disparadores:

```sh
mysqldump --skip-triggers base_de_la_tienda > tienda.sql
```

o ejecutas `optimizar.sh instalar cvd` en el servidor nuevo, que crea la cuenta.

## Limitaciones conocidas

Son riesgos asumidos. Para aprovechar cualquiera de ellos hace falta, de entrada, ser root, el usuario Unix de la
tienda o un proceso local.

- **Las piezas compiladas** (`zlib-ng`, `php-compilado`, `h3`) no reciben las actualizaciones de seguridad de tu
  distribución. Hay que pedirlas con una opción `--acepto-…` explícita. El instalador rechaza una carpeta de PHP o de
  zlib-ng compilados si ella, las carpetas que la contienen o lo que señalan sus enlaces no son de root o alguien más
  puede escribir en ellas: root ejecuta ese PHP y Nginx carga esa biblioteca como root.
- Las claves de firma de nginx.org que usan `h3` y la guardia de njs se descargan por HTTPS y no se comprueba su huella.
  La descarga de zlib-ng sí se comprueba contra un SHA-256 fijado.
- El borde toma la IP del visitante de `X-Real-IP`. Tu servidor público **tiene que sobrescribirla** con
  `proxy_set_header X-Real-IP $remote_addr;`. Cualquier proceso local que llegue a `127.0.0.1:8093` puede ponerla.
- `h3` se fía de `X-Real-IP` cuando la petición viene de `127.0.0.1`, por lo mismo.
- Los parámetros de búsqueda y de paginación (`q=`, `s=`, `page=`…) forman parte de la clave de la caché. Alguien puede
  llenarla con muchas variantes; el tamaño de la caché tiene un tope, así que lo que cuesta es movimiento de disco, no
  una caída.
- El calentador de páginas se ejecuta con un usuario temporal de systemd (`DynamicUser`) y el grupo `adm`, para poder
  leer su propio registro de Nginx después de logrotate. Con ese grupo también puede leer otros registros que
  pertenecen a `adm`.
- El conversor opcional a WebP puede gastar mucha memoria con imágenes muy grandes.
- Si los ficheros de la tienda son de root, el vigilante se ejecutaría como root. `comprobar` lo avisa; no ejecutes
  una tienda como root.
- `quitar` repone el fichero del pool de PHP-FPM tal como estaba antes de instalar. Los cambios hechos en él después se
  pierden.
- El instalador comprueba de quién son los directorios del usuario de la tienda antes de escribir en ellos, pero la
  comprobación y la escritura no son atómicas.
