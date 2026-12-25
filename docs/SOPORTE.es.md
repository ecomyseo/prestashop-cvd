# Guía de soporte

[English](SUPPORT.md) · **Español**

Para quien atiende una incidencia en un servidor con esta caché instalada, aunque no la haya visto nunca. En los
ejemplos, `tienda` es el nombre de la instalación (el que se dio con `--nombre`). Todo se ejecuta como root.

## 1. Los tres primeros minutos

```sh
# ¿Qué hay instalado y cómo está?
bash /opt/optimizar/instalar/optimizar.sh estado

# ¿Están en marcha los servicios?
systemctl list-units 'cvd-*'

# ¿Qué ha pasado en la última hora?
journalctl -u cvd-vigilante-tienda -u cvd-disparadores-tienda --since "1 hour ago" --no-pager | tail -50
```

## 2. ¿Es la caché? Apágala y mira

```sh
systemctl stop cvd-vigilante-tienda     # en 3 segundos como mucho, todo va directo a PrestaShop
```

- El problema **desaparece** → es de la caché. Déjala apagada y sigue con la tabla del punto 5.
- El problema **sigue** → casi seguro no es la caché. Para descartarlo del todo, deja el servidor público como estaba
  antes (punto 3).

```sh
systemctl start cvd-vigilante-tienda    # volver a encenderla
```

Para que siga apagada tras reiniciar el servidor: `systemctl disable --now cvd-vigilante-tienda`.

## 3. Sacarla del camino o quitarla

1. En el servidor público de Nginx, devolver el `location` que apuntaba a `127.0.0.1:8093` a como estaba.
2. `nginx -t && systemctl reload nginx`. La tienda ya no pasa por la caché.
3. Para desinstalar: `bash /opt/optimizar/instalar/optimizar.sh quitar cvd --nombre=tienda`

El orden importa: `quitar` se niega si el servidor público todavía apunta a la caché, porque la web daría un 502.
En cPanel, el cambio del servidor público es el fichero que se añadió en
`/etc/nginx/conf.d/users/USUARIO/DOMINIO/`.

## 4. Qué hay en el servidor

### Servicios

| Servicio | Qué hace | Si se para |
|---|---|---|
| `cvd-vigilante-tienda.service` | Lee la versión de los datos y se la da a Nginx | La caché se apaga; la tienda sigue |
| `cvd-disparadores-tienda.path` | Repone los disparadores cuando aparece una tabla nueva | La reparación hay que lanzarla a mano |
| `cvd-revisar-tienda.timer` | Cada 5 minutos: que PHP siga cargando la marca (si un panel la quita, la repone) y que las páginas salgan de la copia | Tras actualizarse el panel, las fichas dejan de guardarse sin avisar |
| `cvd-optimizador-tienda.service` | Optimiza cada página antes de guardarla | Las páginas salen sin optimizar |
| `cvd-webp-tienda.service` | Convierte imágenes a WebP | Las imágenes salen en su formato original |
| `cvd-calentador-tienda.service` | Mantiene guardadas las páginas más visitadas | Más visitas esperan a PrestaShop |
| `cvd-urls-tienda.timer` | Rehace cada noche la lista de páginas del catálogo | La lista se queda vieja |

### Puertos (solo en 127.0.0.1)

| Puerto | Qué es |
|---|---|
| 8092 | Origen: la tienda sin caché |
| 8093 | Borde: la caché; aquí apunta el servidor público |
| 8094 | Control del vigilante (pide la clave interna) |
| 8095, 8096 | Compresión |
| 8097 | Conversor WebP |
| 8098 | Optimizador de páginas |
| 8099 | Origen con la marca de visitantes (solo si ya había un origen) |

### Ficheros

| Ruta | Qué es |
|---|---|
| `/etc/nginx/conf.d/optimizar-*.conf` | Configuración de Nginx de la caché |
| `/etc/optimizar/` | Configuración y claves (solo root) |
| `/opt/optimizar/` | Programas, y una copia del instalador |
| `/var/lib/optimizar/` | Qué se instaló y copia de cada fichero modificado (`copias/`) |
| `/var/cache/nginx/cvd-tienda/` | Las páginas guardadas |
| `/var/log/nginx/optimizar-cvd-tienda.log` | Direcciones pedidas y si salieron de la caché (sin IP) |
| `/etc/systemd/system/cvd-*` | Los servicios |

En la base de datos: la base `cvd_tienda`, el usuario `cvd_tienda` (solo lectura) y tres disparadores `cvd_*` por cada
tabla vigilada de la tienda. En los ficheros de PrestaShop no se modifica nada.

## 5. Síntomas y soluciones

| Síntoma | Qué mirar y qué hacer |
|---|---|
| **502 en toda la web** | `nginx -t`, `systemctl status nginx` y PHP-FPM. Comprobar que el borde responde: `curl -sI http://127.0.0.1:8093/`. Si el servidor público apunta a una caché ya quitada, devolverlo a como estaba (punto 3) |
| **502 solo al entrar en la cuenta** (`upstream sent too big header`) | Faltan las líneas `proxy_buffer_size` y `proxy_buffers` en el servidor público (están en el README) |
| **Un cambio no se ve** | Esperar 3 minutos (copia anterior, `--respaldo`). Si era un fichero de plantilla editado a mano, vaciar la caché de PrestaShop. Si sigue, apagar la caché (punto 2) y comparar |
| **La caché no guarda nada** | Con la orden de abajo: `X-Ps-Borde: directa` = esa petición no se puede guardar; `MISS` siempre = la tienda no contesta 200 (suele faltar `X-Forwarded-Proto`); sin `X-Cvd` = mirar el registro del vigilante |
| **Las fichas van lentas y la portada no** (tras actualizarse el panel o cambiar de PHP) | El panel ha quitado la marca del pool de PHP-FPM. Se repone sola en 5 minutos; a mano: `bash /opt/optimizar/instalar/optimizar.sh revisar cvd --nombre=tienda`. Si la unidad queda en fallo, el motivo está en `journalctl -u cvd-revisar-tienda` |
| **Páginas lentas a ratos, que al repetir van bien** | `journalctl -u cvd-vigilante-tienda \| grep 'sin latido'`: cada línea es un rato en que el vigilante no pudo avisar a Nginx y las visitas fueron directas a PrestaShop. La máquina o MariaDB van muy cargadas; `autocomprobación en … ms`, en ese mismo registro, dice cuánto le cuesta la suya |
| **Se apagó al instalar un módulo** | Es lo previsto y se repara sola. A mano: `bash /opt/optimizar/instalar/optimizar.sh reparar cvd --nombre=tienda` |
| **Apagada con la tienda en mantenimiento** | Es lo previsto. Se enciende sola al abrir la tienda |
| **El carrito de la cabecera sale vacío** | La plantilla no admite el carrito compartido: reinstalar con `--carrito-compartido=no` |
| **Error 1449 al guardar** (tras copiar la base de datos a otro servidor) | Los disparadores se copiaron sin su usuario: borrar los disparadores `cvd_*` de la copia |
| **Respuestas 429** | Límite de páginas nuevas por IP (`--limite-fallos`) o tope a agentes de IA (`--limite-ia`) |

```sh
curl -sI -H 'Host: tienda.example' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8093/ | grep -i '^x-'
```

## 6. Antes de pegar algo en un tique

La salida de `nginx -T` y los ficheros de `/etc/optimizar/` contienen claves. **No los pegues.** La salida de
`optimizar.sh estado` y la de `journalctl` sirven para diagnosticar; revísalas antes de compartirlas, porque llevan el
dominio y las rutas de la tienda.
