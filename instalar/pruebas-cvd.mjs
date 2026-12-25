// Pruebas del módulo njs (plantillas/cvd.js ya rellenado) con Node y una memoria compartida de pega: la versión caduca
// sin latido, apagar la quita y la pausa solo dura mientras se repite. node pruebas-cvd.mjs RUTA_DEL_MODULO
import { createHash } from 'crypto';
import { pathToFileURL } from 'url';

const datos = new Map();
globalThis.ngx = {
    shared: {
        cvd_prueba: {
            get: (k) => datos.get(k),
            set: (k, v) => datos.set(k, v),
            add: (k, v) => (datos.has(k) ? false : (datos.set(k, v), true)),
            delete: (k) => datos.delete(k),
            keys: () => [...datos.keys()],
        },
    },
};
let ahora = 1000000;
Date.now = () => ahora;

const cvd = (await import(pathToFileURL(process.argv[2]).href)).default;
let mal = 0;

function igual(que, sale, esperado) {
    if (sale !== esperado) {
        console.log(`${que}: sale «${sale}» y tocaba «${esperado}»`);
        mal++;
    }
}

// /resumen: por qué está apagada, qué falta y las últimas invalidaciones.
{
    const pide = (f, args) => {
        const r = {args: args || {}, headersOut: {}, return(c, t) { this.codigo = c; this.cuerpo = t || ''; }};
        cvd[f](r);
        return r;
    };
    const mira = () => JSON.parse(pide('resumen').cuerpo);
    igual('sin aviso de grupos', mira().grupo_ajeno, 0);
    igual('el aviso de grupo se acepta', pide('aviso', {g: '4'}).codigo, 204);
    igual('grupo ajeno en el resumen', mira().grupo_ajeno, 4);
    ahora += 30000;
    igual('un aviso de grupo viejo no cuenta', mira().grupo_ajeno, 0);
    igual('resumen sin vigilante', mira().cache + '/' + /no da versión/.test(mira().motivo), 'apagada/true');
    igual('el aviso se acepta', pide('aviso', {d: 'ps_x(0, parece de contenido); ps_log(0, registro)'}).codigo, 204);
    igual('resumen incompleta', mira().motivo, 'vigilancia incompleta');
    igual('con las tablas', mira().faltan.join('|'), 'ps_x(0, parece de contenido)|ps_log(0, registro)');
    ahora += 30000;
    igual('un aviso viejo no cuenta', mira().faltan.length, 0);
    pide('apagar', {pausa: 'abc'});
    igual('resumen en pausa', /condición de apagado/.test(mira().motivo), true);
    pide('poner', {v: 'a1', m: 'inicio'});
    pide('poner', {v: 'a1', m: 'inicio'});
    ahora += 1000;
    pide('poner', {v: 'a2', m: 'datos,hora'});
    pide('grupos', {v: '3:z1,7:z1'});
    pide('poner', {v: 'a3', m: '<x>'});
    const s = mira();
    igual('resumen activa', s.cache + '/' + s.motivo + '/' + s.faltan.length, 'activa//0');
    igual('invalidaciones, la última primero y sin repetir el latido', s.invalidaciones.map((x) => x.que).join('|'),
        'general|grupos de fichas 3,7|general (datos,hora)|general (inicio)');
    for (let i = 0; i < 20; i++) {
        pide('poner', {v: 'b' + i});
    }
    igual('se guardan diez', mira().invalidaciones.length, 10);
    datos.clear();
}

