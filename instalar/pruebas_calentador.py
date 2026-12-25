"""El calentador (plantillas/calentador.py) con un reloj y una tienda de pega.
05/12/2026: terminada la pasada del catálogo volvía a empezar sin parar; 19.500 peticiones en seis minutos sobre un
catálogo de 34 direcciones ya guardadas."""
import json
import os
import re
import sys
import tempfile
import threading
import time
import types

AQUI = os.path.dirname(os.path.abspath(__file__))
PLANTILLAS = os.path.join(AQUI, 'plantillas')


def mal(texto):
    print('calentador: ' + texto)
    sys.exit(1)


def de_gzip_a_brotli():
    """22/12/2026: el borde de una tienda con lo aprendido en gzip pasa a brotli. Las calientes siguen siéndolo; si ya
    hay algo aprendido en brotli, lo de gzip es de quien no lo admite y no se toca."""
    filas = [['/a', 'd', 'gzip', 5.0, time.time()], ['/b', 'm', '', 3.0, time.time()]]
    for cod, mas, espera in (('br', [], {('/a', 'd', 'br'), ('/b', 'm', '')}), ('gzip', [], {('/a', 'd', 'gzip'), ('/b', 'm', '')}),
                             ('br', [['/c', 'd', 'br', 1.0, time.time()]], {('/a', 'd', 'gzip'), ('/b', 'm', ''), ('/c', 'd', 'br')})):
        with tempfile.TemporaryDirectory() as d:
            os.environ['CVD_COD'] = cod
            try:
                a = cargar(d, '1h').Aprendizaje()
            finally:
                del os.environ['CVD_COD']
            a.cargar({'puntos': filas + mas})
            if set(a.puntos) != espera or set(a.calientes) != espera:
                mal('con %s, lo aprendido queda en %s' % (cod, sorted(a.puntos)))


def enchufado():
    """Cada @HUECO@ de la unidad lo rellena cvd.sh, y el tope llega al programa."""
    with open(os.path.join(PLANTILLAS, 'cvd-calentador.service'), encoding='utf-8') as f:
        unidad = f.read()
    with open(os.path.join(AQUI, 'piezas', 'cvd.sh'), encoding='utf-8') as f:
        guion = f.read()
    fin = guion.index('rellenar "$PLANTILLAS/cvd-calentador.service"')
    bloque = guion[guion.rindex('SUST=(', 0, fin):fin]
    for hueco in sorted(set(re.findall(r'@([A-Z_]+)@', unidad))):
        if '[%s]=' % hueco not in bloque:
            mal('cvd.sh no rellena @%s@ en la unidad' % hueco)
    if 'Environment=CVD_TOPE=@TOPE@' not in unidad:
        mal('la unidad no le pasa el tope')


def cargar(carpeta, tope):
    os.environ.update({'CVD_LOG': os.path.join(carpeta, 'borde.log'), 'CVD_URLS': os.path.join(carpeta, 'urls.txt'),
                       'CVD_CUBOS': '0', 'CVD_TOPE': tope, 'STATE_DIRECTORY': carpeta})
    sys.dont_write_bytecode = True
    modulo = types.ModuleType('calentador')
    with open(os.path.join(PLANTILLAS, 'calentador.py'), encoding='utf-8') as f:
        exec(compile(f.read(), 'calentador.py', 'exec'), modulo.__dict__)
    return modulo


class Reloj:
    """Hace de «parar» y de «time»: esperar adelanta el reloj, y en los momentos marcados pasa algo."""

    def __init__(self):
        self.t = 1000.0
        self.fin = 0.0
        self.sucesos = []

    def is_set(self):
        return self.t >= self.fin

    def wait(self, s):
        self.t += max(s, 0.001)
        while self.sucesos and self.sucesos[0][0] <= self.t:
            self.sucesos.pop(0)[1]()


def escribir_lista(ruta, direcciones, marca):
    with open(ruta, 'w', encoding='utf-8') as f:
        f.write(''.join(d + '\n' for d in direcciones))
    os.utime(ruta, (marca, marca))


