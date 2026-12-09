#!/usr/bin/env python3
"""Pruebas de plantillas/geo.py con bases MaxMind de pega, escritas aquí byte a byte.

    pruebas_geo.py                    pasa las pruebas
    pruebas_geo.py --escribir DEST    deja en DEST la base de pega (la usa pruebas.sh)

La base de pega reproduce lo que hace una de verdad: las IPv4 colgando de 96 ceros, los alias ::ffff:0:0/96 y 2002::/16
que apuntan a ellas, fichas con punteros, otros datos antes del país y fichas sin país o con «registered_country».
"""

import ipaddress
import os
import struct
import subprocess
import sys
import tempfile

AQUI = os.path.dirname(os.path.abspath(__file__))
GEO = os.path.join(AQUI, "plantillas", "geo.py")


def control(tipo, n):
    """Byte de control de un valor (n: tamaño o número de elementos)."""
    if n < 29:
        resto, extra = n, b""
    elif n < 285:
        resto, extra = 29, bytes([n - 29])
    else:
        resto, extra = 30, (n - 285).to_bytes(2, "big")
    if tipo <= 7:
        return bytes([(tipo << 5) | resto]) + extra
    return bytes([resto, tipo - 7]) + extra


def cadena(s):
    b = s.encode("utf-8")
    return control(2, len(b)) + b


