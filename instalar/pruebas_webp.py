"""El conversor de fotos (plantillas/webp.py) y lo que el borde le pide al origen.
05/12/2026: la tienda ya servía sus propias WebP (un módulo que deja «foto.jpg.webp» junto a la foto) y el conversor
pedía la foto sin decir que admitía WebP: recibía el JPG, lo convertía a más calidad y cada foto pesaba de 2 a 4 veces
más que sin optimizar (53 fotos: 594 KB hoy, 2,1 MB por el borde)."""
import http.client
import importlib.util
import io
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

AQUI = os.path.dirname(os.path.abspath(__file__))
PLANTILLAS = os.path.join(AQUI, 'plantillas')


def mal(texto):
    print('webp: ' + texto)
    sys.exit(1)


def configuracion():
    """El origen puede elegir la foto según Accept: la copia y lo que se le pide tienen que ir a la par."""
    with open(os.path.join(PLANTILLAS, 'cvd-prestashop.conf'), encoding='utf-8') as f:
        conf = f.read()
    for trozo in ('map $http_accept $cvd_@N@_imgf {\n    default j;\n    "~*image/webp" w;\n}',
                  'map $cvd_@N@_imgf $cvd_@N@_acepta {\n    default "*/*";\n    w "image/webp,*/*";\n}',
                  'proxy_set_header Accept $cvd_@N@_acepta;',
                  'proxy_cache_key "$cvd_@N@_proto|@HOST@|i5|$cvd_@N@_fich|$cvd_@N@_imgf$cvd_@N@_fv";'):
        if trozo not in conf:
            mal('en cvd-prestashop.conf falta: ' + trozo.split('\n')[0])
    # La copia de hojas, guiones y demás no distingue por Accept: al origen se le pide siempre lo mismo.
    ficheros = conf[conf.index('(css|js|mjs|svg|'):conf.index('(jpe?g|png)$" {')]
    if 'proxy_set_header Accept "*/*";' not in ficheros:
        mal('la copia compartida de ficheros reenvía el Accept del visitante al origen')


def foto(formato, lado, calidad):
    from PIL import Image
    im = Image.effect_noise((lado, lado), 60).convert('RGB')
    salida = io.BytesIO()
    im.save(salida, formato, quality=calidad)
    return salida.getvalue()


def conversor():
    try:
        from PIL import features
        if not features.check('webp'):
            raise ImportError
    except ImportError:
        return False
    spec = importlib.util.spec_from_file_location('cvd_webp', os.path.join(PLANTILLAS, 'webp.py'))
    webp = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(webp)
    # 07/12/2026: un cartel que era una foto en PNG (2,2 MB) se quedaba en 1,5 MB al convertirlo sin pérdidas.
    from PIL import Image, ImageDraw, ImageFilter
    ruido = Image.effect_noise((700, 700), 60).filter(ImageFilter.GaussianBlur(1)).convert('RGB')
    en_png = io.BytesIO()
    ruido.save(en_png, 'PNG')
    salida = webp.a_webp(en_png.getvalue(), 82)
    if salida is None or Image.open(io.BytesIO(salida)).convert('RGB').getpixel((9, 9)) is None:
        mal('una foto en PNG no se convierte')
    sin_perdidas = io.BytesIO()
    ruido.save(sin_perdidas, 'WEBP', lossless=True)
    if len(salida) >= len(sin_perdidas.getvalue()) // 2:
        mal('una foto en PNG sale sin pérdidas: %d bytes' % len(salida))
    dibujo = Image.new('RGB', (700, 700), 'white')
    for x in range(0, 700, 20):
        ImageDraw.Draw(dibujo).line((x, 0, 700 - x, 699), fill=(200, 0, 0))
    en_png = io.BytesIO()
    dibujo.save(en_png, 'PNG')
    salida = webp.a_webp(en_png.getvalue(), 82)
    if salida is None or Image.open(io.BytesIO(salida)).convert('RGB').tobytes() != dibujo.tobytes():
        mal('un dibujo en PNG ya no sale idéntico')
    jpg = foto('JPEG', 200, 98)
    propia = foto('WEBP', 200, 20)

    class Origen(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            suya = self.path == '/con.jpg' and 'image/webp' in self.headers.get('Accept', '')
            datos = propia if suya else jpg
            self.send_response(200)
            self.send_header('Content-Type', 'image/webp' if suya else 'image/jpeg')
            self.send_header('Content-Length', str(len(datos)))
            self.end_headers()
            self.wfile.write(datos)

    origen = ThreadingHTTPServer(('127.0.0.1', 0), Origen)
    borde = ThreadingHTTPServer(('127.0.0.1', 0), webp.Conversor)
    borde.origen = ('127.0.0.1', origen.server_address[1])
    borde.dominio, borde.calidad = 'tienda.test', 82
    for s in (origen, borde):
        s.daemon_threads = True
        threading.Thread(target=s.serve_forever, daemon=True).start()

    def pedir(ruta):
        c = http.client.HTTPConnection('127.0.0.1', borde.server_address[1], timeout=20)
        c.request('GET', ruta)
        r = c.getresponse()
        res = r.getheader('Content-Type'), r.read()
        c.close()
        return res

    try:
        tipo, datos = pedir('/con.jpg')
        if tipo != 'image/webp' or datos != propia:
            mal('la tienda tiene su propia WebP (%d bytes) y sale otra cosa: %s de %d' % (len(propia), tipo, len(datos)))
        tipo, datos = pedir('/sin.jpg')
        if tipo != 'image/webp' or len(datos) >= len(jpg):
            mal('una foto sin WebP propia no sale convertida: %s de %d (JPG de %d)' % (tipo, len(datos), len(jpg)))
    finally:
        borde.shutdown()
        origen.shutdown()
    return True


configuracion()
if conversor():
    print('webp.py: respeta la WebP de la tienda, convierte la que no la tiene y la copia distingue por Accept')
else:
    print('webp: la configuración distingue por Accept (sin Pillow con WebP, el conversor no se ha probado aquí)')
