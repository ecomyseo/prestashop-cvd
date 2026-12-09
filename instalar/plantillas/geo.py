#!/usr/bin/env python3
"""Redes de un país según una base MaxMind (GeoLite2), para el mapa «geo» de Nginx.

    geo.py BASE.mmdb ISO          escribe una línea «red 0;» por cada red de ese país

Con la geolocalización de PrestaShop activada la página depende del país, así que el borde solo da la copia compartida
a las direcciones del país de la tienda; el resto va a PrestaShop, que decide con la misma base de datos.
Sin dependencias: solo la biblioteca de Python.
"""

import ipaddress
import mmap
import struct
import sys

MARCA = b"\xab\xcd\xefMaxMind.com"


class Base:
    def __init__(self, datos):
        self.d = datos
        i = datos.rfind(MARCA)
        if i < 0:
            raise ValueError("no es una base MaxMind (falta la marca de sus datos)")
        inicio_meta = i + len(MARCA)
        meta, _ = self.valor(inicio_meta, inicio_meta)
        self.nodos = meta["node_count"]
        self.bits = meta["record_size"]
        self.version = meta["ip_version"]
        if self.bits not in (24, 28, 32) or self.version not in (4, 6):
            raise ValueError("formato no admitido (registros de %r bits, IP %r)" % (self.bits, self.version))
        self.ancho = self.bits * 2 // 8
        self.datos = self.nodos * self.ancho + 16
        self.paises = {}

    def nodo(self, n):
        o = n * self.ancho
        v = int.from_bytes(self.d[o:o + self.ancho], "big")
        if self.bits == 28:
            # El byte central lleva los cuatro bits altos de cada rama.
            return ((v >> 4) & 0x0F000000) | (v >> 32), v & 0x0FFFFFFF
        return v >> self.bits, v & ((1 << self.bits) - 1)

    def cabecera(self, o):
        """(tipo, tamaño, contenido) del valor que empieza en «o». De un puntero: (1, destino, siguiente)."""
        d = self.d
        c = d[o]
        o += 1
        tipo = c >> 5
        if tipo == 1:
            s = (c >> 3) & 3
            v = c & 7
            extra = int.from_bytes(d[o:o + s + 1], "big")
            if s == 0:
                p = (v << 8) | extra
            elif s == 1:
                p = ((v << 16) | extra) + 2048
            elif s == 2:
                p = ((v << 24) | extra) + 526336
            else:
                p = extra
            return 1, p, o + s + 1
        if tipo == 0:
            tipo = d[o] + 7
            o += 1
        n = c & 31
        if n == 29:
            n = 29 + d[o]
            o += 1
        elif n == 30:
            n = 285 + int.from_bytes(d[o:o + 2], "big")
            o += 2
        elif n == 31:
            n = 65821 + int.from_bytes(d[o:o + 3], "big")
            o += 3
        return tipo, n, o

    def valor(self, o, base):
        """Descodifica el valor que empieza en «o»; los punteros cuentan desde «base». Devuelve (valor, siguiente)."""
        d = self.d
        tipo, n, o = self.cabecera(o)
        if tipo == 1:
            return self.valor(base + n, base)[0], o
        if tipo == 2:
            return d[o:o + n].decode("utf-8"), o + n
        if tipo == 3:
            return struct.unpack(">d", d[o:o + 8])[0], o + 8
        if tipo == 15:
            return struct.unpack(">f", d[o:o + 4])[0], o + 4
        if tipo == 4:
            return bytes(d[o:o + n]), o + n
        if tipo in (5, 6, 9, 10):
            return int.from_bytes(d[o:o + n], "big"), o + n
        if tipo == 8:
            return int.from_bytes(d[o:o + n], "big", signed=n == 4), o + n
        if tipo == 14:
            return bool(n), o
        if tipo == 7:
            m = {}
            for _ in range(n):
                k, o = self.valor(o, base)
                m[k], o = self.valor(o, base)
            return m, o
        if tipo == 11:
            lista = []
            for _ in range(n):
                v, o = self.valor(o, base)
                lista.append(v)
            return lista, o
        raise ValueError("tipo de dato desconocido en la base: %d" % tipo)

    def saltar(self, o):
        """Posición que sigue al valor que empieza en «o», sin descodificarlo."""
        pendientes = 1
        while pendientes:
            tipo, n, o = self.cabecera(o)
            pendientes -= 1
            if tipo == 7:
                pendientes += 2 * n
            elif tipo == 11:
                pendientes += n
            elif tipo not in (1, 14):
                o += n
        return o

    def campo(self, o, clave):
        """Posición del valor de «clave» en el mapa de datos que empieza en «o» (siguiendo punteros), o None."""
        tipo, n, o = self.cabecera(o)
        if tipo == 1:
            tipo, n, o = self.cabecera(self.datos + n)
        if tipo != 7:
            return None
        for _ in range(n):
            k, o = self.valor(o, self.datos)
            if k == clave:
                return o
            o = self.saltar(o)
        return None

    def pais(self, registro, vistos):
        """ISO del país donde está la red (record.country.iso_code), o None. Solo se descodifica ese dato."""
        o = self.datos + registro - self.nodos - 16
        if o not in vistos:
            iso = None
            c = self.campo(o, "country")
            if c is not None:
                # Casi todas las fichas apuntan al mismo mapa de país: se lee una sola vez.
                tipo, n, _ = self.cabecera(c)
                destino = self.datos + n if tipo == 1 else c
                if destino not in self.paises:
                    i = self.campo(destino, "iso_code")
                    self.paises[destino] = None if i is None else self.valor(i, self.datos)[0]
                iso = self.paises[destino]
            vistos[o] = iso
        return vistos[o]

    def redes(self, iso):
        """(redes IPv4, redes IPv6) cuyo país es «iso»."""
        vistos = {}
        v4, v6 = [], []

        def recorrer(inicio, largo, clase, salida, aparte=None):
            nodos, nodo = self.nodos, self.nodo
            pila = [(inicio, 0, 0)]
            while pila:
                r, prefijo, hondo = pila.pop()
                # Se baja por la rama izquierda y la derecha queda apuntada.
                while r < nodos and hondo < largo and not (r == aparte and hondo > 0):
                    r, derecha = nodo(r)
                    prefijo <<= 1
                    hondo += 1
                    pila.append((derecha, prefijo | 1, hondo))
                if r > nodos and self.pais(r, vistos) == iso:
                    salida.append(clase((prefijo << (largo - hondo), hondo)))

        if self.version == 4:
            recorrer(0, 32, ipaddress.IPv4Network, v4)
            return v4, v6
        # En una base IPv6 las direcciones IPv4 cuelgan de 96 ceros; ::ffff:0:0/96 y 2002::/16 apuntan al mismo
        # sitio y se saltan para no escribir cada red varias veces.
        r = 0
        for _ in range(96):
            if r >= self.nodos:
                break
            r = self.nodo(r)[0]
        if r != self.nodos:
            recorrer(r, 32, ipaddress.IPv4Network, v4)
        recorrer(0, 128, ipaddress.IPv6Network, v6, r if r < self.nodos else None)
        return v4, v6


def main(argv):
    if len(argv) != 3 or len(argv[2]) != 2 or not argv[2].isalpha() or not argv[2].isupper():
        print("uso: geo.py BASE.mmdb ISO", file=sys.stderr)
        return 2
    try:
        with open(argv[1], "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
            v4, v6 = Base(m).redes(argv[2])
    except (OSError, ValueError, KeyError, IndexError, struct.error, RecursionError) as e:
        print("geo.py: %s: %s" % (argv[1], e), file=sys.stderr)
        return 1
    if not v4 and not v6:
        print("geo.py: la base no tiene redes de %s" % argv[2], file=sys.stderr)
        return 1
    for redes in (v4, v6):
        for red in ipaddress.collapse_addresses(redes):
            sys.stdout.write("%s 0;\n" % red.compressed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
