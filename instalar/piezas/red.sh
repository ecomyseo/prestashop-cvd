# Pieza «red»: ventana TCP inicial grande en las rutas por defecto (initcwnd). Sin compilar nada ni tocar Nginx.
#   Con la ventana de Linux (10 paquetes, unos 14 KB), una página de 40-70 KB comprimida necesita dos o tres idas y
#   vueltas para llegar; con 48 llega en una. Medido en el banco: el HTML de la ficha (44 KB br) son 35 paquetes con los
#   registros TLS de 4 KB y los dos tickets de sesión; con 32 aún hacían falta dos viajes.
# Ficheros: /usr/local/sbin/optimizar-ventana-inicial, /etc/systemd/system/optimizar-ventana-inicial.service,
# optimizar-ventana-vigilar.{timer,service} y, si existen sus carpetas, el aviso de networkd-dispatcher y el de
# NetworkManager (la red rehace las rutas sin la ventana). El aviso no basta: el 10/12/2026 una actualización de systemd
# reinició networkd, las rutas perdieron la ventana y routable.d no saltó; por eso se mira además cada 5 minutos.

red_rutas() {
    RED_SBIN=/usr/local/sbin/optimizar-ventana-inicial
    RED_UNIDAD=/etc/systemd/system/optimizar-ventana-inicial.service
    RED_VIGILAR=/etc/systemd/system/optimizar-ventana-vigilar.service
    RED_CADA=/etc/systemd/system/optimizar-ventana-vigilar.timer
    RED_NWD=/etc/networkd-dispatcher/routable.d/50-optimizar-ventana-inicial
    RED_NM=/etc/NetworkManager/dispatcher.d/50-optimizar-ventana-inicial
    RED_VENTANA=$(op ventana 48)
    RED_RECEPCION=32
}

# Con pipefail, una máquina sin IPv6 haría fallar cualquier tubería que empiece aquí.
red_por_defecto() {
    ip -4 route show default 2>/dev/null
    ip -6 route show default 2>/dev/null
    return 0
}

# Las rutas por defecto que no llevan la ventana $1, sin las que anuncia el router. La red puede dejar la misma dos veces
# (el DHCP la repone sin borrar la de antes): cuenta la primera, que es la que usa el núcleo.
red_sin_ventana() {
    red_por_defecto | grep '^default ' | grep -vE ' proto ra| expires ' | awk -v con=" initcwnd $1 " '
        {
            limpia = $0
            gsub(/ (initcwnd|initrwnd) [0-9]+/, "", limpia)
            sub(/ +$/, "", limpia)
            if (limpia in vista) next
            vista[limpia] = 1
            if (!index($0 " ", con)) print
        }'
}

red_comprobar() {
    red_rutas
    if [[ ! "$RED_VENTANA" =~ ^[0-9]+$ ]] || [ "$RED_VENTANA" -lt 10 ] || [ "$RED_VENTANA" -gt 100 ]; then
        falta "--ventana=$RED_VENTANA: tiene que ser un número entre 10 y 100"
    elif [ "$RED_VENTANA" -gt 64 ]; then
        aviso "--ventana=$RED_VENTANA: medido, con más de 48 la página no llega antes (un Windows acepta unos 64 KB de entrada)"
    fi
    if ! command -v ip > /dev/null; then
        falta "no está la orden ip (paquete iproute2)"
        return 0
    fi
    if [ -z "$(red_por_defecto | grep '^default ')" ]; then
        falta "no hay ninguna ruta por defecto en la que poner la ventana"
        return 0
    fi
    bien "rutas por defecto: $(red_por_defecto | grep -c '^default ')"
    if red_por_defecto | grep '^default ' | grep -E ' initcwnd [0-9]+' > /dev/null && ! estado_leer red; then
        aviso "alguna ruta ya lleva initcwnd: «quitar» la dejará sin él, no con el valor de antes"
    fi
    if red_por_defecto | grep -E '^[[:space:]]+nexthop' > /dev/null; then
        aviso "hay rutas con varios caminos (nexthop): esas no se tocan"
    fi
    if red_por_defecto | grep '^default ' | grep -E ' proto ra| expires ' > /dev/null; then
        aviso "la ruta de IPv6 la anuncia el router: no se toca (los visitantes por IPv6 no ganan nada)"
    fi
    if [ -d "$(dirname "$RED_NWD")" ] || [ -d "$(dirname "$RED_NM")" ]; then
        bien "aviso de red para rehacerla si la red se reconfigura"
    else
        bien "ni networkd-dispatcher ni NetworkManager: si la red se reconfigura, la ventana vuelve en menos de 5 minutos"
    fi
}

red_plan() {
    red_rutas
    decir "  escribir $RED_SBIN y $RED_UNIDAD (activado al arrancar)"
    decir "  escribir $RED_VIGILAR y $RED_CADA (cada 5 minutos repone la ventana si la red la ha quitado)"
    if [ -d "$(dirname "$RED_NWD")" ]; then decir "  escribir $RED_NWD"; fi
    if [ -d "$(dirname "$RED_NM")" ]; then decir "  escribir $RED_NM"; fi
    decir "  rutas por defecto ahora:"
    red_por_defecto | sed 's/^/      /'
    decir "  quedarán con: initcwnd $RED_VENTANA initrwnd $RED_RECEPCION (no corta ninguna conexión)"
}

