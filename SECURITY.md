# Security

**English** · [Español](SECURITY.es.md)

## Reporting a vulnerability

Please report it privately through GitHub: **Security → Report a vulnerability** in this repository. Do not open a
public issue. Include the affected file, the steps to reproduce and what an attacker gains.

Only the latest version on the `main` branch receives fixes.

## What the installer does as root

`optimizar.sh` must run as root. `comprobar`, `plan` and `estado` change nothing. `instalar cvd` writes only these
places, and backs up every file it replaces first (in `/var/lib/optimizar/copias`):

| Where | What |
|---|---|
| `/opt/optimizar/` | the installer itself, the watcher (`vigilante.php`) and the helper scripts |
| `/etc/optimizar/cvd-<name>.env` | the watcher's MariaDB account (mode 600, root); systemd hands it to the watcher |
| `/etc/nginx/conf.d/optimizar-cvd-<name>.conf` | the edge (`127.0.0.1:8093`) and the uncached origin (`127.0.0.1:8092`) |
| `/etc/systemd/system/cvd-*-<name>.*` | the watcher, the trigger repair unit and the optional helpers |
| MariaDB | a database `cvd_<name>`, two accounts and three triggers per shop table (below) |
| `/var/lib/optimizar/` | the install state and the backups |

It never edits PrestaShop files, its modules or your public server block. `quitar cvd` removes all of the above and
restores the backups.

## Privilege model

- **The watcher** runs as the shop's Unix user, never as root. Its MariaDB account `cvd_<name>` can only read the
  `cvd_<name>` database and six shop tables (`configuration`, `specific_price`, `country`, `lang`, `lang_shop`, `shop`).
- **The triggers** belong to a separate, locked account `cvd_<name>.def`@`localhost` that cannot log in. It holds
  `SELECT, TRIGGER` on the shop database and `SELECT, UPDATE` on `cvd_<name>`. A trigger never runs with root's rights.
- **Repair.** When a module creates a new table, the watcher drops a flag and a root unit adds the missing triggers.
  That unit reads shop tables only with the watcher's account, never as root.
- **Checks during `comprobar` and `instalar`** read shop tables with the shop's own database user from
  `app/config/parameters.php`, running the MariaDB client as the owner of the shop files. Root only reads
  `information_schema` and the `cvd_<name>` database. The client always runs with `--no-defaults --local-infile=0`.
- The installer refuses to continue if any table it needs to read has been replaced by a view.
- **Filling the shared cache** sends the shop a request with no visitor cookies, body, `Authorization`, `Referer`,
  `Accept-Language`, forwarded-host headers, client-IP headers from CDNs or the device headers that PrestaShop's mobile
  detection reads besides the User-Agent (`X-Wap-Profile`, `X-OperaMini-Phone-UA`, `CloudFront-Is-Mobile-Viewer`…).
  Logged-in customers, carts, checkout, module URLs, the back office, any URL with `.php/` in it (PHP answers it even
  when it ends in `.css` or `.jpg`) and any request other than `GET`/`HEAD` always go straight to PHP.

## Before you restore a database dump on another server

The shop tables carry triggers whose definer is `cvd_<name>.def`@`localhost`. If you restore a dump on a server where
that account does not exist, every write to those tables fails with **error 1449** ("The user specified as a definer
does not exist"). Either dump without triggers:

```sh
mysqldump --skip-triggers shop_db > shop.sql
```

or run `optimizar.sh instalar cvd` on the new server, which creates the account.

## Known limitations

These are accepted risks. Each needs root, the shop's Unix user or a local process to begin with.

- **Compiled pieces** (`zlib-ng`, `php-compilado`, `h3`) do not receive your distribution's security updates. They
  need an explicit `--acepto-…` flag. The installer refuses a compiled PHP or zlib-ng folder unless that folder, every
  folder above it and the targets of its links belong to root and only root can write to them: root runs that PHP and
  Nginx loads that library as root.
- The nginx.org signing keys used by `h3` and by the njs guard are downloaded over HTTPS and not pinned by fingerprint.
  The zlib-ng download is checked against a pinned SHA-256.
- The edge takes the visitor's IP from `X-Real-IP`. Your public server **must overwrite it** with
  `proxy_set_header X-Real-IP $remote_addr;`. Any local process that can reach `127.0.0.1:8093` can set it.
- `h3` trusts `X-Real-IP` from `127.0.0.1`, for the same reason.
- Search and pagination parameters (`q=`, `s=`, `page=`…) are part of the cache key. Someone can fill the cache with
  many variants; the cache size is capped, so the cost is disk churn, not an outage.
- The page warmer runs as a temporary systemd user (`DynamicUser`) with the `adm` group, so that it can read its own
  Nginx log after logrotate. With that group it can also read other logs that belong to `adm`.
- The optional WebP converter can use a lot of memory on very large images.
- If the shop files belong to root, the watcher would run as root. `comprobar` warns about it; do not run a shop as
  root.
- `quitar` restores the PHP-FPM pool file as it was before the install. Changes made to it afterwards are lost.
- The installer checks file ownership before writing to directories that the shop's user owns, but the check and the
  write are not atomic.
