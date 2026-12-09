#!/usr/bin/env python3
"""cvd: convierte a WebP al vuelo las imágenes JPG y PNG que le pide el borde de Nginx. El borde guarda el resultado.

Pide la misma dirección al origen y, si lo que llega es una imagen y en WebP pesa menos, devuelve la WebP con la misma
fecha de cambio; si no, la original. No escribe nada en disco ni toca los ficheros de la tienda.

Entorno: CVD_ORIGEN=host:puerto  CVD_HOST=dominio  CVD_ESCUCHA=127.0.0.1:8097  CVD_WEBP_CALIDAD=80
"""
import http.client
import io
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from PIL import Image, ImageOps

MAXIMO = 16 * 1024 * 1024
PNG_FOTO = 200 * 1024
Image.MAX_IMAGE_PIXELS = 40 * 1000 * 1000
# Convertir gasta CPU: no más a la vez que procesadores menos uno, para no quitar sitio a la tienda.
TURNO = threading.Semaphore(max(1, (os.cpu_count() or 2) - 1))
PASAN = ('Content-Type', 'Last-Modified', 'Cache-Control', 'Expires', 'ETag', 'Set-Cookie', 'Location')


def a_webp(datos, calidad):
    """La imagen en WebP, o None si no conviene (animada, ilegible o más grande que la original)."""
    try:
        im = Image.open(io.BytesIO(datos))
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

    def atender(self, con_cuerpo):
        maquina, puerto = self.server.origen
        # El borde solo manda aquí a quien admite WebP, y hay que decírselo al origen: si la tienda ya tiene las suyas
        # (un módulo que deja «foto.jpg.webp» junto a la foto) las sirve él y no se vuelve a convertir el JPG.
        cabeceras = {'Host': self.server.dominio, 'Accept-Encoding': 'identity', 'Accept': 'image/webp,image/*,*/*;q=0.8'}
        for nombre in ('If-Modified-Since', 'X-Forwarded-Proto', 'X-Real-IP', 'X-Forwarded-For', 'User-Agent', 'X-Cvd-Clave'):
            if self.headers.get(nombre):
                cabeceras[nombre] = self.headers[nombre]
        conexion = http.client.HTTPConnection(maquina, puerto, timeout=30)
        try:
            conexion.request('GET', self.path, headers=cabeceras)
            r = conexion.getresponse()
            datos = r.read(MAXIMO + 1)
            if len(datos) > MAXIMO:
                raise ValueError('imagen de más de 16 MB')
            estado = r.status
            propias = {n: r.getheader(n) for n in PASAN if r.getheader(n)}
        except Exception as e:
            print('origen: %s' % e, file=sys.stderr, flush=True)
            self.send_response(502)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        finally:
            conexion.close()
        if estado == 200 and propias.get('Content-Type', '').split(';')[0] in ('image/jpeg', 'image/png'):
            with TURNO:
                nuevo = a_webp(datos, self.server.calidad)
            if nuevo is not None:
                datos = nuevo
                propias['Content-Type'] = 'image/webp'
                # La huella del origen es la de la original: el borde revalida solo con la fecha.
                propias.pop('ETag', None)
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


def main():
    servidor = Servidor(direccion(os.environ.get('CVD_ESCUCHA', '127.0.0.1:8097')), Conversor)
    servidor.daemon_threads = True
    servidor.origen = direccion(os.environ['CVD_ORIGEN'])
    servidor.dominio = os.environ['CVD_HOST']
    servidor.calidad = int(os.environ.get('CVD_WEBP_CALIDAD', '80'))
    servidor.serve_forever()


if __name__ == '__main__':
    main()