class Borde:
    """El borde de pega: guarda cada copia un tope; una versión o un grupo de productos nuevos piden otra."""

    def __init__(self, reloj, tope=3600):
        self.r = reloj
        self.tope = tope
        self.version = 'a'
        self.grupo = {}
        self.hasta = {}
        self.frias = 0.0  # lo más que ha pasado una copia caducada hasta rehacerse
        self.pedidas = []
        self.nunca = ()   # páginas que la tienda no deja guardar

    def clave(self, uri, disp):
        m = re.match(r'/(\d+)-', uri)
        return (uri, disp, self.version, self.grupo.get(int(m.group(1)) % 4, 'x') if m else '')

    def calentar(self, uri, disp, cod):
        self.pedidas.append((self.r.t, uri, disp))
        if not self.version or uri in self.nunca:
            return 200, '-', 0.5  # directa a la tienda: no deja copia
        k = self.clave(uri, disp)
        hasta = self.hasta.get(k)
        if hasta is not None and self.r.t < hasta:
            return 200, 'HIT', 0.001
        if hasta is not None:
            self.frias = max(self.frias, self.r.t - hasta)
        self.hasta[k] = self.r.t + self.tope
        # La primera vez tarda más (PrestaShop en frío): así van las tiendas.
        return (200, 'MISS', 2.0) if hasta is None else (200, 'EXPIRED', 0.5)

    def control(self, ruta):
        if ruta == '/cubos':
            return ''.join('%d:%s\n' % (g, self.grupo.get(g, 'x')) for g in range(4))
        return json.dumps({'version': self.version})

    def enchufar(self, c, carpeta):
        c.calentar = self.calentar
        c.control = self.control
        c.parar = self.r
        c.time = types.SimpleNamespace(monotonic=lambda: self.r.t, time=time.time, strftime=time.strftime)
        c.registro = lambda texto: None
        c.PROC = os.path.join(carpeta, 'no-hay')
        os.getloadavg = lambda: (0.0, 0.0, 0.0)

    def sin_copia(self, claves):
        """Las que llevan caducadas (o sin guardar) más de diez segundos."""
        return [k for k in claves if self.hasta.get(self.clave(*k), 0) + 10 < self.r.t]


def copias_sin_huecos():
    """08/12/2026 (dos tiendas reales): la pasada siguiente empezaba un tope después del PRINCIPIO de la anterior,
    con las copias todavía vigentes (solo aciertos); caducaban minutos después y se quedaban frías casi una hora."""
    paginas = ['/p%d.html' % i for i in range(40)]
    todas = [(u, disp) for u in paginas for disp in 'dm']
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        escribir_lista(os.path.join(d, 'urls.txt'), paginas, 1000000)
        # Una página caliente que no está en la lista del catálogo.
        with open(os.path.join(d, 'borde.log'), 'w', encoding='ascii') as f:
            f.write(('%.3f 200 d gzip - /ropa/?page=2\n' % time.time()) * 2)
        r = Reloj()
        borde = Borde(r)
        borde.enchufar(c, d)
        r.fin = 1000.0 + 4 * 3600 + 900
        c.Calentador().bucle()
        todas_y_caliente = todas + [('/ropa/?page=2', 'd')]
        if borde.frias > 10:
            mal('una copia se queda caducada %.0f s antes de rehacerse' % borde.frias)
        if borde.sin_copia(todas_y_caliente):
            mal('al final hay %d páginas sin copia' % len(borde.sin_copia(todas_y_caliente)))
        if len(borde.pedidas) > len(todas_y_caliente) * 7:
            mal('machaca el borde: %d peticiones para %d páginas en 4 horas' % (len(borde.pedidas), len(todas)))
    # Al arrancar ya hay copias y no se sabe de cuándo son.
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        escribir_lista(os.path.join(d, 'urls.txt'), paginas, 1000000)
        r = Reloj()
        borde = Borde(r)
        borde.enchufar(c, d)
        for clave in todas:
            borde.hasta[borde.clave(*clave)] = r.t + 1000
        r.fin = 1000.0 + 2 * 3600
        c.Calentador().bucle()
        if borde.frias > 310 or borde.sin_copia(todas):
            mal('copias que ya estaban: %.0f s caducadas, %d sin copia' % (borde.frias, len(borde.sin_copia(todas))))
    # Una venta renueva un grupo: sus fichas se vuelven a pedir aunque no sean calientes.
    fichas = ['/%d-silla.html' % i for i in range(4, 12)]
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        c.CUBOS = 4
        escribir_lista(os.path.join(d, 'urls.txt'), fichas, 1000000)
        r = Reloj()
        borde = Borde(r)
        borde.enchufar(c, d)
        r.sucesos = [(2000.0, lambda: borde.grupo.__setitem__(1, 'y'))]
        r.fin = 2100.0
        c.Calentador().bucle()
        faltan = borde.sin_copia([(u, disp) for u in fichas for disp in 'dm'])
        if faltan:
            mal('tras una venta quedan sin copia %d fichas de su grupo' % len(faltan))
        otras = [u for t, u, _ in borde.pedidas if t >= 2000 and int(u[1:].split('-')[0]) % 4 != 1]
        if otras:
            mal('tras una venta vuelve a pedir fichas de otros grupos: %d' % len(otras))


