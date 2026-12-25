#!/usr/bin/env python3
"""Pruebas del optimizador de páginas: qué reglas de la hoja entran en lo crítico. python3 pruebas_optimizador.py"""
import importlib.util
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

spec = importlib.util.spec_from_file_location(
    'optimizador', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'plantillas', 'optimizador.py'))
o = importlib.util.module_from_spec(spec)
original = os.environ.pop('CVD_OPT_CARGA', None)
try:
    estable = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(estable)
    os.environ['CVD_OPT_CARGA'] = '1'
    spec.loader.exec_module(o)
finally:
    if original is None:
        os.environ.pop('CVD_OPT_CARGA', None)
    else:
        os.environ['CVD_OPT_CARGA'] = original

HTML = '''<!DOCTYPE html><html lang="es"><head><title>x</title>
<noscript><div class="sin-js"></div></noscript></head>
<body class="ficha">
<div class="a"><p>texto<span class="b">uno</span></p></div>
<h1 id="titulo"></h1><p class="x">dos</p>
<p>abierto<div class="d"></div>
<ul><li class="i1">uno<li class="i2">dos</ul>
<div class="modal" aria-hidden="true"><div class="w-1/2"></div></div>
<input type="text" name="q"><a href="/">enlace</a>
<template><div class="plantilla"></div></template>
<svg><path class="trazo"/><circle class="circulo"/></svg>
<script>var c = "show";</script>
</body></html>'''

c = o.Criterio(HTML, o.palabras_en_linea(HTML))
fallos = []

# Debe conservar la última posición y no mezclar los contextos de dos reglas.
ejemplo = '.a{color:red}.b{color:blue}.a{color:red}@media screen{.a{color:red}}'
if o.critico(o.trocear(ejemplo), o.Criterio(HTML, set()), 'https://tienda.test/a.css', 'tienda.test') != ejemplo[13:]:
    fallos.append('CSS repetido y orden de la cascada')
anticipo = o.Pagina('tienda.test', None, 0)
caso = ('<head><style data-cvd-critico>@font-face{font-family:fontello;src:url("/themes/panda/a.woff2")}'
        '</style></head><body><img fetchpriority="high" src="/foto.jpg"></body>')
if (estable.CARGA or not o.CARGA or estable.Pagina('tienda.test', None, 0).anticipar(caso) != caso
        or estable.critico(estable.trocear(ejemplo), estable.Criterio(HTML, set()),
                           'https://tienda.test/a.css', 'tienda.test') != ejemplo
        or 'function vigila(){suelta();' not in estable.GUARDIA or 'if(!F)return;' not in o.GUARDIA):
    fallos.append('Se han mezclado los modos de carga')
primera = anticipo.anticipar(caso)
if primera.count('data-cvd-anticipo') != 2 or anticipo.anticipar(primera) != primera:
    fallos.append('anticipos duplicados o ausentes')
for variante in ['srcset="/otra.jpg 2x"', 'loading="lazy"', 'crossorigin', 'referrerpolicy="no-referrer"']:
    if 'as="image"' in anticipo.anticipar(caso.replace('<img ', '<img ' + variante + ' ')):
        fallos.append('variante de imagen alterada ' + variante)
for variante in ['//otra.test/foto.jpg', 'data:image/png;base64,AAAA', '/foto.jpg?x=3']:
    if 'as="image"' in anticipo.anticipar(caso.replace('/foto.jpg', variante)):
        fallos.append('ruta de imagen inadecuada')
if 'as="image"' in anticipo.anticipar(caso.replace('<img', '<picture><source srcset="/a.webp"><img')):
    fallos.append('la fuente de picture tiene prioridad')
if anticipo.arreglar(caso, 'default-src self') != caso:
    fallos.append('una página con CSP debe quedar intacta')


def debe(selector, esperado):
    if c.casa(selector) != esperado:
        fallos.append('%s debería dar %s' % (selector, esperado))


for selector in ('.a .b', 'div > p > .b', 'h1 + .x', '#titulo ~ p', '.i1 + .i2', '.modal.show', ':root',
                 'html body.ficha', '.a:not(.b)', ':not(.zzz)', '[data-x], a', 'input[type="TEXT" i]', '[name=q]',
                 '.w-1\\/2', '.trazo + .circulo', '.a::before', '& .b', 'svg|a', 'p:first-child', '*'):
    debe(selector, True)
for selector in ('.b .a', '.x + h1', 'p .d', '.i1 .i2', '.show', '.toast.show', '.sin-js', '.plantilla', 'a:hover',
                 '.a:focus-within .b', 'input[type=checkbox]', '[data-nada]', '#otro', 'table td', '.trazo .circulo'):
    debe(selector, False)

piezas = o.trocear('@font-face{font-family:A;src:url(data:font/woff2;base64,%s)}'
                   '@font-face{font-family:B;src:url(/b.woff2)}.a{color:red}.no{color:blue}'
                   '@media (min-width:1px){.b{top:0}.no{top:1px}}a:hover{color:green}' % ('A' * 3000))
css = o.critico(piezas, c, 'https://tienda.test/temas/t.css', 'tienda.test')
for dentro in ('font-family:B', '.a{color:red}', '.b{top:0}'):
    if dentro not in css:
        fallos.append('falta en lo crítico: ' + dentro)
for fuera in ('font-family:A', '.no{', 'a:hover'):
    if fuera in css:
        fallos.append('sobra en lo crítico: ' + fuera)

# Animaciones: entran las que se usan, y las que nadie nombra no cuestan una expresión sobre toda la hoja cada una.
piezas = o.trocear('.a{animation:late 1s}@keyframes late{to{top:0}}@keyframes lat{to{top:1px}}'
                   + ''.join('@keyframes sobra%d{to{top:0}}' % i for i in range(300)))
busca, veces = o.re.search, []
o.re.search = lambda *a, **k: (veces.append(1), busca(*a, **k))[1]
try:
    css = o.critico(piezas, c, 'https://tienda.test/temas/t.css', 'tienda.test')
finally:
    o.re.search = busca
if '@keyframes late{' not in css or '@keyframes lat{' in css or 'sobra' in css:
    fallos.append('animaciones: no entran solo las usadas')
if len(veces) > 5:
    fallos.append('animaciones: %d búsquedas para una sola usada' % len(veces))

# Guiones de <head>: dentro solo los pequeños, de la tienda, que paran el pintado y no rompen el <script>.
FICHEROS = {'/js/cabeza.js': 'window.a = 1;', '/js/diferido.js': 'window.b = 2;', '/js/cierra.js': 'x("</script>");',
            '/js/grande.js': 'var g = 0;' + ' ' * o.GUION_DENTRO, '/js/pie.js': 'window.p = 3;'}


def traer(url, aceptar, borde=False):
    ruta = o.urlsplit(url).path  # También sirve el de otra.test: quien no debe pedirlo es el optimizador.
    if ruta not in FICHEROS:
        return 404, 'text/html', b''
    return 200, 'text/css' if ruta.endswith('.css') else 'application/javascript', FICHEROS[ruta].encode()


PAGINA = ('<html><head><script src="/js/cabeza.js"></script><script src="/js/diferido.js" defer></script>'
          '<script src="/js/cierra.js"></script><script src="/js/grande.js"></script>'
          '<script src="https://otra.test/js/cabeza.js"></script></head>'
          '<body><script src="/js/pie.js"></script></body></html>')
nuevo = o.Pagina('tienda.test', traer, 0).arreglar(PAGINA)
for dentro in ('<script data-cvd-src="/js/cabeza.js">window.a = 1;</script>', '<script src="/js/diferido.js" defer>',
               '<script src="/js/cierra.js">', '<script src="/js/grande.js">',
               '<script src="https://otra.test/js/cabeza.js">', '<script src="/js/pie.js">'):
    if dentro not in nuevo:
        fallos.append('guiones: falta ' + dentro)
if o.Pagina('tienda.test', traer, 0).arreglar(PAGINA, "script-src 'self'") != PAGINA:
    fallos.append('con CSP en la cabecera la página debe salir tal cual')
con_meta = PAGINA.replace('<head>', '<head><meta http-equiv="Content-Security-Policy" content="default-src \'self\'">')
if o.Pagina('tienda.test', traer, 0).arreglar(con_meta) != con_meta:
    fallos.append('con CSP en un <meta> la página debe salir tal cual')

# Fuentes: con los estilos dentro, fuera los preload de fuentes de <head>; los iconos por ligaduras, font-display:block.
CRITICO = ('<style data-cvd-critico>@font-face{font-display:swap;font-family:Material Icons;src:url(/i.woff2)}'
           '@font-face{font-family:"Texto";src:url(/t.woff2)}.material-icons{font-family:Material Icons,sans-serif;'
           'font-feature-settings:"liga";width:1em}.texto{font-family:Texto}</style>')
FUENTES = ('<html><head>%s<link rel="preload" href="/i.woff2" as="font" crossorigin>'
           '<link rel="preload" as="font" type="font/woff2" href="/t.woff2" crossorigin>'
           '<link rel="preload" href="/h.css" as="style"><noscript><link rel="preload" href="/n.woff2" as="font"></noscript>'
           '</head><body><link rel="preload" href="/b.woff2" as="font"></body></html>')
nuevo = o.Pagina('tienda.test', traer, 0).fuentes(FUENTES % CRITICO)
for fuera in ('/i.woff2" as="font"', 'href="/t.woff2"'):
    if fuera in nuevo:
        fallos.append('fuentes: sobra ' + fuera)
for dentro in ('<link rel="preload" href="/h.css" as="style">', '<link rel="preload" href="/n.woff2" as="font">',
               '<link rel="preload" href="/b.woff2" as="font">',
               '<style data-cvd-fuentes>@font-face{font-display:block;font-family:Material Icons;src:url(/i.woff2)}'
               '</style></head>'):
    if dentro not in nuevo:
        fallos.append('fuentes: falta ' + dentro)
if nuevo.count('@font-face') != 3 or 'font-display:block;font-family:"Texto"' in nuevo:
    fallos.append('fuentes: solo la fuente de iconos pasa a font-display:block')
if o.Pagina('tienda.test', traer, 0).fuentes(FUENTES % '') != FUENTES % '':
    fallos.append('fuentes: sin los estilos dentro, los preload de fuentes se quedan')