// 18/12/2026: la huella de los ficheros de módulos y temas, en sus claves y para el optimizador.
{
    const pone = (args) => cvd.poner({args, return() {}});
    const h = (uri) => cvd.huella({uri});
    pone({v: 'a1'});
    igual('sin huella, la clave como estaba', h('/modules/m/a.js') + cvd.sello({}), '');
    pone({v: 'a2', f: '0123456789abcdef'});
    for (const uri of ['/modules/m/a.js', '/themes/x/a.css', '/js/a.js']) {
        igual('huella en ' + uri, h(uri), '|0123456789abcdef');
    }
    igual('no en assets/cache, que lleva la suya en el nombre', h('/themes/x/assets/cache/a.css'), '');
    igual('ni en las fotos', h('/img/p/1.jpg'), '');
    pone({v: 'a3'});
    pone({v: 'a4', f: 'NO|vale'});
    igual('sin huella o con una mala se queda la anterior', cvd.sello({}), '0123456789abcdef');
    pone({v: 'a5', f: 'fedcba9876543210'});
    igual('otra huella, otra clave', h('/js/a.js'), '|fedcba9876543210');
    datos.clear();
}

// Etiquetas de campaña: fuera de la dirección de la copia, salvo las que lee PHP. Con «etiquetas», el módulo viene pintado
// como en una tienda con un módulo activo que lee epik y otro que lee ttclid.
const deUna = process.argv.includes('etiquetas');
for (const [llega, sale] of [
    ['/19-jamones', '/19-jamones'],
    ['/19-jamones?gclid=abc&utm_source=google', '/19-jamones'],
    ['/19-jamones?page=2&fbclid=x&order=y', '/19-jamones?order=y&page=2'],
    ['/19-jamones?page=2&order=y&', '/19-jamones?order=y&page=2'],
    ['/19-jamones?', '/19-jamones'],
    ['/19-jamones?&', '/19-jamones'],
    ['/3-a?q=Categor%c3%adas-Men', '/3-a?q=Categor%C3%ADas-Men'],
    ['/3-Ropa//x%c3%a1?page=2', '/3-Ropa//x%C3%A1?page=2'],
    ['/x?s=b&page=2&s=a', '/x?page=2&s=b&s=a'],
    ['/?gad_source=1&gbraid=a&wbraid=b', '/'],
    ['/x?id_currency=2&gclid=a', '/x?id_currency=2'],
    ['/x?utm_source=mailchimp&utm_medium=e', '/x?utm_source=mailchimp&utm_medium=e'],
    ['/x?utm_medium=e&mc_cid=1', '/x?utm_medium=e&mc_cid=1'],
    ['/x?xgclid=1', '/x?xgclid=1'],
    // 22/12/2026: los anuncios de Pinterest. «pp» solo con sus dos valores: con otro podría ser un parámetro de la tienda.
    ['/10-muebles?pp=0&epik=dj0yJnU9&utm_source=pinterest', deUna ? '/10-muebles?pp=0&epik=dj0yJnU9&utm_source=pinterest' : '/10-muebles'],
    ['/10-muebles?epik=dj0yJnU9&pp=1&page=2', deUna ? '/10-muebles?epik=dj0yJnU9&pp=1&page=2' : '/10-muebles?page=2'],
    ['/x?utm_source=tiktok&ttclid=E.C.P', deUna ? '/x?utm_source=tiktok&ttclid=E.C.P' : '/x'],
    ['/x?utm_source=tiktok', '/x'],
    ['/x?xttclid=1', '/x?xttclid=1'],
    ['/x?pp=2', '/x?pp=2'],
    ['/x?pp=10', '/x?pp=10'],
    ['/x?pp', '/x?pp'],
    ['/x?app=1&xepik=1', '/x?app=1&xepik=1'],
]) {
    igual('campaña ' + llega, cvd.uri({ variables: { request_uri: llega } }), sale);
}

