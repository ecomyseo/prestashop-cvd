#!/bin/sh
# Generado por optimizar.sh (pieza red). Ventana TCP inicial de @VENTANA@ paquetes en las rutas por defecto, IPv4 e IPv6:
# la página comprimida sale entera en la primera ida y vuelta en vez de en dos o tres. Lo lanza al arrancar
# optimizar-ventana-inicial.service y, si existe, el aviso de red de networkd-dispatcher o de NetworkManager cuando la
# red vuelve a estar lista (la red las rehace sin la ventana).
#   optimizar-ventana-inicial          la pone
#   optimizar-ventana-inicial quitar   la quita (lo hace el servicio al pararlo)
#   optimizar-ventana-inicial vigilar  la repone en las rutas que la han perdido (cada 5 minutos,
#                                      optimizar-ventana-vigilar.timer), si el servicio está puesto
# Las rutas de IPv6 que anuncia el router (proto ra, con caducidad) se dejan como están: las rehace él solo.
mal=0
vistas=''
if [ "${1:-}" = vigilar ]; then
    systemctl is-active --quiet optimizar-ventana-inicial || exit 0
fi
t=$(mktemp) || exit 1
for v in 4 6; do
    ip -$v route show default 2>/dev/null > "$t" || continue
    # Con varios caminos, «route change» sin los nexthop los borraría.
    if grep nexthop "$t" > /dev/null; then
        echo "IPv$v: ruta por defecto con varios caminos (nexthop): se deja como está"
        continue
    fi
    while read -r r; do
        case "$r" in
        default\ *) ;;
        *) continue ;;
        esac
        case "$r" in
        *" proto ra"* | *" expires "*)
            echo "IPv$v: $r: la anuncia el router, se deja como está"
            continue
            ;;
        esac
        # Lo que se va a cambiar, sin la ventana que ya tuviera.
        limpia=$(printf '%s\n' "$r" | sed -E 's/ (initcwnd|initrwnd) [0-9]+//g')
        if [ "${1:-}" = vigilar ]; then
            # La red puede dejar la misma ruta dos veces (el DHCP la repone sin borrar la de antes): cuenta la primera,
            # que es la que usa el núcleo.
            case "$vistas" in
            *"|$limpia|"*) continue ;;
            esac
            vistas="$vistas|$limpia|"
            case "$r " in
            *" initcwnd @VENTANA@ "*) continue ;;
            esac
            echo "IPv$v: la red ha rehecho la ruta sin la ventana y se repone: $r"
        fi
        r=$limpia
        if [ "${1:-}" = quitar ]; then
            # shellcheck disable=SC2086
            ip -$v route change $r || mal=1
        else
            # shellcheck disable=SC2086
            ip -$v route change $r initcwnd @VENTANA@ initrwnd @RECEPCION@ || mal=1
        fi
    done < "$t"
done
rm -f "$t"
[ "${1:-}" != vigilar ] || exit $mal
ip route show default
ip -6 route show default 2>/dev/null
exit $mal