FICHEROS['/css/t.css'] = ('@font-face{font-display:swap;font-family:Material Icons;src:url(/i.woff2)}'
                          '.material-icons{font-family:Material Icons;font-feature-settings:"liga"}'
                          + ''.join('.no%d{color:red}' % n for n in range(300)))
ENTERA = ('<html><head><link rel="preload" href="/i.woff2" as="font" crossorigin><link rel="stylesheet" href="/css/t.css">'
          '</head><body><i class="material-icons">shopping_cart</i></body></html>')
nuevo = o.Pagina('tienda.test', traer, 0).arreglar(ENTERA)
if 'as="font"' in nuevo or '<style data-cvd-fuentes>' not in nuevo:
    fallos.append('fuentes: arreglar() no quita el preload de la fuente ni bloquea los iconos')
if o._bloquear('@font-face{font-family:X;src:url(/x.woff2)}') != '@font-face{font-display:block;font-family:X;src:url(/x.woff2)}':
    fallos.append('fuentes: una @font-face sin font-display también pasa a block')

# Tras el primer fotograma (punto 5): desde el paquete del pie, y los defer, esperan al cargador. La hoja completa no
# espera: va con media="print" y una copia suya, la barrera, para al primer guion del <body> hasta que llega.
FICHEROS.update({'/themes/t/assets/cache/bottom-abc123.js': 'window.jq = 1;', '/js/despues.js': 'window.d = 4;',
                 '/js/escribe.js': 'document.write("x");', '/themes/core.js': 'window.core = 1;'})
BOTTOM = '<script src="/themes/t/assets/cache/bottom-abc123.js" integrity="sha-x" crossorigin="anonymous"></script>'
TRAS = ('<html><head><script src="/js/cabeza.js"></script><script src="/js/diferido.js" defer></script>'
        '<link rel="stylesheet" href="/css/t.css"></head><body><p>hola</p>'
        '<script src="/js/antes.js" async></script><script>var antes = 1;</script>%s'
        '<script>prestashop.on("x", f);</script><script src="/js/tarde.js" async></script>'
        '<script type="application/ld+json">{}</script>'
        '<noscript><script src="/js/despues.js"></script></noscript><script src="/js/despues.js"></script>%s</body></html>')


def tras(html, tras_pintado=True):
    pagina = o.Pagina('tienda.test', traer, 0, tras_pintado)
    return pagina.arreglar(html), pagina.hechos


muestra = (TRAS % (BOTTOM, '<script src="/js/despues.js"></script>')).replace(
    '<body>', '<body id="category"><!-- kiwik.infinitescroll.VERSION -->')
for motor, cuenta in ((estable, 4), (o, 3)):
    salida = motor.Pagina('tienda.test', traer, 0, True).arreglar(muestra)
    if (salida.count('as="script"') != cuenta or (motor.LISTADO in salida) != motor.CARGA
            or salida.count('data-cvd-diferido="/js/despues.js"') != 2):
        fallos.append('Precargas y listado según el modo de carga')

nuevo, hechos = tras(TRAS % (BOTTOM, ''))
for dentro in ('<script type="text/cvd-tras-pintado" data-cvd-diferido="/themes/t/assets/cache/bottom-abc123.js" '
               'integrity="sha-x" crossorigin="anonymous"></script>',
               '<script type="text/cvd-tras-pintado">prestashop.on("x", f);</script>',
               '<script type="text/cvd-tras-pintado" data-cvd-diferido="/js/diferido.js" data-cvd-defer></script>',
               '<script type="text/cvd-tras-pintado" data-cvd-diferido="/js/despues.js"></script>',
               '<script src="/js/antes.js" async></script>', '<script>var antes = 1;</script>',
               '<script src="/js/tarde.js" async></script>',
               '<script type="application/ld+json">{}</script>', '<noscript><script src="/js/despues.js"></script>',
               '<link rel="stylesheet" href="/css/t.css" media="print" data-cvd-hoja="all" fetchpriority="low">',
               '<link rel="stylesheet" href="/css/t.css" data-cvd-barrera fetchpriority="low">' + o.HOJAS_PUESTAS):
    if dentro not in nuevo:
        fallos.append('tras el pintado: falta ' + dentro)
# Los aplazados se piden justo detrás de la barrera (un móvil lento enseñaba el aviso de cookies más tarde que sin el
# sistema), con los mismos atributos que el guion para que no se bajen dos veces. Van en un <template>: como enlaces
# sueltos el navegador los pedía a la vez que la hoja y el primer pintado de la portada salía medio segundo más tarde.
PRECARGAS = ('<template data-cvd-precargas>'
             '<link rel="preload" as="script" href="/js/diferido.js">'
             '<link rel="preload" as="script" href="/themes/t/assets/cache/bottom-abc123.js" integrity="sha-x" '
             'crossorigin="anonymous">'
             '<link rel="preload" as="script" href="/js/despues.js">'
             '</template>')
if o.HOJAS_PUESTAS + PRECARGAS + o.PRECARGAR not in nuevo or nuevo.count('as="script"') != 3 \
        or o.CARGADOR + '</body>' not in nuevo:
    fallos.append('tras el pintado: las precargas van en su <template> y se piden justo detrás de la barrera')
if 'importNode(p.content' not in o.PRECARGAR or 'template[data-cvd-precargas]' not in o.PRECARGAR:
    fallos.append('tras el pintado: hay que pedir lo que hay en el <template> de precargas')
# Con un guion arriba la barrera queda a media página: las precargas van con ella, sin esperar a leer lo demás.
temprano, _ = tras((TRAS % (BOTTOM, '')).replace('<p>hola</p>', '<script>medir(document.body.offsetWidth)</script><p>hola</p>'))
if o.HOJAS_PUESTAS + '<template data-cvd-precargas>' not in temprano \
        or not 0 < temprano.find(o.PRECARGAR) < temprano.find('<p>hola</p>'):
    fallos.append('tras el pintado: las precargas se piden detrás de la barrera, no al final de la página')
if 'tras 4' not in hechos or nuevo.count('<script type="text/cvd-tras-pintado"') != 4 or "this.rel='stylesheet'" in nuevo:
    fallos.append('tras el pintado: deben esperar 4 guiones y la hoja, sin el onload de antes (%s)' % hechos)
if nuevo.find('<script') != nuevo.find(o.COLA) or nuevo.count(o.COLA) != 1 or nuevo.count(o.CARGADOR) != 1:
    fallos.append('tras el pintado: la cola va una vez y antes del primer <script>, y el cargador una vez')
nuevo, hechos = tras(TRAS % ('<script src="/themes/core.js"></script>', ''))
if '<script type="text/cvd-tras-pintado" data-cvd-diferido="/themes/core.js"></script>' not in nuevo:
    fallos.append('tras el pintado: sin el paquete del pie, core.js también marca el comienzo')
for motivo, pagina in (('un guion de otro sitio', TRAS % (BOTTOM, '<script src="https://otra.test/js/despues.js"></script>')),
                       ('document.write en línea', TRAS % (BOTTOM, '<script>document.write("x")</script>')),
                       ('document.write en un fichero', TRAS % (BOTTOM, '<script src="/js/escribe.js"></script>')),
                       ('un fichero que no llega', TRAS % (BOTTOM, '<script src="/js/no-existe.js"></script>')),
                       ('el paquete del pie en <head>', TRAS.replace('</head>', BOTTOM + '</head>') % ('', ''))):
    nuevo, hechos = tras(pagina)
    if '<script type="text/cvd-tras-pintado"' in nuevo or o.COLA in nuevo or o.CARGADOR + '</body>' not in nuevo \
            or 'data-cvd-hoja' not in nuevo or 'as="script"' in nuevo:
        fallos.append('tras el pintado: con %s no se aplaza ningún guion, pero la hoja sí' % motivo)
nuevo, hechos = tras(TRAS % (BOTTOM, ''), False)
if 'cvd-tras-pintado' in nuevo or 'data-cvd-cargador' in nuevo or o.COLA in nuevo or o.HOJAS_PUESTAS not in nuevo \
        or 'data-cvd-barrera' not in nuevo:
    fallos.append('tras el pintado: con CVD_OPT_TRAS_PINTADO=0, la hoja con su barrera y ningún guion aplazado')
nuevo, hechos = tras((TRAS % (BOTTOM, '')).replace('</body></html>', ''))
if 'cvd-tras-pintado' in nuevo or 'data-cvd' in nuevo.replace('data-cvd-src', '') \
        or '<link rel="stylesheet" href="/css/t.css">' not in nuevo:
    fallos.append('tras el pintado: sin </body> no hay dónde poner la barrera, así que la hoja se queda como estaba')

# La barrera (07/12/2026): sin ella el JavaScript de la tienda corría solo con los estilos críticos y la página saltaba.
# Va delante del primer guion del <body> que mira la página, y ni los comentarios ni las cadenas cuentan como etiquetas.
ENLACE = '<link rel="stylesheet" href="/css/t.css">'
COPIA = '<link rel="stylesheet" href="/css/t.css" data-cvd-barrera fetchpriority="low">'
DATOS = '<script>window.dataLayer = window.dataLayer || []; dataLayer.push({"event": "ver"});</script>'
TRAMPAS = ('<!-- <script>vieja()</script> --><script type="application/json">{"a": "<svg><script><link></head></body>"}'
           '</script><noscript><script>sin()</script></noscript><template><script>t()</script></template>')
REAL = '<script>document.querySelector("p").offsetHeight;</script>'
nuevo = tras('<html><head>%s</head><body><p>a</p>%s%s<p>b</p>%s<p>c</p></body></html>' % (ENLACE, TRAMPAS, DATOS, REAL))[0]
if nuevo.count(COPIA) != 1 or COPIA + o.HOJAS_PUESTAS + REAL not in nuevo or TRAMPAS + DATOS not in nuevo:
    fallos.append('barrera: no va justo delante del primer guion que mira la página')
nuevo = tras('<html><head>%s</head><body><svg><script>document.title</script></svg></body></html>' % ENLACE)[0]
if COPIA + o.HOJAS_PUESTAS + '<svg>' not in nuevo:
    fallos.append('barrera: dentro de un <svg> el <link> no vale, tiene que ir antes del bloque')
