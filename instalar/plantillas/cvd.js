// Caché versionada por datos (cvd), instancia «@N@»: la versión de los datos de la tienda vive en la memoria
// compartida de Nginx (zona cvd_@N@). Generado por optimizar.sh el @FECHA@.
//
// El vigilante (cvd-vigilante-@N@.service) la pone cada vez que cambia algo que pinta páginas y, además, la repite una
// vez por segundo como latido. Sin latido reciente (vigilante parado, base de datos caída, vigilancia incompleta) la
// versión sale vacía y el borde ni sirve ni guarda copias: falla hacia lo seguro, nunca hacia lo rancio.
//
// Además de la versión general hay una por grupo de productos (el resto de dividir id_product entre @CUBOS@): una venta
// que solo cambia las unidades de un producto renueva las fichas de su grupo y deja guardado todo lo demás.

import crypto from 'crypto';
import fs from 'fs';

const LATIDO_MAX_MS = 3000;
// Respaldo (--respaldo=SEGUNDOS, 0 = apagado): tras un cambio de datos, y durante esos segundos como mucho, una página
// que aún no tiene copia de la versión nueva puede salir de la copia de la versión anterior en lugar de esperar a que
// PrestaShop la pinte otra vez. La ventana se cuenta desde el primer cambio de la racha.
const RESPALDO_MS = @RESPALDO@ * 1000;
const CUBOS = @CUBOS@;
// Invitados con carrito sobre la página compartida, con el guion que les repinta la cabecera.
const CARRITO = '@CARRITO@' === 'si';
// Direcciones que llevan el idioma delante: en las demás, una cookie de otro idioma obliga a ir directo.
const CON_IDIOMA = /^\/(@IDIOMAS@)(\/|$)/;
const FICHA = /\/([0-9]+)(-[0-9]+)?-[^\/]*\.html$/;
// Cookies con las que la tienda pinta distinto la misma dirección (lista o cuadrícula en algunos temas): quien trae
// una va directo a PrestaShop. Todo módulo o tema que pinte distinto según una cookie que cvd-marca.php no mire tiene
// que estar aquí: se añade al instalar con --cookie-directa=a,b. Lo que dependa de una cabecera de la petición no lo
// cubre esta lista: hay que quitarle a ese módulo esa diferencia o no usar la copia en esas direcciones.
const COOKIES_DIRECTAS = /(^|;)\s*(@COOKIES@)=/;

// Etiquetas de campaña (anuncios y boletines) que solo lee el navegador: con «compartidas» se quitan de la dirección que
// usa la copia y de la que llega a PrestaShop, así la copia no lleva las de nadie; el navegador las sigue viendo. Las
// que lee PHP (mailchimppro: mc_cid, mc_eid, utm_source=mailchimp; y las de una sola plataforma que el instalador ha visto
// leer a un módulo activo) dejan la visita entera como llegó, es decir, directa. Toda etiqueta que se añada aquí va también
// en CVD_CAMPANAS_GENERALES o CVD_CAMPANAS_DE_UNA (piezas/cvd.sh), que es donde se busca si alguien la lee.
// Pinterest pone dos: epik (el clic) y pp=0 o pp=1 (anuncio, o visita que viene de uno guardado).
const CAMPANAS = '@CAMPANAS@' !== 'directas';
const CAMPANA = /^(gclid|gbraid|wbraid|gclsrc|gad_source|gad_campaignid|dclid|fbclid|msclkid|ttclid|twclid|srsltid|epik|_gl|utm_[a-z_]+)(=|$)|^pp=[01]$/;
const CAMPANA_DE_PHP = /^(mc_cid=|mc_eid=|utm_source=mailchimp$@CAMPANAS_PHP@)/;
const ESCAPE = /%[0-9a-fA-F]{2}/g;
const mayusculas = (e) => e.toUpperCase();

function uri(r) {
    const u = r.variables.request_uri;
    const i = u.indexOf('?');
    if (i < 0) {
        return u;
    }
    const partes = u.slice(i + 1).split('&');
    const quedan = [];
    for (let j = 0; j < partes.length; j++) {
        if (CAMPANAS) {
            if (CAMPANA_DE_PHP.test(partes[j])) {
                return u;
            }
            if (CAMPANA.test(partes[j])) {
                continue;
            }
        }
        if (partes[j]) {
            quedan.push({texto: partes[j].replace(ESCAPE, mayusculas), nombre: partes[j].split('=')[0], sitio: j});
        }
    }
    // El mismo listado pedido con los parámetros en otro orden es una sola copia. Los repetidos conservan el suyo: PHP
    // se queda con el último.
    quedan.sort((a, b) => (a.nombre < b.nombre ? -1 : a.nombre > b.nombre ? 1 : a.sitio - b.sitio));
    const cola = quedan.map((p) => p.texto).join('&');
    // La ruta se deja como llega: ni se juntan barras ni se cambian mayúsculas.
    return u.slice(0, i).replace(ESCAPE, mayusculas) + (cola ? '?' + cola : '');
}

