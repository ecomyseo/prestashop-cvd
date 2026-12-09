// Pruebas del guion del carrito (plantillas/cvd-carrito.js) con Node y un navegador de pega: solo pide con la cookie
// cvd_c=1, pide por POST a la dirección de la tienda, pinta el carrito y descarta la respuesta si mientras tanto se ha
// añadido algo; y si el tema no tiene dónde pintarlo, avisa y vuelve una sola vez a la tienda.
// node pruebas-carrito.mjs RUTA_DEL_GUION
import fs from 'fs';
import vm from 'vm';

const codigo = fs.readFileSync(process.argv[2], 'utf8');
let mal = 0;

function igual(que, sale, esperado) {
    const a = JSON.stringify(sale);
    const b = JSON.stringify(esperado);
    if (a !== b) {
        console.log(`${que}: sale ${a} y tocaba ${b}`);
        mal++;
    }
}

function elemento() {
    const clases = new Set(['no_show_empty']);
    return {
        textContent: '',
        outerHTML: '',
        clases,
        classList: {
            toggle: (c, si) => (si ? clases.add(c) : clases.delete(c)),
            remove: (c) => clases.delete(c),
        },
    };
}

// Una caja con hijos que se pueden mover, como las del desplegable del carrito en Warehouse.
function caja(...hijos) {
    const c = {
        children: hijos,
        get firstChild() {
            return c.children[0] || null;
        },
        appendChild(h) {
            h.de.children.splice(h.de.children.indexOf(h), 1);
            h.de = c;
            c.children.push(h);
        },
        set textContent(v) {
            c.children.length = 0;
        },
    };
    hijos.forEach((h) => {
        h.de = c;
    });
    return c;
}

// «panda» o «clasico» según las cajas que tenga la página; «porId» son las que se buscan por su identificador.
// «otro»: un tema con dirección del carrito pero sin ninguna de las cajas. «pagina»: lo que cambia de la visita.
function navegador(cookie, tema, respuesta, porId = {}, pagina = {}) {
    const cajas = tema === 'panda'
        ? { '.shoppingcart-list': elemento(), '.ajax_cart_quantity': elemento(), '.cart_body': elemento(), '.ajax_cart_total': elemento() }
        : tema === 'otro' ? {} : { '.blockcart': elemento() };
    const cargas = [];
    const avisos = [];
    const idas = [];
    const memoria = pagina.memoria || new Map();
    const pedidas = [];
    const emitidos = [];
    const oyentes = {};
    const relojes = [];
    const ventana = {};
    let contestar;
    const window = {
        st_refresh_url: tema === 'panda' || tema === 'otro' ? 'https://tienda.test/module/carrito/ajax' : undefined,
        console: { warn: (t) => avisos.push(t) },
        location: {
            protocol: 'https:', host: 'tienda.test', pathname: '//ficha', search: pagina.search || '', hash: '#a',
            replace: (u) => idas.push(u),
        },
        sessionStorage: {
            getItem: (k) => {
                if (pagina.sinMemoria) {
                    throw new Error('no hay');
                }
                return memoria.get(k) || null;
            },
            setItem: (k, v) => memoria.set(k, v),
        },
        prestashop: { emit: (nombre) => emitidos.push(nombre), cart: { products_count: 0 } },
        addEventListener: (que, f) => {
            ventana[que] = f;
            if (que === 'load') {
                cargas.push(f);
            }
        },
        setTimeout: (f) => relojes.push(f),
        fetch: (url, opciones) => {
            pedidas.push([url, opciones]);
            return new Promise((vale) => {
                contestar = () => vale({ json: async () => respuesta });
            });
        },
    };
    const document = {
        cookie,
        activeElement: pagina.foco || null,
        addEventListener: (que, f) => {
            oyentes[que] = f;
        },
        querySelector: (s) => {
            if (s === '.blockcart[data-refresh-url]') {
                return tema === 'clasico' ? { getAttribute: () => 'https://tienda.test/module/ps_shoppingcart/ajax' } : null;
            }
            return s.split(', ').map((x) => cajas[x]).find(Boolean) || null;
        },
        querySelectorAll: (s) => (cajas[s] ? [cajas[s]] : []),
        getElementById: (id) => porId[id] || null,
        createElement: () => ({
            innerHTML: '',
            querySelector: () => ({
                outerHTML: '<div class="blockcart">nuevo</div>',
                querySelector: () => ({ textContent: '3' }),
            }),
        }),
    };
    vm.runInNewContext(codigo, { window, document });
    return {
        cajas,
        window,
        pedidas,
        emitidos,
        oyentes,
        ventana,
        document,
        relojes,
        avisos,
        idas,
        memoria,
        // La página termina de cargar y pasan los relojes que queden.
        terminar: () => {
            cargas.forEach((f) => f());
            relojes.slice().forEach((f) => f());
        },
        contestar: async () => {
            contestar();
            await new Promise((r) => setImmediate(r));
        },
    };
}

const respuesta = { preview: '<ul class="shoppingcart-list">dos</ul>', products_count: 12, total_value: '9,90 €' };

for (const cookie of ['', 'a=1; xcvd_c=1', 'cvd_c=', 'cvd_c=10']) {
    igual(`con las cookies «${cookie}» no se pide nada`, navegador(cookie, 'panda', respuesta).pedidas.length, 0);
}

let n = navegador('a=1; cvd_c=1', 'panda', respuesta);
igual('con la cookie se pide una vez', n.pedidas.length, 1);
n.relojes.forEach((f) => f());
igual('sin repetir mientras no conteste', n.pedidas.length, 1);
igual('a la dirección de la tienda, por POST y con su sesión',
    [n.pedidas[0][0], n.pedidas[0][1].method, n.pedidas[0][1].credentials],
    ['https://tienda.test/module/carrito/ajax', 'POST', 'same-origin']);
