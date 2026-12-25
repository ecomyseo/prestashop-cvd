# Support guide

**English** · [Español](SOPORTE.es.md)

For whoever handles an incident on a server running this cache, even if they have never seen it. In the examples,
`tienda` is the instance name (the one given with `--nombre`). Run everything as root.

## 1. The first three minutes

```sh
# What is installed and how is it?
bash /opt/optimizar/instalar/optimizar.sh estado

# Are the services running?
systemctl list-units 'cvd-*'

# What happened in the last hour?
journalctl -u cvd-vigilante-tienda -u cvd-disparadores-tienda --since "1 hour ago" --no-pager | tail -50
```

## 2. Is it the cache? Switch it off and look

```sh
systemctl stop cvd-vigilante-tienda     # within 3 seconds, everything goes straight to PrestaShop
```

- The problem **goes away** → it is the cache. Leave it off and use the table in section 5.
- The problem **stays** → it is almost certainly not the cache. To rule it out completely, restore the public server
  block (section 3).

```sh
systemctl start cvd-vigilante-tienda    # switch it back on
```

To keep it off across reboots: `systemctl disable --now cvd-vigilante-tienda`.

## 3. Take it out of the path, or remove it

1. In the public Nginx server block, restore the `location` that pointed to `127.0.0.1:8093`.
2. `nginx -t && systemctl reload nginx`. The shop no longer goes through the cache.
3. To uninstall: `bash /opt/optimizar/instalar/optimizar.sh quitar cvd --nombre=tienda`

The order matters: uninstalling is refused while the public server still points at the cache, because the site would
return 502. On cPanel, the public server change is the file added under `/etc/nginx/conf.d/users/USER/DOMAIN/`.

## 4. What is on the server

### Services

| Service | What it does | If it stops |
|---|---|---|
| `cvd-vigilante-tienda.service` | Watcher: reads the data version and gives it to Nginx | Cache turns off; shop keeps working |
| `cvd-disparadores-tienda.path` | Restores triggers when a new table appears | Repair has to be run by hand |
| `cvd-revisar-tienda.timer` | Every 5 minutes: checks that PHP still loads the visitor marker (puts it back if a panel removed it) and that pages are served from cache | After a panel update, product pages silently stop being cached |
| `cvd-optimizador-tienda.service` | Optimizes each page before it is stored | Pages are served unoptimized |
| `cvd-webp-tienda.service` | Converts images to WebP | Images are served as they are |
| `cvd-calentador-tienda.service` | Cache warmer for the most visited pages | More visits wait for PrestaShop |
| `cvd-urls-tienda.timer` | Rebuilds the list of catalogue pages nightly | The list gets stale |

### Ports (127.0.0.1 only)

| Port | What it is |
|---|---|
| 8092 | Origin: the shop without cache |
| 8093 | Edge: the cache; the public server points here |
| 8094 | Watcher control (needs the internal key) |
| 8095, 8096 | Compression |
| 8097 | WebP converter |
| 8098 | Page optimizer |
| 8099 | Origin with the visitor marker (only if an origin already existed) |

### Files

| Path | What it is |
|---|---|
| `/etc/nginx/conf.d/optimizar-*.conf` | Nginx configuration of the cache |
| `/etc/optimizar/` | Settings and keys (root only) |
| `/opt/optimizar/` | Programs, and a copy of the installer |
| `/var/lib/optimizar/` | What was installed, and a backup of every modified file (`copias/`) |
| `/var/cache/nginx/cvd-tienda/` | Cached pages |
| `/var/log/nginx/optimizar-cvd-tienda.log` | Requested URLs and whether they were served from cache (no IPs) |
| `/etc/systemd/system/cvd-*` | The services |

In the database: the `cvd_tienda` schema, the read-only `cvd_tienda` user, and three `cvd_*` triggers on each watched
shop table. No PrestaShop file is modified.

## 5. Symptoms and fixes

| Symptom | What to check and do |
|---|---|
| **502 on the whole site** | `nginx -t`, `systemctl status nginx` and PHP-FPM. Check the edge answers: `curl -sI http://127.0.0.1:8093/`. If the public server points at a removed cache, restore it (section 3) |
| **502 only when logging in** (`upstream sent too big header`) | The `proxy_buffer_size` and `proxy_buffers` lines are missing in the public server (see the README) |
| **A change does not show** | Wait 3 minutes (previous copy, `--respaldo`). If a template file was edited by hand, clear the PrestaShop cache. If it persists, switch the cache off (section 2) and compare |
| **Nothing gets cached** | With the command below: `X-Ps-Borde: directa` = that request cannot be cached; always `MISS` = the shop is not answering 200 (usually `X-Forwarded-Proto` is missing); no `X-Cvd` = check the watcher log |
| **Product pages are slow but the home page is not** (after a panel update or a PHP version change) | The panel removed the visitor marker from the PHP-FPM pool. It is put back within 5 minutes; by hand: `bash /opt/optimizar/instalar/optimizar.sh revisar cvd --nombre=tienda`. If the unit fails, the reason is in `journalctl -u cvd-revisar-tienda` |
| **Pages are slow now and then, and fast when reloaded** | `journalctl -u cvd-vigilante-tienda \| grep 'sin latido'`: each line is a spell when the watcher could not signal Nginx and visits went straight to PrestaShop. The machine or MariaDB is overloaded; `autocomprobación en … ms`, in the same log, shows how long its own check takes |
| **It switched off after installing a module** | Expected, and it repairs itself. By hand: `bash /opt/optimizar/instalar/optimizar.sh reparar cvd --nombre=tienda` |
| **Off while the shop is in maintenance mode** | Expected. It switches back on when the shop opens |
| **Header cart shows empty** | The theme does not support the shared cart: reinstall with `--carrito-compartido=no` |
| **Error 1449 on every save** (after copying the database to another server) | Triggers were copied without their user: drop the `cvd_*` triggers on the copy |
| **429 responses** | Per-IP limit on uncached pages (`--limite-fallos`) or AI crawler limit (`--limite-ia`) |

```sh
curl -sI -H 'Host: shop.example' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8093/ | grep -i '^x-'
```

## 6. Before pasting anything into a ticket

The output of `nginx -T` and the files in `/etc/optimizar/` contain keys. **Do not paste them.** The output of
`optimizar.sh estado` and `journalctl` is fine for diagnosis; read it before sharing, as it includes the shop's domain
and paths.
