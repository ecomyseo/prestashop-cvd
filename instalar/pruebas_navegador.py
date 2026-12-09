#!/usr/bin/env python3
"""Prueba en un Chromium de verdad del punto 5 del optimizador (guiones y hoja tras el primer fotograma).

Sirve en 127.0.0.1 una página de prueba tal cual y arreglada por el optimizador, las abre con Playwright y exige:
el mismo orden de ejecución de guiones y manejadores (DOMContentLoaded, $(function…) al estilo jQuery, load,
window.onload) que la original, cero errores de JavaScript, la hoja completa aplicada y nada pendiente al acabar.
Dos casos: el evento load llega antes de que corra lo aplazado (página sin imágenes) y después (una imagen lenta).

Y el de la barrera (07/12/2026), con una hoja que tarda 0,9 s: el guion de la tienda ve la hoja entera, igual que sin el
optimizador; la cascada queda en su orden; lo de encima se pinta antes. La misma página sin la barrera tiene que fallar.

Necesita Playwright con Chromium (en el banco: /root/pw/bin/python pruebas_navegador.py). No se lanza en el equipo
de desarrollo: allí basta con pruebas_optimizador.py.
"""
import importlib.util
import os
import re
import sys
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location(
    'optimizador', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'plantillas', 'optimizador.py'))
o = importlib.util.module_from_spec(spec)
spec.loader.exec_module(o)

PNG = bytes.fromhex('89504e470d0a1a0a0000000d4948445200000001000000010806000000'
                    '1f15c4890000000d49444154789c6360000002000100e221bc330000000049454e44ae426082')
FICHEROS = {
    '/css/t.css': ('.x{color:rgb(1,2,3)}.z{color:rgb(4,5,6)}.fijo{position:fixed;top:0;left:0}'
                   + ''.join('.no%d{color:red}' % n for n in range(300))),
    '/js/d1.js': 'o("defer:"+(window.fin?"fin":"sin"));',
    '/themes/t/assets/cache/bottom-abc123.js': (
        'window.jq=1;window.tPie=performance.now();o("pie");'
        'document.addEventListener("DOMContentLoaded",function(){o("dcl-pie")});'
        'window.$ready=function(f){if(document.readyState!=="loading")setTimeout(f);'
        'else document.addEventListener("DOMContentLoaded",f)};'
        '$ready(function(){o("ready-pie:"+(window.fin?"fin":"sin"))});'
        'if(document.readyState==="complete")o("onload-directo");else window.onload=function(){o("onload")};'),
    '/js/fin.js': 'window.fin=1;o("fin");var z=document.createElement("div");z.className="z";z.id="zeta";'
                  'z.textContent="z";document.body.appendChild(z);'
                  # Un módulo que mete un aviso fijo en el pie: el cargador le quita content-visibility al pie.
                  'var f=document.createElement("b");f.className="fijo";f.id="fijo";f.textContent="aviso";'
                  'document.getElementById("footer").appendChild(f);',
}
PAGINA = ('<!DOCTYPE html><html><head><meta charset="utf-8"><title>prueba</title>'
          '<script>window.orden=[];function o(x){orden.push(x)}'
          'document.addEventListener("DOMContentLoaded",function(){o("dcl:"+(window.fin?"fin":"sin"))});'
          'window.addEventListener("load",function(){o("load:"+(window.fin?"fin":"sin"))});'
          'document.addEventListener("readystatechange",function(){o("rsc:"+document.readyState)});</script>'
          '<script src="/js/d1.js" defer></script><link rel="stylesheet" href="/css/t.css"></head>'
          '<body><p class="x" id="equis">Texto de la ficha</p>%s'
          '<section class="ps-categoryproducts" id="relacionados"><p>relacionados</p></section>'
          '<footer id="footer"><p>pie</p></footer><script>o("antes")</script>'
          '<script src="/themes/t/assets/cache/bottom-abc123.js"></script>'
          '<script>o("tras:"+(window.jq?"jq":"sin"));$ready(function(){o("ready-tras")});'
          'window.addEventListener("load",function(){o("load-tras")})</script>'
          '<script src="/js/fin.js"></script></body></html>')
SERVIDAS = {}

# El guion fabrica la clase en el momento: su regla no puede estar en lo crítico, solo en la hoja entera.
FICHEROS['/css/lenta.css'] = ('.x{color:rgb(1,2,3)}.sonda{height:77px}.mando{color:rgb(8,8,8)}'
                              + ''.join('.no%d{color:red}' % n for n in range(300)))