// Hojas, JavaScript, fuentes e imágenes: la ruta que se guarda y se pide al origen es la ya normalizada por Nginx (sin
// «./», barras dobles ni letras escritas como %xx) y, como mucho, un parámetro de versión: el número a secas que pone
// PrestaShop, o v, ver y version. Cualquier otro parámetro no cuenta: con él cualquiera llenaría la caché de copias.
const VERSION_DE_FICHERO = /^((v|ver|version)=[A-Za-z0-9._-]{1,32}|v?[0-9][0-9.]{0,20})$/;

function fichero(r) {
    const u = r.variables.request_uri;
    // Un nombre que no es UTF-8 (ficheros antiguos con tildes en Latin-1) no se puede volver a escribir: va tal como llega.
    if (r.uri.indexOf('�') >= 0) {
        return u;
    }
    const ruta = r.uri.split('/').map(encodeURIComponent).join('/');
    const i = u.indexOf('?');
    if (i < 0) {
        return ruta;
    }
    const version = u.slice(i + 1).split('&').find((p) => VERSION_DE_FICHERO.test(p));
    return version ? ruta + '?' + version : ruta;
}

// 18/12/2026: la huella que dio el vigilante a los ficheros de módulos y temas. Va en la clave de lo que se guarda de
// esas carpetas: al actualizar un módulo o el tema, las copias (br, gzip o sin comprimir) dejan de valer al momento. Lo
// de assets/cache lleva su huella en el nombre, y el resto (fotos, /img) no depende de ella.
function huella(r) {
    if (!/^\/(themes|modules|js)\//.test(r.uri) || r.uri.indexOf('/assets/cache/') >= 0) {
        return '';
    }
    const f = zona().get('f');
    return f ? '|' + f : '';
}

// La misma huella a secas, para que el optimizador la ponga en las direcciones que van dentro de la página.
function sello() {
    return zona().get('f') || '';
}

// La cadena de parámetros de «uri», para decidir si la página se puede guardar.
function parametros(r) {
    const u = uri(r);
    const i = u.indexOf('?');
    return i < 0 ? '' : u.slice(i + 1);
}

function zona() {
    return ngx.shared['cvd_@N@'];
}

// Cambia cada vez que la memoria compartida nace de cero (reinicio de Nginx): las versiones de grupo se habrían
// perdido, así que ninguna copia guardada antes puede volver a servirse.
function nacimiento(d) {
    let i = d.get('i');
    if (!i) {
        d.add('i', Date.now().toString(36) + Math.floor(Math.random() * 1e6).toString(36));
        i = d.get('i');
    }
    return i;
}

function version(r) {
    const d = zona();
    const v = d.get('v');
    const t = Number(d.get('t') || 0);
    if (!v || Date.now() - t > LATIDO_MAX_MS) {
        return '';
    }
    return v + '.' + nacimiento(d);
}

function cubo(r) {
    const d = zona();
    const m = FICHA.exec(r.uri);
    const grupo = m ? d.get('c' + (Number(m[1]) % CUBOS)) || '' : '';
    const idiomas = d.get('l') || '';
    if (!idiomas) {
        return grupo;
    }
    const prefijo = CON_IDIOMA.exec(r.uri);
    if (!prefijo) {
        return grupo + ';l=' + idiomas;
    }
    const iso = prefijo[1] + ':';
    const sello = idiomas.split(',').find((marca) => marca.startsWith(iso));
    return sello ? grupo + ';l=' + sello : grupo;
}

// 0: este visitante puede usar la copia compartida. 1: va directo a PrestaShop. 2: puede usarla y, además, el país de su
// navegador ya no cuenta, porque PrestaShop solo lo mira en la primera visita.
// Sin cookie de PrestaShop, 0. Con ella, solo si la tienda lo ha marcado como anónimo (cookie cvd_p, que pone
// marca.php): la marca lleva la huella de la cookie de PrestaShop de ese momento, así que en cuanto la cookie cambia
// (entrar, llenar el carrito) una marca antigua deja de valer.
function personal(r) {
    const cookies = r.headersIn['Cookie'] || '';
    if (COOKIES_DIRECTAS.test(cookies)) {
        return '1';
    }
    if (cookies.indexOf('PrestaShop-') < 0) {
        return '0';
    }
    let marca = '';
    const tienda = [];
    const trozos = cookies.split(';');
    for (let i = 0; i < trozos.length; i++) {
        const t = trozos[i].trim();
        const igual = t.indexOf('=');
        if (igual < 1) {
            continue;
        }
        const nombre = t.slice(0, igual);
        if (nombre === 'cvd_p') {
            marca = t.slice(igual + 1);
        } else if (nombre.indexOf('PrestaShop-') === 0) {
            tienda.push(t.slice(igual + 1));
        }
    }
    // «c» al final: invitado con carrito; solo se comparte si la instalación lo pidió (--carrito-compartido=si).
    if (!/^[0-9a-f]{16}[do]p?c?$/.test(marca) || (marca.endsWith('c') && !CARRITO)) {
        return '1';
    }
    // «o»: la cookie guarda un idioma que no es el de la tienda.
    if (marca[16] === 'o' && !CON_IDIOMA.test(r.uri)) {
        return '1';
    }
    for (let i = 0; i < tienda.length; i++) {
        if (crypto.createHash('md5').update(tienda[i]).digest('hex').slice(0, 16) === marca.slice(0, 16)) {
            return marca[17] === 'p' ? '2' : '0';
        }
    }
    return '1';
}