def apagones():
    """22/12/2026 (una tienda real en un servidor de 2 núcleos): el borde se quedaba unos segundos sin latido 460 veces al
    día y el calentador volvía a pedir 1.000 páginas en cada una, con las copias intactas."""
    def montar(d, paginas, calientes, sucesos, fin, lento=False):
        c = cargar(d, '30d')
        c.CUBOS = 4
        c.CONEXIONES = 1
        escribir_lista(os.path.join(d, 'urls.txt'), paginas, 1000000)
        with open(os.path.join(d, 'borde.log'), 'w', encoding='ascii') as f:
            f.write(''.join('%.3f 200 d gzip - %s\n' % (time.time(), u) for u in calientes for _ in range(2)))
        r = Reloj()
        borde = Borde(r, 30 * 86400)
        borde.enchufar(c, d)
        if lento:
            # Cada página gasta un segundo: así un apagón cae a mitad de la cola.
            c.calentar = lambda *clave: (r.wait(1.0), borde.calentar(*clave))[1]
        r.sucesos = [(t, lambda que=que, valor=valor: setattr(borde, 'version', valor) if que == 'version'
                      else borde.grupo.__setitem__(que, valor)) for t, que, valor in sucesos]
        r.fin = fin
        c.Calentador().bucle()
        return borde

    fichas = ['/%d-silla.html' % i for i in range(4, 12)]
    todas = sorted((u, disp) for u in fichas for disp in 'dm')
    with tempfile.TemporaryDirectory() as d:
        borde = montar(d, fichas, ['/', '/ropa/'], [
            (1100.0, 'version', ''), (1104.0, 'version', 'a'),
            (1200.0, 'version', ''), (1202.0, 1, 'y'), (1204.0, 'version', 'a'),
            (1300.0, 'version', ''), (1304.0, 'version', 'b')], 1400.0)

        def entre(desde, hasta):
            return sorted((u, disp) for t, u, disp in borde.pedidas if desde <= t < hasta)
        if not set(todas) <= set(entre(0, 1100)):
            mal('al arrancar no pide todas las páginas')
        if entre(1100, 1200):
            mal('un apagón corto que acaba con la misma versión hace pedir otra vez %d páginas que siguen guardadas' % len(entre(1100, 1200)))
        grupo = [(u, disp) for u, disp in todas if int(u[1:].split('-')[0]) % 4 == 1]
        if entre(1200, 1300) != grupo:
            mal('una venta durante un apagón corto: pide %r y tocaba solo su grupo' % entre(1200, 1300))
        if not set(todas) | {('/', 'd'), ('/ropa/', 'd')} <= set(entre(1300, 1400)):
            mal('un apagón que acaba con otra versión: no vuelve a pedir las páginas')
    # A mitad de recalentar: la que estaba en marcha va directa a la tienda y no deja copia. Al volver la misma versión
    # se piden esa y las que faltaban, sin repetir las hechas. Con un apagón más corto que la petición, igual: cuando
    # contesta, el borde ya está encendido otra vez y el control no dice nada.
    calientes = ['/ropa/?page=%d' % i for i in range(2, 22)]
    for vuelve in (1112.0, 1108.6):
        with tempfile.TemporaryDirectory() as d:
            borde = montar(d, ['/'], calientes, [
                (1100.0, 'version', 'b'), (1108.0, 'version', ''), (vuelve, 'version', 'b')], 1200.0, True)
            hechas = [u for t, u, _ in borde.pedidas if t >= 1100.0 and u != '/']
            faltan = borde.sin_copia([(u, 'd') for u in calientes])
            if faltan:
                mal('un apagón de %.1f s a mitad de recalentar deja sin copia %r' % (vuelve - 1108.0, faltan))
            if len(hechas) != len(calientes) + 1:
                mal('un apagón de %.1f s a mitad de recalentar: %d peticiones para %d páginas'
                    % (vuelve - 1108.0, len(hechas), len(calientes)))
    # Una página que la tienda no deja guardar no se pide sin parar por eso.
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '10m')
        escribir_lista(os.path.join(d, 'urls.txt'), ['/', '/cuenta'], 1000000)
        r = Reloj()
        borde = Borde(r)
        borde.nunca = ('/cuenta',)
        borde.enchufar(c, d)
        r.fin = 1000.0 + 4 * 600
        uno = c.Calentador()
        uno.bucle()
        veces = len([1 for _, u, disp in borde.pedidas if (u, disp) == ('/cuenta', 'd')])
        if not 2 <= veces <= 6:
            mal('una página que no se guarda nunca se pide %d veces en cuatro caducidades' % veces)
        # Una que se guardó después de un apagón vuelve a tener su repetición en el siguiente.
        k = ('/', 'd', 'br')
        for cache, espera in (('-', c.MARGEN), ('-', c.TOPE + c.MARGEN), ('MISS', c.TOPE + c.MARGEN), ('-', c.MARGEN)):
            uno.apuntar_caducidad(k, 200, cache, r.t)
            if uno.vence[k] != r.t + espera:
                mal('tras contestar %r la vuelve a pedir en %.0f s y tocaba en %.0f' % (cache, uno.vence[k] - r.t, espera))


