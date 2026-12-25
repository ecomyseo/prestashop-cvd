#!/usr/bin/env python3
"""cvd: arregla al vuelo las páginas que el borde de Nginx va a guardar, para que el navegador las pinte antes.

Está entre el compresor de páginas y PrestaShop, y solo pasan por aquí las páginas que el borde todavía no tiene
guardadas: el visitante recibe la copia guardada, ya arreglada. Cuatro cambios, cada uno solo si sale bien; si algo
falla, la página sale tal cual la dio PrestaShop:

  1. Hojas de estilo de la propia tienda: dentro de la página va solo lo que puede afectar a esa página (las reglas
     cuyos selectores pueden casar con las etiquetas, clases, ids y atributos del HTML o de su JavaScript), y la hoja
     completa se pide igual, sin parar el pintado, y se aplica al llegar. Sin JavaScript, la hoja de siempre.
  2. La imagen principal (la primera <img fetchpriority="high">), si pesa poco, viaja dentro de la página en su
     tamaño mayor: se ahorra un viaje de ida y vuelta y nunca se ve peor que antes.
  3. Los guiones de la propia tienda que paran el pintado desde <head> (sin async ni defer) y pesan poco van dentro
     de la página, en el mismo sitio y con el mismo contenido: otro viaje menos.
  4. Con los estilos ya dentro, fuera los <link rel="preload" as="font">: Chrome no pinta nada hasta que llegan
     (o hasta 100 ms más tarde), aunque la página ya esté lista. Las fuentes de iconos por ligaduras (las que
     escriben «shopping_cart» y sale un carrito) pasan a font-display:block, para que no se vea la palabra
     mientras llega la fuente.
  5. Tras el primer fotograma: Chrome no enseña nada hasta haber ejecutado el JavaScript que para el pintado, y el
     del pie de PrestaShop (el paquete bottom-*.js, o core.js sin él) son cientos de KB. Ese guion, todos los que lo
     siguen y los defer se ejecutan después de pintar, en el mismo orden; la hoja completa se aplica justo antes.
     Hasta que acaban, document.readyState dice «loading» y los manejadores de DOMContentLoaded, readystatechange
     y load (también window.onload) esperan; después se llaman en su orden, como antes: así $(function…) de jQuery
     sigue corriendo cuando ya están todos. Si alguno es de otro sitio o usa document.write, no se aplaza nada.

Si el compresor pide brotli (X-Cvd-Brotli: 1, cuando Nginx no tiene ese módulo), la página arreglada sale ya comprimida con
la biblioteca del sistema (libbrotlienc, la que usan curl y Apache). Sin ella, y todo lo demás, sale como siempre.

Si la página trae una política de seguridad de contenidos (CSP), sale tal cual: lo que va dentro no la cumpliría.
El contenido del JavaScript no se cambia. No escribe nada en disco.

Entorno: CVD_ORIGEN=host:puerto  CVD_HOST=dominio  CVD_ESCUCHA=127.0.0.1:8098
         CVD_BORDE=host:puerto  (de ahí sale la imagen, ya en WebP y guardada; sin él, del origen)
         CVD_OPT_IMAGEN=10240   (bytes como máximo de la imagen que va dentro; 0 = ninguna)
         CVD_OPT_PROCESOS=auto  (procesos que arreglan páginas: auto = la mitad de los núcleos, hasta 8 y lo que cabe
                                 en la memoria libre; un número; 1 = un solo proceso como antes)
         CVD_OPT_TRAS_PINTADO=1 (0 = el JavaScript y la hoja completa, como antes del punto 5)
         CVD_OPT_GUION=         (con --carrito-compartido=si, el fichero del guion del carrito: en la página que sale en
                                 brotli lo mete este programa, porque el compresor ya no puede)
         CVD_OPT_CARGA=0        (1 = activar las mejoras de carga solo tras validarlas en esta tienda)
         CVD_OPT_PRERENDER=0    (1 = con --precarga=prerender: la GUARDIA no deja cargar los guiones de otros sitios,
                                 la analítica y los píxeles, ni mandar balizas hasta que el visitante entra en la página)
Prueba sin servidor: optimizador.py probar entrada.html salida.html
"""
import base64
import bisect
import functools
import hashlib
import http.client
import json
import os
import re
import sys
import threading
import time
from collections import OrderedDict
from html.parser import HTMLParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, urljoin, urlsplit

MAXIMO_HTML = 8 * 1024 * 1024
MAXIMO_FICHERO = 4 * 1024 * 1024
# Si lo que cabe en la página pasa de esta parte de la hoja, no compensa: se deja la hoja como estaba.
PROPORCION = 0.7
FUENTE_DENTRO = 2048  # bytes: una @font-face con la fuente metida (data:) y más grande que esto no va en lo crítico
GUION_DENTRO = 8192  # bytes: un guion de <head> que para el pintado y pesa menos que esto va dentro de la página
FICHERO_VALE = 60  # segundos que se da por bueno un fichero ya pedido a la tienda
FICHEROS_TOPE = 32 * 1024 * 1024  # bytes que pueden ocupar en memoria los ficheros recordados
CSP_EN_PAGINA = re.compile(r'''<meta\b[^>]*http-equiv\s*=\s*["']?\s*content-security-policy\b''', re.I)
SALTOS = {'connection', 'keep-alive', 'transfer-encoding', 'content-length', 'proxy-connection', 'te', 'trailer',
          'upgrade', 'proxy-authenticate', 'proxy-authorization'}
TURNO = threading.Semaphore(max(1, (os.cpu_count() or 2) - 1))

# Lo que un módulo calcula en PHP para cada visitante sale igual para todos en una página guardada (18/12/2026: el
# event_id de view_item y el session_id de DataLayer Tag Manager). Se sustituyen únicamente dentro de la declaración
# JSON de Media::addJsDef, sin depender de que el objeto esté escrito en una sola línea.
DATOS_GTM = re.compile(r'^[ \t]*var[ \t]+gtm_ecommerce_data\s*=\s*', re.M)
ID_DE_VISTA = re.compile(r'([,{]\s*"event_id"\s*:\s*)"ps_view_[0-9]+_[0-9a-f]{8}"')
ID_DE_VISTA_JS = '"ps_view_"+Date.now()+"_"+Math.random().toString(36).slice(2,10)'
SESION_VACIA = re.compile(r'([,{]\s*"session_id"\s*:\s*)""')
VAR_SESION = re.compile(r'^(\s*var\s+session_id\s*=\s*)""(?=\s*;)', re.M)
PROPIEDAD_GA4 = re.compile(r'''^[ \t]*var[ \t]+idgav4\s*=\s*["']G-([A-Z0-9]{2,20})["'][ \t]*;''', re.M)
FIN_JSON = re.compile(r'\s*;')
JSON_GTM = json.JSONDecoder()


def por_visitante(html):
    if '/modules/datalayertagmanager/' not in html:
        return html

    propiedad = PROPIEDAD_GA4.search(html)
    if propiedad and propiedad.group(1) != 'XXXXXX':
        cookie = '_ga_' + propiedad.group(1)
        sesion = rf'((document.cookie.match(/(?:^|;\s*){cookie}=GS\d+\.\d+\.s?(\d+)/)||[])[1]||"")'
    else:
        # Con varias propiedades y sin conocer la configurada, solo se rellena si todas tienen la misma sesión.
        sesion = (r'(function(){var s="",a=document.cookie.match(/(?:^|;\s*)_ga_[^=;]+=GS\d+\.\d+\.s?\d+/g)||[];'
                  r'for(var i=0;i<a.length;i++){var n=a[i].match(/=GS\d+\.\d+\.s?(\d+)$/)[1];'
                  r'if(s&&s!==n)return "";s=n;}return s;})()')

    partes, anterior = [], 0
    for inicio in DATOS_GTM.finditer(html):
        try:
            datos, final = JSON_GTM.raw_decode(html, inicio.end())
        except ValueError:
            continue
        if not isinstance(datos, (dict, list)) or not FIN_JSON.match(html, final):
            continue
        texto = ID_DE_VISTA.sub(lambda m: m.group(1) + ID_DE_VISTA_JS, html[inicio.end():final])
        partes.extend((html[anterior:inicio.end()], SESION_VACIA.sub(lambda m: m.group(1) + sesion, texto)))
        anterior = final
    partes.append(html[anterior:])
    return VAR_SESION.sub(lambda m: m.group(1) + sesion, ''.join(partes))


class Saltar(Exception):
    """Esta hoja no se toca (y la página sigue con la original)."""


class Memoria:
    """Lo último que se ha calculado, por huella del contenido: las hojas y el JavaScript cambian poco."""

    def __init__(self, tope):
        self.tope, self.datos, self.cerrojo = tope, OrderedDict(), threading.Lock()

    def obtener(self, clave, calcular):
        with self.cerrojo:
            if clave in self.datos:
                self.datos.move_to_end(clave)
                return self.datos[clave]
        valor = calcular()
        with self.cerrojo:
            self.datos[clave] = valor
            while len(self.datos) > self.tope:
                self.datos.popitem(last=False)
        return valor


HOJAS = Memoria(16)
GUIONES = Memoria(64)
MEDIDAS = {}  # dirección de una imagen: (hasta cuándo vale, (ancho, alto))
MEDIDA_VALE = 6 * 3600
IMAGENES_TOPE = 200  # imágenes distintas que se miran por página

# ---------------------------------------------------------------------------------------------------------- CSS

ESPECIAL = re.compile(r'/\*|["\'{};]|url\(', re.I)
COMENTARIO = re.compile(r'("(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\')|/\*.*?\*/', re.S)
URL = re.compile(r'url\(\s*(?:"((?:[^"\\]|\\.)*)"|\'((?:[^\'\\]|\\.)*)\'|([^)"\'\s]*))\s*\)', re.I)
IMPORTADA = re.compile(r'@import\s*(?:url\(\s*(?:"([^"]*)"|\'([^\']*)\'|([^)"\'\s]*))\s*\)|"([^"]*)"|\'([^\']*)\')$', re.I)
AGRUPAN = {'media', 'supports', 'layer', 'container', 'scope', 'document', '-moz-document', 'starting-style'}
ANIMACIONES = {'keyframes', '-webkit-keyframes', '-moz-keyframes', '-o-keyframes'}


def _cadena(t, i):
    """Índice tras la cadena que empieza en t[i]."""
    comilla, i, n = t[i], i + 1, len(t)
    while i < n:
        c = t[i]
        if c == '\\':
            i += 2
        elif c == comilla or c == '\n':
            return i + 1
        else:
            i += 1
    return n


def _url(t, i):
    """Índice tras un url( sin comillas (las de dentro no abren cadena); i va justo tras «url(»."""
    j = i
    while j < len(t) and t[j] in ' \t\r\n\f':
        j += 1
    if j < len(t) and t[j] in '"\'':
        return i
    k = t.find(')', j)
    return len(t) if k < 0 else k + 1


def _saltar(t, m):
    """Avanza sobre un comentario, una cadena o un url(; None si es una llave o un punto y coma."""
    s, i = m.group(0), m.start()
    if s == '/*':
        k = t.find('*/', i + 2)
        if k < 0:
            raise Saltar('comentario sin cerrar')
        return k + 2
    if s in ('"', "'"):
        return _cadena(t, i)
    if s.lower() == 'url(':
        return _url(t, i + 4)
    return None


def _fin_bloque(t, i):
    """Índice tras la llave que cierra la que abre en t[i]."""
    profundidad = 0
    while True:
        m = ESPECIAL.search(t, i)
        if not m:
            raise Saltar('bloque sin cerrar')
        siguiente = _saltar(t, m)
        if siguiente is not None:
            i = siguiente
            continue
        i = m.end()
        if m.group(0) == '{':
            profundidad += 1
        elif m.group(0) == '}':
            profundidad -= 1
            if profundidad == 0:
                return i


def trocear(t):
    """Las piezas de primer nivel de una hoja: (preludio, cuerpo) o (preludio, None) para «@algo …;»."""
    piezas, i, inicio = [], 0, 0
    while True:
        m = ESPECIAL.search(t, i)
        if not m:
            break
        siguiente = _saltar(t, m)
        if siguiente is not None:
            i = siguiente
            continue
        s, i = m.group(0), m.start()
        if s == '{':
            fin = _fin_bloque(t, i)
            piezas.append((COMENTARIO.sub(lambda x: x.group(1) or '', t[inicio:i]).strip(), t[i + 1:fin - 1]))
            i = inicio = fin
        elif s == ';':
            preludio = COMENTARIO.sub(lambda x: x.group(1) or '', t[inicio:i]).strip()
            if preludio:
                piezas.append((preludio, None))
            i = inicio = i + 1
        else:
            i = inicio = i + 1
    return piezas


def _ident(s, i):
    """Un identificador de CSS desde s[i], con sus escapes resueltos."""
    salida, n = [], len(s)
    while i < n:
        c = s[i]
        if c == '\\' and i + 1 < n:
            m = re.match(r'[0-9a-fA-F]{1,6}[ \t\r\n\f]?', s[i + 1:i + 8])
            if m:
                codigo = int(m.group(0).strip(), 16)
                salida.append(chr(codigo) if 0 < codigo <= 0x10FFFF and not 0xD800 <= codigo <= 0xDFFF else '\ufffd')
                i += 1 + len(m.group(0))
            else:
                salida.append(s[i + 1])
                i += 2
        elif c.isalnum() or c in '-_' or ord(c) > 127:
            salida.append(c)
            i += 1
        else:
            break
    return ''.join(salida), i