// Las diez últimas invalidaciones, para /resumen.
function anotar(d, que) {
    const lista = JSON.parse(d.get('h') || '[]');
    lista.unshift([Date.now(), que]);
    d.set('h', JSON.stringify(lista.slice(0, 10)));
}

function poner(r) {
    const v = r.args.v || '';
    if (!/^[0-9a-z.]{1,40}$/.test(v)) {
        r.return(400, 'version no valida\n');
        return;
    }
    const d = zona();
    const antes = d.get('v');
    if (antes !== v) {
        const m = r.args.m || '';
        const motivos = m.split(',');
        // Una invalidación comercial o de horario también descarta el respaldo abierto por un cambio anterior.
        if (motivos.includes('comercial') || motivos.includes('hora') || motivos.includes('inicio')
            || motivos.includes('tablas') || motivos.includes('centinela')) {
            d.delete('r');
            d.delete('rt');
        } else if (RESPALDO_MS && antes && (!d.get('r') || Date.now() - Number(d.get('rt') || 0) > RESPALDO_MS)) {
            // Una racha de cambios ordinarios conserva la copia anterior a la racha durante la misma ventana.
            d.set('r', antes);
            d.set('rt', String(Date.now()));
        }
        anotar(d, /^[a-z0-9_,]{1,60}$/.test(m) ? 'general (' + m + ')' : 'general');
    }
    d.set('v', v);
    d.set('t', String(Date.now()));
    // La huella de los ficheros de módulos y temas; sin ella (el vigilante aún los recorre) se queda la anterior.
    const f = r.args.f || '';
    if (/^[0-9a-f]{8,32}$/.test(f)) {
        d.set('f', f);
    }
    if (r.args.l === '' || /^[a-z]{2,3}(?:-[a-z]{2,5})?:[0-9]{1,20}(?:,[a-z]{2,3}(?:-[a-z]{2,5})?:[0-9]{1,20}){0,127}$/.test(r.args.l || '')) {
        const idiomas = r.args.l;
        if (d.get('l') !== idiomas) {
            d.set('l', idiomas);
            anotar(d, 'traducciones');
        }
    }
    d.delete('p');
    r.return(204);
}

// La versión anterior que aún puede respaldar, con el mismo formato que «version»; vacía fuera de la ventana, sin latido
// o con el respaldo apagado.
function respaldo(r) {
    if (!RESPALDO_MS) {
        return '';
    }
    const d = zona();
    const antes = d.get('r');
    const ahora = Date.now();
    if (!antes || ahora - Number(d.get('rt') || 0) > RESPALDO_MS) {
        return '';
    }
    if (!d.get('v') || ahora - Number(d.get('t') || 0) > LATIDO_MAX_MS) {
        return '';
    }
    return antes + '.' + nacimiento(d);
}

// /c?v=grupo:version,grupo:version
// Un cambio de grupo (el stock o el precio de unas fichas) no abre respaldo, a propósito: solo deja sin copia a esas
// fichas, y servirles la anterior sería enseñar el stock o el precio viejos. La copia de respaldo lleva en la clave el
// grupo de ahora, así que durante un cambio general tampoco la recibe la ficha que acaba de cambiar.
// TODO: respaldar también esas fichas pediría guardar la versión anterior de cada grupo y aceptar ese dato viejo.
function grupos(r) {
    const lista = (r.args.v || '').split(',');
    for (let i = 0; i < lista.length; i++) {
        if (!/^[0-9]{1,5}:[0-9a-z.]{1,40}$/.test(lista[i])) {
            r.return(400, 'grupo no valido\n');
            return;
        }
    }
    const ids = [];
    for (let i = 0; i < lista.length; i++) {
        const p = lista[i].split(':');
        zona().set('c' + p[0], p[1]);
        ids.push(p[0]);
    }
    anotar(zona(), 'grupos de fichas ' + ids.slice(0, 8).join(',') + (ids.length > 8 ? ' y más' : ''));
    r.return(204);
}