nuevo = tras('<html><head></head><body>%s<p>a</p>%s</body></html>' % (ENLACE, REAL))[0]
if 'data-cvd' in nuevo or ENLACE not in nuevo:
    fallos.append('barrera: una hoja del <body> se queda como está')
for js, esperado in (('window.x = {"a": 1, "b": "document"};', True), ('dataLayer.push({e: 1}); // $(x)', True),
                     ('if (typeof w === "undefined") { w = []; } w.push(1);', True), ('$(".a").show();', False),
                     ('document.body.className = "x";', False), ('var a = function () {};', False),
                     ('iniciar();', False), ('var h = el.offsetHeight;', False), ('x.y = () => 1;', False),
                     ('new Swiper(".a");', False)):
    if o._inofensivo(js) != esperado:
        fallos.append('barrera: _inofensivo(%r) debería dar %s' % (js, esperado))
nuevo = tras(TRAS % (BOTTOM, ''))[0]
ya = (TRAS % (BOTTOM, '')).replace('</body>', '<script data-cvd-cargador></script></body>')
if tras(nuevo)[0] != nuevo or tras(ya)[0] != ya:
    fallos.append('tras el pintado: una página ya arreglada sale tal cual')

# Lo que queda por debajo de la primera pantalla (punto 6): content-visibility, solo en los bloques medidos.
BLOQUES = ('<p>hola</p><div class="col product__bottom"><p>pestañas</p></div><div class="product-comments-wrapper">'
           '<div class="modal fade"></div></div><section class="ps-categoryproducts mt-3"></section>'
           '<footer class="footer" id="footer"></footer>')
nuevo, hechos = tras((TRAS % (BOTTOM, '')).replace('<p>hola</p>', BLOQUES))
regla = '<style data-cvd-abajo>.product__bottom,.ps-categoryproducts,#footer%s</style>' % o.REGLA_ABAJO
critico = nuevo.find('<style data-cvd-critico>')
if 'abajo 3' not in hechos or nuevo.count('<style data-cvd-abajo>') != 1 or critico < 0 \
        or nuevo.find(regla) != nuevo.find('</style>', critico) + len('</style>'):
    fallos.append('abajo: la regla de los 3 bloques va justo detrás de los estilos críticos (%s)' % hechos)
if 'product-comments' in o.REGLA_ABAJO + ''.join(s for s, _ in o.ABAJO):
    fallos.append('abajo: los comentarios llevan modales fijas, no pueden ir con content-visibility')
for motivo, cambio, esperado in (
        ('solo el pie', '<p>hola</p><footer id=footer class="x">', '#footer'),
        ('clases parecidas', '<p>hola</p><div class="product__bottom-x ps-categoryproducts2"></div>', None),
        ('nada debajo', '<p>hola</p>', None)):
    nuevo, hechos = tras((TRAS % (BOTTOM, '')).replace('<p>hola</p>', cambio))
    puesto = re.findall(r'<style data-cvd-abajo>([^{]*)\{', nuevo)
    if puesto != ([esperado] if esperado else []) or (esperado is None) == any(h.startswith('abajo') for h in hechos):
        fallos.append('abajo: con %s sale %s' % (motivo, puesto))
for motivo, pagina in (('CVD_OPT_TRAS_PINTADO=0', tras((TRAS % (BOTTOM, '')).replace('<p>hola</p>', BLOQUES), False)[0]),
                       ('sin </body>', tras((TRAS % (BOTTOM, '')).replace('<p>hola</p>', BLOQUES)
                                            .replace('</body></html>', ''))[0])):
    if '<style data-cvd-abajo>' in pagina:
        fallos.append('abajo: con %s no se pone content-visibility' % motivo)
for trozo in ('hecho=1;suelta();if(d.prerendering)', '{suelta();if(w.cvdLiberar)', '"fixed"', 'dropdown-menu'):
    if trozo not in o.CARGADOR:
        fallos.append('abajo: el cargador no suelta los bloques con algo fijo (%s)' % trozo)

# Con --precarga=prerender (CVD_OPT_PRERENDER=1): la GUARDIA va la primera, antes que la COLA, y los <script async> de
# otro sitio esperan como text/cvd-fuera a que el visitante entre. Los de la tienda, los de <noscript> y los que no son
# async se quedan como estaban; y sin prerender no cambia nada.
GTAG = 'https://www.googletagmanager.com/gtag/js?id=G-1'
FUERA = ('<p>hola</p><script async src="%s" id="g"></script>'
         '<noscript><script async src="https://otro.test/n.js"></script></noscript>' % GTAG)
CON_FUERA = (TRAS % (BOTTOM, '')).replace('<p>hola</p>', FUERA).replace(
    '<head>', '<head><script src="https://cdn.otro.test/sincrono.js"></script>')
pagina = o.Pagina('tienda.test', traer, 0, True, True)
nuevo = pagina.arreglar(CON_FUERA)
primero = nuevo.find('<script')
for falta, mal in (('guardia la primera', primero != nuevo.find('<script data-cvd-guardia>')),
                   ('guardia antes que la cola', not -1 < nuevo.find('data-cvd-guardia') < nuevo.find('data-cvd-cola')),
                   ('cuenta de guiones de otro sitio (F=1)', 'var F=1,' not in nuevo),
                   ('async de otro sitio en espera', '<script type="text/cvd-fuera" async data-cvd-fuera="%s" id="g">'
                    '</script>' % GTAG not in nuevo),
                   ('el de <noscript> intacto', '<noscript><script async src="https://otro.test/n.js"></script>'
                    '</noscript>' not in nuevo),
                   ('el que no es async intacto', '<script src="https://cdn.otro.test/sincrono.js"></script>' not in nuevo),
                   ('el async de la tienda intacto', 'data-cvd-fuera="/js/' in nuevo),
                   ('apuntado en hechos', 'guardia' not in pagina.hechos or 'fuera 1' not in pagina.hechos),
                   ('no se aplica dos veces', o.Pagina('tienda.test', traer, 0, True, True).arreglar(nuevo) != nuevo)):
    if mal:
        fallos.append('prerender: falla %s' % falta)
sin_prerender = tras(CON_FUERA)[0]
if 'data-cvd-guardia' in sin_prerender or 'text/cvd-fuera' in sin_prerender:
    fallos.append('prerender: sin CVD_OPT_PRERENDER=1 pone la guardia o retiene guiones')

# Prioridad de las imágenes. La portada de Panda (st_swiper) llega sin src y la carga su JavaScript al final: sale ya
# cargada, como la dejaría él, y con fetchpriority="high"; sus <source> también, y fuera la rueda de espera. Nunca high
# con lazy; "low" en las diapositivas de Bootstrap que no se ven; lazy en el pie. Lo que trae la tienda no se toca.
FICHEROS['/css/panda.css'] = '.swiper-lazy-loaded{opacity:1}' + ''.join('.nada%d{color:red}' % n for n in range(300))
PANDA = ('<html><head><link rel="stylesheet" href="/css/panda.css"></head><body>'
         '<div class="swiper-container"><div class="swiper-wrapper">'
         '<div class="swiper-slide"><a href="/x"><picture><!--[if IE 9]><video style="display: none;"><![endif]-->'
         '<source data-srcset="/img/movil.jpg" media="(max-width: 480px)"><!--<source data-srcset="/img/no.jpg">-->'
         '<img class="st_swiper_image swiper-lazy " data-src="/img/uno.jpg" alt="Uno" width="1905" height="780" />'
         '</picture></a><div class="swiper-lazy-preloader swiper-lazy-preloader-white"></div></div>'
         '<div class="swiper-slide"><img class="st_swiper_image swiper-lazy" data-src="/img/dos.jpg" alt="Dos"></div>'
         '</div></div>%s'
         '<ul class="carousel-inner"><li class="carousel-item active"><div><img src="/img/a.jpg" alt="A"></div>'
         '<li class="carousel-item "><div><img src="/img/b.jpg" alt="B"></div>'
         '<li class="carousel-item"><img src="/img/c.jpg" alt="C" fetchpriority="auto">'
         '<li class="otro"><img src="/img/d.jpg" alt="D"></ul>'
         '<noscript><img src="/img/n.png" alt="N" fetchpriority="high" loading="lazy"></noscript>'
         '<footer id="footer"><div><img src="/img/f.png" alt="F"><img src="/img/g.png" alt="G" loading="eager">'
         '<img src="data:image/gif;base64,R0" data-src="/img/h.png" alt="H">'
         '<img src="/img/vacia.gif" data-src="/img/i.png" alt="I"></div></footer>'
         '<img src="/img/despues.png" alt="Despues"></body></html>')


def imagen_de(html, alt):
    for m in re.finditer(r'<img\b(?:[^>"\']|"[^"]*"|\'[^\']*\')*>', html):
        atr = o.atributos(m.group(0)[4:-1])
        if atr.get('alt') == alt:
            return atr
    return None


pedidas_img = []


def traer_img(url, aceptar, borde=False):
    if '/img/' in url:
        pedidas_img.append(o.urlsplit(url).path)
        return 200, 'image/jpeg', b'x' * 100
    return traer(url, aceptar, borde)