def _cierre(s, i, abre, cierra):
    """Índice tras el «cierra» que empareja con el «abre» de s[i], saltando cadenas."""
    profundidad, n = 0, len(s)
    while i < n:
        c = s[i]
        if c in '"\'':
            i = _cadena(s, i)
            continue
        if c == '\\':
            i += 2
            continue
        if c == abre:
            profundidad += 1
        elif c == cierra:
            profundidad -= 1
            if profundidad == 0:
                return i + 1
        i += 1
    return n


def _selectores(lista):
    """Parte una lista de selectores por las comas de primer nivel."""
    partes, i, inicio, n = [], 0, 0, len(lista)
    while i < n:
        c = lista[i]
        if c in '"\'':
            i = _cadena(lista, i)
        elif c == '(':
            i = _cierre(lista, i, '(', ')')
        elif c == '[':
            i = _cierre(lista, i, '[', ']')
        elif c == '\\':
            i += 2
        elif c == ',':
            partes.append(lista[inicio:i])
            i = inicio = i + 1
        else:
            i += 1
    partes.append(lista[inicio:])
    return partes


ATRIBUTO_CSS = re.compile(r'''\[\s*(?:[\w*-]*\|(?!=))?([\w-]+)\s*(?:([~|^$*]?=)\s*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|([^\s\]]+)))?\s*([iIsS])?\s*\]$''')
# Lo que solo pasa al mover el ratón, enfocar o pulsar: en el primer pintado no casa, y la hoja completa ya habrá
# llegado cuando el visitante haga algo.
INTERACCION = {'hover', 'focus', 'focus-visible', 'focus-within', 'active', 'visited'}
PARTES = {}


def partes(selector):
    """El selector en compuestos, de izquierda a derecha: [(combinador, [sencillos])]. None si trae algo que no se
    entiende: entonces se da por bueno."""
    salida, actual, combinador, i, n = [], [], ' ', 0, len(selector)
    while i < n:
        c = selector[i]
        if c in ' \t\r\n\f>+~':
            j, k = i, None
            while j < n and selector[j] in ' \t\r\n\f>+~':
                if selector[j] in '>+~':
                    k = selector[j]
                j += 1
            if actual:
                salida.append((combinador, actual))
                actual = []
            combinador, i = k or ' ', j
        elif c in '.#':
            valor, i = _ident(selector, i + 1)
            if not valor:
                return None
            actual.append(('c' if c == '.' else 'i', valor))
        elif c == '[':
            fin = _cierre(selector, i, '[', ']')
            m = ATRIBUTO_CSS.match(selector[i:fin])
            if not m:
                return None
            valor = next((g for g in m.group(3, 4, 5) if g is not None), None)
            operador = None if valor is not None and '\\' in valor else m.group(2)
            actual.append(('a', m.group(1).lower(), operador, valor))
            i = fin
        elif c == ':':
            elemento = selector[i + 1:i + 2] == ':'
            nombre, i = _ident(selector, i + (2 if elemento else 1))
            nombre, argumento = nombre.lower(), None
            if selector[i:i + 1] == '(':
                fin = _cierre(selector, i, '(', ')')
                argumento, i = selector[i + 1:fin - 1], fin
            if nombre == 'root' and not elemento:
                actual.append(('t', 'html'))
            else:
                actual.append(('p', nombre, argumento, elemento))
        elif c == '*':
            actual.append(('*',))
            i += 1
        elif c.isalpha() or c in '_-\\' or ord(c) > 127:
            valor, i = _ident(selector, i)
            if not valor:
                return None
            actual.append(('t', valor.lower()))
        else:
            return None
    if actual:
        salida.append((combinador, actual))
    return salida or None


def _valor(operador, esperado, real):
    """Sin distinguir mayúsculas: holgado a propósito."""
    if operador is None:
        return True
    esperado, real = (esperado or '').lower(), real.lower()
    if operador == '=':
        return real == esperado
    if operador == '~=':
        return esperado in real.split()
    if operador == '|=':
        return real == esperado or real.startswith(esperado + '-')
    if not esperado:
        return False
    return {'^=': real.startswith, '$=': real.endswith, '*=': real.__contains__}[operador](esperado)


def _compuesto(simples, nodo, js, js_min):
    """¿Puede el elemento casar con esta parte? Lo que el JavaScript sabe poner (clases, ids, atributos) se da por
    bueno, pero algo de lo que pide lo tiene que tener ya el elemento: el JavaScript cambia el estado de lo que hay,
    y lo que crea él se pinta después, con la hoja completa ya llegada."""
    pide = tiene = False
    for s in simples:
        tipo = s[0]
        if tipo == 't':
            if s[1] != nodo.etiqueta:
                return False
            pide = tiene = True
        elif tipo == 'c':
            pide = True
            if s[1] in nodo.clases:
                tiene = True
            elif s[1] not in js:
                return False
        elif tipo == 'i':
            pide = True
            if s[1] == nodo.id:
                tiene = True
            elif s[1] not in js:
                return False
        elif tipo == 'a':
            pide = True
            if s[1] in nodo.atr and _valor(s[2], s[3], nodo.atr[s[1]]):
                tiene = True
            elif s[1] not in js_min:
                return False
    return tiene or not pide


def _casa(compuestos, validos, k, nodo, memo):
    """El elemento cumple el compuesto k: ¿casan también los de su izquierda? «>» se mira como « » y «+» como «~»:
    holgado a propósito, por si el árbol que se ha sacado del HTML no es igual que el del navegador."""
    if k == 0:
        return True
    casa, hermanos, antes, subidos = False, compuestos[k][0] in '+~', validos[k - 1], []
    otro = nodo.anterior if hermanos else nodo.padre
    while otro is not None:
        # memo[(k, otro)]: de otro hacia arriba (o hacia atrás) hay quien cumpla. Los hermanos y primos comparten casi
        # todo ese camino: sin apuntarlo por el camino se recorría entero para cada uno.
        clave = (k, otro)
        if clave in memo:
            casa = memo[clave]
            break
        subidos.append(clave)
        if otro in antes and _casa(compuestos, validos, k - 1, otro, memo):
            casa = True
            break
        otro = otro.anterior if hermanos else otro.padre
    for clave in subidos:
        memo[clave] = casa
    return casa


VACIAS = {'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'keygen', 'link', 'meta', 'param', 'source',
          'track', 'wbr'}
CIERRAN_P = {'address', 'article', 'aside', 'blockquote', 'details', 'dialog', 'div', 'dl', 'fieldset', 'figcaption',
             'figure', 'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header', 'hgroup', 'hr', 'main', 'menu',
             'nav', 'ol', 'p', 'pre', 'section', 'table', 'ul'}
AMBITO_P = {'button', 'table', 'td', 'th', 'caption', 'object', 'marquee', 'applet', 'html', 'body'}
_FILAS = ({'thead', 'tbody', 'tfoot', 'tr', 'td', 'th'}, {'table'})
CIERRAN = {'li': ({'li'}, {'ul', 'ol', 'menu'}), 'dt': ({'dt', 'dd'}, {'dl'}), 'dd': ({'dt', 'dd'}, {'dl'}),
           'option': ({'option'}, {'select', 'datalist', 'optgroup'}), 'optgroup': ({'optgroup', 'option'}, {'select'}),
           'tr': ({'tr', 'td', 'th'}, {'table', 'thead', 'tbody', 'tfoot'}), 'td': ({'td', 'th'}, {'tr', 'table'}),
           'th': ({'td', 'th'}, {'tr', 'table'}), 'thead': _FILAS, 'tbody': _FILAS, 'tfoot': _FILAS}
OCULTAS = {'noscript', 'template'}


class Nodo:
    __slots__ = ('etiqueta', 'id', 'clases', 'atr', 'padre', 'anterior')

    def __init__(self, etiqueta, atr, padre, anterior):
        self.etiqueta, self.atr, self.padre, self.anterior = etiqueta, atr, padre, anterior
        self.id = atr.get('id', '').strip()
        self.clases = frozenset(atr.get('class', '').split())


class Arbol(HTMLParser):
    """Los elementos de la página como los pinta el navegador: sin lo de dentro de <noscript> ni de <template>."""

    def __init__(self, html):
        super().__init__(convert_charrefs=True)
        self.pila, self.oculto, self.nodos = [[Nodo('', {}, None, None), None]], 0, []
        self.por_etiqueta, self.por_id, self.por_clase, self.por_atributo = {}, {}, {}, {}
        self.feed(html)
        self.close()

    def updatepos(self, i, j):
        return j  # Aquí nadie pregunta por la línea y la columna, y contarlas es parte apreciable de la lectura.

    def _cerrar(self, cierra, hasta):
        for k in range(len(self.pila) - 1, 0, -1):
            etiqueta = self.pila[k][0].etiqueta
            if etiqueta in cierra:
                del self.pila[k:]
                return
            if etiqueta in hasta:
                return

    def handle_starttag(self, etiqueta, atr, vacia=False):
        if self.oculto or etiqueta in OCULTAS:
            if etiqueta in OCULTAS and not vacia:
                self.oculto += 1
            return
        if etiqueta in CIERRAN_P:
            self._cerrar({'p'}, AMBITO_P)
        if etiqueta in CIERRAN:
            self._cerrar(*CIERRAN[etiqueta])
        padre = self.pila[-1]
        valores = {}
        for nombre, valor in atr:
            valores.setdefault(nombre, valor or '')
        nodo = Nodo(etiqueta, valores, padre[0], padre[1])
        padre[1] = nodo
        self.nodos.append(nodo)
        self.por_etiqueta.setdefault(etiqueta, []).append(nodo)
        if nodo.id:
            self.por_id.setdefault(nodo.id, []).append(nodo)
        for clase in nodo.clases:
            self.por_clase.setdefault(clase, []).append(nodo)
        for nombre in valores:
            self.por_atributo.setdefault(nombre, []).append(nodo)
        if not vacia and etiqueta not in VACIAS:
            self.pila.append([nodo, None])

    def handle_startendtag(self, etiqueta, atr):
        self.handle_starttag(etiqueta, atr, True)

    def handle_endtag(self, etiqueta):
        if self.oculto:
            if etiqueta in OCULTAS:
                self.oculto -= 1
            return
        for k in range(len(self.pila) - 1, 0, -1):
            if self.pila[k][0].etiqueta == etiqueta:
                del self.pila[k:]
                return

    def candidatos(self, simples, js, js_min):
        """Los elementos que pueden casar con un compuesto: alguna de sus partes la tienen que tener de verdad."""
        estrictas, posibles = [], []
        for s in simples:
            if s[0] == 't':
                estrictas.append(self.por_etiqueta.get(s[1], ()))
            elif s[0] in 'ci':
                indice = self.por_clase if s[0] == 'c' else self.por_id
                (posibles if s[1] in js else estrictas).append(indice.get(s[1], ()))
            elif s[0] == 'a':
                (posibles if s[1] in js_min else estrictas).append(self.por_atributo.get(s[1], ()))
        if estrictas:
            return min(estrictas, key=len)
        if posibles:
            return list({id(nodo): nodo for lista in posibles for nodo in lista}.values())
        return self.nodos


class Criterio:
    """Decide si un selector puede casar con algo de la página cuando se pinta por primera vez."""

    def __init__(self, html, js):
        self.arbol = Arbol(html)
        self.js, self.js_min = frozenset(js), frozenset(p.lower() for p in js)
        self.vistos, self.cumplen = {}, {}

    def cumplidores(self, simples):
        """Los elementos de la página que cumplen un compuesto. La hoja repite los mismos miles de veces."""
        clave = tuple(simples)
        validos = self.cumplen.get(clave)
        if validos is None:
            validos = self.cumplen[clave] = {
                nodo for nodo in self.arbol.candidatos(simples, self.js, self.js_min)
                if _compuesto(simples, nodo, self.js, self.js_min)}
        return validos

    def casa(self, selector):
        selector = selector.strip()
        if selector in self.vistos:
            return self.vistos[selector]
        compuestos = PARTES.get(selector, False)
        if compuestos is False:
            if len(PARTES) > 200000:
                PARTES.clear()
            compuestos = PARTES[selector] = partes(selector)
        if compuestos is None:
            casa = True
        elif any(s[0] == 'p' and not s[3] and s[1] in INTERACCION for _, simples in compuestos for s in simples):
            casa = False
        else:
            validos = []
            for _, simples in compuestos:
                validos.append(self.cumplidores(simples))
                if not validos[-1]:
                    break
            memo, ultimo = {}, len(compuestos) - 1
            casa = len(validos) == len(compuestos) and validos[-1] and any(
                _casa(compuestos, validos, ultimo, nodo, memo) for nodo in validos[-1])
        self.vistos[selector] = bool(casa)
        return bool(casa)


