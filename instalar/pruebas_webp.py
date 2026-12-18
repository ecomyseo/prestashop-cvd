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
import time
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
    # 12/12/2026: la 203 del conversor ocupado no recibía Cache-Control ni Vary (add_header sin «always»), y un 404 o un 502
    # heredaría la vida de un año del fichero. Y con el conversor devolviendo 502, la copia vieja se sigue sirviendo.
    imagenes = conf[conf.index('(jpe?g|png)$" {'):]
    imagenes = imagenes[:imagenes.index('location @cvd_@N@_directa')]
    for trozo in ('add_header Cache-Control $cvd_@N@_cc_img always;', 'add_header Vary "Accept" always;',
                  'proxy_cache_use_stale updating error timeout http_429 http_502;'):
        if trozo not in imagenes:
            mal('el bloque de imágenes de cvd-prestashop.conf no tiene: ' + trozo)
    if 'map $status $cvd_@N@_cc_img {\n    default "no-store";\n    ~^(200|206|304)$ $cvd_@N@_cc;\n}' not in conf:
        mal('falta el map que deja solo a la 200, 206 y 304 heredar la vida del fichero')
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
        protocol_version = 'HTTP/1.1'

        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path == '/condicional.jpg' and self.headers.get('If-None-Match') == '"propia"':
                self.send_response(304)
                self.send_header('ETag', '"propia"')
                self.end_headers()
                return
            suya = self.path == '/con.jpg' and 'image/webp' in self.headers.get('Accept', '')
            suya = suya or self.path.endswith('.webp')
            datos = propia if suya else jpg
            # /<cuánto llega>-<cómo se declara>.jpg: «corta» manda la mitad y cierra, «cabecera» solo 100 bytes; la
            # longitud va como número, con un espacio detrás, no va («sin») o la respuesta va por «trozos».
            cuanto, _, como = self.path[1:].partition('.')[0].partition('-')
            manda = {'corta': datos[:len(datos) // 2], 'cabecera': datos[:100]}.get(cuanto, datos)
            self.close_connection = True
            self.send_response(200)
            self.send_header('Content-Type', 'image/webp' if suya else 'image/jpeg')
            self.send_header('Connection', 'close')
            if como == 'trozos':
                self.send_header('Transfer-Encoding', 'chunked')
            elif como != 'sin':
                self.send_header('Content-Length', str(len(datos)) + (' ' if como == 'espacio' else ''))
            self.end_headers()
            if como != 'trozos':
                self.wfile.write(manda)
                return
            self.wfile.write(b'%x\r\n' % len(datos) + manda)
            if len(manda) == len(datos):
                self.wfile.write(b'\r\n0\r\n\r\n')

    origen = ThreadingHTTPServer(('127.0.0.1', 0), Origen)
    borde = ThreadingHTTPServer(('127.0.0.1', 0), webp.Conversor)
    borde.origen = ('127.0.0.1', origen.server_address[1])
    borde.dominio, borde.calidad = 'tienda.test', 82
    for s in (origen, borde):
        s.daemon_threads = True
        threading.Thread(target=s.serve_forever, daemon=True).start()

    def pedir(ruta, plazo=20, cabeceras=None):
        c = http.client.HTTPConnection('127.0.0.1', borde.server_address[1], timeout=plazo)
        pedir.cortada = False
        try:
            c.request('GET', ruta, headers=cabeceras or {})
            r = c.getresponse()
            try:
                cuerpo = r.read()
            except http.client.IncompleteRead as e:
                cuerpo, pedir.cortada = e.partial, True
            return r.status, r.getheader('Content-Type'), cuerpo, r.getheader('Cache-Control') or ''
        except OSError as e:
            mal('%s no contesta en %d s: %s' % (ruta, plazo, e))
        finally:
            c.close()

    try:
        _, tipo, datos, _ = pedir('/con.jpg')
        if tipo != 'image/webp' or datos != propia:
            mal('la tienda tiene su propia WebP (%d bytes) y sale otra cosa: %s de %d' % (len(propia), tipo, len(datos)))
        estado, tipo, datos, cc = pedir('/sin.jpg')
        if estado != 200 or tipo != 'image/webp' or len(datos) >= len(jpg) or 'no-store' in cc:
            mal('una foto sin WebP propia no sale convertida: %d %s de %d (JPG de %d)' % (estado, tipo, len(datos), len(jpg)))
        if pedir('/condicional.jpg', cabeceras={'If-None-Match': '"propia"'})[0] != 304:
            mal('no se revalida la WebP propia por su ETag')
        presupuesto(webp)
        ocupado(webp, pedir, jpg)
        grande(webp, pedir, jpg)
        incompleta(webp, pedir, borde)
        de_paso(webp, pedir, borde, jpg)
        cortes(webp, pedir, jpg, propia)
    finally:
        borde.shutdown()
        origen.shutdown()
    ficheros(webp)
    return True


def presupuesto(webp):
    """El reparto de huecos y píxeles: lo que no cabe espera lo que se le dice y nada más, y al salir se devuelve."""
    p = webp.Presupuesto(2, 100)
    if not p.entrar(60, 0) or p.entrar(60, 0.2):
        mal('el presupuesto deja abrir 120 millones de píxeles con 100')
    if not p.entrar(40, 0) or p.entrar(1, 0.2):
        mal('el presupuesto deja convertir tres fotos con dos huecos')
    p.salir(60)
    if not p.entrar(50, 0):
        mal('el presupuesto no devuelve los píxeles al salir')
    # Quien espera entra en cuanto otro sale, sin agotar su plazo.
    threading.Timer(0.3, p.salir, (50,)).start()
    antes = time.monotonic()
    if not p.entrar(50, 5) or time.monotonic() - antes > 2:
        mal('quien espera no entra cuando otro sale')


def ocupado(webp, pedir, jpg):
    """10/12/2026: con un robot pidiendo fotos, cada petición esperaba turno sin límite. El borde se cansaba a los 60 s,
    las esperas se apilaban y el conversor se quedó sin ficheros abiertos: 3.563 fotos sin servir en una hora."""
    turno, espera = webp.TURNO, webp.ESPERA
    webp.TURNO, webp.ESPERA = webp.Presupuesto(1, 24 * 1000 * 1000), 0.5
    try:
        webp.TURNO.entrar(1, 0)
        antes = time.monotonic()
        estado, tipo, datos, cc = pedir('/sin.jpg', plazo=10)
        if time.monotonic() - antes > 5:
            mal('con el conversor ocupado, la foto tarda %.1f s' % (time.monotonic() - antes))
        if estado != 203 or tipo != 'image/jpeg' or datos != jpg or 'no-store' not in cc:
            mal('con el conversor ocupado no sale la original sin guardar: %d %s %s' % (estado, tipo, cc))
        webp.TURNO.salir(1)
        estado, tipo, _, _ = pedir('/sin.jpg')
        if estado != 200 or tipo != 'image/webp':
            mal('libre otra vez, la foto no sale convertida: %d %s' % (estado, tipo))
        if webp.TURNO.huecos != 1 or webp.TURNO.pixeles != webp.TURNO.tope:
            mal('una conversión no devuelve su sitio: %d huecos, %d píxeles' % (webp.TURNO.huecos, webp.TURNO.pixeles))
    finally:
        webp.TURNO, webp.ESPERA = turno, espera


def grande(webp, pedir, jpg):
    """Una foto que no cabe nunca no se intenta (systemd mataba el conversor por memoria): va la original, y esa sí se
    guarda, que mañana tampoco cabrá."""
    turno = webp.TURNO
    webp.TURNO = webp.Presupuesto(2, 10000)
    try:
        estado, tipo, datos, cc = pedir('/sin.jpg')
        if estado != 200 or tipo != 'image/jpeg' or datos != jpg or 'no-store' in cc:
            mal('una foto demasiado grande no sale tal cual: %d %s %s' % (estado, tipo, cc))
        if webp.TURNO.huecos != 2 or webp.TURNO.pixeles != 10000:
            mal('una foto demasiado grande ocupa sitio en el conversor')
    finally:
        webp.TURNO = turno


def incompleta(webp, pedir, borde):
    """12/12/2026: una foto que el origen corta a mitad (dice 175.866 bytes y manda 87.933) se convertía, salía con 200 y
    Nginx la guardaba: la mitad de la foto, para todos, durante días. Ahora es un 502, que el borde no guarda."""
    estado, _, datos, cc = pedir('/corta-numero.jpg')
    if estado != 502 or datos:
        mal('una foto cortada por el origen sale con %d y %d bytes en vez de un 502 vacío' % (estado, len(datos)))
    if 'max-age' in cc:
        mal('el 502 de una foto cortada se puede guardar: ' + cc)
    # Entera después de la cortada: la siguiente petición vuelve a funcionar y el sitio de lectura se devolvió.
    estado, tipo, _, _ = pedir('/sin.jpg')
    if estado != 200 or tipo != 'image/webp':
        mal('tras una foto cortada, la siguiente no sale convertida: %d %s' % (estado, tipo))


def de_paso(webp, pedir, borde, jpg):
    """12/12/2026: el cuerpo entero se leía antes de esperar turno. Con las lecturas agotadas la foto pasa de largo, en
    trozos, sin guardarse en el conversor y sin que el borde la pueda guardar."""
    lecturas = webp.LECTURAS
    webp.LECTURAS = webp.threading.BoundedSemaphore(1)
    try:
        webp.LECTURAS.acquire()
        estado, tipo, datos, cc = pedir('/sin.jpg')
        if estado != 203 or tipo != 'image/jpeg' or datos != jpg or 'no-store' not in cc:
            mal('con las lecturas agotadas la foto no pasa tal cual sin guardar: %d %s %s' % (estado, tipo, cc))
        estado, _, datos, _ = pedir('/corta-numero.jpg')
        if estado == 200 and len(datos) == len(jpg):
            mal('una foto cortada que pasa de largo sale como si estuviera entera')
        webp.LECTURAS.release()
        if not webp.LECTURAS.acquire(blocking=False):
            mal('pasar de largo ocupa un sitio de lectura')
        webp.LECTURAS.release()
        estado, tipo, _, _ = pedir('/sin.jpg')
        if estado != 200 or tipo != 'image/webp':
            mal('con lecturas libres la foto no sale convertida: %d %s' % (estado, tipo))
        # El cliente ya tiene la respuesta cuando el servidor aún está devolviendo el sitio: se espera un poco.
        for _ in range(50):
            if webp.LECTURAS.acquire(blocking=False):
                break
            time.sleep(0.05)
        else:
            mal('convertir no devuelve su sitio de lectura')
    finally:
        webp.LECTURAS = lecturas


def cortes(webp, pedir, jpg, propia):
    """12/12/2026, seguimiento: media foto seguía guardándose si la longitud acababa en un espacio o no venía. Ninguna
    respuesta que el borde pueda guardar (200) puede ser una foto a medias, y la entera se sigue guardando aunque el
    origen no diga cuánto pesa."""
    medidas = ('numero', 'espacio', 'sin', 'trozos')
    for como in medidas:
        estado, tipo, datos, cc = pedir('/entera-%s.jpg' % como)
        if estado != 200 or tipo != 'image/webp' or len(datos) >= len(jpg) or 'no-store' in cc:
            mal('foto entera (%s) no sale convertida: %d %s %s' % (como, estado, tipo, cc))
        estado, _, datos, cc = pedir('/corta-%s.jpg' % como)
        if estado != 502 or datos:
            mal('foto cortada (%s) sale con %d y %d bytes en vez de un 502 vacío' % (como, estado, len(datos)))
    estado, tipo, datos, cc = pedir('/entera-sin.webp')
    if estado != 200 or datos != propia:
        mal('la WebP de la tienda sin longitud no sale tal cual: %d %s' % (estado, tipo))
    for ruta in ('/corta-sin.webp', '/corta-numero.webp', '/cabecera-sin.jpg'):
        estado, _, _, cc = pedir(ruta)
        if estado != 502 and (estado != 203 or 'no-store' not in cc):
            mal('%s se puede guardar a medias: %d %s' % (ruta, estado, cc))
    lecturas = webp.LECTURAS
    webp.LECTURAS = webp.threading.BoundedSemaphore(1)
    webp.LECTURAS.acquire()
    try:
        for como in ('numero', 'espacio'):
            estado, _, datos, cc = pedir('/entera-%s.jpg' % como)
            if estado != 203 or datos != jpg or 'no-store' not in cc or pedir.cortada:
                mal('de paso, la foto entera (%s) no sale tal cual: %d %s' % (como, estado, cc))
            estado, _, datos, cc = pedir('/corta-%s.jpg' % como)
            if estado == 200 or 'no-store' not in cc:
                mal('de paso, la foto cortada (%s) se puede guardar: %d %s' % (como, estado, cc))
            # Con la longitud declarada, además, quien la recibe tiene que notar que le falta un trozo.
            if como in ('numero', 'espacio') and not pedir.cortada:
                mal('de paso, la foto cortada (%s) sale como si estuviera entera' % como)
        for ext in ('jpg', 'webp'):
            for modo in ('sin', 'trozos'):
                for parte in ('entera', 'corta'):
                    ruta = '/%s-%s.%s' % (parte, modo, ext)
                    estado, _, datos, cc = pedir(ruta)
                    esperado = jpg if ext == 'jpg' else propia
                    if parte == 'entera' and (estado != 203 or datos != esperado or 'no-store' not in cc):
                        mal('la reserva no entrega el original completo de ' + ruta)
                    if parte == 'corta' and (estado != 502 or datos or 'no-store' not in cc):
                        mal('sin sitio ni longitud fiable, %s devuelve %d y %d bytes' % (ruta, estado, len(datos)))
        with webp.RESERVA:
            estado, _, datos, cc = pedir('/entera-sin.jpg')
            if estado != 502 or datos or 'no-store' not in cc:
                mal('sin reserva tiene que rechazar la descarga sin almacenar nada')
        # La lectura se libera durante la espera. Se aprovecha la misma descarga sin consumir otro turno.
        temporizador = webp.threading.Timer(0.06, webp.LECTURAS.release)
        temporizador.start()
        estado, tipo, datos, _ = pedir('/entera-sin.jpg')
        temporizador.join()
        if estado != 200 or tipo != 'image/webp' or not datos:
            mal('una lectura liberada a tiempo no recupera la foto sin longitud')
    finally:
        webp.LECTURAS = lecturas


def ficheros(webp):
    """Los 1.024 ficheros abiertos que da systemd se quedaban cortos: el conversor sube su límite al arrancar."""
    import types
    pedido = []
    falso = types.SimpleNamespace(RLIMIT_NOFILE=7, RLIM_INFINITY=-1, getrlimit=lambda r: (1024, 524288),
                                  setrlimit=lambda r, v: pedido.append(v))
    real = sys.modules.get('resource')
    sys.modules['resource'] = falso
    try:
        webp.mas_ficheros()
    finally:
        if real is None:
            del sys.modules['resource']
        else:
            sys.modules['resource'] = real
    if pedido != [(65536, 524288)]:
        mal('el conversor no sube su límite de ficheros abiertos: %s' % pedido)
    if real is not None:
        blando, duro = real.getrlimit(real.RLIMIT_NOFILE)
        if webp.mas_ficheros() < min(duro, 65536):
            mal('el conversor no consigue subir su límite de ficheros abiertos')


configuracion()
if conversor():
    print('webp.py: respeta la WebP de la tienda, convierte la que no la tiene, no espera sin límite ni abre fotos que '
          'no caben, sube sus ficheros abiertos y la copia distingue por Accept')
else:
    print('webp: la configuración distingue por Accept (sin Pillow con WebP, el conversor no se ha probado aquí)')