def direcciones_con_tildes():
    """05/12/2026: una dirección con «í» en la lista tiraba el servicio (UnicodeEncodeError) y no volvía a calentar."""
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        pedidas = []

        class Conexion:
            def request(self, metodo, ruta, headers=None):
                ruta.encode('ascii')
                if ' ' in ruta:
                    raise ValueError('espacio en la dirección')
                pedidas.append(ruta)

            def getresponse(self):
                return types.SimpleNamespace(status=200, read=lambda: b'', getheader=lambda n, p=None: 'MISS')

        c.conexiones.obtener = lambda destino: Conexion()
        for uri, esperada in (('/jab\u00f3n de ni\u00f1os.html', '/jab%C3%B3n%20de%20ni%C3%B1os.html'),
                              ('/ya%C3%AD.html?page=2&order=product.price.asc', '/ya%C3%AD.html?page=2&order=product.price.asc'),
                              ('/3-ropa', '/3-ropa')):
            try:
                estado = c.calentar(uri, 'd', 'br')[0]
            except ValueError as e:
                mal('una dirección con tildes tira el calentador: %s' % type(e).__name__)
            if estado != 200 or pedidas[-1] != esperada:
                mal('dirección con tildes: %d, «%s»' % (estado, pedidas[-1:]))


def maquina(c, carpeta):
    """Un /proc y una carga de pega: devuelve «poner(ocupado, carga, libre)», que adelanta los contadores."""
    c.PROC = carpeta
    c.NUCLEOS = 8
    total = [0, 0]

    def poner(ocupado, carga, libre):
        total[0] += 1000
        total[1] += int(round(1000 * (1 - ocupado)))
        with open(os.path.join(carpeta, 'stat'), 'w', encoding='ascii') as f:
            f.write('cpu  %d 0 0 %d 0 0 0 0 0 0\n' % (total[0] - total[1], total[1]))
        with open(os.path.join(carpeta, 'meminfo'), 'w', encoding='ascii') as f:
            f.write('MemTotal:       1000 kB\nMemAvailable:   %d kB\n' % int(libre * 1000))
        os.getloadavg = lambda: (carga * 8, 0.0, 0.0)

    return poner