BARRERA = ('<!DOCTYPE html><html><head><meta charset="utf-8"><title>barrera</title>'
           '<script>window.mide=function(){var s=document.createElement("div");s.className="son"+"da";'
           'document.body.appendChild(s);var h=s.offsetHeight;s.remove();return h};'
           'document.addEventListener("DOMContentLoaded",function(){window.enDcl=mide()});</script>'
           '<link rel="stylesheet" href="/css/lenta.css"><style>.mando{color:rgb(7,7,7)}</style></head>'
           '<body><p class="x">Texto de encima</p><p class="mando" id="mando">manda el estilo de la página</p>'
           '<script>window.enGuion=mide();</script><p>debajo</p></body></html>')


class Servir(BaseHTTPRequestHandler):
    def log_message(self, *argumentos):
        pass

    def do_GET(self):
        ruta = self.path.split('?')[0]
        if ruta == '/css/lenta.css':
            time.sleep(0.9)
        if ruta == '/foto.png':
            time.sleep(3)
            datos, tipo = FOTO, 'image/png'
        elif ruta == '/css/huecos.css':
            time.sleep(0.3)
            datos, tipo = FICHEROS[ruta].encode(), 'text/css'
        elif ruta == '/lento.png':
            time.sleep(1.5)
            datos, tipo = PNG, 'image/png'
        elif ruta in SERVIDAS:
            datos, tipo = SERVIDAS[ruta].encode(), 'text/html; charset=utf-8'
        elif ruta in FICHEROS:
            datos = FICHEROS[ruta].encode()
            tipo = 'text/css' if ruta.endswith('.css') else 'application/javascript'
        else:
            self.send_response(404)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        self.send_response(200)
        self.send_header('Content-Type', tipo)
        self.send_header('Content-Length', str(len(datos)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(datos)


def traer(url, aceptar, borde=False):
    ruta = o.urlsplit(url).path
    if ruta not in FICHEROS:
        return 404, 'text/html', b''
    return 200, 'text/css' if ruta.endswith('.css') else 'application/javascript', FICHEROS[ruta].encode()


def barrera(navegador, maquina):
    fallos = []
    for tras_pintado in (True, False):
        modo = 'tras' if tras_pintado else 'sin-tras'
        pagina = o.Pagina(maquina, traer, 0, tras_pintado)
        arreglada = pagina.arreglar(BARRERA)
        rota = re.sub(r'<link[^>]*data-cvd-barrera[^>]*>', '', arreglada)
        if rota == arreglada or not any(h.startswith('css ') for h in pagina.hechos):
            return ['barrera/%s: el optimizador no difirió la hoja (%s)' % (modo, pagina.hechos)]
        vistos = {}
        for version, html in (('original', BARRERA), ('arreglada', arreglada), ('rota', rota)):
            SERVIDAS['/barrera-%s-%s.html' % (modo, version)] = html
            contexto = navegador.new_context()
            hoja = contexto.new_page()
            errores = []
            hoja.on('pageerror', lambda e, errores=errores: errores.append(str(e)))
            hoja.goto('http://%s/barrera-%s-%s.html' % (maquina, modo, version))
            hoja.wait_for_timeout(1000)
            vistos[version] = hoja.evaluate('''() => ({
                guion: window.enGuion, dcl: window.enDcl,
                mando: getComputedStyle(document.getElementById("mando")).color,
                medios: [...document.querySelectorAll('head link[rel="stylesheet"]')].map(x => x.media),
                copias: document.querySelectorAll("link[data-cvd-barrera]").length,
                fcp: (performance.getEntriesByName("first-contentful-paint")[0] || {}).startTime})''')
            vistos[version]['errores'] = errores
            contexto.close()
        a, b, r = vistos['original'], vistos['arreglada'], vistos['rota']
        print('barrera/%s: original %s\nbarrera/%s: arreglada %s\nbarrera/%s: rota %s' % (modo, a, modo, b, modo, r))
        for nombre in ('guion', 'dcl', 'mando', 'errores'):
            if a[nombre] != b[nombre]:
                fallos.append('barrera/%s: %s cambia: %s sin el optimizador, %s con él' % (modo, nombre, a[nombre], b[nombre]))
        if a['guion'] != 77 or b['copias'] or b['medios'] not in (['all'], ['']):
            fallos.append('barrera/%s: la hoja no queda en su sitio (%s)' % (modo, b))
        if not b['fcp'] or b['fcp'] >= 800 or b['fcp'] >= a['fcp']:
            fallos.append('barrera/%s: lo de encima no se pinta antes de que llegue la hoja (%s / %s)' % (modo, b['fcp'], a['fcp']))
        if r['guion'] == 77:
            fallos.append('barrera/%s: la prueba no caza una página sin barrera' % modo)
    return fallos


# Imágenes sin medidas que tardan: lo de debajo tiene que estar, antes de que lleguen, donde estará cuando lleguen.
def _png(ancho, alto):
    def trozo(nombre, datos):
        return len(datos).to_bytes(4, 'big') + nombre + datos + zlib.crc32(nombre + datos).to_bytes(4, 'big')
    return (b'\x89PNG\r\n\x1a\n' + trozo(b'IHDR', ancho.to_bytes(4, 'big') + alto.to_bytes(4, 'big') + b'\x08\x02\0\0\0')
            + trozo(b'IDAT', zlib.compress((b'\0' + b'\x80' * 3 * ancho) * alto)) + trozo(b'IEND', b''))


FOTO = _png(600, 400)
FICHEROS['/css/huecos.css'] = (
    'body{margin:0}.caja{width:300px}.caja img{max-width:100%;height:auto}.logo{height:40px}.tope{max-height:50px}'
    '.libre{width:auto;height:auto}.relleno{padding:10px;box-sizing:border-box;max-width:100%;height:auto}.junto{display:inline-block}'
    + ''.join('.no%d{color:red}' % n for n in range(300)))
HUECOS = ('<!DOCTYPE html><html><head><meta charset="utf-8"><title>huecos</title>'
          '<link rel="stylesheet" href="/css/huecos.css"></head><body>'
          '<div class="caja"><img src="/foto.png" alt="un banner"></div><p>1</p>'
          '<img class="logo" src="/foto.png" alt=""><span>2</span><p>3</p>'
          '<img class="tope" src="/foto.png"><p>4</p><div class="caja"><img class="relleno" src="/foto.png"></div><p>5</p>'
          '<img src="/foto.png" width="120"><p>6</p><img src="/foto.png" height="30"><span>7</span>'
          '<div class="junto caja"><img src="/foto.png"></div><span>8</span>'
          '<img class="libre" src="/foto.png" width="160" height="45"><p>9</p><img src="/foto.png" width="90" height="20">'
          '<p>10</p><div class="caja"><img src="/foto.png" width="900" height="100"></div><p>fin</p></body></html>')
CAJAS = ('() => [...document.querySelectorAll("img,p,span")].map(e => { const r = e.getBoundingClientRect();'
         ' return [r.left, r.top, r.width, r.height].map(Math.round) })')


def huecos(navegador, maquina):
    def traer_huecos(url, aceptar, borde=False):
        if o.urlsplit(url).path == '/foto.png':
            return 200, 'image/png', FOTO
        return traer(url, aceptar, borde)

    pagina = o.Pagina(maquina, traer_huecos, 0)
    arreglada = pagina.arreglar(HUECOS)
    if 'hueco 10' not in pagina.hechos or not any(h.startswith('css ') for h in pagina.hechos):
        return ['huecos: el optimizador no reservó los 10 huecos (%s)' % pagina.hechos]
    rota = re.sub(r'<style data-cvd-medidas>.*?</style>', '', arreglada, flags=re.S)
    SERVIDAS['/huecos-original.html'], SERVIDAS['/huecos-arreglada.html'] = HUECOS, arreglada
    SERVIDAS['/huecos-rota.html'] = rota
    fallos, vistos = [], {}
    for version in ('original', 'arreglada', 'rota'):
        contexto = navegador.new_context()
        hoja = contexto.new_page()
        errores = []
        hoja.on('pageerror', lambda e, errores=errores: errores.append(str(e)))
        hoja.goto('http://%s/huecos-%s.html' % (maquina, version), wait_until='commit')
        antes = None
        if version != 'original':
            hoja.wait_for_timeout(1800)  # La hoja (0,3 s) ya está; las fotos (3 s), no.
            antes = hoja.evaluate(CAJAS)
        hoja.wait_for_load_state('load')
        hoja.wait_for_timeout(300)
        vistos[version] = (antes, hoja.evaluate(CAJAS), hoja.evaluate('document.querySelectorAll("img[data-cvd-m]").length'),
                           errores)
        contexto.close()
    final = vistos['original'][1]
    antes, despues, marcas, errores = vistos['arreglada']
    if antes != final:
        fallos.append('huecos: antes de llegar las fotos no está como quedará\n  quedará: %s\n  antes:   %s' % (final, antes))
    if despues != final or marcas or errores:
        fallos.append('huecos: al cargar no queda como sin el optimizador (marcas %s, errores %s)\n  %s\n  %s'
                      % (marcas, errores, final, despues))
    if vistos['rota'][0] == final:
        fallos.append('huecos: la prueba no caza una página sin la reserva')
    return fallos


def main():
    from playwright.sync_api import sync_playwright
    servidor = ThreadingHTTPServer(('127.0.0.1', 0), Servir)
    puerto = servidor.server_address[1]
    threading.Thread(target=servidor.serve_forever, daemon=True).start()
    maquina = '127.0.0.1:%d' % puerto
    fallos = []
    for caso, imagen in (('rapida', ''), ('lenta', '<img src="/lento.png" width="1" height="1" alt="">')):
        original = PAGINA % imagen
        pagina = o.Pagina(maquina, traer, 0)
        arreglada = pagina.arreglar(original)
        if 'tras 4' not in pagina.hechos or o.COLA not in arreglada or 'abajo 2' not in pagina.hechos:
            fallos.append('%s: el optimizador no aplazó los 4 guiones ni puso content-visibility abajo (%s)'
                          % (caso, pagina.hechos))
        SERVIDAS['/original-%s.html' % caso] = original
        SERVIDAS['/arreglada-%s.html' % caso] = arreglada
    with sync_playwright() as p:
        navegador = p.chromium.launch()
        try:
            for caso in ('rapida', 'lenta'):
                vistos = {}
                for version in ('original', 'arreglada'):
                    contexto = navegador.new_context()
                    hoja = contexto.new_page()
                    errores = []
                    hoja.on('pageerror', lambda e, errores=errores: errores.append(str(e)))
                    hoja.goto('http://%s/%s-%s.html' % (maquina, version, caso))
                    hoja.wait_for_function('window.orden && orden.indexOf("load-tras") >= 0', timeout=20000)
                    hoja.wait_for_timeout(600)
                    vistos[version] = hoja.evaluate('''() => ({
                        orden: orden.slice(),
                        x: getComputedStyle(document.getElementById("equis")).color,
                        z: getComputedStyle(document.getElementById("zeta")).color,
                        pendientes: document.querySelectorAll('script[type="text/cvd-tras-pintado"]').length,
                        estado: document.readyState,
                        propio: Object.getOwnPropertyDescriptor(document, "readyState") !== undefined,
                        cv: [getComputedStyle(document.getElementById("relacionados")).contentVisibility,
                             getComputedStyle(document.getElementById("footer")).contentVisibility],
                        fijo: document.getElementById("fijo").getBoundingClientRect().top,
                        fcp: (performance.getEntriesByName("first-contentful-paint")[0] || {}).startTime,
                        pie: window.tPie})''')
                    vistos[version]['errores'] = errores
                    contexto.close()
                a, b = vistos['original'], vistos['arreglada']
                # readystatechange: la arreglada lo da una vez al liberar, con el estado de ese momento; aparte.
                sin_rsc = [[x for x in v['orden'] if not x.startswith('rsc:')] for v in (a, b)]
                if sin_rsc[0] != sin_rsc[1]:
                    fallos.append('%s: orden distinto\n  original:  %s\n  arreglada: %s' % (caso, *sin_rsc))
                if 'rsc:complete' not in b['orden'] or (caso == 'lenta' and 'rsc:interactive' not in b['orden']):
                    fallos.append('%s: readystatechange no llega a la arreglada: %s' % (caso, b['orden']))
                for v, nombre in ((a, 'original'), (b, 'arreglada')):
                    if v['errores']:
                        fallos.append('%s/%s: errores de JavaScript: %s' % (caso, nombre, v['errores']))
                    if v['x'] != 'rgb(1, 2, 3)' or v['z'] != 'rgb(4, 5, 6)':
                        fallos.append('%s/%s: la hoja no se aplica (x=%s z=%s)' % (caso, nombre, v['x'], v['z']))
                if a['cv'] != ['visible', 'visible'] or b['cv'] != ['auto', 'visible'] or a['fijo'] != 0 or b['fijo'] != 0:
                    fallos.append('%s: content-visibility debe quedarse en relacionados y soltarse en el pie, que lleva '
                                  'algo fijo (original %s %s, arreglada %s %s)' % (caso, a['cv'], a['fijo'], b['cv'], b['fijo']))
                if b['pendientes'] or b['estado'] != 'complete' or b['propio']:
                    fallos.append('%s: queda algo a medias (%s)' % (caso, b))
                print('%s: original %s\n%s: arreglada %s\n%s: primer pintado %s ms; paquete del pie %s ms (original %s / %s)'
                      % (caso, a['orden'], caso, b['orden'], caso, b['fcp'], b['pie'], a['fcp'], a['pie']))
            fallos += barrera(navegador, maquina)
            fallos += huecos(navegador, maquina)
        finally:
            navegador.close()
    servidor.shutdown()
    print('\n'.join(fallos) or 'navegador: todas las pruebas bien')
    return 1 if fallos else 0


if __name__ == '__main__':
    sys.exit(main())