def _absolutas(css, base, maquina):
    """Las direcciones relativas de url() dejan de serlo: la regla ya no vive en la hoja sino en la página."""
    def cambiar(m):
        valor = m.group(1) if m.group(1) is not None else m.group(2) if m.group(2) is not None else m.group(3)
        if not valor or valor.startswith(('data:', '#')) or re.match(r'[a-z][a-z0-9+.-]*:', valor, re.I):
            return m.group(0)
        nueva = urljoin(base, valor.replace('\\', ''))
        partes = urlsplit(nueva)
        if partes.netloc.lower() == maquina:
            nueva = nueva[len(partes.scheme) + 3 + len(partes.netloc):]
        return 'url("%s")' % nueva.replace('"', '%22')
    return URL.sub(cambiar, css)


CARGA = os.environ.get('CVD_OPT_CARGA', '0').strip() == '1'


def _critico(piezas, criterio, animaciones, nivel):
    salida, ultima = [], {}
    for preludio, cuerpo in piezas:
        if not preludio.startswith('@'):
            if cuerpo is not None and any(criterio.casa(s) for s in _selectores(preludio)):
                regla = preludio + '{' + cuerpo + '}'
                # Solo reglas idénticas del mismo bloque. Prevalece la última posición en la cascada.
                if CARGA and '{' not in cuerpo and '}' not in cuerpo:
                    if regla in ultima:
                        salida[ultima[regla]] = ''
                    ultima[regla] = len(salida)
                salida.append(regla)
            continue
        m = re.match(r'@([\w-]+)', preludio)
        nombre = m.group(1).lower() if m else ''
        if cuerpo is None:
            if nombre == 'import':
                raise Saltar('@import')
            if nombre != 'charset':
                salida.append(preludio + ';')
        elif nombre in AGRUPAN:
            if nombre == 'media' and re.fullmatch(r'@media\s+(only\s+)?print', preludio, re.I):
                continue
            if nombre == 'layer' and preludio.strip().lower() == '@layer':
                raise Saltar('capa sin nombre')
            dentro = _critico(trocear(cuerpo), criterio, animaciones, nivel + 1)
            # Una capa se deja aunque quede vacía: su sitio en la hoja decide cuál gana.
            if dentro or nombre == 'layer':
                salida.append(preludio + '{' + dentro + '}')
        elif nombre in ANIMACIONES and nivel == 0:
            animaciones.append((preludio.split(None, 1)[1].strip() if ' ' in preludio else '', preludio, cuerpo))
        elif nombre == 'font-face' and len(cuerpo) > FUENTE_DENTRO and 'data:' in cuerpo:
            continue  # Una fuente metida en la hoja: llega con la hoja completa, que no para el pintado.
        elif nombre != 'page':
            salida.append(preludio + '{' + cuerpo + '}')
    return ''.join(salida)


def importadas(piezas, base):
    """Los «@import» sin condiciones del principio de la hoja, como direcciones, y el resto de las piezas.

    Van como <link> delante de los estilos críticos: paran el pintado igual que antes y conservan su sitio en la cascada.
    Un «@import» con condiciones o detrás de una regla sigue haciendo que la hoja se quede como está.
    """
    direcciones, n = [], 0
    for preludio, cuerpo in piezas:
        m = IMPORTADA.match(preludio) if cuerpo is None else None
        direccion = ''.join(filter(None, m.groups())) if m else ''
        if direccion:
            direcciones.append(urljoin(base, direccion.replace('\\', '')))
        elif cuerpo is not None or not preludio.lower().startswith('@charset'):
            break
        n += 1
    return direcciones, piezas[n:]


def critico(piezas, criterio, base, maquina):
    """Lo de la hoja que puede afectar a la página, listo para ir dentro de un <style>."""
    animaciones = []
    css = _critico(piezas, criterio, animaciones, 0)
    for nombre, preludio, cuerpo in animaciones:
        nombre = nombre.strip('"\'')
        # «nombre in css» antes de la expresión: con cientos de animaciones sin usar, la expresión sola recorría la hoja
        # una vez por cada una (0,45 s de cada página sin guardar en una tienda real, 07/12/2026).
        if nombre and nombre in css and re.search(r'(?<![\w-])' + re.escape(nombre) + r'(?![\w-])', css):
            css += preludio + '{' + cuerpo + '}'
    css = COMENTARIO.sub(lambda x: x.group(1) or '', css)
    css = _absolutas(css, base, maquina)
    return re.sub(r'</(style)', r'<\\/\1', css, flags=re.I)

# --------------------------------------------------------------------------------------------------------- HTML

ETIQUETA = re.compile(r'<([a-zA-Z][a-zA-Z0-9:-]*)((?:[^>"\']|"[^"]*"|\'[^\']*\')*)>')
ATRIBUTO = re.compile(r'([^\s=/>"\']+)(?:\s*=\s*(?:"([^"]*)"|\'([^\']*)\'|([^\s>"\']+)))?')
GUION = re.compile(r'<script\b((?:[^>"\']|"[^"]*"|\'[^\']*\')*)>(.*?)</script\s*>', re.S | re.I)
# Para «sellar»: las etiquetas <link> y lo que se puede sellar (guiones y hojas de módulos y tema).
ENLACE = re.compile(r'<link\b(?:[^>"\']|"[^"]*"|\'[^\']*\')*>', re.I)
SELLABLE = re.compile(r'/(themes|modules|js)/.*\.(css|js)$')
CADENA_JS = re.compile(r'"((?:[^"\\\n]|\\.)*)"|\'((?:[^\'\\\n]|\\.)*)\'|`((?:[^`\\]|\\.)*)`', re.S)
PALABRA = re.compile(r'-?[A-Za-z_][\w-]*')


def atributos(texto):
    """Los atributos de una etiqueta: {nombre en minúscula: valor}."""
    salida = {}
    for m in ATRIBUTO.finditer(texto):
        valor = next((g for g in m.groups()[1:] if g is not None), '')
        salida.setdefault(m.group(1).lower(), valor)
    return salida


def palabras_js(js):
    """Las palabras de las cadenas de un JavaScript: las clases e ids que puede poner al ejecutarse."""
    salida = set()
    for m in CADENA_JS.finditer(js):
        salida.update(PALABRA.findall(m.group(1) or m.group(2) or m.group(3) or ''))
    return salida


def palabras_en_linea(html):
    """Las palabras del JavaScript escrito dentro de la página."""
    salida = set()
    for m in GUION.finditer(html):
        if 'src' not in atributos(m.group(1)):
            salida |= palabras_js(m.group(2))
    return salida

# ------------------------------------------------------------------------------------------------- la página


def _familia(cuerpo):
    """La primera familia de un font-family, sin comillas y en minúscula."""
    m = re.search(r'font-family\s*:\s*([^;,}]+)', cuerpo, re.I)
    return m.group(1).strip().strip('"\'').strip().lower() if m else ''


def caras_de_iconos(css):
    """Las @font-face de las fuentes de iconos por ligaduras (una regla las usa con font-feature-settings "liga")."""
    iconos = {_familia(c) for c in re.findall(r'\{([^{}]*)\}', css)
              if re.search(r'font-feature-settings\s*:[^;}]*liga', c, re.I) and _familia(c)}
    return [c for c in re.findall(r'@font-face\s*\{[^{}]*\}', css, re.I) if _familia(c) in iconos]


def _bloquear(cara):
    if re.search(r'font-display\s*:', cara, re.I):
        return re.sub(r'font-display\s*:\s*[^;}]*', 'font-display:block', cara, flags=re.I)
    return cara.replace('{', '{font-display:block;', 1)


def _mismo_sitio(url, maquina):
    partes = urlsplit(url)
    return partes.netloc.lower() == maquina and partes.scheme in ('http', 'https')


@functools.lru_cache(maxsize=8)
def _minusculas(html):
    """La página en minúscula, una sola vez por texto: en una de 475 KB, rehacerla en cada mirada costaba 200 ms."""
    bajo = html.lower()
    # Algún carácter raro (İ) cambia de longitud y descuadraría las posiciones: entonces, solo las letras ASCII.
    return bajo if len(bajo) == len(html) else html.encode('utf-8', 'surrogatepass').lower().decode('utf-8', 'surrogatepass')


APERTURA = re.compile(r'<!--|<(script|style|textarea|title|template|noscript)(?![\w-])(?:[^>"\']|"[^"]*"|\'[^\']*\')*>')


@functools.lru_cache(maxsize=8)
def _inertes(html):
    """Los tramos que el navegador no lee como etiquetas: comentarios y lo de dentro de <script>, <style>, <textarea>,
    <title>, <template> y <noscript>. Devuelve dónde empieza cada uno y dónde acaba."""
    bajo, inicios, finales, pos = _minusculas(html), [], [], 0
    while True:
        m = APERTURA.search(bajo, pos)
        if not m:
            return inicios, finales
        if m.group(1) is None:
            inicio, fin = m.start() + 1, bajo.find('-->', m.start() + 2)
            fin = len(bajo) if fin < 0 else fin + 3
        else:
            inicio, fin = m.end(), bajo.find('</' + m.group(1), m.end())
            fin = len(bajo) if fin < 0 else fin
        inicios.append(inicio)
        finales.append(fin)
        pos = fin


def _inerte(html, i):
    inicios, finales = _inertes(html)
    k = bisect.bisect_right(inicios, i) - 1
    return k >= 0 and i < finales[k]


def _reales(html, patron):
    """Dónde casa de verdad el patrón (en minúscula) como etiqueta."""
    return (m.start() for m in re.finditer(patron, _minusculas(html)) if not _inerte(html, m.start()))


def _guiones(html):
    """Los <script> de la página, en orden: ni los de comentarios, cadenas de JavaScript, <noscript> o <template>."""
    for i in _reales(html, r'<script(?![\w-])'):
        m = GUION.match(html, i)
        if m:
            yield m


def _fin_cabeza(html):
    return next(_reales(html, r'</head(?![\w-])'), -1)


def _fin_cuerpo(html):
    bajo = _minusculas(html)
    i = bajo.rfind('</body')
    while i >= 0 and _inerte(html, i):
        i = bajo.rfind('</body', 0, i)
    return i


def medidas(datos):
    """Ancho y alto con que se pinta una imagen PNG, GIF, JPEG o WebP, leídos de su cabecera; None si no se saben."""
    if datos[:8] == b'\x89PNG\r\n\x1a\n' and datos[12:16] == b'IHDR':
        ancho, alto = int.from_bytes(datos[16:20], 'big'), int.from_bytes(datos[20:24], 'big')
    elif datos[:6] in (b'GIF87a', b'GIF89a'):
        ancho, alto = int.from_bytes(datos[6:8], 'little'), int.from_bytes(datos[8:10], 'little')
    elif datos[:4] == b'RIFF' and datos[8:12] == b'WEBP' and len(datos) >= 30:
        trozo = datos[12:16]
        if trozo == b'VP8X':
            ancho, alto = (int.from_bytes(datos[i:i + 3], 'little') + 1 for i in (24, 27))
        elif trozo == b'VP8L':
            bits = int.from_bytes(datos[21:25], 'little')
            ancho, alto = (bits & 0x3FFF) + 1, (bits >> 14 & 0x3FFF) + 1
        elif trozo == b'VP8 ':
            ancho, alto = (int.from_bytes(datos[i:i + 2], 'little') & 0x3FFF for i in (26, 28))
        else:
            return None
    elif datos[:2] == b'\xff\xd8':
        i, girada = 2, False
        while True:
            if i + 9 > len(datos) or datos[i] != 0xFF:
                return None
            marca = datos[i + 1]
            if marca == 0xFF:
                i += 1
                continue
            largo = int.from_bytes(datos[i + 2:i + 4], 'big')
            if marca == 0xE1 and datos[i + 4:i + 10] == b'Exif\0\0':
                girada = _girada(datos[i + 10:i + 2 + largo])
            if 0xC0 <= marca <= 0xCF and marca not in (0xC4, 0xC8, 0xCC):
                alto, ancho = int.from_bytes(datos[i + 5:i + 7], 'big'), int.from_bytes(datos[i + 7:i + 9], 'big')
                if girada:
                    ancho, alto = alto, ancho
                break
            i += 2 + largo
    else:
        return None
    return (ancho, alto) if ancho and alto else None


def _girada(tiff):
    """Si la orientación EXIF tumba la foto (5 a 8): el navegador la pinta con el ancho y el alto cambiados."""
    orden = 'little' if tiff[:2] == b'II' else 'big'
    i = int.from_bytes(tiff[4:8], orden)
    for n in range(int.from_bytes(tiff[i:i + 2], orden)):
        entrada = tiff[i + 2 + 12 * n:i + 14 + 12 * n]
        if int.from_bytes(entrada[:2], orden) == 0x0112:
            return 5 <= int.from_bytes(entrada[8:10], orden) <= 8
    return False


# El primer guion del pie de PrestaShop: el paquete de su caché de guiones o, sin ella, core.js.
PIE = re.compile(r'(?:/bottom-[0-9a-f]+\.js|/themes/core\.js)$', re.I)
ESCRIBE = re.compile(r'document\s*\.\s*write(?:ln)?\s*\(')
EJECUTABLE = ('', 'text/javascript', 'application/javascript')