// /apagar quita la versión. Con la condición de apagado cumplida (mantenimiento, geolocalización que no se puede
// atender…) el vigilante manda además /apagar?pausa=<su arranque> cada segundo: así /estado distingue «apagada a
// propósito, con el vigilante en marcha» de un vigilante que no llega.
function apagar(r) {
    const d = zona();
    d.delete('v');
    d.delete('r');
    d.delete('rt');
    const p = r.args.pausa || '';
    if (/^[0-9a-z]{1,20}$/.test(p)) {
        d.set('p', p);
        d.set('pt', String(Date.now()));
    }
    r.return(204);
}

function pausa(d) {
    return Date.now() - Number(d.get('pt') || 0) <= LATIDO_MAX_MS ? d.get('p') || '' : '';
}

function estado(r) {
    const d = zona();
    const t = Number(d.get('t') || 0);
    r.headersOut['Content-Type'] = 'application/json';
    r.return(200, JSON.stringify({
        version: version(r),
        respaldo: respaldo(r),
        traducciones: d.get('l') || '',
        guardada: d.get('v') || '',
        latido_ms: t ? Date.now() - t : -1,
        pausa: pausa(d),
    }) + '\n');
}

// /aviso?d=… lo manda el vigilante en cada revisión mientras la vigilancia está incompleta. Solo guarda el texto para
// /resumen: apagar la caché es cosa de /apagar.
// /aviso?g=N: la marca ha visto a un visitante sin cuenta en el grupo de precios N.
function aviso(r) {
    const d = zona();
    if (r.args.g !== undefined) {
        d.set('g', String(parseInt(r.args.g, 10) || 0));
        d.set('gt', String(Date.now()));
        r.return(204);
        return;
    }
    d.set('a', String(r.args.d || '').slice(0, 1500));
    d.set('at', String(Date.now()));
    r.return(204);
}

// Para una persona con curl: si la caché está activa y por qué no, las tablas sin disparadores, las últimas
// invalidaciones y la ventana de respaldo. El vigilante revisa cada 10 s: un aviso más viejo ya no cuenta.
function resumen(r) {
    const d = zona();
    const ahora = Date.now();
    const activa = version(r) !== '';
    const incompleta = !activa && ahora - Number(d.get('at') || 0) <= 25000;
    let motivo = '';
    if (!activa) {
        motivo = pausa(d) ? 'condición de apagado de la tienda (mantenimiento, países o redes)'
            : incompleta ? 'vigilancia incompleta'
                : 'el vigilante no da versión: parado, fallando o recién arrancado (journalctl -u cvd-vigilante-@N@)';
    }
    const enRespaldo = respaldo(r) !== '';
    r.headersOut['Content-Type'] = 'application/json; charset=utf-8';
    r.return(200, JSON.stringify({
        cache: activa ? 'activa' : 'apagada',
        motivo: motivo,
        faltan: incompleta ? (d.get('a') || '').split('; ') : [],
        grupo_ajeno: ahora - Number(d.get('gt') || 0) <= 25000 ? Number(d.get('g') || 0) : 0,
        respaldo_quedan_s: enRespaldo ? Math.ceil((RESPALDO_MS - (ahora - Number(d.get('rt') || 0))) / 1000) : 0,
        invalidaciones: JSON.parse(d.get('h') || '[]').map(function (e) {
            return {hace_s: Math.round((ahora - e[0]) / 1000), que: e[1]};
        }),
    }, null, 1) + '\n');
}

// Para el calentador: «grupo:versión» de cada grupo que ya tiene versión propia, una por línea. Así sabe qué fichas
// acaba de renovar una venta sin preguntar a la base de datos.
function cubos(r) {
    const d = zona();
    const claves = d.keys(CUBOS + 20);
    const lineas = [];
    for (let i = 0; i < claves.length; i++) {
        if (claves[i][0] !== 'c') {
            continue;
        }
        const v = d.get(claves[i]);
        if (v) {
            lineas.push(claves[i].slice(1) + ':' + v);
        }
    }
    r.headersOut['Content-Type'] = 'text/plain';
    r.return(200, lineas.join('\n') + (lineas.length ? '\n' : ''));
}

// Lo que el compresor pone en lugar de «</head>» en las páginas que van a la caché: el guion del carrito. Si no se
// puede leer, la página sale como llegó.
function guion(r) {
    try {
        return '<script data-cvd="carrito">' + fs.readFileSync('@CARRITO_JS@', 'utf8') + '</script></head>';
    } catch (e) {
        r.error('cvd: no se puede leer el guion del carrito: ' + e.message);
        return '</head>';
    }
}

export default {huella, sello, uri, parametros, fichero, version, respaldo, cubo, personal, poner, grupos, apagar, aviso, estado, resumen, cubos, guion};