def entero(tipo, v):
    b = v.to_bytes((v.bit_length() + 7) // 8, "big")
    return control(tipo, len(b)) + b


def mapa(*pares):
    return control(7, len(pares)) + b"".join(cadena(k) + v for k, v in pares)


def lista(*valores):
    return control(11, len(valores)) + b"".join(valores)


def puntero(destino):
    assert destino < 2048
    return bytes([0x20 | (destino >> 8), destino & 0xFF])


class Escritor:
    def __init__(self, bits, version):
        self.bits = bits
        self.version = version
        self.nodos = [[None, None]]
        self.datos = bytearray()

    def dato(self, b):
        o = len(self.datos)
        self.datos += b
        return o

    def bits_de(self, red):
        red = ipaddress.ip_network(red)
        v, largo = int(red.network_address), red.prefixlen
        total = 32 if self.version == 4 else 128
        if red.version == 4 and self.version == 6:
            largo += 96
        return [(v >> (total - 1 - i)) & 1 for i in range(largo)]

    def bajar(self, camino):
        """Nodo al que lleva «camino», creando los que falten."""
        n = 0
        for b in camino:
            h = self.nodos[n][b]
            if h is None:
                self.nodos.append([None, None])
                h = self.nodos[n][b] = ("nodo", len(self.nodos) - 1)
            assert h[0] == "nodo"
            n = h[1]
        return n

    def meter(self, red, desplazamiento):
        camino = self.bits_de(red)
        n = self.bajar(camino[:-1])
        assert self.nodos[n][camino[-1]] is None
        self.nodos[n][camino[-1]] = ("dato", desplazamiento)

    def alias(self, red, nodo):
        """La red «red» apunta al mismo subárbol que el nodo dado."""
        red = ipaddress.ip_network(red)
        v = int(red.network_address)
        camino = [(v >> (127 - i)) & 1 for i in range(red.prefixlen)]
        n = self.bajar(camino[:-1])
        assert self.nodos[n][camino[-1]] is None
        self.nodos[n][camino[-1]] = ("nodo", nodo)

    def bytes(self):
        total = len(self.nodos)

        def registro(h):
            if h is None:
                return total
            return h[1] if h[0] == "nodo" else total + 16 + h[1]

        arbol = bytearray()
        for izq, der in self.nodos:
            a, b = registro(izq), registro(der)
            if self.bits == 28:
                arbol += (a & 0xFFFFFF).to_bytes(3, "big")
                arbol.append(((a >> 24) << 4) | (b >> 24))
                arbol += (b & 0xFFFFFF).to_bytes(3, "big")
            else:
                arbol += a.to_bytes(self.bits // 8, "big") + b.to_bytes(self.bits // 8, "big")
        meta = mapa(
            ("node_count", entero(6, total)),
            ("record_size", entero(5, self.bits)),
            ("ip_version", entero(5, self.version)),
            ("build_epoch", entero(9, 1700000000)),
            ("languages", lista(cadena("en"), cadena("es"))),
            ("description", mapa(("en", cadena("Base de pega para las pruebas de cvd, sin datos reales")))),
        )
        return bytes(arbol) + b"\0" * 16 + bytes(self.datos) + b"\xab\xcd\xefMaxMind.com" + meta


def base_de_pega(bits=28, version=6):
    e = Escritor(bits, version)
    # Mapas de país compartidos, a los que las fichas apuntan, como en las bases de verdad.
    es = e.dato(mapa(("geoname_id", entero(6, 2510769)), ("iso_code", cadena("ES"))))
    fr = e.dato(mapa(("geoname_id", entero(6, 3017382)), ("iso_code", cadena("FR"))))
    # La ficha normal: antes del país hay un mapa con un decimal y un booleano que hay que saltar sin descodificar.
    antes = mapa(("latitude", control(3, 8) + struct.pack(">d", 40.4)), ("is_in_european_union", control(14, 1)))
    ficha_es = e.dato(mapa(("location", antes), ("country", puntero(es))))
    ficha_fr = e.dato(mapa(("location", antes), ("country", puntero(fr))))
    # El país escrito dentro de la ficha, sin puntero.
    ficha_es_dentro = e.dato(mapa(("country", mapa(("iso_code", cadena("ES"))))))
    # Está en Francia aunque la red esté registrada en España: cuenta dónde está.
    registrada = e.dato(mapa(("registered_country", puntero(es)), ("country", puntero(fr))))
    sin_pais = e.dato(mapa(("continent", mapa(("code", cadena("EU")))), ("registered_country", puntero(es))))
    # Un registro del árbol que apunta a un puntero.
    indirecta = e.dato(puntero(ficha_es))

    e.meter("10.0.0.0/25", ficha_es)
    e.meter("10.0.0.128/25", ficha_es_dentro)
    e.meter("11.0.0.0/8", ficha_fr)
    e.meter("172.16.0.0/12", indirecta)
    e.meter("192.0.2.0/24", ficha_es_dentro)
    e.meter("198.51.100.0/24", registrada)
    e.meter("203.0.113.0/24", sin_pais)
    if version == 6:
        raiz4 = e.bajar([0] * 96)
        e.alias("::ffff:0:0/96", raiz4)
        e.alias("2002::/16", raiz4)
        e.meter("2001:db8::/32", ficha_es)
        e.meter("2a00::/12", ficha_fr)
    return e.bytes()


def geo(*argumentos):
    r = subprocess.run([sys.executable, "-I", GEO] + list(argumentos), stdin=subprocess.DEVNULL,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
    return r.returncode, r.stdout.splitlines(), r.stderr


def cargar_geo():
    import importlib.util

    spec = importlib.util.spec_from_file_location("geo_cvd", GEO)
    modulo = importlib.util.module_from_spec(spec)
    antes = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        spec.loader.exec_module(modulo)
    finally:
        sys.dont_write_bytecode = antes
    return modulo


def probar():
    mal = []

    def comprobar(nombre, obtenido, esperado):
        if obtenido != esperado:
            mal.append("%s: esperaba %r y sale %r" % (nombre, esperado, obtenido))

    es4 = ["10.0.0.0/24 0;", "172.16.0.0/12 0;", "192.0.2.0/24 0;"]
    fr4 = ["11.0.0.0/8 0;", "198.51.100.0/24 0;"]
    with tempfile.TemporaryDirectory() as t:
        ruta = os.path.join(t, "pega.mmdb")

        def base(contenido):
            with open(ruta, "wb") as f:
                f.write(contenido)

        for bits in (24, 28, 32):
            base(base_de_pega(bits, 6))
            r, redes, err = geo(ruta, "ES")
            comprobar("ES, %d bits" % bits, (r, redes, err), (0, es4 + ["2001:db8::/32 0;"], ""))
            r, redes, err = geo(ruta, "FR")
            comprobar("FR, %d bits" % bits, (r, redes, err), (0, fr4 + ["2a00::/12 0;"], ""))
        base(base_de_pega(24, 4))
        r, redes, err = geo(ruta, "ES")
        comprobar("base solo IPv4", (r, redes, err), (0, es4, ""))
        r, redes, err = geo(ruta, "PT")
        comprobar("país sin redes: falla y no escribe nada", (r, redes), (1, []))
        comprobar("país sin redes: lo dice", "no tiene redes de PT" in err, True)
        entera = base_de_pega(28, 6)
        for nombre, contenido in (("no es una base", b"esto no es una base"), ("vacía", b""),
                                  ("cortada", entera[:40] + entera[entera.rfind(b"\xab\xcd\xefMaxMind.com"):])):
            base(contenido)
            r, redes, err = geo(ruta, "ES")
            comprobar("base %s: falla sin escribir redes" % nombre, (r, redes, "Traceback" in err), (1, [], False))
        r, redes, _ = geo(os.path.join(t, "no-esta.mmdb"), "ES")
        comprobar("base que no está", (r, redes), (1, []))
        for iso in ("es", "ESP", "E1", ""):
            r, redes, _ = geo(ruta, iso)
            comprobar("código «%s»" % iso, (r, redes), (2, []))

    modulo = cargar_geo()
    # Registros de 28 bits con los cuatro bits altos de cada rama usados: solo pasa en bases de más de 16 millones.
    b = modulo.Base.__new__(modulo.Base)
    b.d = bytes.fromhex("123456AB654321")
    b.bits, b.ancho = 28, 7
    comprobar("28 bits, bits altos", b.nodo(0), (0x0A123456, 0x0B654321))
    # Las cuatro longitudes de puntero.
    for crudo, destino in ((b"\x23\x45", 0x345), (b"\x2b\x45\x67", 0x34567 + 2048),
                           (b"\x33\x45\x67\x89", 0x3456789 + 526336), (b"\x38\x45\x67\x89\xab", 0x456789AB)):
        b.d = crudo
        comprobar("puntero %s" % crudo.hex(), b.cabecera(0), (1, destino, len(crudo)))
    # Tamaños de 29 en adelante, en cadenas largas.
    for largo in (28, 29, 284, 285, 700):
        b.d = cadena("a" * largo)
        comprobar("cadena de %d" % largo, b.valor(0, 0), ("a" * largo, len(b.d)))

    for m in mal:
        print("FALLA  geo.py: %s" % m)
    if mal:
        return 1
    print("geo.py: bases de 24, 28 y 32 bits, alias IPv6, punteros y errores, todo bien")
    return 0


def main(argv):
    if len(argv) == 3 and argv[1] == "--escribir":
        with open(argv[2], "wb") as f:
            f.write(base_de_pega())
        return 0
    return probar()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
