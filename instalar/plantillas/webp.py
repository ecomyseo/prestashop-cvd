#!/usr/bin/env python3
"""cvd: convierte a WebP al vuelo las imágenes JPG y PNG que le pide el borde de Nginx. El borde guarda el resultado.

Pide la misma dirección al origen y, si lo que llega es una imagen y en WebP pesa menos, devuelve la WebP con la misma
fecha de cambio; si no, la original. Solo usa un temporal privado si falta la longitud y se agotan las lecturas.
No modifica los ficheros de la tienda.

Entorno: CVD_ORIGEN=host:puerto  CVD_HOST=dominio  CVD_ESCUCHA=127.0.0.1:8097  CVD_WEBP_CALIDAD=80
"""
import http.client
import io
import os
import sys
import tempfile
import threading
import time
import warnings
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from PIL import Image, ImageOps

MAXIMO = 16 * 1024 * 1024
PNG_FOTO = 200 * 1024
Image.MAX_IMAGE_PIXELS = 40 * 1000 * 1000
# El tamaño se mira antes de abrirla entera (coste()): el aviso de Pillow solo llenaba el registro.
warnings.simplefilter('ignore', Image.DecompressionBombWarning)
# Lo que más espera una foto a que haya sitio para convertirla. Sin tope, con un robot pidiendo fotos, las peticiones se
# apilaban hasta agotar los ficheros abiertos y el borde dejaba de esperar a los 60 s (10/12/2026: 1.379 «Too many
# open files» en una hora y 3.563 fotos sin servir).
ESPERA = 8
# Fotos que se guardan enteras en memoria a la vez (16 MB cada una como mucho). Las demás pasan de largo sin convertir.
LECTURAS = threading.BoundedSemaphore(6)
# Una única descarga por bloques sin longitud, con un temporal de hasta 16 MiB y el mismo presupuesto de píxeles.
RESERVA = threading.BoundedSemaphore(1)
PASAN = ('Content-Type', 'Last-Modified', 'Cache-Control', 'Expires', 'ETag', 'Set-Cookie', 'Location')


class Presupuesto:
    """Cuántas fotos se convierten a la vez y cuántos píxeles hay abiertos en memoria. Lo que no cabe espera, como mucho
    los segundos que se le digan."""

    def __init__(self, huecos, pixeles):
        self.huecos = huecos
        self.pixeles = pixeles
        self.tope = pixeles
        self._cambio = threading.Condition()

    def entrar(self, coste, espera):
        limite = time.monotonic() + espera
        with self._cambio:
            while self.huecos < 1 or self.pixeles < coste:
                queda = limite - time.monotonic()
                if queda <= 0:
                    return False
                self._cambio.wait(queda)
            self.huecos -= 1
            self.pixeles -= coste
            return True

    def salir(self, coste):
        with self._cambio:
            self.huecos += 1
            self.pixeles += coste
            self._cambio.notify_all()


# Convertir gasta CPU: no más a la vez que procesadores menos uno, para no quitar sitio a la tienda. Y memoria: una foto
# abierta gasta unos 8 bytes por píxel entre la imagen, su copia girada y el codificador; 24 millones son unos 200 MB
# de los 384 del servicio. Sin ese tope, varias fotos grandes a la vez pasaban del límite y systemd lo mataba.
TURNO = Presupuesto(max(1, (os.cpu_count() or 2) - 1), 24 * 1000 * 1000)


def coste(datos, archivo=None):
    """Los píxeles que cuesta convertirla (un PNG, el triple: sin pérdidas gasta mucha más memoria), o None si no se puede
    o no cabría nunca. Pillow solo lee la cabecera: la foto no se descomprime."""
    try:
        with Image.open(archivo if archivo is not None else io.BytesIO(datos)) as im:
            ancho, alto = im.size
            png = im.format == 'PNG'
    except Exception as e:
        print('no se convierte: %s' % e, file=sys.stderr, flush=True)
        return None
    pixeles = ancho * alto * (3 if png else 1)
    if pixeles > TURNO.tope:
        print('no se convierte: %dx%d es demasiado grande' % (ancho, alto), file=sys.stderr, flush=True)
        return None
    return pixeles


