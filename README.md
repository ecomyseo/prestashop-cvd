# prestashop-cvd: data-versioned full-page cache for PrestaShop

**English** · [Español](README.es.md)

A full-page cache in front of PrestaShop that **knows when the shop data changes**, installed, checked and removed by one
script, **without modifying a single file of PrestaShop or its modules**.

- Built from standard parts: Nginx with the njs module, MariaDB triggers, systemd services, PHP CLI and Python 3.
- One command shows its health, one command removes it, and every file it touches is backed up first.
- If any of its parts fails, the cache switches itself off and the shop answers as if it were not there.

> **You need root on a VPS or dedicated server** with systemd, Nginx and MariaDB. It cannot be installed on shared
> hosting.

> The installer messages, option names and detailed reference are in Spanish. The five commands you need are translated
> [below](#try-it-on-your-server).

## Contents

- [Is it for you](#is-it-for-you)
- [How it works](#how-it-works)
- [Try it on your server](#try-it-on-your-server)
- [For hosting and support teams](#for-hosting-and-support-teams)
- [Measured results](#measured-results)
- [Optional pieces](#optional-pieces)
- [Limitations](#limitations)
- [Security](#security)
- [License](#license)

## Is it for you

| Requirement | Detail |
|---|---|
| Access | root |
| System | Debian, Ubuntu, RHEL and derivatives, with systemd 235 or later |
| Web server | Nginx with njs 0.8 or later, plus the `realip` and `gunzip` modules |
| Database | MariaDB (**not** MySQL) |
| PHP | PHP-FPM, and PHP CLI with `pdo_mysql` |
| Shop | PrestaShop at the root of the domain, with friendly URLs. Multistore: one shop per cache instance |
| Optional | Python 3.7+ (page optimizer), Pillow (WebP images), Nginx brotli module |

`optimizar.sh comprobar` checks all of this on your server and tells you what is missing. It changes nothing.

## How it works

```
visitor ─▶ public server (443) ─▶ edge (127.0.0.1:8093) ─▶ origin: the shop, uncached (127.0.0.1:8092) ─▶ PHP-FPM
                                     ▲
                  watcher ───────────┘ data version, every 50 ms (control 127.0.0.1:8094)
```

1. Three database triggers on each shop table increase a counter whenever a row is added, changed or deleted.
2. A **watcher** service reads that counter every 50 ms and hands the new version to the Nginx **edge**.
3. The version is part of the cache key. A changed price, stock level or text shows on the next visit. (By default,
   for up to 180 seconds after a change a page that has no new copy yet may be served from the previous one; set
   `--respaldo=0` to turn that off.)

What is **never** cached: logged-in customers, checkout, account pages, the back office, AJAX requests, anything that
is not `GET` or `HEAD`, module URLs (where payment gateways call back).

**Fail-safe:** if the watcher stops, a new database table appears without triggers, or the shop is in maintenance mode,
the cache turns itself off. New tables are repaired automatically within seconds.

**Updated modules and themes:** when a CSS, JS, font or image file changes under `themes/`, `modules/` or `js/`, or
someone clicks **Clear cache** in PrestaShop, the compressed copies are rebuilt and pages link the CSS and JS with a new
stamp, so browsers download them again. Any `.br` or `.gz` files already on disk are not used.

## Try it on your server

Use a test server or a staging copy of your shop first.

```sh
git clone https://github.com/ecomyseo/prestashop-cvd.git
cd prestashop-cvd

# 1. Check: what can be installed here and what is missing. Changes nothing.
sudo bash instalar/optimizar.sh comprobar cvd --plataforma=prestashop --raiz=/var/www/shop

# 2. Plan: every file it would write. Changes nothing.
sudo bash instalar/optimizar.sh plan cvd --plataforma=prestashop --raiz=/var/www/shop

# 3. Install. Asks for confirmation. Your public site is not touched yet.
sudo bash instalar/optimizar.sh instalar cvd --plataforma=prestashop --raiz=/var/www/shop --instalar-paquetes
```

| Command | Meaning | Changes the server |
|---|---|---|
| `comprobar` | check requirements | no |
| `plan` | show what would be done | no |
| `instalar` | install | yes |
| `estado` | status | no |
| `quitar` | uninstall | yes |

`--raiz` is the shop folder (the one containing `app/config/parameters.php`). `--instalar-paquetes` installs missing
packages with `apt`; leave it out on RHEL-based systems.

### Last step: point your public server at the cache

The installer never edits your public server block. In it, replace whatever sends pages to PHP with:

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

In the same `server`, if they are missing, add `http2 on;` and `keepalive_timeout 300s;`: while the connection stays open,
the next page starts arriving after one network round trip instead of three (measured: 45-49 ms instead of 226). `http2 on;`
needs Nginx 1.25.1 or later (`nginx -v`). With an older one, such as the 1.22 in Debian 12 or the 1.24 in Ubuntu 24.04, add
`http2` to the existing `listen` lines instead: `listen 443 ssl http2;`.

Then `sudo nginx -t && sudo systemctl reload nginx`.

### Check that it works

Run twice on the server; the second answer must say `HIT`:

```sh
curl -sI -H 'Host: shop.example' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8093/ | grep -i x-nginx-cache
```

Then, in a browser without cookies: add a product to the cart, log in, and place a test order with each payment method.

### Remove it

First restore your public server block and reload Nginx. Then:

```sh
sudo bash instalar/optimizar.sh quitar cvd
```

## For hosting and support teams

Everything has a fixed name and a fixed place, so any colleague can diagnose a server they have never seen. The
**[support guide](docs/SUPPORT.md)** has the full list; the short version:

| Question | Answer |
|---|---|
| Is it installed, and is it healthy? | `sudo bash /opt/optimizar/instalar/optimizar.sh estado` |
| Which services does it run? | `systemctl list-units 'cvd-*'` |
| Where are the logs? | `journalctl -u 'cvd-*'` |
| The shop misbehaves: turn the cache off **now** | `sudo systemctl stop cvd-vigilante-tienda` |
| Turn it back on | `sudo systemctl start cvd-vigilante-tienda` |
| Remove it completely | Restore the public server block, then `optimizar.sh quitar cvd` |

(`tienda` is the default instance name; `--nombre` changes it.)

## Measured results

Product page, real browser, PrestaShop 9.2 test shop with 35,000 products; without cache → with cache:

| | Fibre: first visit | Fibre: next product | Mobile: first visit | Mobile: next product |
|---|---|---|---|---|
| First byte | 0.26 → **0.10 s** | 0.20 → **0.05 s** | 0.71 → **0.43 s** | 0.38 → **0.21 s** |
| First paint | 0.53 → **0.38 s** | 0.33 → **0.24 s** | 1.62 → **0.97 s** | 0.50 → **0.34 s** |
| Page complete | 0.75 → **0.51 s** | 0.45 → **0.36 s** | 2.19 → **1.26 s** | 1.22 → **0.73 s** |
| Downloaded | 1.2 → **0.44 MB** | 0.56 → **0.17 MB** | 1.2 → **0.44 MB** | 0.56 → **0.17 MB** |

On a 2-core machine, throughput over the whole catalogue went from 8.6 to 16–19 pages per second. Your numbers depend
on your shop, theme and server.

## Optional pieces

Each piece is installed separately. None is installed unless you name it.

| Piece | What it does | Uses distribution packages only |
|---|---|---|
| `cvd` | The cache described above | yes |
| `red` | Larger initial TCP window, so a page arrives in fewer round trips | yes |
| `ajustes` | OPcache, JIT and PHP-FPM settings | yes |
| `zlib-ng` | Faster compression in Nginx | **no**, compiled |
| `php-compilado` | PHP-FPM built with PGO | **no**, compiled |
| `h3` | HTTP/3 through a separate Nginx | **no**, compiled |

**Compiled pieces stop receiving your distribution's security updates.** They require an explicit `--acepto-…` flag and
are not recommended on servers that a third party has to support.

## Limitations

- Root only. No shared hosting.
- MariaDB only.
- Visits served from the cache never reach PHP, so PrestaShop's internal statistics do not count them. JavaScript
  analytics still do.
- A module that changes the page by visitor IP or country without setting a cookie is not compatible.
- **Plesk:** supported; use "Additional nginx directives" for the last step.
- **cPanel:** needs PHP-FPM enabled for the domain (not `lsapi`) and ea-nginx. Remove your ea-nginx include file
  **before** uninstalling, or the site returns 502. Certificate renewal, `upcp` and Cloudflare in front have not been
  tested there.
- Test on staging first. This software is provided without warranty (see the license).

## Security

The installer runs as root. Read [SECURITY.md](SECURITY.md) to see what it changes and how to report a vulnerability.

## Documentation

- [Support guide](docs/SUPPORT.md) · [Guía de soporte](docs/SOPORTE.es.md)
- [Full reference: every option and behaviour](instalar/LEEME.md) (Spanish)

## License

[MIT](LICENSE)