def recursos():
    """06/12/2026: «sería subirlo si hay recursos libres». Sube de una en una, baja a la mitad y se para."""
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        poner = maquina(c, d)
        r = c.Recursos(6)
        t = [0.0]

        def paso(ocupado, carga, libre):
            poner(ocupado, carga, libre)
            t[0] += c.Recursos.CADA
            return r.ajustar(t[0])

        vistos = [paso(0.1, 0.1, 0.8) for _ in range(9)]
        if vistos != [1, 2, 3, 4, 5, 6, 6, 6, 6]:
            mal('con la máquina libre no sube de una en una hasta el máximo: %s' % vistos)
        if r.ajustar(t[0] + 0.1) != 6:
            mal('cambia de ritmo antes de tener una medida nueva')
        for nombre, medida, esperado in (
                ('procesador ocupado: a la mitad', (0.9, 0.5, 0.8), 3),
                ('carga por encima de los núcleos: a la mitad', (0.3, 1.2, 0.8), 1),
                ('sin memoria: parado', (0.3, 0.2, 0.05), 0),
                ('sigue apretada: parado', (0.8, 0.4, 0.8), 0),
                ('vuelve a estar libre: una', (0.1, 0.2, 0.8), 1),
                ('y otra', (0.1, 0.2, 0.8), 2),
                ('a medias: se queda', (0.65, 0.4, 0.8), 2),
                ('con carga alta no sube', (0.1, 0.9, 0.8), 2),
                ('con poca memoria no sube', (0.1, 0.2, 0.12), 2),
                ('a la mitad otra vez', (0.9, 0.4, 0.8), 1),
                ('y parado', (0.9, 0.4, 0.8), 0),
                ('parado y a medias con poca carga: una', (0.65, 0.3, 0.8), 1)):
            sale = paso(*medida)
            if sale != esperado:
                mal('%s: %d en lugar de %d' % (nombre, sale, esperado))
    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        c.PROC = os.path.join(d, 'no-hay')
        os.getloadavg = lambda: (0.0, 0.0, 0.0)
        r = c.Recursos(6)
        if [r.ajustar(10.0 * i) for i in range(3)] != [1, 1, 1]:
            mal('sin /proc tiene que ir de una en una')
    nucleos = os.cpu_count
    try:
        for texto, conexiones, cpus, esperado in (('auto', '2', 2, 2), ('', '1', 2, 1), ('auto', '1', 12, 6),
                                                  ('auto', '1', 64, 8), ('3', '1', 64, 3), ('99', '1', 4, 32),
                                                  ('0', '1', 4, 1)):
            os.cpu_count = lambda: cpus
            os.environ.update({'CVD_MAXIMO': texto, 'CVD_CONEXIONES': conexiones})
            with tempfile.TemporaryDirectory() as d:
                sale = cargar(d, '1h').MAXIMO
            if sale != esperado:
                mal('máximo %r con %s conexiones y %d núcleos: %d en lugar de %d' % (texto, conexiones, cpus, sale, esperado))
    finally:
        os.cpu_count = nucleos
        os.environ.pop('CVD_MAXIMO', None)
        os.environ.pop('CVD_CONEXIONES', None)


def catalogo_a_la_vez():
    """Con la máquina libre el catálogo se pide de varias en varias y sin descansos; apretada, no se pide."""
    with tempfile.TemporaryDirectory() as d:
        os.environ['CVD_MAXIMO'] = '4'
        try:
            c = cargar(d, '1h')
        finally:
            os.environ.pop('CVD_MAXIMO')
        poner = maquina(c, d)
        direcciones = ['/p%d.html' % i for i in range(60)]
        escribir_lista(os.path.join(d, 'urls.txt'), direcciones, 1000000)
        r = Reloj()
        a_la_vez = []
        pedidas = []
        cerrojo = threading.Lock()
        juntas = []

        def calentar(uri, disp, cod):
            with cerrojo:
                pedidas.append((r.t, uri, disp))
            time.sleep(0.01)
            return 200, 'MISS', 0.5

        c.calentar = calentar
        c.control = lambda ruta: json.dumps({'version': 'a'})
        c.parar = r
        c.time = types.SimpleNamespace(monotonic=lambda: r.t, time=time.time, strftime=time.strftime)
        c.registro = lambda texto: None
        uno = c.Calentador()
        real = uno.tanda

        def tanda(claves):
            juntas.append((r.t, len(claves)))
            a_la_vez.append(len(claves))
            r.wait(0.5)  # lo que tarda la tanda, que va a la vez
            poner(0.2, 0.2, 0.8)
            return real(claves)

        uno.tanda = tanda
        poner(0.2, 0.2, 0.8)
        r.fin = 1000.0 + 120
        uno.bucle()
        toda = sorted((u, disp) for u in direcciones for disp in 'dm')
        if sorted((u, disp) for _, u, disp in pedidas) != toda:
            mal('de varias en varias, cada dirección una vez por dispositivo: %d peticiones' % len(pedidas))
        if max(a_la_vez) != 4:
            mal('con la máquina libre no llega al máximo: %s' % max(a_la_vez))
        tarda = pedidas[-1][0] - pedidas[0][0]
        if tarda > 30:
            mal('120 páginas de medio segundo con la máquina libre: %.0f s (sigue descansando)' % tarda)
        # Apretada desde el principio: ni una del catálogo.
        if os.path.exists(os.path.join(d, 'aprendizaje.json')):
            os.remove(os.path.join(d, 'aprendizaje.json'))
        del pedidas[:]
        r2 = Reloj()
        r2.fin = 1000.0 + 60
        c.parar = r2
        c.time = types.SimpleNamespace(monotonic=lambda: r2.t, time=time.time, strftime=time.strftime)
        poner(0.95, 2.0, 0.8)
        c.Calentador().bucle()
        if pedidas:
            mal('con la máquina apretada pide el catálogo: %d peticiones' % len(pedidas))