def a_webp(datos, calidad, imagen=None):
    """La imagen en WebP, o None si no conviene (animada, ilegible o más grande que la original)."""
    try:
        im = imagen if imagen is not None else Image.open(io.BytesIO(datos))
        if getattr(im, 'is_animated', False):
            return None
        png = im.format == 'PNG'
        perfil = im.info.get('icc_profile')
        # La orientación de la cámara va en EXIF y la WebP se guarda sin él: se gira antes.
        im = ImageOps.exif_transpose(im)
        if im.mode == 'CMYK':
            im, perfil = im.convert('RGB'), None
        elif im.mode not in ('RGB', 'RGBA'):
            im = im.convert('RGBA' if 'A' in im.mode or 'transparency' in im.info else 'RGB')
        salida = io.BytesIO()
        extra = {'icc_profile': perfil} if perfil else {}
        # Un PNG suele ser un dibujo o un logotipo: sin pérdidas.
        im.save(salida, 'WEBP', quality=calidad, method=4, lossless=png, **extra)
        nuevo = salida.getvalue()
        # Salvo que sea una foto guardada como PNG (un cartel de 2 MB seguía en 1,5 MB sin pérdidas): si aún pesa y
        # con calidad 90 baja de la mitad, es una foto. Un dibujo ocupa menos sin pérdidas y no cambia.
        if png and len(nuevo) > PNG_FOTO:
            salida = io.BytesIO()
            im.save(salida, 'WEBP', quality=max(calidad, 90), method=4, **extra)
            if len(salida.getvalue()) < len(nuevo) // 2:
                nuevo = salida.getvalue()
    except Exception as e:
        print('no se convierte: %s' % e, file=sys.stderr, flush=True)
        return None
    return nuevo if len(nuevo) < len(datos) else None