# Antes del primer <script>: mientras falte lo aplazado, document.readyState dice «loading» y los manejadores de
# DOMContentLoaded, readystatechange (de document), load y onload (de window) esperan en una cola. Cuando ya ha corrido
# (cvdLiberar) se llaman en su orden: primero los de DOMContentLoaded y readystatechange, después los de load. Los que
# se apunten después de esos eventos se llaman igual, como si hubieran llegado a tiempo; y quitar el manejador antes de
# que lo llamen lo anula, también cuando la llamada ya está pendiente.
COLA = ('<script data-cvd-cola>(function(d,w){var c=[],p=[],l=0,h=null,hw=function(e){if(h)return h.call(w,e)},'
        'E=EventTarget.prototype,'
        'A=E.addEventListener,R=E.removeEventListener,'
        'D=Object.getOwnPropertyDescriptor(Document.prototype,"readyState"),'
        'O=Object.getOwnPropertyDescriptor(w,"onload");'
        'function estado(){return D&&D.get?D.get.call(d):"complete"}'
        'function busca(a,o,t,f){for(var i=a.length;i--;)if(a[i][0]===o&&a[i][1]===t&&a[i][2]===f)return i;return-1}'
        'function vale(o,t){return t==="DOMContentLoaded"&&(o===d||o===w)||t==="readystatechange"&&o===d'
        '||t==="load"&&o===w}'
        'function llama(o,t,f){var r=[o,t,f];p.push(r);r[3]=setTimeout(function(){var i=p.indexOf(r);if(i<0)return;'
        'p.splice(i,1);var v=new Event(t);try{Object.defineProperty(v,"target",{value:d});'
        'Object.defineProperty(v,"currentTarget",{value:o})}catch(e){}'
        'if(typeof f==="function")f.call(o,v);else if(f&&typeof f.handleEvent==="function")f.handleEvent(v)})}'
        'function envuelve(o){o.addEventListener=function(t,f,q){'
        'if(f&&vale(o,t)){if(!l){if(busca(c,o,t,f)<0)c.push([o,t,f,q]);return}'
        'if(t==="DOMContentLoaded"?estado()!=="loading":t==="load"&&estado()==="complete")'
        '{if(busca(p,o,t,f)<0)llama(o,t,f);return}}'
        'return A.call(this,t,f,q)};'
        'o.removeEventListener=function(t,f,q){var i=busca(c,o,t,f);if(i>=0)c.splice(i,1);i=busca(p,o,t,f);'
        'if(i>=0){clearTimeout(p[i][3]);p.splice(i,1)}return R.call(this,t,f,q)}}'
        'envuelve(d);envuelve(w);'
        'try{Object.defineProperty(d,"readyState",{configurable:true,get:function(){return l?estado():"loading"}})}'
        'catch(e){}'
        'if(O&&O.configurable&&O.get&&O.set)try{Object.defineProperty(w,"onload",{configurable:true,'
        'enumerable:O.enumerable,get:function(){return h||O.get.call(w)},'
        'set:function(f){if(l){h=null;return O.set.call(w,f)}h=typeof f==="function"?f:null;'
        'if(busca(c,w,"load",hw)<0)c.push([w,"load",hw])}})}catch(e){}'
        'w.cvdLiberar=function(){if(l)return;l=1;try{delete d.readyState}catch(e){}var r=c.splice(0);'
        'r.filter(function(x){return x[1]!=="load"}).concat(r.filter(function(x){return x[1]==="load"}))'
        '.forEach(function(x){if(x[1]!=="readystatechange")return x[0].addEventListener(x[1],x[2],x[3]);'
        'A.call(d,x[1],x[2],x[3]);if(estado()!=="loading")llama(d,x[1],x[2])});'
        '}'
        '})(document,window);</script>')

# Al final del <body>: tras DOMContentLoaded y el primer fotograma (requestAnimationFrame y luego setTimeout; 200 ms
# como mucho, por si la pestaña está oculta) ejecuta lo aplazado: primero los guiones normales en el orden del documento
# y después los defer. Las hojas completas ya están puestas: DOMContentLoaded espera a la barrera (ver HOJAS_PUESTAS).
# Si la imagen principal (<img fetchpriority="high">) aún no ha llegado, antes espera a tenerla descodificada (500 ms
# como mucho): si no, llega con el hilo ocupado en el JavaScript y se pinta después de él. En la portada del banco, el
# LCP iba 72 ms por detrás del primer pintado con la imagen ya descargada.
ESPERA_IMAGEN_MS = 500
# Bloques que en las tiendas medidas quedan siempre por debajo de la primera pantalla: con content-visibility:auto el
# navegador no los maqueta ni los pinta hasta que se acercan, y el primer fotograma sale antes. Los comentarios de
# producto, no: llevan ventanas modales position:fixed, que la contención encerraría dentro del bloque. Y si otro tema
# o un módulo mete algo fijo o un desplegable en uno de estos, el cargador se lo quita a ese bloque (suelta()).
_CLASE = r'''\bclass\s*=\s*["'][^"'>]*(?<![\w-])%s(?![\w-])'''
ABAJO = (('.product__bottom', _CLASE % 'product__bottom'), ('.ps-categoryproducts', _CLASE % 'ps-categoryproducts'),
         ('#footer', r'''<footer\b[^>]*?\bid\s*=\s*["']?footer(?![\w-])'''))
REGLA_ABAJO = '{content-visibility:auto;contain-intrinsic-size:auto 600px}'
PRECARGAR = ('<script data-cvd-precargar>(function(d){var p=d.querySelector("template[data-cvd-precargas]");'
             'if(p)d.head.appendChild(d.importNode(p.content,true))})(document);</script>')
# Entre un guion en línea y el siguiente, cede el turno con scheduler.yield() (donde existe) para que un toque del
# visitante no espere a que acaben todos; sin él, sigue de seguido como siempre. El orden no cambia.
CARGADOR = ('<script data-cvd-cargador>(function(d,w){var hecho=0,ya2=0;'
            'function suelta(){var s=d.querySelector("style[data-cvd-abajo]"),r=s&&s.sheet&&s.sheet.cssRules[0];'
            'if(!r||!("contentVisibility" in d.body.style))return;'
            '[].forEach.call(d.querySelectorAll(r.selectorText),function(b){if(b.style.contentVisibility)return;'
            'var t=b.getElementsByTagName("*"),i,p;for(i=0;i<t.length;i++){p=getComputedStyle(t[i]).position;'
            'if(p==="fixed"||p==="sticky"||t[i].classList&&t[i].classList.contains("dropdown-menu"))'
            '{b.style.contentVisibility="visible";return}}})}'
            'function entra(){var z=0,g=function(){if(!z++)guiones()};'
            'requestAnimationFrame(function(){setTimeout(g,0)});setTimeout(g,200)}'
            'function corre(){if(hecho)return;hecho=1;suelta();if(d.prerendering)'
            'EventTarget.prototype.addEventListener.call(d,"prerenderingchange",entra,{once:true});else guiones()}'
            'function cede(g){var y=w.scheduler;if(y&&y.yield)y.yield().then(g,g);else g()}'
            'function guiones(){var l=[].slice.call(d.querySelectorAll(\'script[type="text/cvd-tras-pintado"]\'));'
            'l=l.filter(function(s){return!s.hasAttribute("data-cvd-defer")})'
            '.concat(l.filter(function(s){return s.hasAttribute("data-cvd-defer")}));'
            '(function sig(i){if(i>=l.length){suelta();if(w.cvdLiberar)w.cvdLiberar();return}'
            'var v=l[i],n=d.createElement("script"),k,a,s=0,f=function(){if(!s++)sig(i+1)};'
            'for(k=0;k<v.attributes.length;k++){a=v.attributes[k];'
            'if(a.name==="type"||a.name==="data-cvd-defer")continue;'
            'n.setAttribute(a.name==="data-cvd-diferido"?"src":a.name,a.value)}'
            'if(v.hasAttribute("data-cvd-diferido")){n.async=false;n.addEventListener("load",f);'
            'n.addEventListener("error",f);v.parentNode.replaceChild(n,v)}'
            'else{n.text=v.text;v.parentNode.replaceChild(n,v);cede(f)}})(0)}'
            'function va(){if(ya2)return;ya2=1;requestAnimationFrame(function(){setTimeout(corre,0)});'
            'setTimeout(corre,200)}'
            'function arranca(){var i=d.querySelector(\'img[fetchpriority="high"]\');if(!i||i.complete)return va();'
            'setTimeout(va,' + str(ESPERA_IMAGEN_MS) + ');if(i.decode)i.decode().then(va,va);'
            'else{i.addEventListener("load",va);i.addEventListener("error",va)}}'
            'if(d.readyState==="loading")EventTarget.prototype.addEventListener.call(d,"DOMContentLoaded",arranca);'
            'else arranca()})(document,window);</script>')

# La garantía que da el navegador, que un guion no se ejecuta hasta que están los estilos que tiene delante, no se puede
# perder: la tienda mide y mueve bloques con su JavaScript y, solo con los estilos críticos, la cabecera se encogía y
# volvía (una tienda real, 07/12/2026: CLS de 0,001 a 0,295). La hoja de <head> se queda en su sitio con
# media="print", que no para nada, y delante del primer guion del <body> va una copia normal, la barrera: lo de encima se
# pinta con los estilos críticos y el guion siguiente (y DOMContentLoaded) esperan a la hoja entera. Entonces este guion
# devuelve su media a la de <head> y quita la copia, así el orden de la cascada es el de la tienda.
HOJAS_PUESTAS = ('<script data-cvd-hojas>(function(d){var b=d.querySelectorAll("link[data-cvd-barrera]");'
                 '[].forEach.call(d.querySelectorAll("link[data-cvd-hoja]"),function(x,i){var y=b[i],f=function(){'
                 'x.onload=x.onerror=null;x.media=x.getAttribute("data-cvd-hoja");'
                 'if(y&&y.parentNode)y.parentNode.removeChild(y)};'
                 'if(x.sheet)f();else x.onload=x.onerror=f})})(document);</script>')


# Quita la marca de las <img> con hueco reservado en cuanto llegan o fallan (la captura ve el load de cada imagen).
HUECOS = ('<script data-cvd-huecos>!function(f){document.addEventListener("load",f,!0);'
          'document.addEventListener("error",f,!0)}(function(e){var t=e.target;'
          't&&t.tagName==="IMG"&&t.removeAttribute("data-cvd-m")});</script>')


CADENA_O_COMENTARIO = re.compile(r'''("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*')|/\*.*?\*/|//[^\n]*''', re.S)
# Con cualquiera de estas cosas no se da por hecho que al guion le dé igual el estilo de la página.
MIRA_LA_PAGINA = re.compile(r'''[`/$]|=>|\]\s*\(|\)\s*\(|\b(?:document|function|jQuery|eval|new|class|import|getComputedStyle)\b'''
                            r'''|\.\s*(?:offset\w*|client\w*|scroll\w*|style\w*|body|head)\b''')


def _inofensivo(js):
    """Un guion que solo apunta datos (window.x = {…}, dataLayer.push({…})): le da igual que los estilos hayan llegado."""
    codigo = CADENA_O_COMENTARIO.sub(lambda m: '""' if m.group(1) else ' ', js)
    return (not MIRA_LA_PAGINA.search(codigo)
            and all(n in ('push', 'typeof', 'if') for n in re.findall(r'([\w]+)\s*\(', codigo)))


def _sin_atributos(etiqueta, nombres):
    """La etiqueta sin esos atributos."""
    cabeza, resto = re.match(r'(<[a-zA-Z][\w:-]*)(.*)$', etiqueta, re.S).groups()
    return cabeza + ATRIBUTO.sub(lambda a: '' if a.group(1).lower() in nombres else a.group(0), resto)


def _con_atributos(etiqueta, texto):
    fin = len(etiqueta) - (2 if etiqueta.endswith('/>') else 1)
    return etiqueta[:fin].rstrip() + ' ' + texto + etiqueta[fin:]


def _comillas(valor):
    return valor.replace('"', '&quot;')


# Prioridad de las imágenes: fetchpriority="high" solo en la principal y nunca junto a loading="lazy" (el navegador la
# pediría tarde igual), "low" en las diapositivas de un carrusel que no se ven y loading="lazy" en el pie y los bloques de
# abajo. Para saber dónde está cada <img> se recorren los bloques que la contienen.
BLOQUES = ('div', 'li', 'ul', 'ol', 'section', 'footer', 'article', 'aside', 'nav', 'main', 'header')
MARCA_BLOQUE = r'</?(?:%s|img)(?![\w-])' % '|'.join(BLOQUES)
PEREZOSAS = {'data-src', 'data-lazy', 'data-lazy-src', 'data-original', 'data-srcset'}
RUEDA_SWIPER = re.compile(r'''<(div|span)\b(?:[^>"']|"[^"]*"|'[^']*')*?\bclass\s*=\s*["'][^"'>]*(?<![\w-])'''
                          r'''swiper-lazy-preloader(?![\w-])[^"'>]*["'](?:[^>"']|"[^"]*"|'[^']*')*>\s*</\1\s*>''', re.I)


