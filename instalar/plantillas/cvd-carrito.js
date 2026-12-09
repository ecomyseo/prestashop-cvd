/* cvd: carrito de un invitado sobre la página compartida (--carrito-compartido=si). La copia guardada es la de un
 * visitante sin carrito; con la cookie cvd_c=1 este guion pide a la tienda el carrito de ESTE visitante y repinta la
 * cabecera. Se inserta dentro de la página: no puede llevar la etiqueta de cierre de un guion. */
(function () {
    'use strict';
    function conCookie() {
        return /(?:^|;)\s*cvd_c=1(?:;|$)/.test(document.cookie);
    }
    var tenia = conCookie();
    var pidiendo = false;
    var hecho = false;
    var tocado = 0;

    document.addEventListener('click', function (e) {
        if (e.target && e.target.closest && e.target.closest('[data-button-action="add-to-cart"]')) {
            tocado += 1;
        }
    }, true);
    /* Al volver «atrás» el navegador devuelve la página como se dejó: el carrito puede haber cambiado después, también
     * en una que se abrió sin ninguno, y haberse vaciado (la cookie ya no está, pero la cabecera sigue contando). */
    window.addEventListener('pageshow', function (e) {
        if (e.persisted && (tenia || tocado || conCookie())) {
            tenia = true;
            hecho = false;
            pedir();
        }
    });
    if (!tenia) {
        return;
    }

    function direccion() {
        if (window.st_refresh_url) {
            return window.st_refresh_url;
        }
        var caja = document.querySelector('.blockcart[data-refresh-url]');
        return caja ? caja.getAttribute('data-refresh-url') : '';
    }

    function cada(selector, hacer) {
        Array.prototype.forEach.call(document.querySelectorAll(selector), hacer);
    }

    function avisar(resp) {
        function emitir() {
            if (window.prestashop && typeof window.prestashop.emit === 'function') {
                /* La copia guardada trae el objeto de un visitante sin carrito: hay guiones que leen de él la cifra. */
                if (window.prestashop.cart && resp.products_count !== undefined) {
                    window.prestashop.cart.products_count = parseInt(resp.products_count, 10) || 0;
                }
                window.prestashop.emit('stUpdatedCart', { reason: {}, resp: resp });
                return true;
            }
            return false;
        }
        if (!emitir()) {
            window.addEventListener('load', function () { window.setTimeout(emitir, 0); });
        }
    }

    function pintarPanda(resp) {
        cada('.shoppingcart-list', function (lista) { lista.outerHTML = resp.preview; });
        if (resp.products_count !== undefined) {
            var n = parseInt(resp.products_count, 10) || 0;
            cada('.ajax_cart_quantity', function (e) {
                e.textContent = n;
                e.classList.toggle('dozens', n > 9);
                e.classList.toggle('lingge', n === 0);
            });
            if (n > 0) {
                cada('.cart_body', function (e) { e.classList.remove('no_show_empty'); });
            }
        }
        if (resp.total_value !== undefined) {
            cada('.ajax_cart_total', function (e) { e.textContent = resp.total_value; });
        }
        avisar(resp);
    }

    /* Tema Warehouse: en móvil el contador de la cabecera va fuera del bloque y el tema lleva el contenido del
     * desplegable a otra caja. Si ya lo había llevado, el contenido nuevo va detrás; si aún no, lo llevará él. */
    function pintarClasico(resp) {
        var molde = document.createElement('div');
        molde.innerHTML = resp.preview;
        var nueva = molde.querySelector('.blockcart');
        if (!nueva) {
            return;
        }
        var movil = document.getElementById('_mobile_blockcart-content');
        var llevado = !!(movil && movil.children.length);
        var cifra = nueva.querySelector('.cart-products-count-btn');
        var antes = tocado;
        cada('.blockcart', function (vieja) { vieja.outerHTML = nueva.outerHTML; });
        var origen = document.getElementById('_desktop_blockcart-content');
        if (llevado && origen) {
            movil.textContent = '';
            while (origen.firstChild) {
                movil.appendChild(origen.firstChild);
            }
        }
        function contar() {
            var contador = document.getElementById('mobile-cart-products-count');
            if (contador && cifra && antes === tocado) {
                contador.textContent = cifra.textContent;
            }
        }
        contar();
        if (document.readyState !== 'complete') {
            window.addEventListener('load', contar);
        }
    }

    function pintar(resp) {
        if (!resp || typeof resp.preview !== 'string') {
            return false;
        }
        if (document.querySelector('.shoppingcart-list, .ajax_cart_quantity')) {
            pintarPanda(resp);
        } else if (document.querySelector('.blockcart')) {
            pintarClasico(resp);
        } else {
            return false;
        }
        return true;
    }

    function pedir() {
        var url = direccion();
        if (hecho || pidiendo || !url || !window.fetch) {
            return;
        }
        pidiendo = true;
        var antes = tocado;
        window.fetch(url, {
            method: 'POST',
            body: '',
            credentials: 'same-origin',
            headers: {
                'Content-Type': 'application/x-www-form-urlencoded',
                'X-Requested-With': 'XMLHttpRequest',
                'Accept': 'application/json'
            }
        }).then(function (r) { return r.json(); }).then(function (resp) {
            pidiendo = false;
            /* Si mientras tanto ha añadido algo, la tienda ya ha pintado un carrito más nuevo que este. */
            if (antes !== tocado) {
                hecho = true;
            } else {
                hecho = pintar(resp);
            }
        }).catch(function () { pidiendo = false; });
    }

    /* El tema no tiene dónde pintar el carrito (otro tema, o uno actualizado): antes que dejar la cabecera contando
     * mal, se pide la página a la tienda, una sola vez por pestaña. Recargar sin más devolvería la misma copia
     * guardada; con un parámetro que la caché no admite va directa, y esa página ya no lleva este guion. */
    var avisado = false;
    function sinSitio() {
        if (avisado || hecho || tocado
            || (direccion() && document.querySelector('.shoppingcart-list, .ajax_cart_quantity, .blockcart'))) {
            return;
        }
        avisado = true;
        if (window.console) {
            window.console.warn('cvd: el tema no tiene dónde pintar el carrito (.shoppingcart-list, .ajax_cart_quantity '
                + 'o .blockcart con data-refresh-url): la cabecera puede no coincidir con el carrito.');
        }
        var aqui = window.location;
        var foco = document.activeElement;
        try {
            /* Sin dónde apuntar que ya se ha hecho, no se recarga; tampoco a quien está escribiendo. */
            if ((foco && /^(INPUT|TEXTAREA|SELECT)$/.test(foco.tagName)) || window.sessionStorage.getItem('cvd_sin')
                || /[?&]cvd_sin=1(?:&|$)/.test(aqui.search)) {
                return;
            }
            window.sessionStorage.setItem('cvd_sin', '1');
        } catch (e) {
            return;
        }
        aqui.replace(aqui.protocol + '//' + aqui.host + aqui.pathname + aqui.search
            + (aqui.search ? '&' : '?') + 'cvd_sin=1' + aqui.hash);
    }
    window.addEventListener('load', function () { window.setTimeout(sinSitio, 6000); });

    document.addEventListener('DOMContentLoaded', pedir);
    window.addEventListener('load', pedir);
    [300, 1200, 3000, 6000].forEach(function (ms) { window.setTimeout(pedir, ms); });
    pedir();
}());