pagina = o.Pagina('tienda.test', traer_img, 10240)
nuevo = pagina.arreglar(PANDA % '')
uno, dos = imagen_de(nuevo, 'Uno'), imagen_de(nuevo, 'Dos')
for falta, mal in (
        ('portada con src', not uno or uno.get('src') != '/img/uno.jpg' or 'data-src' in uno),
        ('portada con fetchpriority="high"', not uno or uno.get('fetchpriority') != 'high' or 'loading' in uno),
        ('portada marcada como cargada para Swiper', not uno or 'swiper-lazy-loaded' not in uno.get('class', '').split()),
        ('<source> con srcset', not re.search(r'<source\s+media="\(max-width: 480px\)" srcset="/img/movil\.jpg">', nuevo)),
        ('<source> de un comentario intacta', '<!--<source data-srcset="/img/no.jpg">-->' not in nuevo),
        ('sin la rueda de espera', 'swiper-lazy-preloader' in nuevo),
        ('la segunda diapositiva sigue perezosa', not dos or 'src' in dos or dos.get('data-src') != '/img/dos.jpg'),
        ('lo crítico ve la portada ya cargada', '.swiper-lazy-loaded{opacity:1}' not in nuevo),
        ('activa intacta', imagen_de(nuevo, 'A') != {'src': '/img/a.jpg', 'alt': 'A'}),
        ('baja la que no se ve', (imagen_de(nuevo, 'B') or {}).get('fetchpriority') != 'low'),
        ('la que trae su prioridad intacta', (imagen_de(nuevo, 'C') or {}).get('fetchpriority') != 'auto'),
        ('un <li> cierra el anterior', 'fetchpriority' in (imagen_de(nuevo, 'D') or {})),
        ('<noscript> intacto', '<img src="/img/n.png" alt="N" fetchpriority="high" loading="lazy">' not in nuevo),
        ('perezosa en el pie', (imagen_de(nuevo, 'F') or {}).get('loading') != 'lazy'),
        ('la del pie con su carga intacta', (imagen_de(nuevo, 'G') or {}).get('loading') != 'eager'),
        ('la del pie con carga propia intacta', 'loading' in (imagen_de(nuevo, 'H') or {})),
        ('la del pie con su cargador perezoso intacta', 'loading' in (imagen_de(nuevo, 'I') or {})),
        ('después del pie, intacta', 'loading' in (imagen_de(nuevo, 'Despues') or {})),
        ('apuntado en hechos', not {'portada', 'baja 1', 'perezosa 1'} <= set(pagina.hechos))):
    if mal:
        fallos.append('prioridad: falla %s (%s)' % (falta, pagina.hechos))
#  Sin <source>, la portada sería la imagen principal que se mete en la página: pesa demasiado para pedirla cada vez.
o.Pagina('tienda.test', traer_img, 10240).arreglar((PANDA % '').replace(
    '<source data-srcset="/img/movil.jpg" media="(max-width: 480px)">', '').replace(
    '<!--<source data-srcset="/img/no.jpg">-->', ''))
if '/img/uno.jpg' in pedidas_img:
    fallos.append('prioridad: la portada de Panda se pide para meterla en la página')
otra = o.Pagina('tienda.test', traer, 0)
if otra.prioridad(nuevo) != nuevo or otra.hechos:
    fallos.append('prioridad: no se aplica dos veces')
# Si la página ya marca su imagen principal, la de Panda se queda como está; y la principal nunca con lazy.
LOGO = '<img src="/img/logo.png" alt="Logo" fetchpriority="high" loading="lazy">'
pagina = o.Pagina('tienda.test', traer, 0)
nuevo = pagina.prioridad(PANDA % LOGO)
if 'src' in (imagen_de(nuevo, 'Uno') or {'src': 1}) or 'swiper-lazy-preloader' not in nuevo:
    fallos.append('prioridad: con otra imagen principal la portada de Panda no se toca')
if (imagen_de(nuevo, 'Logo') or {}) != {'src': '/img/logo.png', 'alt': 'Logo', 'fetchpriority': 'high'} \
        or 'alta 1' not in pagina.hechos or 'portada' in pagina.hechos:
    fallos.append('prioridad: fetchpriority="high" con loading="lazy" pierde lo segundo (%s)' % pagina.hechos)
# Una diapositiva sin cerrar o que no es la primera: no se sabe dónde acaba, no se toca.
for motivo, html in (('sin cerrar', (PANDA % '').split('<ul class="carousel-inner">')[0].replace('</div></div>', '')),
                     ('segunda', (PANDA % '').replace('<div class="swiper-slide"><a', '<div class="swiper-slide"></div>'
                                                      '<div class="swiper-slide"><a', 1))):
    if 'src' in (imagen_de(o.Pagina('tienda.test', traer, 0).prioridad(html), 'Uno') or {'src': 1}):
        fallos.append('prioridad: portada de Panda %s, tocada' % motivo)