# Con --precarga=prerender, antes de todo (y de la COLA): mientras la página se pinta por adelantado (document.prerendering)
# no deja entrar en ella ningún <script> de otro sitio (Google Analytics, Tag Manager, píxeles) ni salir balizas
# (navigator.sendBeacon) ni peticiones de la página (XMLHttpRequest, fetch). Los guarda en orden y, cuando el visitante entra en la página (prerenderingchange) y ya se ha
# pintado un fotograma, los suelta. Los <script async> de otro sitio que trae la página escritos tal cual los convierte el
# optimizador en text/cvd-fuera (Pagina.fuera): la GUARDIA los vuelve a poner al entrar, o al leerlos si la página no se
# pintó por adelantado. El JavaScript de la propia tienda que va tras el pintado ya espera en el CARGADOR.
INICIO_VIGILA = 'if(!F)return;' if CARGA else ''
AL_LEER = ('if(F)A.call(d,"DOMContentLoaded",function(){L=1;if(m)m.disconnect();if(!e&&h<F)suelta()});'
           if CARGA else 'A.call(d,"DOMContentLoaded",function(){L=1;if(m)m.disconnect();if(!e)suelta()});')
GUARDIA = ('<script data-cvd-guardia>(function(d,w){var F=@F@,h=0,q=[],e=0,L=0,m,o=w.location.origin,n=w.navigator,'
           'B=n.sendBeacon,A=w.EventTarget.prototype.addEventListener;'
           'function fuera(x){var s;if(!x||x.nodeType!==1||String(x.tagName).toUpperCase()!=="SCRIPT"'
           '||!(s=x.getAttribute("src")))return 0;try{return new w.URL(s,d.baseURI).origin!==o}catch(z){return 0}}'
           'function guarda(P,k,i){var f=P&&P[k];if(!f)return;P[k]=function(){var a=arguments,j;'
           'if(e)for(j=i<0?0:i;j<(i<0?a.length:i+1);j++)if(fuera(a[j])){q.push([f,this,a,k]);return i<0?void 0:a[i]}'
           'return f.apply(this,a)}}'
           'function suelta(){[].forEach.call(d.querySelectorAll(\'script[type="text/cvd-fuera"]\'),function(v){'
           'var x=d.createElement("script"),k,a;for(k=0;k<v.attributes.length;k++){a=v.attributes[k];'
           'if(a.name!=="type")x.setAttribute(a.name==="data-cvd-fuera"?"src":a.name,a.value)}'
           'x.async=true;v.parentNode.replaceChild(x,v);h++})}'
           'function vigila(){' + INICIO_VIGILA + 'suelta();if(h>=F||L)return;m=new w.MutationObserver(function(){suelta();'
           'if(h>=F)m.disconnect()});m.observe(d.documentElement,{childList:true,subtree:true})}'
           + AL_LEER +
           'if(!d.prerendering)return vigila();e=1;'
           'guarda(w.Node.prototype,"appendChild",0);guarda(w.Node.prototype,"insertBefore",0);'
           'guarda(w.Element.prototype,"append",-1);guarda(w.Element.prototype,"prepend",-1);'
           'guarda(w.Element.prototype,"insertAdjacentElement",1);'
           'if(B)n.sendBeacon=function(){if(e){q.push([B,n,arguments]);return true}return B.apply(n,arguments)};'
           # Las peticiones de la propia página (XMLHttpRequest y fetch) también esperan: las de una página pintada por
           # adelantado salen marcadas como precarga, el borde las rechaza con 503 y al entrar nadie las repetía
           # (una tienda real, 07/12/2026: opiniones y bloques por AJAX sin cargar en la ficha).
           'var X=w.XMLHttpRequest&&w.XMLHttpRequest.prototype,O=X&&X.open,S=X&&X.send,G=w.fetch;'
           'if(S){X.open=function(){this.cvdSinc=arguments[2]===false;return O.apply(this,arguments)};'
           'X.send=function(){if(e&&!this.cvdSinc){q.push([S,this,arguments]);return}return S.apply(this,arguments)}}'
           'if(G)w.fetch=function(){var a=arguments;if(!e)return G.apply(w,a);'
           'return new w.Promise(function(v,r){q.push([function(){G.apply(w,a).then(v,r)},w,[]])})};'
           'A.call(d,"prerenderingchange",function(){var z=0,g=function(){if(z++)return;e=0;vigila();'
           'q.splice(0).forEach(function(x){try{x[0].apply(x[1],x[2])}catch(y){'
           'if(x[3]==="insertBefore")try{x[1].appendChild(x[2][0])}catch(y2){}}})};'
           'w.requestAnimationFrame(function(){w.setTimeout(g,0)});w.setTimeout(g,200)},{once:true})'
           '})(document,window);</script>')


# El listado necesita la primera petición para comparar los productos y detectar el final.
# Solo se limita el adelanto opcional. Se conservan las llamadas con devolución, los filtros,
# la restauración de página y el control de peticiones en curso del propio módulo.
LISTADO = (
    'try{if(w.jQuery)w.jQuery(function(){try{(function(k){'
    'if(!k||k.cvdLista||!["1.1.13","2.1.4"].includes(k.VERSION)||k.CURRENT_PAGE!==1'
    '||k.SANDBOX_MODE||typeof k.getProductsPage!=="function"'
    '||typeof k.prefetchMultipleProductPages!=="function")return;'
    'var previo=k.prefetchMultipleProductPages,pedir=k.getProductsPage;'
    'k.getProductsPage=function(a){'
    'if(a&&!a.callback&&a.page===0&&k.current_page_top===1)return false;'
    'if(a&&!a.callback&&k.page_cache&&k.page_cache[a.page]&&k.page_cache[a.page].loaded===false)return false;'
    'return pedir.apply(this,arguments)};'
    'k.prefetchMultipleProductPages=function(a){'
    'if(!a||a.number!==3||a.callback||!k.page_cache||typeof k.current_page_bottom!=="number"'
    '||!k.page_cache[1]||!k.page_cache[1].loaded)return previo.apply(this,arguments);'
    'var sig=k.current_page_bottom+1;'
    'if(a.page>sig||a.page+3<=sig)return previo.apply(this,arguments);'
    'if(k.page_cache[sig]||k.waiting_for_next_page)return;'
    'var lista=d.querySelector("#js-product-list");'
    'if(!lista)return previo.apply(this,arguments);'
    'if(lista.getBoundingClientRect().bottom>w.innerHeight*2)return;'
    'return previo.call(this,{page:sig,number:1})};'
    'k.cvdLista=true})(w.kiwik&&w.kiwik.infinitescroll)}catch(ignorado){}})}catch(ignorado){}'
)


