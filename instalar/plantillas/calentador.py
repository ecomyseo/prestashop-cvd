#!/usr/bin/env python3
"""Calentador de la caché versionada por datos (cvd).

Mantiene guardadas en el borde las páginas que de verdad piden los visitantes de ESTA tienda, para que ninguno espere a
PrestaShop después de un cambio de datos:

  - Aprende: lee el registro del borde (solo las páginas que se pueden guardar y que han pedido visitantes; sus propias
    peticiones llevan X-Cvd-Calentador y no cuentan) y lleva una puntuación por página, dispositivo y compresión que se
    va olvidando con el tiempo (vida media CVD_VIDA_MEDIA_H horas). Las CVD_CALIENTES mejores son el «grupo caliente».
  - Cuando la versión general cambia (un cambio de datos, un reinicio de Nginx), espera 2 s a que se asiente y vuelve a
    pedir el grupo caliente en orden de puntuación, con CVD_CONEXIONES peticiones a la vez. Si el borde se apaga un rato
    y vuelve con la misma versión, sus copias siguen valiendo: sigue donde estaba.
  - Cuando una venta solo renueva un grupo de productos (/cubos del control), vuelve a pedir solo las fichas calientes
    de ese grupo.
  - Mientras sobran recursos, recorre el catálogo entero (la lista que deja cvd-urls). Empieza con una sola conexión
    y descansando lo mismo que tarda cada página; si quedan procesador y memoria libres sube de una en una hasta
    CVD_MAXIMO conexiones sin descanso, baja a la mitad en cuanto la máquina se ocupa y se para si sigue apretada.
    Las mismas conexiones de más sirven para recalentar antes el grupo caliente.
  - Cada copia se vuelve a pedir en cuanto caduca (CVD_TOPE), sea del catálogo o del grupo caliente. Si al pedirla ya
    estaba guardada no se sabe de cuándo es, y se vuelve a mirar al rato.

Pide con HEAD: el borde lo convierte en GET para la caché (proxy_cache_convert_head), así que PrestaShop pinta la
página y queda guardada, pero no viaja el cuerpo. Nunca manda cookies: calienta lo que ve un visitante anónimo.

Configuración por entorno (la pone la unidad cvd-calentador-<n>.service):
  CVD_BORDE CVD_CONTROL   anfitrión:puerto del borde y del control de Nginx
  CVD_HOST CVD_PROTO      dominio público y esquema (https)
  CVD_LOG                 registro de aprendizaje del borde
  CVD_URLS                lista del catálogo (una dirección por línea, sin dominio)
  CVD_CUBOS               grupos de productos (0: sin grupos)
  CVD_COD                 compresión del catálogo: br o gzip
  CVD_TOPE                lo que vale como mucho una copia (--tope): 90s, 5m, 1h, 30d
  CVD_CALIENTES           tamaño del grupo caliente (5000)
  CVD_CONEXIONES          peticiones a la vez al recalentar (2)
  CVD_MAXIMO              peticiones a la vez mientras sobran recursos: 1-32 o auto (la mitad de los núcleos, 8 como
                          mucho y nunca menos que CVD_CONEXIONES)
  STATE_DIRECTORY         carpeta de estado (la crea systemd)

  python3 calentador.py            bucle (lo arranca systemd)
  python3 calentador.py --estado   imprime el estado guardado y sale
"""

import collections
import concurrent.futures
import heapq
import http.client
import urllib.parse
import json
import math
import os
import re
import signal
import sys
import threading
import time