await n.contestar();
igual('pinta la lista', n.cajas['.shoppingcart-list'].outerHTML, respuesta.preview);
igual('pinta la cantidad', n.cajas['.ajax_cart_quantity'].textContent, 12);
igual('marca las dos cifras', n.cajas['.ajax_cart_quantity'].clases.has('dozens'), true);
igual('pinta el total', n.cajas['.ajax_cart_total'].textContent, '9,90 €');
igual('quita el carrito vacío', n.cajas['.cart_body'].clases.has('no_show_empty'), false);
igual('avisa al tema sin fingir que se ha añadido nada', n.emitidos, ['stUpdatedCart']);
igual('pone al día la cifra del objeto de la tienda', n.window.prestashop.cart.products_count, 12);
n.relojes.forEach((f) => f());
igual('ya pintado no vuelve a pedir', n.pedidas.length, 1);

n = navegador('cvd_c=1', 'panda', respuesta);
n.oyentes.click({ target: { closest: () => ({}) } });
await n.contestar();
igual('si mientras tanto se añade algo, la respuesta vieja no se pinta', n.cajas['.shoppingcart-list'].outerHTML, '');

n = navegador('cvd_c=1', 'clasico', respuesta);
await n.contestar();
igual('tema sin Panda: se cambia el bloque del carrito', n.cajas['.blockcart'].outerHTML, '<div class="blockcart">nuevo</div>');
// Warehouse en móvil: el tema ya ha llevado el contenido a su caja, o todavía no.
for (const [llevado, enMovil, enEscritorio] of [[true, ['nuevo'], []], [false, [], ['nuevo']]]) {
    const porId = {
        '_mobile_blockcart-content': llevado ? caja({ v: 'viejo' }) : caja(),
        '_desktop_blockcart-content': caja({ v: 'nuevo' }),
        'mobile-cart-products-count': { textContent: '0' },
    };
    n = navegador('cvd_c=1', 'clasico', respuesta, porId);
    await n.contestar();
    const que = llevado ? 'ya llevado' : 'sin llevar';
    igual(`Warehouse ${que}: contador del móvil`, porId['mobile-cart-products-count'].textContent, '3');
    igual(`Warehouse ${que}: caja del móvil`, porId['_mobile_blockcart-content'].children.map((h) => h.v), enMovil);
    igual(`Warehouse ${que}: caja de escritorio`, porId['_desktop_blockcart-content'].children.map((h) => h.v), enEscritorio);
}

// «Atrás»: la página vuelve de la memoria del navegador tal como se dejó.
const volver = (nav) => nav.ventana.pageshow && nav.ventana.pageshow({ persisted: true });
n = navegador('', 'panda', respuesta);
volver(n);
igual('atrás y sin carrito: no se pide nada', n.pedidas.length, 0);
n.document.cookie = 'cvd_c=1';
n.ventana.pageshow && n.ventana.pageshow({ persisted: false });
igual('una carga normal no cuenta como volver atrás', n.pedidas.length, 0);
volver(n);
igual('atrás tras llenar el carrito en otra página: se pide', n.pedidas.length, 1);
await n.contestar();
igual('y se pinta', n.cajas['.ajax_cart_quantity'].textContent, 12);
n.document.cookie = '';
volver(n);
igual('atrás tras vaciar el carrito que ya se había pintado: se vuelve a pedir', n.pedidas.length, 2);
n = navegador('', 'panda', respuesta);
n.oyentes.click({ target: { closest: () => ({}) } });
volver(n);
igual('atrás en la página donde se añadió, ya vaciado el carrito: se pide', n.pedidas.length, 1);

// Un tema sin dónde pintar: aviso y una sola vuelta a la tienda.
for (const tema of ['panda', 'clasico']) {
    n = navegador('cvd_c=1', tema, respuesta);
    await n.contestar();
    n.terminar();
    igual(`con las cajas del tema ${tema} no hay aviso ni recarga`, [n.avisos.length, n.idas], [0, []]);
}
n = navegador('cvd_c=1', 'otro', respuesta);
await n.contestar();
igual('antes de que acabe de cargar no se decide nada', [n.avisos.length, n.idas.length], [0, 0]);
n.terminar();
n.terminar();
igual('sin cajas: un aviso', n.avisos.length, 1);
igual('y una sola ida, a la misma dirección con un parámetro que no se guarda',
    n.idas, ['https://tienda.test//ficha?cvd_sin=1#a']);
for (const [que, pagina] of [
    ['en la misma pestaña no se repite', { memoria: n.memoria }],
    ['ya con el parámetro no se repite', { search: '?a=1&cvd_sin=1' }],
    ['sin memoria de pestaña no se recarga', { sinMemoria: true }],
    ['a quien está escribiendo no se le recarga', { foco: { tagName: 'INPUT' } }],
]) {
    const m = navegador('cvd_c=1', 'otro', respuesta, {}, pagina);
    m.terminar();
    igual(que, [m.avisos.length, m.idas.length], [1, 0]);
}
n = navegador('cvd_c=1', 'otro', respuesta);
n.oyentes.click({ target: { closest: () => ({}) } });
n.terminar();
igual('si acaba de añadir algo, no se recarga', n.idas.length, 0);
n = navegador('', 'otro', respuesta);
n.terminar();
igual('sin carrito, ni aviso ni recarga', [n.avisos.length, n.idas.length], [0, 0]);

igual('el guion cabe dentro de la página', codigo.toLowerCase().includes('</script'), false);

if (mal > 0) {
    process.exit(1);
}
console.log('cvd-carrito.js: pide solo con su cookie y pinta el carrito de quien mira');