class Pagina:
    def __init__(self, maquina, traer, imagen_max, tras_pintado=True, prerender=False):
        self.maquina, self.traer, self.imagen_max, self.tras_pintado = maquina, traer, imagen_max, tras_pintado
        self.hechos, self.aplazados, self.diferir, self.precargas = [], 0, False, []
        self.prerender, self.fueras = prerender, 0
        self.barreras, self.heroe = [], None
        self.sello, self.sellados = '', 0

    def hojas(self, html):
        """Las hojas que paran el pintado: (posición, etiqueta, dirección)."""
        salida = []
        for m in re.finditer(r'<link\b(?:[^>"\']|"[^"]*"|\'[^\']*\')*>', html, re.I):
            atr = atributos(m.group(0)[5:-1])
            rel = atr.get('rel', '').lower().split()
            media = atr.get('media', 'all').strip().lower() or 'all'
            href = urljoin('https://%s/' % self.maquina, atr.get('href', ''))
            if ('stylesheet' not in rel or 'alternate' in rel or media not in ('all', 'screen')
                    or 'onload' in atr or 'disabled' in atr or not _mismo_sitio(href, self.maquina)
                    or _inerte(html, m.start())):
                continue
            salida.append((m.start(), m.group(0), href))
        return salida

    def guiones(self, html):
        """Las palabras del JavaScript de la propia tienda que carga la página."""
        palabras = set()
        for m in GUION.finditer(html):
            src = atributos(m.group(1)).get('src')
            if not src:
                continue
            url = urljoin('https://%s/' % self.maquina, src)
            if not _mismo_sitio(url, self.maquina):
                continue
            estado, tipo, datos = self.traer(url, '*/*')
            if estado == 200 and len(datos) <= MAXIMO_FICHERO:
                clave = hashlib.sha1(datos).hexdigest()
                palabras |= GUIONES.obtener(clave, lambda: palabras_js(datos.decode('utf-8', 'replace')))
        return palabras

    def estilos(self, html):
        # Solo las de <head>: una del <body> puede ir detrás de la barrera y se quedaría sin devolverle su media.
        cabeza = _fin_cabeza(html)
        hojas = [h for h in self.hojas(html) if h[0] < cabeza]
        if not hojas or _fin_cuerpo(html) < 0:
            return html
        criterio = Criterio(html, self.guiones(html) | palabras_en_linea(html))
        cambios = []
        for _, etiqueta, href in hojas:
            try:
                estado, tipo, datos = self.traer(href, 'text/css,*/*;q=0.1')
                if estado != 200 or 'css' not in tipo or len(datos) > MAXIMO_FICHERO:
                    raise Saltar('la hoja no llega (%s %s)' % (estado, tipo))
                texto = datos.decode('utf-8')
                piezas = HOJAS.obtener(hashlib.sha1(datos).hexdigest(), lambda: trocear(texto))
                fuera, resto = importadas(piezas, href)
                css = critico(resto, criterio, href, self.maquina)
                if len(css) > PROPORCION * len(texto):
                    raise Saltar('casi toda la hoja hace falta (%d de %d)' % (len(css), len(texto)))
            except (Saltar, UnicodeDecodeError) as e:
                print('%s: %s' % (href, e), file=sys.stderr, flush=True)
                continue
            media = atributos(etiqueta[5:-1]).get('media', '').strip() or 'all'
            diferida = _con_atributos(_sin_atributos(etiqueta, {'media', 'fetchpriority'}),
                                      'media="print" data-cvd-hoja="%s" fetchpriority="low"' % media)
            barrera = _con_atributos(_sin_atributos(etiqueta, {'id', 'fetchpriority'}),
                                     'data-cvd-barrera fetchpriority="low"')
            solo = '' if media == 'all' else ' media="%s"' % media
            previas = ''.join('<link rel="stylesheet" href="%s"%s>' % (u.replace('&', '&amp;').replace('"', '%22'), solo)
                              for u in fuera)
            cambios.append((etiqueta, '%s<style data-cvd-critico>%s</style>%s<noscript>%s</noscript>'
                            % (previas, css, diferida, etiqueta), barrera))
            self.hechos.append('css %d/%d' % (len(css), len(texto)))
            if fuera:
                self.hechos.append('import %d' % len(fuera))
        for viejo, nuevo, barrera in cambios:
            if html.count(viejo) == 1:
                html = html.replace(viejo, nuevo)
                self.barreras.append(barrera)
        return html

    def barrera(self, html):
        """Las barreras, delante del primer guion del <body> que se ejecuta al leerlo; sin ninguno, al final."""
        if not self.barreras:
            return html
        cuerpo, sitio = next(_reales(html, r'<body(?![\w-])'), -1), _fin_cuerpo(html)
        for m in _guiones(html):
            atr = atributos(m.group(1))
            if (cuerpo < 0 or m.start() < cuerpo or atr.get('type', '').strip().lower() not in EJECUTABLE
                    or 'nomodule' in atr or ('src' in atr and set(atr) & {'async', 'defer'})
                    or ('src' not in atr and _inofensivo(m.group(2)))):
                continue
            sitio = m.start()
            break
        for etiqueta in ('svg', 'select'):  # Dentro de estos un <link> no vale: la barrera va antes del bloque.
            antes = [i for i in _reales(html, r'</?%s(?![\w-])' % etiqueta) if i < sitio]
            if antes and html[antes[-1] + 1] != '/' and html[html.find('>', antes[-1]) - 1] != '/':
                sitio = antes[-1]
        return html[:sitio] + ''.join(self.barreras) + HOJAS_PUESTAS + html[sitio:]

    def reservar(self, html):
        """El hueco de las <img>: al adelantar el pintado llegarían después y empujarían lo demás.

        También las que traen width y height: si el tema deja los dos en auto, hasta llegar no ocupan nada.

        Solo mientras no han llegado: al cargar (o fallar) se quita la marca y la imagen queda como sin el optimizador.
        Las de srcset, <picture> o carga perezosa por JavaScript no se tocan: su tamaño no se sabe desde aquí."""
        if not (self.barreras or self.aplazados):
            return html
        bajo, cambios, reglas, miradas = _minusculas(html), [], {}, {}
        for i in _reales(html, r'<img(?![\w-])'):
            m = ETIQUETA.match(html, i)
            if not m:
                continue
            atr = atributos(m.group(2))
            src = atr.get('src', '').strip().replace('&amp;', '&')
            if (not src or 'srcset' in atr
                    or set(atr) & {'data-src', 'data-lazy', 'data-lazy-src', 'data-original', 'data-srcset'}):
                continue
            abre = bajo.rfind('<picture', 0, i)
            if abre >= 0 and bajo.find('</picture', abre, i) < 0:
                continue
            url = urljoin('https://%s/' % self.maquina, src)
            if not _mismo_sitio(url, self.maquina):
                continue
            if url not in miradas:
                if len(miradas) >= IMAGENES_TOPE:
                    continue
                miradas[url] = self.medir(url)
            if not miradas[url]:
                continue
            clave = '%dx%d' % miradas[url]
            reglas[clave] = miradas[url]
            corte = m.end(1)
            cambios.append((corte, ' data-cvd-m="%s"' % clave))
        if not cambios:
            return html
        original, partes, pos = html, [], 0
        for corte, marca in cambios:
            partes += [html[pos:corte], marca]
            pos = corte
        html = ''.join(partes) + html[pos:]
        css = ''.join(':where(img[data-cvd-m="%s"]){contain:size;contain-intrinsic-size:%dpx %dpx;aspect-ratio:auto %d/%d}'
                      % ((clave,) + wh + wh) for clave, wh in sorted(reglas.items()))
        sitio = min([x for x in (_fin_cabeza(html), next((m.start() for m in _guiones(html)), -1)) if x >= 0],
                    default=-1)
        if sitio < 0:
            return original
        self.hechos.append('hueco %d' % len(cambios))
        return (html[:sitio] + '<style data-cvd-medidas>@supports (contain-intrinsic-size:1px 1px){%s}</style>' % css
                + HUECOS + html[sitio:])

    def medir(self, url):
        antes = MEDIDAS.get(url)
        if antes and antes[0] > time.monotonic():
            return antes[1]
        estado, tipo, datos = self.traer(url, 'image/*')
        if estado != 200 or not tipo.startswith('image/'):
            return None
        wh = medidas(datos)
        if len(MEDIDAS) >= 20000:
            MEDIDAS.clear()
        MEDIDAS[url] = (time.monotonic() + MEDIDA_VALE, wh)
        return wh

    def prioridad(self, html):
        """Con qué prioridad pide el navegador cada <img>.

        - La primera diapositiva del carrusel de Panda (st_swiper) llega sin src: su JavaScript la carga al final y es lo
          más grande de la portada. Se le pone ya como la dejaría él (src, swiper-lazy-loaded) y con fetchpriority="high",
          salvo que la página ya marque otra imagen como principal.
        - fetchpriority="high" con loading="lazy": se quita lo segundo, que la retrasa hasta saber si se ve.
        - Las de una diapositiva de Bootstrap que no es la activa (no se ven): fetchpriority="low".
        - Las del pie y de los bloques de abajo (los de ABAJO): loading="lazy".
        Solo cambia las que no traen ya su prioridad o su carga: lo que decidió la tienda manda."""
        bajo, pila, imagenes = _minusculas(html), [], []

        def cierra(k, donde):
            for e in pila[k:]:
                e['fin'] = donde
            del pila[k:]

        for i in _reales(html, MARCA_BLOQUE):
            if bajo.startswith('</', i):
                nombre = re.match(r'</([a-z]+)', bajo[i:i + 12]).group(1)
                k = next((k for k in range(len(pila) - 1, -1, -1) if pila[k]['nombre'] == nombre), -1)
                if k >= 0:
                    cierra(k, i)
                continue
            m = ETIQUETA.match(html, i)
            if not m:
                continue
            nombre, atr = m.group(1).lower(), atributos(m.group(2))
            if nombre == 'img':
                caja = next((e for e in reversed(pila) if e['tipo']), None)
                imagenes.append((m, atr, caja, any(e['abajo'] for e in pila)))
                continue
            if nombre == 'li':  # Un <li> cierra el anterior de la misma lista, aunque quede un <div> abierto dentro.
                for k in range(len(pila) - 1, -1, -1):
                    if pila[k]['nombre'] == 'li':
                        cierra(k, i)
                        break
                    if pila[k]['nombre'] != 'div':
                        break
            clases = set(atr.get('class', '').lower().split())
            e = {'nombre': nombre, 'fin': -1, 'tipo': '', 'indice': 0, 'cuenta': 0, 'activo': 'active' in clases,
                 'envoltorio': 'swiper-wrapper' in clases,
                 'abajo': atr.get('id', '').strip().lower() == 'footer' or bool(clases & {'product__bottom',
                                                                                         'ps-categoryproducts'})}
            if 'swiper-slide' in clases:
                padre = next((x for x in reversed(pila) if x['envoltorio']), None)
                e['tipo'] = 'swiper'
                if padre:
                    padre['cuenta'] += 1
                    e['indice'] = padre['cuenta']
            elif 'carousel-item' in clases:
                e['tipo'] = 'carrusel'
            pila.append(e)

        heroe = None
        if not any(a.get('fetchpriority', '').strip().lower() == 'high' for _, a, _, _ in imagenes):
            primera = next((x for x in imagenes if 'st_swiper_image' in x[1].get('class', '').lower().split()), None)
            if primera:
                m, atr, caja, _ = primera
                clases = set(atr.get('class', '').lower().split())
                src = atr.get('src', '').strip().lower()
                if ('swiper-lazy' in clases and not clases & {'swiper-lazy-loaded', 'swiper-lazy-loading'}
                        and atr.get('data-src', '').strip() and (not src or src.startswith('data:'))
                        and caja and caja['tipo'] == 'swiper' and caja['indice'] == 1 and caja['fin'] > m.end()):
                    heroe = primera
        cambios, altas, bajas, perezosas = [], 0, 0, 0
        for x in imagenes:
            m, atr, caja, abajo = x
            prio = atr.get('fetchpriority', '').strip().lower()
            src = atr.get('src', '').strip()
            real = bool(src) and not src.lower().startswith('data:')
            if x is heroe:
                texto = 'class="%s" src="%s"' % (_comillas((atr.get('class', '').strip() + ' swiper-lazy-loaded').strip()),
                                                 _comillas(atr['data-src'].strip()))
                if atr.get('data-srcset', '').strip():
                    texto += ' srcset="%s"' % _comillas(atr['data-srcset'].strip())
                nueva = _con_atributos(_sin_atributos(m.group(0), {'class', 'src', 'srcset', 'data-src', 'data-srcset',
                                                                   'loading', 'fetchpriority'}),
                                       texto + ' fetchpriority="high"')
                cambios.append((m.start(), m.end(), nueva))
                self.heroe = nueva
                abre = bajo.rfind('<picture', 0, m.start())
                if abre >= 0 and bajo.find('</picture', abre, m.start()) < 0:
                    for s in re.finditer(r'<source(?![\w-])', bajo[abre:m.start()]):
                        f = ETIQUETA.match(html, abre + s.start())
                        if not f or _inerte(html, f.start()):
                            continue
                        fuente = atributos(f.group(2))
                        if fuente.get('data-srcset', '').strip() and 'srcset' not in fuente:
                            cambios.append((f.start(), f.end(), _con_atributos(
                                _sin_atributos(f.group(0), {'data-srcset'}),
                                'srcset="%s"' % _comillas(fuente['data-srcset'].strip()))))
                for r in RUEDA_SWIPER.finditer(html, m.end(), caja['fin']):
                    if not _inerte(html, r.start()):
                        cambios.append((r.start(), r.end(), ''))
            elif prio == 'high' and atr.get('loading', '').strip().lower() == 'lazy':
                cambios.append((m.start(), m.end(), _sin_atributos(m.group(0), {'loading'})))
                altas += 1
            elif not prio and real and caja and caja['tipo'] == 'carrusel' and not caja['activo']:
                cambios.append((m.start(), m.end(), _con_atributos(m.group(0), 'fetchpriority="low"')))
                bajas += 1
            elif abajo and real and not prio and 'loading' not in atr and not set(atr) & PEREZOSAS:
                cambios.append((m.start(), m.end(), _con_atributos(m.group(0), 'loading="lazy"')))
                perezosas += 1
        if not cambios:
            return html
        partes, pos = [], len(html)
        for inicio, fin, texto in sorted(cambios, reverse=True):
            partes += [html[fin:pos], texto]
            pos = inicio
        html = html[:pos] + ''.join(reversed(partes))
        self.hechos += (['portada'] if heroe else []) + ['%s %d' % (n, v) for n, v in
                                                         (('alta', altas), ('baja', bajas), ('perezosa', perezosas)) if v]
        return html

    def imagen(self, html):
        if self.imagen_max <= 0:
            return html
        m = re.search(r'<img\b(?:[^>"\']|"[^"]*"|\'[^\']*\')*>', html, re.I)
        while m and (atributos(m.group(0)[4:-1]).get('fetchpriority', '').lower() != 'high' or _inerte(html, m.start())):
            m = re.compile(r'<img\b(?:[^>"\']|"[^"]*"|\'[^\']*\')*>', re.I).search(html, m.end())
        if not m or m.group(0) == self.heroe:  # La de la portada pesa demasiado: pedirla en cada página sería en balde.
            return html
        etiqueta, atr = m.group(0), atributos(m.group(0)[4:-1])
        abre = _minusculas(html).rfind('<picture', 0, m.start())
        if abre >= 0 and _minusculas(html).find('</picture', abre, m.start()) < 0 \
                and re.search(r'<source\b', html[abre:m.start()], re.I):
            return html  # Las <source> mandan sobre la <img>: tocarla no serviría.
        # Con srcset elige el navegador, y otra candidata puede ser otra foto (otro recorte, otro tamaño): no se toca.
        if atr.get('srcset', '').strip() or not atr.get('src', '').strip():
            return html
        url = urljoin('https://%s/' % self.maquina, atr['src'])
        ruta = urlsplit(url).path.lower()
        if not _mismo_sitio(url, self.maquina) or not ruta.endswith(('.jpg', '.jpeg', '.png', '.webp', '.avif', '.gif')):
            return html
        estado, tipo, datos = self.traer(url, 'image/webp,image/*;q=0.8', borde=True)
        tipo = tipo.split(';')[0].strip().lower()
        if estado != 200 or not tipo.startswith('image/') or not datos or len(datos) > self.imagen_max:
            return html
        nueva, cuantas = re.subn(r'''(\ssrc\s*=\s*)(?:"[^"]*"|'[^']*'|[^\s>]+)''',
                                 lambda x: x.group(1) + '"data:%s;base64,%s"' % (tipo, base64.b64encode(datos).decode()),
                                 etiqueta, count=1, flags=re.I)
        if cuantas != 1 or html.count(etiqueta) != 1:
            return html
        self.hechos.append('img %d' % len(datos))
        return html.replace(etiqueta, nueva)

    def en_linea(self, html):
        """Los <script src> de la propia tienda que paran el pintado desde <head> y pesan poco, dentro de la página."""
        cabeza = _fin_cabeza(html)
        if cabeza < 0:
            return html
        cambios = []
        for m in _guiones(html):
            if m.start() >= cabeza:
                break
            atr = atributos(m.group(1))
            tipo = atr.get('type', '').strip().lower()
            if ('src' not in atr or m.group(2).strip()
                    or set(atr) & {'async', 'defer', 'nomodule', 'integrity', 'crossorigin', 'onload', 'onerror', 'nonce'}
                    or tipo not in ('', 'text/javascript', 'application/javascript')):
                continue
            url = urljoin('https://%s/' % self.maquina, atr['src'])
            if not _mismo_sitio(url, self.maquina):
                continue
            estado, tipo, datos = self.traer(url, '*/*')
            if estado != 200 or 'script' not in tipo or not datos or len(datos) > GUION_DENTRO:
                continue
            try:
                js = datos.decode('utf-8')
            except UnicodeDecodeError:
                continue
            # Dentro de un <script> esto cambiaría dónde acaba el guion, y currentScript.src dejaría de existir.
            if re.search(r'<!--|<script|</script|currentScript|sourceMappingURL', js, re.I):
                continue
            cambios.append((m.group(0), '<script data-cvd-src="%s">%s</script>'
                            % (atr['src'].replace('"', '%22'), js)))
        for viejo, nuevo in cambios:
            if html.count(viejo) == 1:
                html = html.replace(viejo, nuevo)
                self.hechos.append('js %d' % (len(nuevo) - len(viejo)))
        return html

    def fuentes(self, html):
        """Fuera los preload de fuentes de <head> si los estilos ya van dentro; los iconos, con font-display:block."""
        cabeza = _fin_cabeza(html)
        if cabeza < 0 or '<style data-cvd-critico>' not in html[:cabeza]:
            return html
        quitar = []
        for m in re.finditer(r'<link\b(?:[^>"\']|"[^"]*"|\'[^\']*\')*>', html[:cabeza], re.I):
            atr = atributos(m.group(0)[5:-1])
            if ('preload' in atr.get('rel', '').lower().split() and atr.get('as', '').strip().lower() == 'font'
                    and not _inerte(html, m.start())):
                quitar.append((m.start(), m.end()))
        if not quitar:
            return html
        caras = caras_de_iconos(''.join(re.findall(r'<style data-cvd-critico>(.*?)</style>', html, re.S)))
        for inicio, fin in reversed(quitar):
            html = html[:inicio] + html[fin:]
        if caras:
            # Después de la hoja completa: de dos @font-face iguales manda la última, y la de la hoja dice swap.
            cabeza = _fin_cabeza(html)
            html = html[:cabeza] + '<style data-cvd-fuentes>%s</style>' % ''.join(map(_bloquear, caras)) + html[cabeza:]
        self.hechos.append('fuentes %d/%d' % (len(quitar), len(caras)))
        return html

    def aplazar(self, html):
        """Desde el primer guion del pie de PrestaShop, y los defer, ejecutados tras el primer fotograma (punto 5)."""
        if not self.diferir:
            return html
        cabeza, elegidos, pie = _fin_cabeza(html), [], None
        for m in _guiones(html):
            atr = atributos(m.group(1))
            if atr.get('type', '').strip().lower() not in EJECUTABLE or set(atr) & {'async', 'nomodule'}:
                continue
            if pie is None and 'src' in atr and 0 <= cabeza < m.start() and PIE.search(urlsplit(atr['src']).path):
                pie = m.start()
            if pie is not None or ('src' in atr and 'defer' in atr):
                elegidos.append((m, atr))
        if pie is None:
            return html
        partes, pos, precargas = [], 0, []
        for m, atr in elegidos:
            if 'src' in atr:
                url = urljoin('https://%s/' % self.maquina, atr['src'])
                if not _mismo_sitio(url, self.maquina):
                    return html  # De otro sitio: no se sabe qué hace ni cuándo espera ejecutarse.
                estado, tipo, datos = self.traer(url, '*/*')
                if estado != 200 or len(datos) > MAXIMO_FICHERO:
                    return html
                js = datos.decode('utf-8', 'replace')
            else:
                js = m.group(2)
            if ESCRIBE.search(js):
                return html  # Tras la carga, document.write borraría la página.
            nuevo = []
            for a in ATRIBUTO.finditer(m.group(1)):
                nombre = a.group(1).lower()
                if nombre not in ('type', 'defer'):
                    nuevo.append('data-cvd-diferido' + a.group(0)[len(a.group(1)):] if nombre == 'src' else a.group(0))
            if 'src' in atr:
                precargas.append('<link rel="preload" as="script"%s>' % ''.join(
                    ' href' + a.group(0)[len(a.group(1)):] if a.group(1).lower() == 'src' else ' ' + a.group(0)
                    for a in ATRIBUTO.finditer(m.group(1))
                    if a.group(1).lower() in ('src', 'crossorigin', 'integrity', 'referrerpolicy', 'fetchpriority')))
            if 'src' in atr and 'defer' in atr:
                nuevo.append('data-cvd-defer')
            partes += [html[pos:m.start()], '<script type="text/cvd-tras-pintado"%s>%s</script>'
                       % (''.join(' ' + n for n in nuevo), m.group(2))]
            pos = m.end()
        # Los enlaces redundantes no aceleran la descarga. Cada script conserva su ejecución original.
        self.aplazados, self.precargas = len(elegidos), (list(dict.fromkeys(precargas)) if CARGA else precargas)
        self.hechos.append('tras %d' % len(elegidos))
        return ''.join(partes) + html[pos:]

    def abajo(self, html):
        """content-visibility:auto, junto a los estilos críticos, para los bloques de ABAJO que trae la página."""
        if not self.diferir:
            return html
        m = re.search(r'<style data-cvd-critico>.*?</style>', html, re.S)
        # El nombre se busca primero a secas: el patrón sin distinguir mayúsculas recorre toda la página carácter a
        # carácter (20 ms cada uno), y la mayoría de las veces el bloque no está.
        bloques = [selector for selector, patron in ABAJO
                   if selector[1:] in _minusculas(html) and re.search(patron, html, re.I)] if m else []
        if not bloques:
            return html
        self.hechos.append('abajo %d' % len(bloques))
        return html[:m.end()] + '<style data-cvd-abajo>%s%s</style>' % (','.join(bloques), REGLA_ABAJO) + html[m.end():]

    def cargador(self, html):
        """El cargador al final del <body> y, con guiones aplazados, la cola de eventos antes del primer <script>."""
        if not (self.aplazados or (self.diferir and self.barreras)):
            return html
        fin = _fin_cuerpo(html)
        cargador = CARGADOR
        if (CARGA and self.aplazados and 'kiwik.infinitescroll.VERSION' in html
                and re.search(r'<body\b[^>]*\sid=["\']category["\']', html, re.I)):
            cargador = cargador.replace('if(w.cvdLiberar)', LISTADO + 'if(w.cvdLiberar)')
            self.hechos.append('listado')
        html = html[:fin] + cargador + html[fin:]
        # Los aplazados se piden en cuanto están las hojas, no cuando les toca ejecutarse: en un móvil lento el aviso de
        # cookies (que pinta el paquete del pie, y es el LCP) salía hasta 1,8 s más tarde que sin el sistema. Justo
        # detrás de la barrera, sin esperar a leer el resto de la página; y desde un <template>, porque como enlaces
        # sueltos el navegador los pedía a la vez que la hoja, que es lo que espera el primer pintado (en la portada de
        # ordenador de una tienda real pasaba de 0,5 a 1,0 s, 07/12/2026).
        if self.precargas:
            bloque = '<template data-cvd-precargas>%s</template>' % ''.join(self.precargas) + PRECARGAR
            sitio = html.find(HOJAS_PUESTAS)
            sitio = sitio + len(HOJAS_PUESTAS) if sitio >= 0 else html.rfind(cargador)
            html = html[:sitio] + bloque + html[sitio:]
        if self.aplazados:
            primero = next(_guiones(html)).start()
            html = html[:primero] + COLA + html[primero:]
        return html

    def fuera(self, html):
        """Con prerender: los <script async> de otro sitio esperan como text/cvd-fuera a que los suelte la GUARDIA."""
        if not self.prerender:
            return html
        partes, pos = [], 0
        for m in _guiones(html):
            atr = atributos(m.group(1))
            if (atr.get('type', '').strip().lower() not in EJECUTABLE or 'async' not in atr or 'nomodule' in atr
                    or not atr.get('src', '').strip()
                    or _mismo_sitio(urljoin('https://%s/' % self.maquina, atr['src'].strip()), self.maquina)):
                continue
            nuevo = []
            for a in ATRIBUTO.finditer(m.group(1)):
                nombre = a.group(1).lower()
                if nombre != 'type':
                    nuevo.append('data-cvd-fuera' + a.group(0)[len(a.group(1)):] if nombre == 'src' else a.group(0))
            partes += [html[pos:m.start()], '<script type="text/cvd-fuera"%s>%s</script>'
                       % (''.join(' ' + x for x in nuevo), m.group(2))]
            pos = m.end()
            self.fueras += 1
        if self.fueras:
            self.hechos.append('fuera %d' % self.fueras)
        return ''.join(partes) + html[pos:]

    def guardia(self, html):
        """Con prerender: la GUARDIA antes del primer <script> (y de la COLA)."""
        if not self.prerender:
            return html
        primero = next((m.start() for m in _guiones(html)), -1)
        if primero < 0:
            return html
        self.hechos.append('guardia')
        return html[:primero] + GUARDIA.replace('@F@', str(self.fueras)) + html[primero:]

    def anticipar(self, html):
        """Un icono del tema y una foto principal como máximo, sin alterar los recursos originales."""
        if not CARGA:
            return html
        fin = _fin_cabeza(html)
        if fin < 0 or '<base' in _minusculas(html) or 'data-cvd-anticipo' in html:
            return html
        cab = html[:fin]
        # Los enlaces solo apuntan a rutas estáticas del mismo origen, sin parámetros ni variantes.
        enlaces = []
        for estilo in re.finditer(r'<style data-cvd-critico>(.*?)</style>', cab, re.S):
            if _inerte(html, estilo.start()):
                continue
            for cara in re.findall(r'@font-face\s*\{[^{}]*\}', estilo[1], re.I):
                if _familia(cara) not in ('material icons', 'fontello') or 'unicode-range' in cara.lower():
                    continue
                m = re.search(r'url\(["\']?(/themes/[\w./-]+\.woff2)["\']?\)', cara)
                if m and '..' not in m[1] and 'local(' not in cara and m[1] not in cab[:estilo.start()]:
                    enlaces.append('<link data-cvd-anticipo rel="preload" as="font" type="font/woff2"'
                                   ' crossorigin href="%s">' % m[1])
                    break
            if enlaces:
                break
        bajo = _minusculas(html)
        for i in _reales(html, r'<img(?![\w-])'):
            m = ETIQUETA.match(html, i)
            if not m or i < fin:
                continue
            atr = atributos(m[2])
            if atr.get('fetchpriority', '').lower() != 'high':
                continue
            src = atr.get('src', '')
            if (not set(atr) & (PEREZOSAS | {'srcset', 'crossorigin', 'referrerpolicy', 'sizes'})
                    and atr.get('loading') != 'lazy' and bajo.rfind('<picture', 0, i) <= bajo.rfind('</picture', 0, i)
                    and re.fullmatch(r'(?:https://' + re.escape(self.maquina) + r')?/(?!/)[\w./%-]+\.(?:png|jpe?g|webp|avif)', src, re.I)
                    and '..' not in src and src not in cab):
                enlaces.append('<link data-cvd-anticipo rel="preload" as="image" fetchpriority="high" href="%s">' % src)
            break
        if not enlaces:
            return html
        # Después de las etiquetas meta y antes de los estilos críticos cuando sea posible.
        sitio = cab.find('<style data-cvd-critico>')
        if sitio < 0 or _inerte(html, sitio) or '<meta' in bajo[sitio:fin]:
            sitio = fin
        self.hechos.append('anticipo %d' % len(enlaces))
        return html[:sitio] + ''.join(enlaces) + html[sitio:]

    def sellar(self, html):
        """18/12/2026: «?v=» con la huella de los ficheros a los guiones y hojas propios de módulos y tema que van sin
        parámetros. Con «un año» en el .htaccess, el navegador que ya los tiene no vuelve a preguntar por ellos: solo una
        dirección nueva le hace bajar el módulo actualizado."""
        if not self.sello:
            return html

        def poner(etiqueta):
            atr = atributos(re.sub(r'^<\w+', '', etiqueta[:-1]))
            # Un módulo ES pedido con dos direcciones se ejecuta dos veces; con «integrity» no se toca nada.
            if ('integrity' in atr or atr.get('type', '').strip().lower() == 'module'
                    or 'modulepreload' in atr.get('rel', '').lower()):
                return etiqueta
            partes, pos = [], 0
            for a in ATRIBUTO.finditer(etiqueta):
                grupo = next((i for i in (2, 3, 4) if a.group(i) is not None), 0)
                if not grupo or a.group(1).lower() not in ('src', 'href', 'data-cvd-diferido'):
                    continue
                valor = a.group(grupo).strip()
                url = urljoin('https://%s/' % self.maquina, valor)
                if ('?' in valor or '#' in valor or not _mismo_sitio(url, self.maquina)
                        or not SELLABLE.search(urlsplit(url).path) or '/assets/cache/' in url):
                    continue
                corte = a.start(grupo) + len(a.group(grupo).rstrip())
                partes += [etiqueta[pos:corte], '?v=f' + self.sello]
                pos = corte
                self.sellados += 1
            return ''.join(partes) + etiqueta[pos:]

        def tramo(texto):
            return ENLACE.sub(lambda m: poner(m.group(0)), texto)

        partes, pos = [], 0
        for m in _guiones(html):
            cierre = m.start(2) - m.start()
            partes += [tramo(html[pos:m.start()]), poner(m.group(0)[:cierre]), m.group(0)[cierre:]]
            pos = m.end()
        partes.append(tramo(html[pos:]))
        if self.sellados:
            self.hechos.append('sello %d' % self.sellados)
        return ''.join(partes)

    def arreglar(self, html, csp=''):
        if 'data-cvd-critico' in html or 'data-cvd-cargador' in html or 'data-cvd-guardia' in html:
            return html
        if csp.strip() or CSP_EN_PAGINA.search(html):
            return self.sellar(html)
        self.diferir = self.tras_pintado and _fin_cuerpo(html) >= 0
        html = self.imagen(self.fuentes(self.abajo(self.estilos(self.en_linea(self.prioridad(html))))))
        html = self.cargador(self.barrera(self.aplazar(self.fuera(html))))
        # Lo último: lo de antes reconoce los ficheros por su dirección sin parámetros.
        return self.sellar(self.anticipar(self.guardia(self.reservar(html))))