class Conversor(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    timeout = 60

    def log_message(self, *argumentos):
        pass

    def do_GET(self):
        self.atender(True)

    def do_HEAD(self):
        self.atender(False)

    def al_origen(self):
        # El borde solo manda aquí a quien admite WebP, y hay que decírselo al origen: si la tienda ya tiene las suyas
        # (un módulo que deja «foto.jpg.webp» junto a la foto) las sirve él y no se vuelve a convertir el JPG.
        cabeceras = {'Host': self.server.dominio, 'Accept-Encoding': 'identity', 'Accept': 'image/webp,image/*,*/*;q=0.8'}
        # Solo conservamos el ETag del origen en las respuestas que no se han transformado.
        for nombre in ('If-None-Match', 'If-Modified-Since', 'X-Forwarded-Proto', 'X-Real-IP', 'X-Forwarded-For', 'User-Agent', 'X-Cvd-Clave'):
            if self.headers.get(nombre):
                cabeceras[nombre] = self.headers[nombre]
        return cabeceras

    def atender(self, con_cuerpo):
        # 12/12/2026: el cuerpo entero (hasta 16 MB) se leía antes de esperar turno, y con un robot pidiendo fotos grandes
        # se juntaban decenas en memoria (el servicio tiene un tope). Solo LECTURAS fotos a la vez se guardan enteras; el
        # resto pasa de largo, en trozos, y el borde no las guarda.
        sitio = LECTURAS
        if not sitio.acquire(blocking=False):
            self.pasar(con_cuerpo)
            return
        try:
            self.convertir(con_cuerpo)
        finally:
            sitio.release()

    def fallo_origen(self):
        self.send_response(502)
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', '0')
        self.end_headers()

    def sin_longitud(self, r, propias, con_cuerpo):
        """Validar antes de responder, sin retener otro cuerpo entero en la cola de memoria."""
        if not RESERVA.acquire(timeout=0.25):
            self.fallo_origen()
            return
        enviada = False
        try:
            with tempfile.TemporaryFile() as tmp:
                while True:
                    trozo = r.read(65536)
                    if not trozo:
                        break
                    if tmp.tell() + len(trozo) > MAXIMO:
                        raise ValueError('imagen de más de 16 MB')
                    tmp.write(trozo)
                largo = tmp.tell()
                if not r.chunked:
                    tmp.seek(0)
                    pixeles = coste(None, tmp)
                    if pixeles is None or not TURNO.entrar(pixeles, 0.25):
                        self.fallo_origen()
                        return
                    try:
                        tmp.seek(0)
                        with Image.open(tmp) as im:
                            im.load()
                    finally:
                        TURNO.salir(pixeles)
                tmp.seek(0)
                propias['Cache-Control'] = 'no-store'
                propias.pop('Expires', None)
                enviada = True
                self.send_response(203)
                for nombre, valor in propias.items():
                    self.send_header(nombre, valor)
                self.send_header('Content-Length', str(largo))
                self.end_headers()
                if con_cuerpo:
                    while True:
                        trozo = tmp.read(65536)
                        if not trozo:
                            break
                        self.wfile.write(trozo)
        except Exception as e:
            print('origen (reserva): %s' % e, file=sys.stderr, flush=True)
            if enviada:
                self.close_connection = True
            else:
                self.fallo_origen()
        finally:
            RESERVA.release()

    def pasar(self, con_cuerpo):
        maquina, puerto = self.server.origen
        conexion = http.client.HTTPConnection(maquina, puerto, timeout=30)
        try:
            try:
                conexion.request('GET', self.path, headers=self.al_origen())
                r = conexion.getresponse()
                estado = r.status
                propias = {n: r.getheader(n) for n in PASAN if r.getheader(n)}
                # Lo que dice pesar, ya interpretado por http.client (admite espacios); None si no lo dice.
                largo = r.length
            except Exception as e:
                print('origen: %s' % e, file=sys.stderr, flush=True)
                self.fallo_origen()
                return
            # Sin una longitud fiable no se puede avisar de un corte una vez enviadas las cabeceras.
            # Reutilizar la respuesta abierta si se libera un sitio, sin iniciar una séptima lectura en memoria.
            if estado == 200 and largo is None:
                sitio = LECTURAS
                if not sitio.acquire(timeout=0.25):
                    self.sin_longitud(r, propias, con_cuerpo)
                    return
                try:
                    self.leer(r, con_cuerpo)
                finally:
                    sitio.release()
                return
            foto = propias.get('Content-Type', '').split(';')[0] in ('image/jpeg', 'image/png')
            if estado == 200 and foto:
                estado = 203
                propias['Cache-Control'] = 'no-store'
                propias.pop('Expires', None)
            self.send_response(estado)
            for nombre, valor in propias.items():
                self.send_header(nombre, valor)
            if estado == 304:
                self.end_headers()
                return
            if largo is not None:
                self.send_header('Content-Length', str(largo))
            else:
                self.send_header('Connection', 'close')
                self.close_connection = True
            self.end_headers()
            if not con_cuerpo:
                return
            try:
                while True:
                    trozo = r.read(65536)
                    if not trozo:
                        break
                    self.wfile.write(trozo)
                if r.length:
                    raise ValueError('lectura incompleta: faltan %d bytes' % r.length)
            except Exception as e:
                # Ya se ha dicho cuánto iba a pesar: cortar la conexión es lo que hace saber que quedó a medias.
                print('origen (de paso): %s' % e, file=sys.stderr, flush=True)
                self.close_connection = True
        finally:
            conexion.close()

    def convertir(self, con_cuerpo):
        maquina, puerto = self.server.origen
        cabeceras = self.al_origen()
        conexion = http.client.HTTPConnection(maquina, puerto, timeout=30)
        try:
            conexion.request('GET', self.path, headers=cabeceras)
            r = conexion.getresponse()
        except Exception as e:
            conexion.close()
            print('origen: %s' % e, file=sys.stderr, flush=True)
            self.fallo_origen()
            return
        try:
            self.leer(r, con_cuerpo)
        finally:
            conexion.close()

    def leer(self, r, con_cuerpo):
        try:
            datos = r.read(MAXIMO + 1)
            if len(datos) > MAXIMO:
                raise ValueError('imagen de más de 16 MB')
            # 12/12/2026: si el origen corta a mitad, read() devuelve lo que llegó sin avisar y esa foto a medias se
            # convertía, salía con 200 y el borde la guardaba. r.length es lo que le falta según lo que el origen dijo
            # (un envío por trozos cortado ya lo avisa read() él solo).
            if r.status == 200 and r.length:
                raise ValueError('lectura incompleta: %d bytes, faltan %d' % (len(datos), r.length))
            sin_medida = r.length is None and not r.chunked
            estado = r.status
            propias = {n: r.getheader(n) for n in PASAN if r.getheader(n)}
        except Exception as e:
            print('origen: %s' % e, file=sys.stderr, flush=True)
            self.fallo_origen()
            return
        finally:
            r.close()
        foto = propias.get('Content-Type', '').split(';')[0] in ('image/jpeg', 'image/png')
        if estado == 200 and (foto or sin_medida):
            pixeles = coste(datos)
            if pixeles is not None and TURNO.entrar(pixeles, ESPERA):
                nuevo = None
                try:
                    if sin_medida:
                        # Validar y convertir con la misma imagen sin duplicar la decodificación.
                        with Image.open(io.BytesIO(datos)) as im:
                            im.load()
                            if foto:
                                nuevo = a_webp(datos, self.server.calidad, im)
                    elif foto:
                        nuevo = a_webp(datos, self.server.calidad)
                except Exception as e:
                    print('no está entera: %s' % e, file=sys.stderr, flush=True)
                    self.fallo_origen()
                    return
                finally:
                    TURNO.salir(pixeles)
                if nuevo is not None:
                    datos = nuevo
                    propias['Content-Type'] = 'image/webp'
                    # La huella del origen es la de la original: el borde revalida solo con la fecha.
                    propias.pop('ETag', None)
            elif sin_medida:
                # Si no se puede validar, ni el primer visitante ni la caché deben recibir una foto dudosa.
                self.fallo_origen()
                return
            elif pixeles is not None:
                # Sin sitio a tiempo: va la original, y el borde no la puede guardar, o se quedaría sin convertir un
                # mes. Las fotos de producto no miran Cache-Control y solo guardan las 200: de ahí el 203. El resto sí
                # lo mira, y el origen suele mandar max-age: de ahí el no-store. La próxima visita ya la recibe en WebP.
                estado = 203
                propias['Cache-Control'] = 'no-store'
                propias.pop('Expires', None)
        self.send_response(estado)
        for nombre, valor in propias.items():
            self.send_header(nombre, valor)
        if estado == 304:
            self.end_headers()
            return
        self.send_header('Content-Length', str(len(datos)))
        self.end_headers()
        if con_cuerpo:
            self.wfile.write(datos)


def direccion(texto):
    maquina, puerto = texto.rsplit(':', 1)
    return maquina.strip('[]'), int(puerto)


class Servidor(ThreadingHTTPServer):
    def handle_error(self, peticion, direccion_cliente):
        # Nginx cierra las conexiones que le sobran: no es un fallo y llenaba el registro de trazas.
        if not isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError)):
            super().handle_error(peticion, direccion_cliente)