BORDE = os.environ.get('CVD_BORDE', '127.0.0.1:8093')
CONTROL = os.environ.get('CVD_CONTROL', '127.0.0.1:8094')
SECRETO = os.environ.get('CVD_SECRETO', '')
HOST = os.environ.get('CVD_HOST', 'localhost')
PROTO = os.environ.get('CVD_PROTO', 'https')
LOG = os.environ.get('CVD_LOG', '')
URLS = os.environ.get('CVD_URLS', '')
CUBOS = int(os.environ.get('CVD_CUBOS', '0') or 0)
COD = os.environ.get('CVD_COD', 'gzip')
CALIENTES = max(1, int(os.environ.get('CVD_CALIENTES', '5000') or 5000))
CONEXIONES = max(1, int(os.environ.get('CVD_CONEXIONES', '2') or 2))
VIDA_MEDIA = max(1.0, float(os.environ.get('CVD_VIDA_MEDIA_H', '12') or 12)) * 3600
ESTADO_DIR = os.environ.get('STATE_DIRECTORY', '').split(':')[0] or os.environ.get('CVD_ESTADO', '.')
CANDIDATAS = max(CALIENTES * 10, 50000)
FILTRO = re.compile(r'[?&]q=')
_TOPE = re.match(r'^(\d+)([smhd]?)$', os.environ.get('CVD_TOPE', ''))
TOPE = max(60, int(_TOPE.group(1)) * {'': 1, 's': 1, 'm': 60, 'h': 3600, 'd': 86400}[_TOPE.group(2)]) if _TOPE else 3600
NUCLEOS = os.cpu_count() or 1
_MAXIMO = os.environ.get('CVD_MAXIMO', '')
MAXIMO = min(32, max(1, int(_MAXIMO))) if _MAXIMO.isdigit() else max(CONEXIONES, min(8, NUCLEOS // 2))
PROC = '/proc'
ESPERA_CAMBIO = 2.0
ESPERA_CAMBIO_MAX = 10.0
ESPERA_GRUPO = 1.5
MARGEN = 2.0                      # lo que se deja pasar tras caducar la copia antes de volver a pedirla
REPASO = max(60, TOPE // 12)      # cuándo se vuelve a mirar una copia que no se sabe cuándo caduca

UA = {
    'd': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 '
         'Safari/537.36 cvd-calentador',
    'm': 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) '
         'Version/18.0 Mobile/15E148 Safari/604.1 cvd-calentador',
    't': 'Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 '
         'Safari/604.1 cvd-calentador',
}
ACEPTA = {'br': 'gzip, deflate, br', 'gzip': 'gzip, deflate', '': None}
FICHA = re.compile(r'/([0-9]+)(-[0-9]+)?-[^/]*\.html$')

parar = threading.Event()


def registro(mensaje):
    sys.stderr.write(time.strftime('%Y-%m-%d %H:%M:%S ') + mensaje + '\n')
    sys.stderr.flush()


def producto(uri):
    """Número de producto de una ficha (o None), mirando solo la ruta, como hace cvd.js."""
    m = FICHA.search(uri.split('?', 1)[0])
    return int(m.group(1)) if m else None


class Conexiones(threading.local):
    """Una conexión HTTP persistente por hilo y destino."""

    def obtener(self, destino):
        c = self.__dict__.get(destino)
        if c is None:
            anfitrion, puerto = destino.rsplit(':', 1)
            c = http.client.HTTPConnection(anfitrion, int(puerto), timeout=60)
            self.__dict__[destino] = c
        return c

    def cerrar(self, destino):
        c = self.__dict__.pop(destino, None)
        if c is not None:
            c.close()


conexiones = Conexiones()


def en_ascii(ruta):
    """Las direcciones con tildes, eñes o espacios (la lista del catálogo las trae tal cual) se piden como las pide un
    navegador: en UTF-8 con %XX. Lo que ya viene codificado se queda igual."""
    return urllib.parse.quote(ruta, safe="/%?&=:+,;@!$'()*-._~#[]")


def pedir(destino, metodo, ruta, cabeceras):
    """Devuelve (estado, cabeceras, cuerpo); reintenta una vez si la conexión persistente se había cerrado."""
    ruta = en_ascii(ruta)
    for intento in (1, 2):
        c = conexiones.obtener(destino)
        try:
            c.request(metodo, ruta, headers=cabeceras)
            r = c.getresponse()
            cuerpo = r.read()
            return r.status, r, cuerpo
        except (http.client.HTTPException, OSError):
            conexiones.cerrar(destino)
            if intento == 2:
                raise
    raise OSError('sin respuesta')


def control(ruta):
    estado, _, cuerpo = pedir(CONTROL, 'GET', ruta, {'Host': 'cvd-control', 'X-Cvd-Clave': SECRETO})
    if estado != 200:
        raise OSError('control %s: %d' % (ruta, estado))
    return cuerpo.decode('utf-8', 'replace')


def calentar(uri, disp, cod):
    """Una página al borde. Devuelve (estado, estado_de_caché, segundos)."""
    cab = {
        'Host': HOST,
        'X-Forwarded-Proto': PROTO,
        # Es la propia máquina, que PrestaShop no geolocaliza. Con geolocalización, el borde no cachea sin esta cabecera.
        'X-Real-IP': '127.0.0.1',
        'X-Cvd-Calentador': '1',
        'User-Agent': UA.get(disp, UA['d']),
        'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    }
    if ACEPTA.get(cod):
        cab['Accept-Encoding'] = ACEPTA[cod]
    t0 = time.monotonic()
    try:
        estado, r, _ = pedir(BORDE, 'HEAD', uri, cab)
        return estado, r.getheader('X-Nginx-Cache', '-'), time.monotonic() - t0
    except (http.client.HTTPException, OSError, ValueError):
        return 0, '-', time.monotonic() - t0


class Aprendizaje:
    """Puntuación con olvido: s(t) = s * 2^-(t - t_ultima) / vida media."""

    def __init__(self):
        self.puntos = {}      # (uri, disp, cod) -> [puntuación, momento]
        self.calientes = []   # claves en orden de puntuación
        self.son_calientes = set()

    def apuntar(self, clave, cuando):
        p = self.puntos.get(clave)
        if p is None:
            self.puntos[clave] = [1.0, cuando]
            return
        p[0] = p[0] * math.pow(2.0, -max(0.0, cuando - p[1]) / VIDA_MEDIA) + 1.0
        p[1] = max(p[1], cuando)

    def valor(self, p, ahora):
        return p[0] * math.pow(2.0, -max(0.0, ahora - p[1]) / VIDA_MEDIA)

    def ordenar(self):
        ahora = time.time()
        orden = sorted(self.puntos.items(), key=lambda kv: self.valor(kv[1], ahora), reverse=True)
        if len(orden) > CANDIDATAS:
            orden = orden[:CANDIDATAS]
            self.puntos = dict(orden)
        # Un filtro (?q=) pedido una sola vez casi siempre es un robot recorriendo combinaciones: no se recalienta.
        self.calientes = [k for k, p in orden if p[0] > 1.0 or not FILTRO.search(k[0])][:CALIENTES]
        self.son_calientes = set(self.calientes)

    def guardar(self):
        datos = {'puntos': [[k[0], k[1], k[2], round(p[0], 4), round(p[1], 1)] for k, p in self.puntos.items()]}
        return datos

    def cargar(self, datos):
        for fila in datos.get('puntos', []):
            try:
                uri, disp, cod, s, t = fila
                self.puntos[(str(uri), str(disp), str(cod))] = [float(s), float(t)]
            except (TypeError, ValueError):
                continue
        # El borde acaba de pasar de gzip a brotli: lo aprendido vale igual, son los mismos navegadores pidiendo lo mismo.
        if COD == 'br' and not any(cod == 'br' for _, _, cod in self.puntos):
            self.puntos = {(uri, disp, 'br' if cod == 'gzip' else cod): p for (uri, disp, cod), p in self.puntos.items()}
        self.ordenar()


class Registro:
    """Lee lo nuevo del registro de aprendizaje, también después de una rotación."""

    def __init__(self, ruta, posicion):
        self.ruta = ruta
        self.f = None
        self.inodo = posicion.get('inodo')
        self.pos = int(posicion.get('pos', 0) or 0)
        self.resto = b''

    def abrir(self):
        try:
            st = os.stat(self.ruta)
        except OSError as e:
            self.sin_leer(e)
            return False
        if self.f is not None and st.st_ino == self.inodo and st.st_size >= self.pos:
            return True
        if self.f is not None:
            self.f.close()
            self.f = None
        try:
            self.f = open(self.ruta, 'rb')
        except OSError as e:
            self.sin_leer(e)
            return False
        if st.st_ino != self.inodo or st.st_size < self.pos:
            # Fichero nuevo (rotado) o primera vez: desde el principio, salvo que sea enorme.
            self.pos = max(0, st.st_size - 64 * 1024 * 1024) if self.inodo is None else 0
            self.inodo = st.st_ino
        self.f.seek(self.pos)
        self.resto = b''
        return True

    def sin_leer(self, e):
        # Sin el registro no se aprende ninguna visita (07/12/2026, Plesk: /var/log/nginx solo lo recorre root).
        if isinstance(e, PermissionError) and not getattr(self, 'avisado', False):
            self.avisado = True
            registro('AVISO: no puedo leer %s (%s): no aprendo las visitas' % (self.ruta, e.strerror))

    def lineas(self, limite=2 * 1024 * 1024):
        if not self.ruta or not self.abrir():
            return []
        trozo = self.f.read(limite)
        if not trozo:
            return []
        self.pos += len(trozo)
        datos = self.resto + trozo
        partes = datos.split(b'\n')
        self.resto = partes.pop()
        return partes


class Recursos:
    """Cuántas peticiones a la vez aguanta ahora mismo la máquina (0: ninguna). Sube de una en una mientras sobran
    procesador y memoria, y baja a la mitad en cuanto faltan."""

    CADA = 2.0

    def __init__(self, maximo):
        self.maximo = maximo
        self.ritmo = 0
        self.antes = None
        self.ultimo = None

    def procesador(self):
        """(tiempo total, tiempo parado) acumulados de todos los núcleos, o None si no se puede saber."""
        try:
            with open(os.path.join(PROC, 'stat'), encoding='ascii') as f:
                v = [int(x) for x in f.readline().split()[1:9]]
            return sum(v), v[3] + v[4]
        except (OSError, ValueError, IndexError):
            return None

    def memoria(self):
        """Fracción de la memoria que queda disponible (1.0 si no se puede saber)."""
        datos = {}
        try:
            with open(os.path.join(PROC, 'meminfo'), encoding='ascii') as f:
                for linea in f:
                    nombre, _, resto = linea.partition(':')
                    datos[nombre] = int(resto.split()[0])
            return datos['MemAvailable'] / datos['MemTotal']
        except (OSError, ValueError, IndexError, KeyError, ZeroDivisionError):
            return 1.0

    def ajustar(self, ahora):
        if self.ultimo is not None and ahora - self.ultimo < self.CADA:
            return self.ritmo
        self.ultimo = ahora
        carga = os.getloadavg()[0] / NUCLEOS
        antes, self.antes = self.antes, self.procesador()
        if antes is None or self.antes is None or self.antes[0] <= antes[0]:
            # Sin medida del procesador (la primera vez, o sin /proc) solo queda la carga: una y con la máquina parada.
            self.ritmo = 1 if carga < 0.5 else 0
            return self.ritmo
        ocupado = 1.0 - (self.antes[1] - antes[1]) / (self.antes[0] - antes[0])
        libre = self.memoria()
        if ocupado > 0.75 or carga > 1.0 or libre < 0.10:
            self.ritmo //= 2
        elif ocupado < 0.55 and carga < 0.7 and libre >= 0.15:
            self.ritmo = min(self.maximo, self.ritmo + 1)
        elif self.ritmo == 0 and carga < 0.5:
            self.ritmo = 1
        return self.ritmo


class Calentador:
    def __init__(self):
        self.aprende = Aprendizaje()
        self.version = None
        self.ultima = None     # la última versión que no estaba vacía
        self.cambio_desde = None
        self.cambio_ultimo = None
        self.cubos = None
        self.grupos = set()
        self.grupos_ultimo = None
        self.cola_cubos = collections.deque()
        self.cola = collections.deque()
        self.catalogo = []
        self.catalogo_mtime = None
        self.catalogo_pos = 0
        self.del_catalogo = set()
        self.vence = {}        # (uri, disp, cod) -> cuándo hay que volver a pedirla
        self.agenda = []       # montón de (cuándo, clave); lo que no coincide con «vence» está superado
        self.turno_vencidas = False
        self.directas = set()  # las que la última vez fueron directas a la tienda, sin dejar copia
        self.cuenta = {'calentadas': 0, 'aciertos': 0, 'fallos': 0, 'catalogo': 0, 'recalentados': 0,
                       'por_grupo': 0, 'aprendidas': 0}
        self.ultimo_recalentado = None
        posicion = {}
        ruta = os.path.join(ESTADO_DIR, 'aprendizaje.json')
        try:
            with open(ruta, encoding='utf-8') as f:
                datos = json.load(f)
            self.aprende.cargar(datos)
            posicion = datos.get('registro', {})
            self.catalogo_pos = int(datos.get('catalogo_pos', 0) or 0)
        except (OSError, ValueError):
            pass
        self.registro = Registro(LOG, posicion)
        self.recursos = Recursos(MAXIMO)
        self.hilos = concurrent.futures.ThreadPoolExecutor(max_workers=max(CONEXIONES, MAXIMO))

    # ---------------------------------------------------------------- aprendizaje
    def leer_registro(self):
        """Devuelve cuántas líneas ha leído (válidas o no): 0 = registro al día."""
        n = 0
        lineas = self.registro.lineas()
        for linea in lineas:
            partes = linea.decode('utf-8', 'replace').split(' ', 5)
            if len(partes) < 6 or partes[1] != '200':
                continue
            try:
                cuando = float(partes[0])
            except ValueError:
                continue
            uri = partes[5].strip()
            if not uri.startswith('/'):
                continue
            self.aprende.apuntar((uri, partes[2] or 'd', partes[3]), cuando)
            n += 1
        self.cuenta['aprendidas'] += n
        return len(lineas)

    def guardar(self):
        datos = self.aprende.guardar()
        datos['registro'] = {'inodo': self.registro.inodo, 'pos': self.registro.pos - len(self.registro.resto)}
        datos['catalogo_pos'] = self.catalogo_pos
        ruta = os.path.join(ESTADO_DIR, 'aprendizaje.json')
        try:
            with open(ruta + '.tmp', 'w', encoding='utf-8') as f:
                json.dump(datos, f, separators=(',', ':'))
            os.replace(ruta + '.tmp', ruta)
        except OSError as e:
            registro('no se puede guardar el aprendizaje: %s' % e)

    def escribir_estado(self):
        estado = dict(self.cuenta)
        estado.update({
            'momento': time.strftime('%Y-%m-%d %H:%M:%S'),
            'version': self.version,
            'candidatas': len(self.aprende.puntos),
            'calientes': len(self.aprende.calientes),
            'pendientes': len(self.cola) + len(self.cola_cubos),
            'catalogo': len(self.catalogo),
            'catalogo_pos': self.catalogo_pos,
            'programadas': len(self.vence),
            'ultimo_recalentado': self.ultimo_recalentado,
            'carga': round(os.getloadavg()[0], 2),
            'conexiones_ahora': self.recursos.ritmo,
            'conexiones_maximas': self.recursos.maximo,
        })
        ruta = os.path.join(ESTADO_DIR, 'estado.json')
        try:
            with open(ruta + '.tmp', 'w', encoding='utf-8') as f:
                json.dump(estado, f, indent=1)
            os.replace(ruta + '.tmp', ruta)
        except OSError:
            pass

    # ---------------------------------------------------------------- catálogo
    def leer_catalogo(self):
        if not URLS:
            return
        try:
            mtime = os.stat(URLS).st_mtime
        except OSError:
            return
        if mtime == self.catalogo_mtime:
            return
        try:
            with open(URLS, encoding='utf-8') as f:
                self.catalogo = [l.strip() for l in f if l.startswith('/')]
        except OSError:
            return
        self.del_catalogo = set(self.catalogo)
        if self.catalogo_mtime is not None:
            self.empezar_pasada()
        self.catalogo_mtime = mtime
        if self.catalogo_pos >= len(self.catalogo) * 2:
            self.catalogo_pos = 0
        registro('catálogo: %d direcciones' % len(self.catalogo))

    def empezar_pasada(self):
        """Una pasada pide cada dirección una vez por dispositivo; después manda la agenda de caducidades."""
        self.catalogo_pos = 0

    # ---------------------------------------------------------------- caducidades
    def agendar(self, clave, cuando):
        self.vence[clave] = cuando
        heapq.heappush(self.agenda, (cuando, clave))

    def apuntar_caducidad(self, clave, estado, cache, ahora):
        if cache != '-':
            self.directas.discard(clave)
        if estado not in (200, 304):
            # Sin respuesta o con la tienda en apuros se reintenta pronto; una redirección o un 404, al caducar.
            self.agendar(clave, ahora + (REPASO if estado == 0 or estado >= 500 else TOPE))
        elif cache == '-' and clave not in self.directas:
            # Sin estado de caché ha ido directa a la tienda y no ha dejado copia: el borde estaba apagado al pedirla,
            # aunque ya no lo esté al contestar. Se repite enseguida; si sale igual, es que esa página no se guarda nunca.
            self.directas.add(clave)
            self.agendar(clave, ahora + MARGEN)
        elif cache not in ('HIT', 'STALE', 'UPDATING'):
            self.agendar(clave, ahora + TOPE + MARGEN)
        elif self.vence.get(clave, 0) <= ahora:
            self.agendar(clave, ahora + REPASO)

    def vencida(self, ahora):
        """La que lleva más tiempo caducada y todavía interesa, o None."""
        while self.agenda and self.agenda[0][0] <= ahora:
            cuando, clave = heapq.heappop(self.agenda)
            if self.vence.get(clave) != cuando:
                continue
            del self.vence[clave]
            uri, disp, cod = clave
            if clave in self.aprende.son_calientes or (cod == COD and disp in 'dm' and uri in self.del_catalogo):
                return clave
        return None

    def de_la_pasada(self):
        if self.catalogo_pos >= len(self.catalogo) * 2:
            return None
        i = self.catalogo_pos
        self.catalogo_pos += 1
        self.cuenta['catalogo'] += 1
        return (self.catalogo[i // 2], 'dm'[i % 2], COD)

    def en_segundo_plano(self, ahora, cuantas):
        """Lo caducado y lo que falte de la pasada, alternando para que ninguno deje parado al otro."""
        lote = []
        while len(lote) < cuantas:
            self.turno_vencidas = not self.turno_vencidas
            clave = self.vencida(ahora) if self.turno_vencidas else None
            clave = clave or self.de_la_pasada() or self.vencida(ahora)
            if clave is None:
                break
            lote.append(clave)
        return lote

    # ---------------------------------------------------------------- control
    def mirar_control(self, ahora):
        try:
            estado = json.loads(control('/estado'))
        except (OSError, ValueError, http.client.HTTPException):
            return
        v = estado.get('version') or ''
        if v and v != self.version:
            # La misma de antes de un apagón corto no ha tirado ninguna copia (la versión lleva dentro la marca de cada
            # arranque de Nginx). 22/12/2026, una tienda en un servidor pequeño: 460 apagones de unos segundos al día y
            # 1.000 páginas pedidas otra vez en cada uno; esa carga traía el apagón siguiente.
            if v != self.ultima:
                if self.version is not None:
                    if self.cambio_desde is None:
                        self.cambio_desde = ahora
                    self.cambio_ultimo = ahora
                if self.version == '':
                    self.cola.clear()
                    self.cola_cubos.clear()
                self.cubos = None
            self.version = self.ultima = v
        elif not v:
            self.version = ''
        if CUBOS <= 0 or not v:
            return
        try:
            texto = control('/cubos')
        except (OSError, http.client.HTTPException):
            return
        actuales = {}
        for linea in texto.splitlines():
            g, _, token = linea.partition(':')
            if g.isdigit() and token:
                actuales[int(g)] = token
        if self.cubos is not None:
            cambiados = {g for g, t in actuales.items() if self.cubos.get(g) != t}
            if cambiados:
                # El vigilante repite el cambio de grupo medio segundo después (eco): se espera a que pase.
                self.grupos |= cambiados
                self.grupos_ultimo = ahora
        self.cubos = actuales

    def soltar_grupos(self, ahora):
        if not self.grupos or ahora - self.grupos_ultimo < ESPERA_GRUPO:
            return
        ya = set(self.cola_cubos)
        for clave in self.aprende.calientes:
            p = producto(clave[0])
            if p is not None and p % CUBOS in self.grupos and clave not in ya:
                self.cola_cubos.append(clave)
                self.cuenta['por_grupo'] += 1
        for uri in self.catalogo:
            p = producto(uri)
            if p is not None and p % CUBOS in self.grupos:
                for disp in 'dm':
                    self.agendar((uri, disp, COD), ahora)
        self.grupos = set()

    def toca_recalentar(self, ahora):
        if self.cambio_desde is None or not self.version:
            return False
        return ahora - self.cambio_ultimo >= ESPERA_CAMBIO or ahora - self.cambio_desde >= ESPERA_CAMBIO_MAX

    # ---------------------------------------------------------------- trabajo
    def tanda(self, claves):
        """Pide las páginas a la vez y devuelve lo que ha salido de cada una."""
        futuros = [self.hilos.submit(calentar, *clave) for clave in claves]
        salidas = [f.result() for f in futuros]
        ahora = time.monotonic()
        for clave, (estado, cache, _) in zip(claves, salidas):
            self.apuntar_caducidad(clave, estado, cache, ahora)
            self.cuenta['calentadas'] += 1
            if estado not in (200, 304):
                self.cuenta['fallos'] += 1
            elif cache == 'HIT':
                self.cuenta['aciertos'] += 1
        return salidas

    def bucle(self):
        if LOG:
            # Primera vez: lo que ya haya en el registro sirve para empezar.
            while not parar.is_set() and self.leer_registro():
                pass
        self.aprende.ordenar()
        self.leer_catalogo()
        registro('arranca: %d candidatas, %d calientes, catálogo %d, %d conexiones (hasta %d si sobran recursos), %d núcleos'
                 % (len(self.aprende.puntos), len(self.aprende.calientes), len(self.catalogo), CONEXIONES,
                    self.recursos.maximo, NUCLEOS))
        ultimo_control = ultimo_orden = ultimo_guardado = ultimo_estado = 0.0
        inicio = True
        while not parar.is_set():
            ahora = time.monotonic()
            self.leer_registro()
            if ahora - ultimo_control >= 1.0:
                self.mirar_control(ahora)
                ultimo_control = ahora
                if inicio and self.version:
                    # Al arrancar no se sabe qué hay guardado con esta versión: se recalienta todo el grupo.
                    self.cambio_desde = self.cambio_ultimo = ahora - ESPERA_CAMBIO
                    inicio = False
            if ahora - ultimo_orden >= 60.0:
                self.aprende.ordenar()
                self.leer_catalogo()
                ultimo_orden = ahora
                # Una página caliente que solo han pintado los visitantes también tiene que renovarse al caducar.
                for clave in self.aprende.calientes:
                    if clave not in self.vence:
                        self.agendar(clave, ahora + REPASO)
            if ahora - ultimo_estado >= 10.0:
                self.escribir_estado()
                ultimo_estado = ahora
            if ahora - ultimo_guardado >= 300.0:
                self.guardar()
                ultimo_guardado = ahora
            self.soltar_grupos(ahora)
            if self.toca_recalentar(ahora):
                self.cola = collections.deque(self.aprende.calientes)
                self.cola_cubos.clear()
                self.grupos = set()
                self.vence.clear()
                del self.agenda[:]
                self.empezar_pasada()
                self.cambio_desde = self.cambio_ultimo = None
                self.cuenta['recalentados'] += 1
                self.ultimo_recalentado = time.strftime('%Y-%m-%d %H:%M:%S')
                registro('versión %s: recalentando %d páginas' % (self.version, len(self.cola)))
            if not self.version:
                parar.wait(0.5)
                continue
            if self.cola_cubos or self.cola:
                if os.getloadavg()[0] > NUCLEOS * 1.5:
                    parar.wait(1.0)
                    continue
                ancho = max(CONEXIONES, self.recursos.ajustar(ahora))
                lote = []
                while len(lote) < ancho and self.cola_cubos:
                    lote.append(self.cola_cubos.popleft())
                while len(lote) < ancho and self.cola:
                    lote.append(self.cola.popleft())
                self.tanda(lote)
                if not self.cola and not self.cola_cubos:
                    registro('versión %s: grupo caliente al día' % self.version)
                continue
            ritmo = self.recursos.ajustar(ahora)
            lote = self.en_segundo_plano(ahora, ritmo)
            if lote:
                salidas = self.tanda(lote)
                pintadas = [segundos for _, cache, segundos in salidas if cache != 'HIT']
                if all(estado not in (200, 304) for estado, _, _ in salidas):
                    parar.wait(1.0)  # nada responde: sin prisa, vaya la máquina como vaya
                elif not pintadas:
                    parar.wait(0.01)
                elif ritmo == 1:
                    parar.wait(max(pintadas))  # con una sola conexión se descansa lo que ha tardado la página
                continue
            parar.wait(0.2)
        self.guardar()
        self.escribir_estado()
        self.hilos.shutdown(wait=True)
        registro('parado')


def main():
    if '--estado' in sys.argv:
        try:
            with open(os.path.join(ESTADO_DIR, 'estado.json'), encoding='utf-8') as f:
                print(f.read())
            return 0
        except OSError as e:
            print('sin estado: %s' % e)
            return 1
    signal.signal(signal.SIGTERM, lambda *_: parar.set())
    signal.signal(signal.SIGINT, lambda *_: parar.set())
    Calentador().bucle()
    return 0


if __name__ == '__main__':
    sys.exit(main())