# El guion y lo que lo lanza cada 5 minutos. No cambia ninguna ruta que ya lleve la ventana: vale también para ponerlo
# al día donde la pieza se instaló sin él.
red_vigilar_poner() {
    local f
    for f in "$RED_SBIN" "$RED_VIGILAR" "$RED_CADA"; do copia "$f"; done
    SUST[VENTANA]=$RED_VENTANA
    SUST[RECEPCION]=$RED_RECEPCION
    rellenar "$PLANTILLAS/optimizar-ventana-inicial.sh" "$RED_SBIN"
    chmod 755 "$RED_SBIN"
    rellenar "$PLANTILLAS/optimizar-ventana-vigilar.service" "$RED_VIGILAR"
    rellenar "$PLANTILLAS/optimizar-ventana-vigilar.timer" "$RED_CADA"
    systemctl daemon-reload
    systemctl enable --quiet optimizar-ventana-vigilar.timer && systemctl restart optimizar-ventana-vigilar.timer
}

red_instalar() {
    red_rutas
    local f
    # Lo primero: si algo falla a medias, «quitar» tiene que saber que hay algo que quitar.
    estado_poner red VENTANA "$RED_VENTANA"
    for f in "$RED_UNIDAD" "$RED_NWD" "$RED_NM"; do
        if [ -d "$(dirname "$f")" ]; then copia "$f"; fi
    done
    red_vigilar_poner ||
        aviso "no arranca optimizar-ventana-vigilar.timer: si la red rehace las rutas, la ventana se pierde hasta el próximo arranque"
    rellenar "$PLANTILLAS/optimizar-ventana-inicial.service" "$RED_UNIDAD"
    if [ -d "$(dirname "$RED_NWD")" ]; then
        printf '#!/bin/sh\n# Generado por optimizar.sh (pieza red).\nexec %s\n' "$RED_SBIN" > "$RED_NWD"
        chmod 755 "$RED_NWD"
    fi
    if [ -d "$(dirname "$RED_NM")" ]; then
        printf '#!/bin/sh\n# Generado por optimizar.sh (pieza red).\n[ "$2" = up ] || exit 0\nexec %s\n' "$RED_SBIN" > "$RED_NM"
        chmod 755 "$RED_NM"
    fi
    systemctl daemon-reload
    systemctl enable optimizar-ventana-inicial > /dev/null 2>&1 || fallo "systemd no acepta $RED_UNIDAD"
    # restart y no start: al reinstalar con otro --ventana, el servicio ya está activo y start no haría nada.
    if ! systemctl restart optimizar-ventana-inicial; then
        "$RED_SBIN" 2>&1 | tail -n 5
        fallo "no he podido poner la ventana en las rutas (lo de arriba); optimizar.sh quitar red lo deshace"
    fi
    if ! red_por_defecto | grep '^default ' | grep " initcwnd $RED_VENTANA " > /dev/null; then
        red_por_defecto
        fallo "las rutas no han quedado con initcwnd $RED_VENTANA (arriba)"
    fi
    estado_poner red PUESTO 1
    bien "ventana inicial de $RED_VENTANA paquetes en las rutas por defecto"
}

red_quitar() {
    red_rutas
    if ! estado_leer red; then
        bien "red no estaba puesto"
        return 0
    fi
    # Al pararlo, el servicio quita la ventana de las rutas (ExecStop). Antes, el que la repone.
    systemctl disable --now optimizar-ventana-vigilar.timer > /dev/null 2>&1 || true
    systemctl disable --now optimizar-ventana-inicial > /dev/null 2>&1 || true
    if red_por_defecto | grep '^default ' | grep -E " initcwnd ${E_VENTANA:-48} " > /dev/null; then
        "$RED_SBIN" quitar > /dev/null 2>&1 || aviso "no he podido quitar la ventana de alguna ruta: se irá al reiniciar"
    fi
    reponer "$RED_NM"
    reponer "$RED_NWD"
    reponer "$RED_CADA"
    reponer "$RED_VIGILAR"
    reponer "$RED_UNIDAD"
    reponer "$RED_SBIN"
    systemctl daemon-reload
    estado_borrar red
    bien "ventana inicial como la deja Linux"
}

red_estado() {
    red_rutas
    if ! estado_leer red; then
        decir "  no puesto"
        return 0
    fi
    decir "  servicio optimizar-ventana-inicial: $(systemctl is-active optimizar-ventana-inicial 2>/dev/null); la repone cada 5 minutos: $(systemctl is-active optimizar-ventana-vigilar.timer 2>/dev/null)"
    if [ -n "$(red_sin_ventana "$E_VENTANA")" ]; then
        decir "  OJO: alguna ruta por defecto ha perdido la ventana (la red la ha rehecho): systemctl restart optimizar-ventana-inicial"
    fi
    red_por_defecto | sed 's/^/  /'
}