def mas_ficheros():
    """Cada petición en curso tiene abiertos dos ficheros (la del borde y la del origen): los 1.024 que da systemd se
    quedaban cortos en cuanto llegaba un robot. Devuelve el límite que queda (None si el sistema no lo tiene)."""
    try:
        import resource
    except ImportError:
        return None
    blando, duro = resource.getrlimit(resource.RLIMIT_NOFILE)
    quiero = 65536 if duro == resource.RLIM_INFINITY else min(duro, 65536)
    if blando != resource.RLIM_INFINITY and blando < quiero:
        try:
            resource.setrlimit(resource.RLIMIT_NOFILE, (quiero, duro))
        except (ValueError, OSError) as e:
            print('no se suben los ficheros abiertos: %s' % e, file=sys.stderr, flush=True)
    return resource.getrlimit(resource.RLIMIT_NOFILE)[0]


def main():
    mas_ficheros()
    servidor = Servidor(direccion(os.environ.get('CVD_ESCUCHA', '127.0.0.1:8097')), Conversor)
    servidor.daemon_threads = True
    servidor.origen = direccion(os.environ['CVD_ORIGEN'])
    servidor.dominio = os.environ['CVD_HOST']
    servidor.calidad = int(os.environ.get('CVD_WEBP_CALIDAD', '80'))
    servidor.serve_forever()


if __name__ == '__main__':
    main()