# ------------------------------------------------------------------------------------------------ brotli
# Nivel 7: tarda lo que gzip 6 y deja la página entre un 17 y un 32 % más pequeña; el 9 gana un 1 % más con el doble de CPU
# y cuatro veces más memoria (medido en tres tiendas, 22/12/2026).
BROTLI_NIVEL = 7
BROTLI_VENTANA = 22
BROTLI_DESDE = 256  # bytes: por debajo no compensa
CABEZA = re.compile(rb'</head>', re.I)


def cargar_brotli():
    """La función que comprime con la biblioteca de brotli del sistema, o None si no está."""
    import ctypes
    try:
        biblioteca = ctypes.CDLL('libbrotlienc.so.1')
        comprime, tope = biblioteca.BrotliEncoderCompress, biblioteca.BrotliEncoderMaxCompressedSize
    except (OSError, AttributeError):
        return None
    comprime.restype, tope.restype, tope.argtypes = ctypes.c_int, ctypes.c_size_t, [ctypes.c_size_t]
    comprime.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_size_t, ctypes.c_char_p,
                         ctypes.POINTER(ctypes.c_size_t), ctypes.c_char_p]

    def brotli(datos):
        largo = ctypes.c_size_t(tope(len(datos)))
        salida = ctypes.create_string_buffer(largo.value)
        # El 1 es el modo «texto».
        if not comprime(BROTLI_NIVEL, BROTLI_VENTANA, 1, len(datos), datos, ctypes.byref(largo), salida):
            return None
        return ctypes.string_at(salida, largo.value)

    return brotli