// Ficheros: una sola dirección por fichero y versión. «uri» es la ruta ya normalizada por Nginx.
for (const [llega, ruta, sale] of [
    ['/themes/x/theme.css', '/themes/x/theme.css', '/themes/x/theme.css'],
    ['/themes/x/theme.css?a=17', '/themes/x/theme.css', '/themes/x/theme.css'],
    ['//themes/./x/%74heme.css', '/themes/x/theme.css', '/themes/x/theme.css'],
    ['/img/favicon.ico?1324977642', '/img/favicon.ico', '/img/favicon.ico?1324977642'],
    ['/modules/m/a.js?v=1.2&x=9', '/modules/m/a.js', '/modules/m/a.js?v=1.2'],
    ['/modules/m/a.js?x=9&ver=2', '/modules/m/a.js', '/modules/m/a.js?ver=2'],
    ['/modules/m/a.js?version=3-b', '/modules/m/a.js', '/modules/m/a.js?version=3-b'],
    ['/modules/m/a.js?v=' + 'a'.repeat(40), '/modules/m/a.js', '/modules/m/a.js'],
    ['/img/cms/dos%20palabras%2By.png', '/img/cms/dos palabras+y.png', '/img/cms/dos%20palabras%2By.png'],
    ['/img/cms/a%3Fb.png', '/img/cms/a?b.png', '/img/cms/a%3Fb.png'],
    ['/img/cms/promoci%F3n.png', '/img/cms/promoci\uFFFDn.png', '/img/cms/promoci%F3n.png'],
]) {
    igual('fichero ' + llega, cvd.fichero({ uri: ruta, variables: { request_uri: llega } }), sale);
}

function peticion(args) {
    return {
        args,
        headersIn: {},
        headersOut: {},
        codigo: 0,
        cuerpo: '',
        return(codigo, cuerpo) {
            this.codigo = codigo;
            this.cuerpo = cuerpo || '';
        },
    };
}

function pedir(funcion, args) {
    const r = peticion(args);
    cvd[funcion](r);
    return r;
}

const version = () => cvd.version(peticion({}));
const estado = () => JSON.parse(pedir('estado', {}).cuerpo);

{
    pedir('poner', {v: 'catalogo.1', m: 'inicio', l: ''});
    const global = version();
    const clave = (uri) => cvd.cubo({uri});
    const anterior = [clave('/es/fichas/1-lampara.html'), clave('/en/categories'), clave('/busqueda')];
    pedir('poner', {v: 'catalogo.1', l: 'en:1'});
    igual('una edición en inglés conserva la versión general', version(), global);
    igual('la edición en inglés conserva el español', clave('/es/fichas/1-lampara.html'), anterior[0]);
    igual('la edición cambia la clave del idioma editado', clave('/en/categories') === anterior[1], false);
    igual('una URL sin idioma usa los contadores de todos', clave('/busqueda') === anterior[2], false);
    pedir('poner', {v: 'catalogo.1', l: 'NO|valido'});
    igual('ignora un sello no válido', estado().traducciones, 'en:1');
    datos.clear();
}

igual('sin latido no hay versión', version(), '');
igual('poner contesta', pedir('poner', { v: 'abc.1' }).codigo, 204);
const puesta = version();
igual('la versión lleva la puesta', puesta.startsWith('abc.1.') && puesta.length > 6, true);
igual('estado la dice', estado().version, puesta);
igual('estado sin pausa', estado().pausa, '');
igual('versión no válida', pedir('poner', { v: 'A b!' }).codigo, 400);
igual('la no válida no entra', version(), puesta);

ahora += 3000;
igual('a los 3 s sigue', version(), puesta);
ahora += 1;
igual('sin latido en 3 s, caduca', version(), '');
igual('y estado la da vacía', estado().version, '');
igual('aunque la guarda', estado().guardada, 'abc.1');

pedir('poner', { v: 'abc.2' });
igual('apagar contesta', pedir('apagar', {}).codigo, 204);
igual('apagar quita la versión', version(), '');
igual('apagar sin pausa no la inventa', estado().pausa, '');
pedir('apagar', { pausa: 'k1' });
igual('la pausa se dice', estado().pausa, 'k1');
pedir('apagar', { pausa: 'NO vale' });
igual('una pausa no válida no cambia la dicha', estado().pausa, 'k1');
ahora += 3001;
igual('la pausa que no se repite se olvida', estado().pausa, '');
pedir('apagar', { pausa: 'k2' });
pedir('poner', { v: 'abc.3' });
igual('poner una versión acaba la pausa', estado().pausa, '');
igual('y vuelve a haber versión', version().startsWith('abc.3.'), true);