nodo = shutil.which('node')
if nodo:
    for nombre, guion in (('cola', o.COLA), ('cargador', o.CARGADOR), ('guardia', o.GUARDIA.replace('@F@', '0')),
                          ('puesta de las hojas', o.HOJAS_PUESTAS)):
        cuerpo = re.sub(r'^<script[^>]*>|</script>$', '', guion)
        with tempfile.NamedTemporaryFile('w', suffix='.js', delete=False, encoding='utf-8') as f:
            f.write(cuerpo)
        r = subprocess.run([nodo, '--check', f.name], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        os.unlink(f.name)
        if r.returncode:
            fallos.append('tras el pintado: el JavaScript de la %s no compila: %s' % (nombre, r.stderr.strip()[:300]))
    # El cargador espera a la imagen principal antes de soltar el JavaScript (500 ms como mucho): se ejecuta con un
    # documento de mentira y un reloj simulado, contando las veces que llega a soltarlo.
    ENTORNO = r'''var MODO = process.argv[2], timers = [], frames = [], now = 0, decodificada = null;
var guiones = 0, escuchas = {}, EventTarget = {prototype: {addEventListener: function (t, f) { escuchas[t] = f; }}};
global.requestAnimationFrame = function (f) { frames.push(f); };
global.setTimeout = function (f, ms) { timers.push({f: f, at: now + (ms || 0)}); };
function step(ms) {
  var fin = now + ms;
  while (now < fin) {
    now += 4;
    if (now % 16 === 0) frames.splice(0).forEach(function (f) { f(); });
    var ya = timers.filter(function (x) { return x.at <= now; });
    timers = timers.filter(function (x) { return x.at > now; });
    ya.forEach(function (x) { x.f(); });
  }
}
var img = MODO === 'sin' || MODO === 'prerender' ? null : {complete: MODO === 'hecha',
  decode: function () { return {then: function (ok) { decodificada = ok; }}; }};
var document = {readyState: 'complete', body: {style: {}}, prerendering: MODO === 'prerender',
  querySelector: function (s) { return s.indexOf('fetchpriority') >= 0 ? img : null; },
  querySelectorAll: function (s) { if (s.indexOf('cvd-tras-pintado') >= 0) guiones++; return []; }};
var window = {};
'''
    COMPROBAR = r'''
function mal(m) { console.log(m); process.exit(1); }
if (MODO === 'imagen') {
  step(300); if (guiones) mal('suelta el JavaScript sin tener la imagen');
  decodificada(); step(40); if (guiones !== 1) mal('no lo suelta al tener la imagen: ' + guiones);
} else if (MODO === 'tope') {
  step(450); if (guiones) mal('no espera a la imagen');
  step(300); if (guiones !== 1) mal('no suelta el JavaScript al llegar al tope: ' + guiones);
} else if (MODO === 'prerender') {
  step(600); if (guiones) mal('pintando por adelantado ejecuta el JavaScript de después del pintado');
  if (!escuchas.prerenderingchange) mal('no espera a que el visitante entre');
  document.prerendering = false; escuchas.prerenderingchange(); step(40);
  if (guiones !== 1) mal('al entrar no ejecuta el JavaScript de después del pintado: ' + guiones);
  step(400); if (guiones !== 1) mal('al entrar lo ejecuta dos veces: ' + guiones);
} else {
  step(40); if (guiones !== 1) mal('sin imagen pendiente no suelta el JavaScript en el primer fotograma: ' + guiones);
}
'''

    def ejecuta(codigo, modo):
        with tempfile.NamedTemporaryFile('w', suffix='.js', delete=False, encoding='utf-8') as f:
            f.write(codigo)
        try:
            r = subprocess.run([nodo, f.name, modo], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        finally:
            os.unlink(f.name)
        return (r.stdout + r.stderr).strip()[:300] if r.returncode else ''

    def cuerpo_de(guion):
        return re.sub(r'^<script[^>]*>|</script>$', '', guion)

    entorno_lista = """
var llamadas=[], k={VERSION:process.argv[2],CURRENT_PAGE:1,current_page_bottom:1,current_page_top:1,
page_cache:{1:{loaded:true}},getProductsPage:function(a){llamadas.push(a.page)},
prefetchMultipleProductPages:function(a){llamadas.push([a.page,a.number])}};
var fondo=4000,d={querySelector:function(){return {getBoundingClientRect:function(){return {bottom:fondo}}}}},
w={innerHeight:800,kiwik:{infinitescroll:k},jQuery:function(f){f()}};
"""
    casos_lista = """
k.prefetchMultipleProductPages({page:1,number:3});
k.getProductsPage({page:0});
if(k.VERSION==="otra"){
 if(k.cvdLista||JSON.stringify(llamadas)!=='[[1,3],0]')throw Error('versión desconocida');
}else{
 if(!k.cvdLista||llamadas.length)throw Error('peticiones sin desplazamiento');
 fondo=900;k.prefetchMultipleProductPages({page:1,number:3});
 k.page_cache[2]={loaded:false};
 k.getProductsPage({page:2});
 k.getProductsPage({page:2,callback:function(){}});
 k.getProductsPage({page:1});
 k.prefetchMultipleProductPages({page:2,number:-1});
 if(JSON.stringify(llamadas)!=='[[2,1],2,1,[2,-1]]')throw Error(JSON.stringify(llamadas));
}
"""
    for version in ('1.1.13', '2.1.4', 'otra'):
        error = ejecuta(entorno_lista + o.LISTADO + casos_lista, version)
        if error:
            fallos.append('listado ' + version + ': ' + error)

    for modo in ('imagen', 'tope', 'sin', 'hecha', 'prerender'):
        error = ejecuta(ENTORNO + cuerpo_de(o.CARGADOR) + COMPROBAR, modo)
        if error:
            fallos.append('imagen principal (%s): %s' % (modo, error))
    # La prueba tiene que saltar si el cargador deja de esperar a que el visitante entre.
    roto = o.CARGADOR.replace('if(d.prerendering)', 'if(0)')
    if roto == o.CARGADOR or not ejecuta(ENTORNO + cuerpo_de(roto) + COMPROBAR, 'prerender'):
        fallos.append('prerender: la prueba del cargador no caza un cargador que no espera a que el visitante entre')

    # Entre un guion en línea y el siguiente, el cargador cede el turno con scheduler.yield() para que un toque del
    # visitante no espere a que acaben todos (INP). Sin scheduler.yield, seguidos como siempre. Y siempre en orden.
    CEDER = r'''var MODO = process.argv[2], timers = [], now = 0, tarea = 0, hechos = [];
global.requestAnimationFrame = function (f) { timers.push({f: f, at: now + 16}); };
global.setTimeout = function (f, ms) { timers.push({f: f, at: now + (ms || 0)}); };
function step(ms) {
  var fin = now + ms;
  while (now < fin) {
    now += 1;
    var ya = timers.filter(function (x) { return x.at <= now; });
    timers = timers.filter(function (x) { return x.at > now; });
    ya.forEach(function (x) { tarea++; x.f(); });
  }
}
function guion(nombre) {
  return {text: nombre, attributes: [{name: 'type', value: 'text/cvd-tras-pintado'}],
    hasAttribute: function () { return false; },
    parentNode: {replaceChild: function (n) { if (n.text) hechos.push([n.text, tarea]); }}};
}
var lista = [guion('a'), guion('b'), guion('c')], EventTarget = {prototype: {addEventListener: function () {}}};
var document = {readyState: 'complete', body: {style: {}}, prerendering: false,
  querySelector: function () { return null; },
  querySelectorAll: function (s) { return s.indexOf('cvd-tras-pintado') >= 0 ? lista.splice(0) : []; },
  createElement: function () { return {setAttribute: function () {}, addEventListener: function () {}}; }};
var window = MODO === 'ceder' ? {scheduler: {yield: function () {
  return {then: function (ok) { timers.push({f: ok, at: now}); }}; }}} : {};
'''
    CEDER_COMPROBAR = r'''
function mal(m) { console.log(m); process.exit(1); }
step(400);
var orden = hechos.map(function (h) { return h[0]; }).join(''), t = hechos.map(function (h) { return h[1]; });
if (orden !== 'abc') mal('los guiones no salen en orden: ' + orden);
var cede = t[1] > t[0] && t[2] > t[1];
if (MODO === 'ceder' && !cede) mal('no cede el turno entre un guion y el siguiente: ' + t);
if (MODO === 'sin' && t[2] !== t[0]) mal('sin scheduler.yield los guiones no van seguidos: ' + t);
'''
    for modo in ('ceder', 'sin'):
        error = ejecuta(CEDER + cuerpo_de(o.CARGADOR) + CEDER_COMPROBAR, modo)
        if error:
            fallos.append('ceder el turno (%s): %s' % (modo, error))
    roto = o.CARGADOR.replace('cede(f)', 'f()')
    if roto == o.CARGADOR or not ejecuta(CEDER + cuerpo_de(roto) + CEDER_COMPROBAR, 'ceder'):
        fallos.append('ceder el turno: la prueba no caza un cargador que no cede el turno')

    # GUARDIA con una ventana de mentira: mientras se pinta por adelantado retiene los <script> de otro sitio (por
    # appendChild, insertBefore, append e insertAdjacentElement) y las balizas; al entrar los suelta en orden, una vez,
    # tras un fotograma. Sin prerender no retiene nada y suelta los text/cvd-fuera según aparecen.
    GUARDIA_ENTORNO = r'''var MODO = process.argv[2], timers = [], frames = [], now = 0, escuchas = {}, hechos = [],
  balizas = [], observadores = 0, avisa = null;
function step(ms) {
  var fin = now + ms;
  while (now < fin) {
    now += 4;
    if (now % 16 === 0) frames.splice(0).forEach(function (f) { f(); });
    var ya = timers.filter(function (x) { return x.at <= now; });
    timers = timers.filter(function (x) { return x.at > now; });
    ya.forEach(function (x) { x.f(); });
  }
}
function lanza(t) { (escuchas[t] || []).splice(0).forEach(function (f) { f(); }); }
function nombre(x) { return x.atr && x.atr.src || x.tagName; }
var NodeP = {
  appendChild: function (x) { hechos.push('pon ' + nombre(x)); return x; },
  insertBefore: function (x, r) { if (r === 'quitado') throw new Error('ya no está'); hechos.push('pon ' + nombre(x)); return x; }
};
var ElementP = Object.create(NodeP);
ElementP.append = function () { for (var i = 0; i < arguments.length; i++) hechos.push('pon ' + nombre(arguments[i])); };
ElementP.prepend = ElementP.append;
ElementP.insertAdjacentElement = function (p, x) { hechos.push('pon ' + nombre(x)); return x; };
function Nodo(etiqueta, src) { this.nodeType = 1; this.tagName = etiqueta; this.atr = {}; if (src) this.atr.src = src; }
Nodo.prototype = Object.create(ElementP);
Nodo.prototype.getAttribute = function (k) { return k in this.atr ? this.atr[k] : null; };
Nodo.prototype.setAttribute = function (k, v) { this.atr[k] = v; };
var estaticos = [];
function estatico(src) {
  var v = {attributes: [{name: 'type', value: 'text/cvd-fuera'}, {name: 'async', value: ''},
                        {name: 'data-cvd-fuera', value: src}, {name: 'id', value: 'g'}],
           parentNode: {replaceChild: function (x, viejo) { estaticos.splice(estaticos.indexOf(viejo), 1);
             hechos.push('estatico ' + nombre(x) + (x.atr.id === 'g' && x.async && !x.atr.type ? '' : ' MAL')); }}};
  estaticos.push(v);
}
var window = {location: {origin: 'https://tienda.test'},
  navigator: {sendBeacon: function (u) { if (this !== window.navigator) throw new Error('this'); balizas.push(u); return true; }},
  EventTarget: {prototype: {addEventListener: function (t, f) { (escuchas[t] = escuchas[t] || []).push(f); }}},
  Node: {prototype: NodeP}, Element: {prototype: ElementP}, URL: URL,
  MutationObserver: function (cb) { this.observe = function () { observadores++; avisa = cb; };
    this.disconnect = function () { observadores--; avisa = null; }; },
  XMLHttpRequest: function () {}, Promise: Promise,
  fetch: function (u) { redes.push('fetch ' + u); return Promise.resolve('r ' + u); },
  requestAnimationFrame: function (f) { frames.push(f); },
  setTimeout: function (f, ms) { timers.push({f: f, at: now + (ms || 0)}); }};
var redes = [], resueltas = [];
window.XMLHttpRequest.prototype.open = function (m, u) { this.u = u; };
window.XMLHttpRequest.prototype.send = function () { redes.push('xhr ' + this.u); };
function pide(u, sinc) { var x = new window.XMLHttpRequest(); x.open('POST', u, !sinc); x.send(''); }
var document = {prerendering: MODO === 'pre', baseURI: 'https://tienda.test/p.html', documentElement: {},
  querySelectorAll: function (s) { return s.indexOf('text/cvd-fuera') >= 0 ? estaticos.slice() : []; },
  createElement: function (t) { return new Nodo(t.toUpperCase()); }};
var GTAG = 'https://www.googletagmanager.com/gtag/js?id=G-1';
if (MODO === 'pre' || MODO === 'normal') estatico(GTAG);
'''
    GUARDIA_COMPROBAR = r'''
function mal(m) { console.log(m); process.exit(1); }
function igual(a, b, m) { if (JSON.stringify(a) !== JSON.stringify(b)) mal(m + ': ' + JSON.stringify(a)); }
var body = new Nodo('BODY'), GTM = 'https://www.googletagmanager.com/gtm.js?id=GTM-X',
  FB = 'https://connect.facebook.net/fbevents.js', BALIZA = 'https://www.google-analytics.com/g/collect';
function terceros(ref) {
  var r = body.appendChild(new Nodo('SCRIPT', GTM));
  if (!r || r.atr.src !== GTM) mal('appendChild no devuelve el nodo');
  body.insertBefore(new Nodo('SCRIPT', FB), ref);
  body.append(new Nodo('SCRIPT', '//cdn.otro.test/a.js'));
  if (body.insertAdjacentElement('beforeend', new Nodo('SCRIPT', 'https://otro.test/b.js')).atr.src
      !== 'https://otro.test/b.js') mal('insertAdjacentElement no devuelve el nodo');
  body.appendChild(new Nodo('SCRIPT', '/modules/x/propio.js'));
  body.appendChild(new Nodo('DIV'));
  if (window.navigator.sendBeacon(BALIZA) !== true) mal('sendBeacon no devuelve true');
  pide('/ajax'); pide('/sincrona', true);
  window.fetch('/f').then(function (v) { resueltas.push(v); });
}
var OTROS = ['pon ' + GTM, 'pon ' + FB, 'pon //cdn.otro.test/a.js', 'pon https://otro.test/b.js'],
  PROPIOS = ['pon /modules/x/propio.js', 'pon DIV'];
if (MODO === 'pre') {
  terceros('quitado'); lanza('DOMContentLoaded'); step(500);
  igual(hechos, PROPIOS, 'mientras se pinta por adelantado deja entrar a otros sitios');
  igual(balizas, [], 'mientras se pinta por adelantado deja salir balizas');
  igual(redes, ['xhr /sincrona'], 'mientras se pinta por adelantado deja salir peticiones de la página');
  document.prerendering = false; lanza('prerenderingchange'); step(40);
  igual(redes, ['xhr /sincrona', 'xhr /ajax', 'fetch /f'], 'al entrar no salen las peticiones retenidas');
  setImmediate(function () { igual(resueltas, ['r /f'], 'la petición retenida no contesta a quien la pidió'); });
  igual(hechos, PROPIOS.concat(['estatico ' + GTAG], OTROS), 'al entrar no suelta lo retenido en orden');
  igual(balizas, [BALIZA], 'al entrar no suelta las balizas');
  step(400); if (hechos.length !== 7) mal('suelta dos veces: ' + hechos.length);
  body.appendChild(new Nodo('SCRIPT', 'https://otro.test/c.js'));
  if (hechos[7] !== 'pon https://otro.test/c.js') mal('después de entrar sigue reteniendo');
  if (observadores) mal('se queda vigilando la página');
} else if (MODO === 'normal') {
  igual(hechos, ['estatico ' + GTAG], 'sin prerender no suelta en el acto el async de otro sitio');
  if (observadores) mal('vigila la página sin hacer falta');
  terceros(null);
  igual(hechos.slice(1), OTROS.concat(PROPIOS), 'sin prerender retiene algo');
  igual(balizas, [BALIZA], 'sin prerender retiene las balizas');
  igual(redes, ['xhr /ajax', 'xhr /sincrona', 'fetch /f'], 'sin prerender retiene peticiones de la página');
} else if (MODO === 'tarde') {
  if (observadores !== 1) mal('no vigila los async de otro sitio que aún no han llegado');
  estatico(GTAG); avisa();
  igual(hechos, ['estatico ' + GTAG], 'no suelta el async de otro sitio al llegar');
  if (observadores) mal('sigue vigilando con todo suelto');
} else if (MODO === 'nunca') {
  lanza('DOMContentLoaded');
  if (observadores) mal('sigue vigilando la página después de leerla entera');
}
'''
    guardia = cuerpo_de(o.GUARDIA.replace('@F@', '1'))
    for modo in ('pre', 'normal', 'tarde', 'nunca'):
        error = ejecuta(GUARDIA_ENTORNO + guardia + GUARDIA_COMPROBAR, modo)
        if error:
            fallos.append('prerender, guardia (%s): %s' % (modo, error))
    # La prueba tiene que saltar si la guardia deja de retener guiones o balizas.
    for viejo, nuevo_ in (('if(e)for', 'if(0)for'), ('if(e){q.push', 'if(0){q.push'),
                          ('if(e&&!this.cvdSinc)', 'if(0)'), ('if(!e)return G.apply', 'if(1)return G.apply')):
        roto = guardia.replace(viejo, nuevo_)
        if roto == guardia or not ejecuta(GUARDIA_ENTORNO + roto + GUARDIA_COMPROBAR, 'pre'):
            fallos.append('prerender: la prueba de la guardia no caza una guardia rota (%s)' % viejo)

# Velocidad (05/12/2026): en una tienda real cada fallo de caché pasaba 0,7-1,3 s aquí dentro. Se cuentan las
# operaciones, no el reloj: así la prueba no depende de lo cargada que esté la máquina.


class Contada(str):
    veces = 0

    def lower(self):
        Contada.veces += 1
        return str.lower(self)


larga = Contada('<noscript></noscript>' + '<p>x</p>' * 50)
for _ in range(40):
    o._inerte(larga, len(larga) - 1)
if Contada.veces != 1:
    fallos.append('velocidad: la página se pasa a minúscula %d veces, no una' % Contada.veces)

miradas = []
de_verdad = o._compuesto
o._compuesto = lambda *a: miradas.append(1) or de_verdad(*a)
rapido = o.Criterio('<body>' + '<p class="a">x</p>' * 50 + '</body>', set())
for n in range(30):
    rapido.casa('body:nth-of-type(%d) .a' % n)
o._compuesto = de_verdad
if len(miradas) > 200:
    fallos.append('velocidad: un compuesto repetido se vuelve a buscar en cada selector (%d miradas)' % len(miradas))


class Mirado(set):
    veces = 0

    def __contains__(self, x):
        Mirado.veces += 1
        return set.__contains__(self, x)


hondo = o.Arbol('<div>' * 30 + '<span></span>' * 100 + '</div>' * 30)
spans = hondo.por_etiqueta['span']
compuestos, memo = [(' ', []), (' ', [])], {}
if any(o._casa(compuestos, [Mirado(), set(spans)], 1, nodo, memo) for nodo in spans) or Mirado.veces > 200:
    fallos.append('velocidad: cada hermano vuelve a subir todo el árbol (%d miradas)' % Mirado.veces)


class Contado(o.Traer):
    """Sin tienda: apunta lo que se le pediría."""

    def __init__(self, **k):
        o.Traer.__init__(self, ('127.0.0.1', 9), None, 'x.test', **k)
        self.pedidos = []

    def pedir(self, url, aceptar, borde):
        self.pedidos.append(url)
        estado = int(url.rsplit('/', 1)[1])
        return estado, 'text/css', b'x' * 100


t = Contado()
for _ in range(5):
    t('https://x.test/200', '*/*')
    t('https://x.test/403', '*/*')
    t('https://x.test/500', '*/*')
if [t.pedidos.count('https://x.test/%d' % e) for e in (200, 403, 500)] != [1, 1, 5]:
    fallos.append('velocidad: los ficheros de la tienda se vuelven a pedir en cada página (%d peticiones)' % len(t.pedidos))
t('https://x.test/200', 'text/css')
t('https://x.test/200', '*/*', borde=True)
if len(t.pedidos) != 9:
    fallos.append('ficheros: otra cabecera u otro destino no puede usar lo recordado')
t = Contado(vale=0)
t('https://x.test/200', '*/*')
t('https://x.test/200', '*/*')
if len(t.pedidos) != 2 or t.peso != 100:
    fallos.append('ficheros: lo caducado se vuelve a pedir y no cuenta dos veces (%d, %d)' % (len(t.pedidos), t.peso))
t = Contado(tope=250)
for n in 'abcd':
    t('https://x.test/%s/200' % n, '*/*')
if t.peso > 250 or len(t.guardado) != 2:
    fallos.append('ficheros: lo recordado no puede pasar del tope (%d bytes)' % t.peso)

# Varios procesos (06/12/2026): un solo proceso de Python usa un núcleo y una cola de páginas se iba a 20-30 s con
# la máquina parada. Aquí se prueba la cuenta y, donde hay fork, el reparto de verdad (hijos, reposición, parada).
if o.procesos_a_usar('1') != 1:
    fallos.append('procesos: 1 tiene que ser uno solo')
n = o.procesos_a_usar('auto')
if not 1 <= n <= max(1, min(8, (os.cpu_count() or 1) // 2)):
    fallos.append('procesos: auto se pasa de la mitad de los núcleos o de 8 (%d)' % n)
if o.procesos_a_usar('1000') > max(1, min(1000, (o.memoria_libre_mb() or 10 ** 9) // 4 // 200)):
    fallos.append('procesos: un número enorme tiene que quedar en lo que cabe en la memoria libre')
if hasattr(os, 'fork') and os.path.isdir('/proc'):
    import signal
    import socket
    import time
    import urllib.request
    import urllib.error

    def hijos_de(pid):
        salida = []
        for d in os.listdir('/proc'):
            if d.isdigit():
                try:
                    with open('/proc/%s/stat' % d) as f:
                        resto = f.read().rsplit(')', 1)[1].split()
                    if int(resto[1]) == pid:
                        salida.append(int(d))
                except (OSError, IndexError, ValueError):
                    pass
        return salida

    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        puerto = s.getsockname()[1]
    entorno = dict(os.environ, CVD_HOST='x.test', CVD_ORIGEN='127.0.0.1:1', CVD_ESCUCHA='127.0.0.1:%d' % puerto,
                   CVD_OPT_PROCESOS='3')
    p = subprocess.Popen([sys.executable, '-I', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'plantillas',
                          'optimizador.py')], env=entorno, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         stdin=subprocess.DEVNULL)
    try:
        for _ in range(50):
            time.sleep(0.1)
            if len(hijos_de(p.pid)) == 3:
                break
        hijos = hijos_de(p.pid)
        if len(hijos) != 3 and (o.procesos_a_usar('3') == 3):
            fallos.append('procesos: con 3 pedidos tenían que arrancar 3 hijos y hay %d' % len(hijos))
        elif len(hijos) >= 2:
            try:
                urllib.request.urlopen('http://127.0.0.1:%d/' % puerto, timeout=5)
            except urllib.error.HTTPError as e:
                if e.code != 502:
                    fallos.append('procesos: con el origen caído tiene que contestar 502 y da %d' % e.code)
            except OSError as e:
                fallos.append('procesos: los hijos no contestan en el puerto (%s)' % e)
            os.kill(hijos[0], signal.SIGKILL)
            for _ in range(60):
                time.sleep(0.1)
                if len(hijos_de(p.pid)) == len(hijos) and hijos[0] not in hijos_de(p.pid):
                    break
            if len(hijos_de(p.pid)) != len(hijos) or hijos[0] in hijos_de(p.pid):
                fallos.append('procesos: un hijo muerto no se repone')
    finally:
        p.terminate()
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
        time.sleep(0.5)
        vivos = []
        for h in locals().get('hijos', []):
            try:
                with open('/proc/%d/stat' % h) as f:
                    if f.read().rsplit(')', 1)[1].split()[0] != 'Z':
                        vivos.append(h)
            except OSError:
                pass
        for h in vivos:
            os.kill(h, signal.SIGKILL)
        if vivos:
            fallos.append('procesos: al parar el padre se quedan hijos vivos')

# El hueco de las imágenes sin medidas y la imagen principal con srcset (07/12/2026, una tienda real: saltaban banners al
# adelantar el pintado y la foto de la ficha cambiaba de forma al meter dentro la candidata 2x de srcset, otro recorte).
def png(ancho, alto):
    return (b'\x89PNG\r\n\x1a\n\0\0\0\rIHDR' + ancho.to_bytes(4, 'big') + alto.to_bytes(4, 'big') + b'\x08\x02\0\0\0')


def jpeg(ancho, alto, orientacion=None):
    exif = b''
    if orientacion:
        cuerpo = (b'Exif\0\0II*\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0' + bytes([orientacion, 0, 0, 0]) + b'\0' * 4)
        exif = b'\xff\xe1' + (len(cuerpo) + 2).to_bytes(2, 'big') + cuerpo
    return (b'\xff\xd8' + exif + b'\xff\xc0\0\x11\x08' + alto.to_bytes(2, 'big') + ancho.to_bytes(2, 'big')
            + b'\x03' + b'\0' * 9)


for nombre, datos, esperado in (
        ('png', png(600, 400), (600, 400)),
        ('gif', b'GIF89a' + (30).to_bytes(2, 'little') + (20).to_bytes(2, 'little'), (30, 20)),
        ('jpeg', jpeg(640, 480), (640, 480)),
        ('jpeg tumbado', jpeg(640, 480, 6), (480, 640)),
        ('jpeg derecho', jpeg(640, 480, 1), (640, 480)),
        ('webp VP8X', b'RIFF\0\0\0\0WEBPVP8X' + b'\0' * 8 + (699).to_bytes(3, 'little') + (1199).to_bytes(3, 'little'),
         (700, 1200)),
        ('webp VP8L', b'RIFF\0\0\0\0WEBPVP8L\0\0\0\0\x2f' + (99 | 49 << 14).to_bytes(4, 'little') + b'\0' * 5, (100, 50)),
        ('webp VP8', b'RIFF\0\0\0\0WEBPVP8 ' + b'\0' * 10 + (800).to_bytes(2, 'little') + (300).to_bytes(2, 'little'),
         (800, 300)),
        ('basura', b'<html>', None), ('jpeg cortado', b'\xff\xd8\xff', None)):
    if o.medidas(datos) != esperado:
        fallos.append('medidas %s: %s en vez de %s' % (nombre, o.medidas(datos), esperado))


def traer_fotos(url, aceptar, borde=False):
    ruta = o.urlsplit(url).path
    if ruta == '/img/banner.png' or ruta == '/img/ficha.png':
        return 200, 'image/png', png(600, 400)
    if ruta == '/css/h.css':
        return 200, 'text/css', ('.x{color:red}' + ''.join('.no%d{color:red}' % n for n in range(300))).encode()
    return 404, 'text/html', b''


FOTOS = ('<html><head><link rel="stylesheet" href="/css/h.css"></head><body><p class="x">a</p>'
         '<img src="/img/banner.png" id="sin"><img src="/img/banner.png" width="120" id="solo-ancho">'
         '<img src="/img/banner.png" width="1" height="1" id="entera"><img data-src="/img/banner.png" src="/img/banner.png" id="perezosa">'
         '<img srcset="/img/banner.png 2x" src="/img/banner.png" id="conjunto"><picture><source srcset="/z.webp">'
         '<img src="/img/banner.png" id="dentro"></picture><img src="/img/no-esta.png" id="rota">'
         '<img src="https://otra.test/img/banner.png" id="ajena"><script>var x=\'<img src="/img/banner.png">\';</script>'
         '<img fetchpriority="high" src="/img/ficha.png" srcset="/img/ficha.png 1x, /img/ficha_2x.png 2x" id="principal">'
         '</body></html>')
nuevo = o.Pagina('tienda.test', traer_fotos, 100000).arreglar(FOTOS)
marcadas = [i for i in ('sin', 'solo-ancho', 'entera', 'perezosa', 'conjunto', 'dentro', 'rota', 'ajena', 'principal')
            if any('data-cvd-m=' in e and 'id="%s"' % i in e for e in o.re.findall(r'<img\b[^>]*>', nuevo))]
if marcadas != ['sin', 'solo-ancho', 'entera']:
    fallos.append('hueco: marcadas %s' % marcadas)
for debe_estar in (':where(img[data-cvd-m="600x400"]){contain:size;contain-intrinsic-size:600px 400px;aspect-ratio:auto 600/400}',
                   '<script data-cvd-huecos>', 'var x=\'<img src="/img/banner.png">\';',
                   '<img fetchpriority="high" src="/img/ficha.png" srcset="/img/ficha.png 1x, /img/ficha_2x.png 2x"'):
    if debe_estar not in nuevo:
        fallos.append('hueco/srcset: falta %s' % debe_estar)
sola = o.Pagina('tienda.test', traer_fotos, 100000).arreglar(
    '<html><head></head><body><img fetchpriority="high" src="/img/ficha.png"></body></html>')
if 'data:image/png;base64,' not in sola or 'data-cvd-m' in sola:
    fallos.append('hueco: sin nada adelantado no se marca, y la imagen sin srcset va dentro: %s' % sola)

# «@import» al principio de la hoja (07/12/2026): sale como <link> delante de lo crítico y la hoja sí se optimiza.
RELLENO = ''.join('.no%d{color:red}' % n for n in range(300))
HOJAS_IMPORT = {
    '/css/t.css': '@charset "utf-8";@import url(https://fuera.test/css2?family=Outfit:wght@300;400&display=swap);'
                  '/* iconos */@import "otra.css";.a{color:red}' + RELLENO,
    '/css/media.css': '@import url(https://fuera.test/p.css) print;.a{color:red}' + RELLENO,
    '/css/tarde.css': '.a{color:red}@import url(https://fuera.test/t.css);' + RELLENO,
}


def traer_import(url, aceptar, borde=False):
    ruta = o.urlsplit(url).path
    if ruta not in HOJAS_IMPORT:
        return 404, 'text/html', b''
    return 200, 'text/css', HOJAS_IMPORT[ruta].encode()


def con_hoja(hoja, media=''):
    pagina = '<html><head><link rel="stylesheet" href="%s"%s></head><body><p class="a">x</p></body></html>' % (hoja, media)
    return o.Pagina('tienda.test', traer_import, 0, True).arreglar(pagina)


nuevo = con_hoja('/css/t.css')
if ('<link rel="stylesheet" href="https://fuera.test/css2?family=Outfit:wght@300;400&amp;display=swap">'
        '<link rel="stylesheet" href="https://tienda.test/css/otra.css"><style data-cvd-critico>.a{color:red}</style>') not in nuevo:
    fallos.append('import: los @import no salen como <link> delante de lo crítico')
if '<link rel="stylesheet" href="/css/t.css" media="print" data-cvd-hoja="all"' not in nuevo:
    fallos.append('import: la hoja con @import no queda diferida')
if ' media="screen"><style data-cvd-critico>' not in con_hoja('/css/t.css', ' media="screen"'):
    fallos.append('import: con media="screen" los <link> la deben llevar')
for hoja in ('/css/media.css', '/css/tarde.css'):
    if 'data-cvd-critico' in con_hoja(hoja):
        fallos.append('import: %s, con condiciones o a mitad de hoja, debe quedarse como está' % hoja)

# Direcciones con tildes: se piden codificadas, y lo ya codificado no se codifica dos veces.
pedidas = []


class Apunta(BaseHTTPRequestHandler):
    def do_GET(self):
        pedidas.append(self.path)
        self.send_response(200)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def log_message(self, *a):
        pass


servidor = HTTPServer(('127.0.0.1', 0), Apunta)
threading.Thread(target=servidor.serve_forever, daemon=True).start()
try:
    o.Traer(servidor.server_address, None, 'tienda.test')('https://tienda.test/img/ibérico%20x.png?v=1&b=a b', 'image/*')
except UnicodeError as e:
    fallos.append('tildes: %r' % e)
if pedidas != ['/img/ib%C3%A9rico%20x.png?v=1&b=a%20b']:
    fallos.append('tildes: dirección mal pedida %r' % pedidas)
servidor.shutdown()

# 18/12/2026: la versión en las direcciones de los guiones y hojas propios de módulos y tema.
SELLADA = ('<html><head><link rel="stylesheet" href="/themes/t/a.css">'
           '<link rel="stylesheet" href="/themes/t/assets/cache/c.css">'
           '<script src="/modules/m/a.js"></script><script src="/modules/m/b.js?v=2"></script>'
           '<script type="module" src="/modules/m/e.js"></script>'
           '<script src="https://otra.test/modules/m/o.js"></script><script src="/js/i.js" integrity="sha256-x"></script>'
           '<script>var u = "<link href=\'/modules/m/c.css\'>";</script></head>'
           '<body><script data-cvd-diferido="/js/d.js" defer></script></body></html>')
pagina = o.Pagina('tienda.test', None, 0)
if pagina.sellar(SELLADA) != SELLADA:
    fallos.append('sello: sin huella la página no se toca')
pagina.sello = 'abc12345'
sellada = pagina.sellar(SELLADA)
if sellada.count('?v=fabc12345') != 3 or any(x not in sellada for x in (
        'href="/themes/t/a.css?v=fabc12345"', 'src="/modules/m/a.js?v=fabc12345"',
        'data-cvd-diferido="/js/d.js?v=fabc12345"')):
    fallos.append('sello: direcciones mal selladas: ' + sellada)
pagina = o.Pagina('tienda.test', None, 0)
pagina.sello = 'abc12345'
if pagina.arreglar(SELLADA, "script-src 'self'") != sellada:
    fallos.append('sello: con CSP solo se sellan las direcciones')
pagina = o.Pagina('tienda.test', traer, 0)
pagina.sello = 'abc12345'
if '<script src="/js/diferido.js?v=fabc12345" defer>' not in pagina.arreglar(PAGINA):
    fallos.append('sello: no sale tras los demás arreglos')
recuerdo = o.Traer(('127.0.0.1', 9), None, 'tienda.test')
recuerdo.guardado['x'], recuerdo.peso = 1, 3
recuerdo.olvidar()
if recuerdo.guardado or recuerdo.peso:
    fallos.append('sello: lo recordado de los ficheros no se olvida')

# 18/12/2026: la copia guardada daba a todos el mismo event_id y session_id vacío.
CACHEADA = ('<script src="/modules/datalayertagmanager/views/js/gtm_core.js"></script>'
            '<script type="text/javascript">\n        var session_id = "";\n        var gtm_ecommerce_data = [{"ecommerce":null},{"event":"view_item",'
            '"event_id":"ps_view_1797618287_95b71d0c","ecommerce":{"session_id":"","items":[]}}];\n'
            '        var otra = {"event_id":"ps_view_1_00000000"};\n</script>')


class SinPagina:
    """Lo que necesita arreglar() del servidor, con todo lo demás fallando: la sustitución no depende de ello."""


peticion = o.Optimizador.__new__(o.Optimizador)
peticion.server, peticion.path, peticion.sello, peticion.hechos = SinPagina(), '/ficha.html', '', None
errores, sys.stderr = sys.stderr, open(os.devnull, 'w')
try:
    servida = peticion.arreglar(CACHEADA.encode('utf-8'), '').decode('utf-8')
finally:
    sys.stderr.close()
    sys.stderr = errores
if 'ps_view_1797618287_95b71d0c' in servida or '"event_id":"ps_view_"+Date.now()+"_"+Math.random()' not in servida:
    fallos.append('visitante: el event_id de la vista sigue siendo el de la copia')
if '"session_id":""' in servida or 'document.cookie.match' not in servida:
    fallos.append('visitante: el session_id vacío no se calcula en el navegador')
if '"event_id":"ps_view_1_00000000"' not in servida:
    fallos.append('visitante: se ha tocado algo fuera de la variable del módulo')
if '"session_id":""' in servida or 'var session_id = "";' in servida:
    fallos.append('visitante: queda un session_id vacío fijo')
ajena = CACHEADA.replace('/modules/datalayertagmanager/', '/modules/otro/')
if o.por_visitante(ajena) != ajena:
    fallos.append('visitante: se ha tocado una página sin el módulo')
node = shutil.which('node')
if node:
    guion = servida.rsplit('<script type="text/javascript">', 1)[1].rsplit('<', 1)[0]
    guion = ('var document={cookie:"a=1; _ga_ABC123=GS2.1.s1797000000$o1"};\n' + guion +
             '\nvar a=gtm_ecommerce_data[1];process.stdout.write(a.event_id+" "+a.ecommerce.session_id+" "+session_id);')
    r = subprocess.run([node, '-e', guion], capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)
    if not re.fullmatch(r'ps_view_[0-9]+_[0-9a-z]{1,8} 1797000000 1797000000', r.stdout):
        fallos.append('visitante: el navegador no obtiene un id propio y su sesión (%r %r)' % (r.stdout, r.stderr[:200]))
    espaciosa = CACHEADA.replace('var gtm_ecommerce_data = [', 'var gtm_ecommerce_data = [\n')
    espaciosa = espaciosa.replace('"event_id":"', '"event_id": "').replace('"session_id":""', '"session_id": ""')
    cookie_doble = '_ga_OTRA=GS2.1.s111$o1; _ga_TIENDA=GS2.1.s222$o1'
    for ajustes, sesion in [('', ''), ('\nvar idgav4 = "G-TIENDA";', '222')]:
        salida = o.por_visitante(espaciosa.replace('</script>', ajustes + '\n</script>'))
        body = salida.rsplit('<script type="text/javascript">', 1)[1].rsplit('<', 1)[0]
        js = 'var document={cookie:"' + cookie_doble + '"};\n' + body + '\n'
        js += 'process.stdout.write(JSON.stringify([gtm_ecommerce_data[1].event_id, gtm_ecommerce_data[1].ecommerce.session_id, session_id]));'
        r = subprocess.run([node, '-e', js], capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)
        if r.returncode or 'ps_view_1797618287_95b71d0c' in r.stdout or not r.stdout.endswith(',"%s","%s"]' % (sesion, sesion)):
            fallos.append('visitante: datos multilínea o cookie de la propiedad configurada incorrectos (%r %r)' % (r.stdout, r.stderr[:200]))

# 22/12/2026: sin el módulo de Nginx, las páginas en brotli las comprime este programa. De punta a punta, con una tienda de
# mentira detrás: qué sale comprimido, qué lleva dentro el guion del carrito y qué sigue saliendo como antes. En memoria, sin
# red: un antivirus que mira el HTTP local (Windows) vacía una respuesta que dice «br» y no lo es.
PAGINAS = {
    '/ficha': (200, 'text/html; charset=utf-8', '<html><head><title>ñ</title></HEAD><body>%s<script>"</head>"</script></body></html>' % ('texto ' * 90), None),
    '/no-hay': (404, 'text/html', '<html><head></head><body>%s</body></html>' % ('no está ' * 60), None),
    '/datos': (200, 'application/json', '{"a":"%s"}' % ('</head>' * 60), None),
    '/corta': (200, 'text/html', '<html><head></head></html>', None),
    '/foto': (200, 'image/webp', 'w' * 900, None),
    '/hecha': (200, 'text/html', 'z' * 900, 'gzip'),
    '/mudada': (302, 'text/html', 'm' * 900, None),
}
recibidas = []


class Tienda:
    # Hace de http.client.HTTPConnection y de su respuesta.
    reason = 'x'

    def __init__(self, *a, **k):
        pass

    def request(self, metodo, ruta, body=None, headers=None):
        recibidas.append({k.lower() for k in headers})
        self.status, tipo, texto, cod = PAGINAS[ruta]
        cuerpo = texto.encode('utf-8')
        self.cabeceras = [('Content-Type', tipo), ('Content-Length', str(len(cuerpo)))] + ([('Content-Encoding', cod)] if cod else [])
        self.cuerpo = io.BytesIO(b'' if metodo == 'HEAD' else cuerpo)

    def getresponse(self):
        return self

    def getheaders(self):
        return self.cabeceras

    def getheader(self, nombre, otro=None):
        return next((v for n, v in self.cabeceras if n.lower() == nombre.lower()), otro)

    def read(self, n=-1):
        return self.cuerpo.read(n)

    def close(self):
        pass


class Frente:
    # Lo que el optimizador mira de su servidor.
    origen, maquina, sello, guion, brotli = ('127.0.0.1', 9), 'tienda.test', '', '', None
    traer, imagen_max, tras_pintado, prerender = o.Traer(('127.0.0.1', 9), None, 'tienda.test'), 0, False, False


def pide(ruta, brotli=None, metodo='GET'):
    # Una petición entera por el optimizador: estado, compresión, cuerpo y largo anunciado.
    p = o.Optimizador.__new__(o.Optimizador)
    p.server, p.client_address = frente, ('127.0.0.1', 1)
    p.rfile = io.BytesIO(('%s %s HTTP/1.1\r\nHost: x\r\n%s\r\n' % (metodo, ruta, 'X-Cvd-Brotli: %s\r\n' % brotli if brotli else '')).encode())
    p.wfile = io.BytesIO()
    de_verdad, o.http.client.HTTPConnection = o.http.client.HTTPConnection, Tienda
    try:
        p.handle_one_request()
    finally:
        o.http.client.HTTPConnection = de_verdad
    cab, _, cuerpo = p.wfile.getvalue().partition(b'\r\n\r\n')
    lineas = cab.decode('latin-1').split('\r\n')
    c = dict(l.lower().split(': ', 1) for l in lineas[1:])
    return int(lineas[0].split()[1]), c.get('content-encoding'), cuerpo, c.get('content-length')


frente = Frente()
with tempfile.TemporaryDirectory() as d:
    frente.guion = os.path.join(d, 'carrito.js')
    with open(frente.guion, 'w', encoding='utf-8') as f:
        f.write('carro("\\1 ñ");')
    METIDO = '<script data-cvd="carrito">carro("\\1 ñ");</script></head>'
    # Un compresor que se puede leer: así se ve qué se ha comprimido, sin depender de que el equipo tenga la biblioteca.
    frente.brotli = lambda datos: b'BR' + datos
    sin = pide('/ficha')
    if sin[1] is not None or 'carrito' in sin[2].decode('utf-8') or sin[2].decode('utf-8') != PAGINAS['/ficha'][2]:
        fallos.append('brotli: sin pedirlo, la página ya no sale como antes (%r)' % (sin[:2],))
    con = pide('/ficha', '1')
    if con[1] != 'br' or con[2] != b'BR' + sin[2].replace(b'</HEAD>', METIDO.encode('utf-8')) or con[3] != str(len(con[2])):
        fallos.append('brotli: la página pedida así no sale comprimida con el guion del carrito dentro (%r)' % (con[:2],))
    if any('x-cvd-brotli' in r for r in recibidas):
        fallos.append('brotli: la petición de compresión llega a PrestaShop')
    # Lo que no se arregla sale como antes: de eso se ocupa Nginx, con gzip y con el guion.
    for ruta, cod in (('/no-hay', None), ('/datos', None), ('/corta', None), ('/foto', None), ('/hecha', 'gzip'), ('/mudada', None)):
        r = pide(ruta, '1')
        if r[:3] != (PAGINAS[ruta][0], cod, PAGINAS[ruta][2].encode()):
            fallos.append('brotli: %s no tenía que cambiar (%r)' % (ruta, r[:2]))
    r = pide('/ficha', '1', 'HEAD')
    if r[1] is not None or r[2] or r[3] != str(len(PAGINAS['/ficha'][2].encode('utf-8'))):
        fallos.append('brotli: una petición HEAD ha cambiado (%r)' % (r,))
    if pide('/ficha', '0')[1] is not None:
        fallos.append('brotli: se comprime sin pedirlo (X-Cvd-Brotli: 0)')
    frente.guion = ''
    if pide('/ficha', '1')[2] != b'BR' + sin[2]:
        fallos.append('brotli: sin carrito compartido se mete algo en la página')
    # Cada fallo, sin comprimir y entera: el compresor hace entonces lo de siempre, guion incluido.
    errores, sys.stderr = sys.stderr, open(os.devnull, 'w')
    try:
        frente.guion = os.path.join(d, 'no-hay.js')
        if pide('/ficha', '1')[:3] != sin[:3]:
            fallos.append('brotli: sin poder leer el guion del carrito, la página sale sin él y ya comprimida')
        frente.guion = ''
        for falla in (lambda datos: None, lambda datos: 1 // 0):
            frente.brotli = falla
            if pide('/ficha', '1')[:3] != sin[:3]:
                fallos.append('brotli: si la compresión falla, la página no sale como antes')
    finally:
        sys.stderr.close()
        sys.stderr = errores
    frente.brotli, errores, sys.stderr = None, sys.stderr, io.StringIO()
    r, dicho, sys.stderr = pide('/ficha', '1'), sys.stderr.getvalue(), errores
    if r[:3] != sin[:3] or dicho:
        fallos.append('brotli: sin la biblioteca, la página no sale como antes o llena el registro (%r)' % dicho)
# La de verdad, si está en este equipo: lo comprimido vuelve a ser lo mismo y ocupa menos que con gzip.
brotli = o.cargar_brotli()
if brotli:
    import ctypes
    import gzip
    datos = ('<p>España, año %d</p>' * 4000 % tuple(range(4000))).encode('utf-8') + bytes(range(256))
    hecho = brotli(datos)
    if not hecho or len(hecho) >= len(gzip.compress(datos, 6)):
        fallos.append('brotli: no comprime más que gzip')
    try:
        abrir = ctypes.CDLL('libbrotlidec.so.1').BrotliDecoderDecompress
        abrir.argtypes = [ctypes.c_size_t, ctypes.c_char_p, ctypes.POINTER(ctypes.c_size_t), ctypes.c_char_p]
        n, sale = ctypes.c_size_t(len(datos) + 10), ctypes.create_string_buffer(len(datos) + 10)
        if abrir(len(hecho), hecho, ctypes.byref(n), sale) != 1 or sale.raw[:n.value] != datos:
            fallos.append('brotli: al abrirlo no sale lo mismo')
    except OSError:
        pass

print('\n'.join(fallos) or 'optimizador: todas las pruebas bien')
sys.exit(1 if fallos else 0)