def main():
    enchufado()
    de_gzip_a_brotli()
    recursos()
    catalogo_a_la_vez()
    for texto, vale in (('90s', 90), ('5m', 300), ('2h', 7200), ('30d', 2592000), ('120', 120), ('1s', 60), ('', 3600)):
        with tempfile.TemporaryDirectory() as d:
            if cargar(d, texto).TOPE != vale:
                mal('--tope=%s no son %d s' % (texto, vale))

    with tempfile.TemporaryDirectory() as d:
        c = cargar(d, '1h')
        lista = os.path.join(d, 'urls.txt')
        direcciones = ['/', '/ropa/', '/zapato.html']
        escribir_lista(lista, direcciones, 1000000)
        r = Reloj()
        borde = Borde(r)
        borde.enchufar(c, d)
        pedidas = borde.pedidas
        # 1000: arranca. 2000: cambia la versión. 3000: se rehace la lista. 5600: caduca lo pintado a las 2000.
        r.sucesos = [(2000.0, lambda: setattr(borde, 'version', 'b')),
                     (3000.0, lambda: escribir_lista(lista, direcciones + ['/nuevo.html'], 2000000))]
        r.fin = 3000.0 + 3600 + 600
        uno = c.Calentador()
        uno.bucle()

        def entre(desde, hasta):
            return [(u, disp) for t, u, disp in pedidas if desde <= t < hasta]

        toda = sorted((u, disp) for u in direcciones for disp in 'dm')
        nueva = sorted((u, disp) for u in direcciones + ['/nuevo.html'] for disp in 'dm')
        for nombre, desde, hasta, esperado in (
                ('al arrancar, una pasada', 1000, 2000, toda),
                ('al cambiar la versión, otra', 2000, 3000, toda),
                ('al cambiar la lista, otra con la lista nueva', 3000, 3200, nueva),
                ('con las copias vigentes, ninguna', 3200, 5500, []),
                ('cuando caducan, una sola más', 5500, 6400, toda),
                ('y la añadida, cuando caduca la suya', 6400, r.fin + 1, [('/nuevo.html', 'd'), ('/nuevo.html', 'm')])):
            hubo = entre(desde, hasta)
            if sorted(hubo) != esperado:
                mal('%s: %d peticiones en lugar de %d' % (nombre, len(hubo), len(esperado)))

        # Lo guardado con la pasada terminada (o más allá, si la lista ha menguado) no deja el recorrido muerto.
        r2 = r.t
        with open(os.path.join(d, 'aprendizaje.json'), 'w', encoding='utf-8') as f:
            json.dump({'catalogo_pos': 999}, f)
        r.fin = r.t + 100
        c.Calentador().bucle()
        if sorted(entre(r2, r.fin + 1)) != nueva:
            mal('al volver a arrancar no recorre el catálogo una vez')
    copias_sin_huecos()
    apagones()
    direcciones_con_tildes()
    with tempfile.TemporaryDirectory() as d:
        a = cargar(d, '1h').Aprendizaje()
        ahora = time.time()
        for uri, veces in (('/2-ropa?q=color-Rojo', 1), ('/2-ropa?page=2&q=color-Azul', 2), ('/1-silla.html', 1)):
            for _ in range(veces):
                a.apuntar((uri, 'd', 'br'), ahora)
        a.ordenar()
        if sorted(k[0] for k in a.calientes) != ['/1-silla.html', '/2-ropa?page=2&q=color-Azul']:
            mal('un filtro pedido una vez (robot) no puede quedar entre las calientes: %r' % a.calientes)
    print('calentador: una pasada por versión o lista, cada copia se rehace al caducar, recibe el tope y pide direcciones con tildes')


if __name__ == '__main__':
    main()