// Quién usa la copia compartida. El módulo viene pintado con las cookies directas st_list_grid y vista; con
// «ninguna» como segundo argumento, sin ellas.
const quien = (cookie) => cvd.personal({ headersIn: cookie ? { Cookie: cookie } : {}, uri: '/x.html' });
const toca = process.argv.includes('ninguna') ? '0' : '1';
// Con «carrito» el módulo viene pintado con --carrito-compartido=si.
const compartido = process.argv.includes('carrito');
const valor = 'abc';
const marca = createHash('md5').update(valor).digest('hex').slice(0, 16) + 'd';
const anonimo = `PrestaShop-0a=${valor}; cvd_p=${marca}`;
igual('sin cookies, copia compartida', quien(''), '0');
igual('anónimo marcado, copia compartida', quien(anonimo), '0');
igual('con cookie de PrestaShop sin marca, directo', quien('PrestaShop-0a=otra'), '1');
igual('la cookie de lista, sola', quien('st_list_grid=list'), toca);
igual('la cookie de lista tras otras', quien(`${anonimo}; st_list_grid=grid`), toca);
igual('la segunda cookie dicha', quien('a=1;vista=2'), toca);
igual('un nombre que solo la contiene no cuenta', quien('xst_list_grid=1'), '0');
igual('ni dentro de un valor', quien('a=st_list_grid=1'), '0');
igual('invitado con carrito', quien(`${anonimo}c`), compartido ? '0' : '1');
igual('invitado con carrito en otro idioma, en la dirección sin idioma', quien(`${anonimo.slice(0, -1)}oc`), '1');
igual('la marca con carrito de otra cookie no vale', quien(`PrestaShop-0a=otra; cvd_p=${marca}c`), '1');
// «p»: PrestaShop ya no mira el país del navegador de ese visitante.
igual('con el país decidido', quien(`${anonimo}p`), '2');
igual('con el país decidido y carrito', quien(`${anonimo}pc`), compartido ? '2' : '1');
igual('con el país decidido, en otro idioma y en la dirección sin idioma', quien(`${anonimo.slice(0, -1)}op`), '1');
igual('con el país decidido, en otro idioma y con él en la dirección',
    cvd.personal({ headersIn: { Cookie: `${anonimo.slice(0, -1)}op` }, uri: '/es/x.html' }), '2');
igual('la marca de otra cookie no decide el país', quien(`PrestaShop-0a=otra; cvd_p=${marca}p`), '1');
igual('una marca mal escrita', quien(`${anonimo}cp`), '1');
// Hay módulos que guardan lo suyo en otra cookie de PrestaShop: vale la que casa con la marca, llegue donde llegue.
igual('con la cookie de un módulo delante', quien(`PrestaShop-0b=otra; ${anonimo}p`), '2');
igual('y con ella detrás', quien(`${anonimo}p; PrestaShop-0b=otra`), '2');

if (compartido) {
    const avisos = [];
    const pagina = cvd.guion({ error: (t) => avisos.push(t) });
    igual('el guion del carrito va dentro de la página', pagina.startsWith('<script data-cvd="carrito">'), true);
    igual('y delante del cierre de la cabecera', pagina.endsWith('</script></head>'), true);
    igual('sin cortar su propia etiqueta', pagina.split('</script>').length, 2);
    igual('y sin avisos', avisos.length, 0);
}

if (mal > 0) {
    process.exit(1);
}
console.log('cvd.js: latido, apagado y pausa, todo bien');