# ------------------------------------------------------------------------------------------------ el servidor


def direccion(texto):
    maquina, puerto = texto.rsplit(':', 1)
    return maquina.strip('[]'), int(puerto)


class Traer:
    """Pide ficheros de la tienda a la propia máquina: al origen, o al borde si hace falta lo que guarda (la WebP).

    Lo pedido se recuerda un rato: cada página usa casi los mismos ficheros y, preparando el catálogo, pedirlos cada
    vez eran decenas de miles de peticiones por hora a la tienda (también las que contestan 403 o 404)."""

    def __init__(self, origen, borde, maquina, vale=FICHERO_VALE, tope=FICHEROS_TOPE):
        self.origen, self.borde, self.maquina = origen, borde, maquina
        self.vale, self.tope, self.peso = vale, tope, 0
        self.guardado, self.cerrojo = OrderedDict(), threading.Lock()

    def olvidar(self):
        with self.cerrojo:
            self.guardado.clear()
            self.peso = 0

    def __call__(self, url, aceptar, borde=False):
        clave = (url, aceptar, borde)
        with self.cerrojo:
            antes = self.guardado.get(clave)
            if antes and antes[0] > time.monotonic():
                return antes[1]
        resultado = self.pedir(url, aceptar, borde)
        # Un fallo pasajero (sin respuesta o 5xx) no se recuerda.
        if resultado[0] in (200, 403, 404, 410):
            with self.cerrojo:
                viejo = self.guardado.pop(clave, None)
                if viejo:
                    self.peso -= len(viejo[1][2])
                self.guardado[clave] = (time.monotonic() + self.vale, resultado)
                self.peso += len(resultado[2])
                while self.peso > self.tope and self.guardado:
                    self.peso -= len(self.guardado.popitem(last=False)[1][1][2])
        return resultado

    def pedir(self, url, aceptar, borde):
        partes = urlsplit(url)
        destino = self.borde if borde and self.borde else self.origen
        conexion = http.client.HTTPConnection(*destino, timeout=15)
        try:
            # La página trae direcciones con tildes tal cual (/img/cms/ibérico.png) y HTTP solo admite ASCII.
            ruta = (partes.path or '/') + ('?' + partes.query if partes.query else '')
            cabeceras = {'Host': self.maquina, 'Accept': aceptar, 'Accept-Encoding': 'identity',
                         'X-Forwarded-Proto': partes.scheme, 'X-Real-IP': '127.0.0.1', 'User-Agent': 'cvd-optimizador'}
            # El origen solo contesta con la clave de la instancia; al borde no se le manda: pone la suya.
            if destino == self.origen and os.environ.get('CVD_SECRETO'):
                cabeceras['X-Cvd-Clave'] = os.environ['CVD_SECRETO']
            conexion.request('GET', quote(ruta, safe="!#$%&'()*+,/:;=?@[]~"), headers=cabeceras)
            r = conexion.getresponse()
            datos = r.read(MAXIMO_FICHERO + 1)
            return r.status, (r.getheader('Content-Type') or '').lower(), datos
        except (OSError, http.client.HTTPException) as e:
            print('%s: %s' % (url, e), file=sys.stderr, flush=True)
            return 0, '', b''
        finally:
            conexion.close()


class Optimizador(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    timeout = 300

    def log_message(self, *argumentos):
        pass

    def do_GET(self):
        self.atender()

    do_HEAD = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_GET

    def atender(self):
        # La conexión con Nginx se reutiliza: lo de la petición anterior no puede pasar a esta.
        self.hechos, self._enviado = None, False
        cabeceras = {n: v for n, v in self.headers.items()
                     if n.lower() not in SALTOS and n.lower() not in ('accept-encoding', 'x-cvd-brotli')}
        cabeceras['Accept-Encoding'] = 'identity'
        sello = self.headers.get('X-Cvd-Ficheros') or ''
        self.sello = sello if re.fullmatch(r'[0-9a-f]{8,32}', sello) else ''
        if self.sello and self.sello != self.server.sello:
            # Ha cambiado un módulo o el tema: lo recordado de sus ficheros y de las medidas ya no vale.
            self.server.sello = self.sello
            self.server.traer.olvidar()
            MEDIDAS.clear()
        largo = int(self.headers.get('Content-Length') or 0)
        cuerpo = self.rfile.read(largo) if largo else None
        conexion = http.client.HTTPConnection(*self.server.origen, timeout=300)
        try:
            conexion.request(self.command, self.path, body=cuerpo, headers=cabeceras)
            r = conexion.getresponse()
            tipo = (r.getheader('Content-Type') or '').lower()
            if self.command == 'GET' and r.status == 200 and tipo.startswith('text/html') \
                    and not r.getheader('Content-Encoding'):
                datos = r.read(MAXIMO_HTML + 1)
                if len(datos) <= MAXIMO_HTML:
                    self.responder(r, self.arreglar(datos, r.getheader('Content-Security-Policy') or ''))
                    return
                self.pasar(r, datos)
            else:
                self.pasar(r, b'')
        except (OSError, http.client.HTTPException) as e:
            print('origen: %s' % e, file=sys.stderr, flush=True)
            if not self._enviado:
                self.send_response(502)
                self.send_header('Content-Length', '0')
                self.end_headers()
            self.close_connection = True
        finally:
            conexion.close()

    def arreglar(self, datos, csp):
        # Antes que nada y fuera del try: si lo demás falla, la página sale igualmente sin datos de otro visitante.
        datos = por_visitante(datos.decode('utf-8', 'surrogateescape')).encode('utf-8', 'surrogateescape')
        try:
            with TURNO:
                antes = time.monotonic()
                pagina = Pagina(self.server.maquina, self.server.traer, self.server.imagen_max, self.server.tras_pintado,
                                self.server.prerender)
                pagina.sello = self.sello
                html = datos.decode('utf-8', 'surrogateescape')
                nuevo = pagina.arreglar(html, csp).encode('utf-8', 'surrogateescape')
                if pagina.hechos:
                    self.hechos = '%s; %d ms' % (', '.join(pagina.hechos), (time.monotonic() - antes) * 1000)
                return nuevo
        except Exception as e:  # Cualquier fallo: la página tal cual.
            print('%s: %r' % (self.path, e), file=sys.stderr, flush=True)
            return datos

    def _cabeceras(self, r):
        self.send_response(r.status, r.reason)
        for nombre, valor in r.getheaders():
            if nombre.lower() not in SALTOS:
                self.send_header(nombre, valor)
        self._enviado = True

    def comprimir(self, datos):
        """La página en brotli si el compresor la pide así. None: sale sin comprimir y él hace lo de siempre.

        El guion del carrito lo mete el compresor en la página que le llega sin comprimir; en una comprimida no puede, así
        que se mete antes, en el mismo sitio (el primer </head>) y con el mismo texto que «guion» de cvd.js."""
        if self.server.brotli is None or self.headers.get('X-Cvd-Brotli') != '1' or len(datos) < BROTLI_DESDE:
            return None
        try:
            if self.server.guion:
                with open(self.server.guion, 'rb') as f:
                    guion = b'<script data-cvd="carrito">' + f.read() + b'</script></head>'
                datos = CABEZA.sub(lambda m: guion, datos, count=1)
            return self.server.brotli(datos)
        except Exception as e:  # Cualquier fallo: sin comprimir.
            print('%s: brotli: %r' % (self.path, e), file=sys.stderr, flush=True)
            return None

    def responder(self, r, datos):
        comprimidos = self.comprimir(datos)
        self._cabeceras(r)
        if self.hechos:
            self.send_header('X-Cvd-Optimizada', self.hechos)
        if comprimidos is not None:
            self.send_header('Content-Encoding', 'br')
            datos = comprimidos
        self.send_header('Content-Length', str(len(datos)))
        self.end_headers()
        self.wfile.write(datos)

    def pasar(self, r, leido):
        """La respuesta tal cual, sin guardarla entera en memoria."""
        sin_cuerpo = self.command == 'HEAD' or r.status in (204, 304) or 100 <= r.status < 200
        largo = r.getheader('Content-Length')
        self._cabeceras(r)
        if sin_cuerpo:
            if largo is not None:
                self.send_header('Content-Length', largo)
            self.end_headers()
            return
        if largo is not None and not leido:
            self.send_header('Content-Length', largo)
            self.end_headers()
            while True:
                trozo = r.read(65536)
                if not trozo:
                    return
                self.wfile.write(trozo)
        self.send_header('Transfer-Encoding', 'chunked')
        self.end_headers()
        trozo = leido or r.read(65536)
        while trozo:
            self.wfile.write(b'%x\r\n%s\r\n' % (len(trozo), trozo))
            trozo = r.read(65536)
        self.wfile.write(b'0\r\n\r\n')


class Servidor(ThreadingHTTPServer):
    request_queue_size = 128
    daemon_threads = True

    def handle_error(self, peticion, cliente):
        # Nginx cierra las conexiones en reposo: no es un fallo (07/12/2026, 1.594 trazas en 40 minutos).
        if not isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError)):
            super().handle_error(peticion, cliente)


def main():
    maquina = os.environ['CVD_HOST'].lower()
    borde = direccion(os.environ['CVD_BORDE']) if os.environ.get('CVD_BORDE') else None
    traer = Traer(direccion(os.environ['CVD_ORIGEN']), borde, maquina)
    imagen_max = int(os.environ.get('CVD_OPT_IMAGEN', '10240'))
    tras_pintado = os.environ.get('CVD_OPT_TRAS_PINTADO', '1').strip() != '0'
    prerender = os.environ.get('CVD_OPT_PRERENDER', '0').strip() == '1'
    if len(sys.argv) == 4 and sys.argv[1] == 'probar':
        pagina = Pagina(maquina, traer, imagen_max, tras_pintado, prerender)
        antes = time.monotonic()
        html = open(sys.argv[2], 'rb').read().decode('utf-8', 'surrogateescape')
        nuevo = pagina.arreglar(html)
        open(sys.argv[3], 'wb').write(nuevo.encode('utf-8', 'surrogateescape'))
        print('%s; %d ms; %d -> %d bytes' % (', '.join(pagina.hechos) or 'sin cambios',
                                             (time.monotonic() - antes) * 1000, len(html), len(nuevo)))
        return
    servidor = Servidor(direccion(os.environ.get('CVD_ESCUCHA', '127.0.0.1:8098')), Optimizador)
    servidor.origen, servidor.maquina, servidor.traer, servidor.imagen_max = traer.origen, maquina, traer, imagen_max
    servidor.tras_pintado, servidor.prerender = tras_pintado, prerender
    servidor.brotli, servidor.guion = cargar_brotli(), os.environ.get('CVD_OPT_GUION', '')
    servidor.sello = ''
    procesos = procesos_a_usar(os.environ.get('CVD_OPT_PROCESOS', 'auto'))
    if procesos > 1:
        supervisar(servidor, procesos)
    servidor.serve_forever()


def memoria_libre_mb():
    try:
        with open('/proc/meminfo') as f:
            for linea in f:
                if linea.startswith('MemAvailable:'):
                    return int(linea.split()[1]) // 1024
    except (OSError, ValueError):
        pass
    return None


def procesos_a_usar(pedido):
    """Cuántos procesos atienden páginas. Un solo proceso de Python usa un solo núcleo (el GIL): con la regex de
    arreglar() pegada a un núcleo, una página de 700 KB tarda ~4 s y una cola de 50 se va a 20 s mientras el resto de
    la máquina está parada. 'auto' = la mitad de los núcleos (como mucho 8) y nunca más de lo que cabe en el cuarto de
    la memoria libre a 200 MB cada uno: en un servidor de 2 núcleos, uno, como siempre. Un número = ese, con el
    mismo tope de memoria. 1 = como antes."""
    if not hasattr(os, 'fork'):
        return 1
    nucleos = os.cpu_count() or 1
    pedido = (pedido or 'auto').strip().lower()
    quiere = max(1, min(8, nucleos // 2)) if pedido == 'auto' else max(1, int(pedido))
    libre = memoria_libre_mb()
    if libre is not None:
        quiere = min(quiere, max(1, libre // 4 // 200))
    return quiere


def supervisar(servidor, procesos):
    """El proceso padre solo reparte: abre el puerto, crea los hijos (que heredan el mismo puerto y se lo reparten el
    sistema operativo) y los repone si alguno muere. Los hijos bajan su prioridad (nice 10): ante la tienda, que gana
    siempre la CPU, la optimización espera, que es lo que se quiere de un trabajo que se puede rehacer."""
    import signal
    hijos = set()

    def hijo():
        pid = os.fork()
        if pid:
            hijos.add(pid)
            return
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        try:
            os.nice(10)
        except OSError:
            pass
        servidor.serve_forever()
        os._exit(0)

    def terminar(*_):
        for pid in list(hijos):
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass
        os._exit(0)

    signal.signal(signal.SIGTERM, terminar)
    signal.signal(signal.SIGINT, terminar)
    for _ in range(procesos):
        hijo()
    print('optimizador: %d procesos' % procesos, file=sys.stderr, flush=True)
    while True:
        try:
            pid, _estado = os.wait()
        except ChildProcessError:
            os._exit(1)
        hijos.discard(pid)
        time.sleep(1)
        hijo()


if __name__ == '__main__':
    main()
