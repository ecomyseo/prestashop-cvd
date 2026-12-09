"""Comprueba DESDE FUERA del servidor que un dominio responde por HTTP/3 (pieza h3 de optimizar.sh).

Uso:   pip install aioquic
       python -I comprobar_h3.py https://dominio.es/ [veces]

Primero pide la página por TCP (HTTP/1.1, con urllib) y enseña su Alt-Svc: es lo que ve un navegador la primera vez y le
dice que pruebe HTTP/3. Después la pide por QUIC (UDP 443) y compara el estado. Sale con 1 si algo falla: sin Alt-Svc, el
UDP 443 cerrado (cortafuegos del servidor o del proveedor) o un estado distinto por QUIC.
Ejecútalo en otra máquina: desde el propio servidor, el UDP no pasa por el cortafuegos del proveedor.
"""
import asyncio
import ssl
import sys
import time
import urllib.error
import urllib.request
from urllib.parse import urlparse

try:
    from aioquic.asyncio import connect
    from aioquic.asyncio.protocol import QuicConnectionProtocol
    from aioquic.h3.connection import H3_ALPN, H3Connection
    from aioquic.h3.events import DataReceived, HeadersReceived
    from aioquic.quic.configuration import QuicConfiguration
except ImportError:
    print('falta aioquic: pip install aioquic')
    sys.exit(2)

AGENTE = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36'


class Cliente(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h3 = H3Connection(self._quic)
        self.esperas = {}

    def quic_event_received(self, ev):
        for e in self.h3.handle_event(ev):
            r = self.esperas.get(getattr(e, 'stream_id', None))
            if r is None:
                continue
            if isinstance(e, HeadersReceived):
                r['cab'] += e.headers
                r.setdefault('t_cab', time.perf_counter())
            elif isinstance(e, DataReceived):
                r['bytes'] += len(e.data)
            if getattr(e, 'stream_ended', False) and not r['fin'].done():
                r['fin'].set_result(True)

    async def get(self, url):
        u = urlparse(url)
        sid = self._quic.get_next_available_stream_id()
        r = {'cab': [], 'bytes': 0, 'fin': asyncio.get_running_loop().create_future()}
        self.esperas[sid] = r
        ruta = (u.path or '/') + ('?' + u.query if u.query else '')
        self.h3.send_headers(sid, [
            (b':method', b'GET'), (b':scheme', b'https'), (b':authority', u.netloc.encode()),
            (b':path', ruta.encode()), (b'user-agent', AGENTE.encode()), (b'accept-encoding', b'br, gzip'),
        ], end_stream=True)
        self.transmit()
        r['t0'] = time.perf_counter()
        await asyncio.wait_for(r['fin'], 20)
        return r


def por_tcp(url):
    pet = urllib.request.Request(url, headers={'User-Agent': AGENTE})
    try:
        with urllib.request.urlopen(pet, timeout=20) as resp:
            return resp.status, resp.headers.get('Alt-Svc')
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get('Alt-Svc')


async def por_quic(url):
    u = urlparse(url)
    conf = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN, verify_mode=ssl.CERT_REQUIRED)
    conf.server_name = u.hostname
    t0 = time.perf_counter()
    async with connect(u.hostname, u.port or 443, configuration=conf, create_protocol=Cliente) as c:
        t_con = time.perf_counter()
        r = await c.get(url)
    cab = {k.decode(): v.decode() for k, v in r['cab']}
    return cab, r['bytes'], (t_con - t0) * 1000, (r.get('t_cab', r['t0']) - r['t0']) * 1000


async def principal(url, veces):
    malo = 0
    estado, alt = por_tcp(url)
    print('TCP   %s  estado %s  Alt-Svc: %s' % (url, estado, alt or '(ninguno)'))
    if not alt or 'h3=' not in alt:
        print('  MAL: sin «Alt-Svc: h3=...» el navegador no sabe que hay HTTP/3 (¿un add_header en la location? optimizar.sh comprobar h3)')
        malo = 1
    for _ in range(veces):
        try:
            cab, n, con, resp = await asyncio.wait_for(por_quic(url), 25)
        except (asyncio.TimeoutError, ConnectionError, OSError) as e:
            print('QUIC  %s  no responde (%s): el UDP 443 no llega. Mira el cortafuegos del servidor (ufw, firewalld) y el del proveedor' % (url, type(e).__name__))
            return 1
        print('QUIC  %s  estado %s  %d bytes  conexión %d ms  respuesta %d ms' % (url, cab.get(':status'), n, con, resp))
        if str(cab.get(':status')) != str(estado):
            print('  MAL: por QUIC da %s y por TCP %s' % (cab.get(':status'), estado))
            malo = 1
    if not malo:
        print('bien: HTTP/3 funciona')
    return malo


def main():
    if hasattr(sys.stdout, 'reconfigure'):  # en Windows, por una tubería o en Git Bash, las tildes salen rotas sin esto
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    if len(sys.argv) < 2 or not sys.argv[1].startswith('https://'):
        print(__doc__)
        return 2
    veces = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    return asyncio.run(principal(sys.argv[1], max(1, veces)))


if __name__ == '__main__':
    sys.exit(main())
