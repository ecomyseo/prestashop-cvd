// Las reglas de precarga de cvd-especulacion.json, tal como cvd.sh las escribe en la configuración de nginx (con las
// barras dobladas) y nginx las devuelve, siguen siendo el mismo JSON; y sus exclusiones apartan los enlaces que cambian
// algo (añadir al carrito, borrar, salir, cambiar de moneda) sin apartar las páginas normales.
// Uso: node pruebas-especulacion.mjs reglas.json fichero-con-lo-que-va-en-nginx prerender|prefetch
import fs from 'node:fs';

const [plantilla, enNginx, modo = 'prerender'] = process.argv.slice(2);
// Con «prerender» van las dos reglas; con «prefetch», solo la de descargar. Y cada una con sus ganas.
const pedidas = modo === 'prefetch' ? {prefetch: 'eager'} : {prefetch: 'eager', prerender: 'moderate'};
const original = fs.readFileSync(plantilla, 'utf8').replace(/\n/g, '');
const escrito = fs.readFileSync(enNginx, 'utf8');
// Lo que hace nginx con una cadena entre comillas: «\\», «\'» y «\"» pierden la barra; «\t», «\r» y «\n» son control.
const servido = escrito.replace(/\\(["'\\tnr])/g, (_, c) => ({t: '\t', n: '\n', r: '\r'})[c] || c);
let mal = 0;
const fallo = (m) => { mal++; console.log(m); };
if (servido !== original) fallo('nginx no devuelve el JSON tal cual: ' + servido.slice(0, 160));
if (/['$]/.test(original)) fallo('el JSON lleva comillas simples o el signo del dólar, que nginx no deja pasar');
let reglas = null;
try {
  reglas = JSON.parse(servido);
} catch (e) {
  fallo('lo que sirve nginx no es JSON y Chrome descartaría todas las reglas: ' + e.message);
}
if (reglas && Object.keys(reglas).sort().join() !== Object.keys(pedidas).sort().join()) {
  fallo('con --precarga=' + modo + ' salen las reglas «' + Object.keys(reglas).join() + '»');
}
for (const [clase, ganas] of Object.entries(pedidas)) {
  const sale = reglas && reglas[clase] && reglas[clase][0].eagerness;
  if (reglas && sale !== ganas) fallo(clase + ' debe ir con eagerness ' + ganas + ' y lleva ' + sale);
}
let probadas = false;
for (const clase of Object.keys(pedidas)) {
  if (!reglas || !reglas[clase] || typeof URLPattern !== 'function') continue;
  probadas = true;
  const y = reglas[clase][0].where.and;
  const base = 'https://tienda.test/';
  const todas = new URLPattern(y[0].href_matches, base);
  const fuera = y.filter((c) => c.not && c.not.href_matches).map((c) => new URLPattern(c.not.href_matches, base));
  // Cada parámetro que cambia algo, solo y detrás de otro: si se cae uno de la lista, salta su caso.
  const cambian = ['add', 'delete', 'update', 'op', 'token', 'mylogout', 'logout', 'SubmitCurrency', 'action', 'ajax',
    'id_currency'];
  const casos = {};
  for (const n of cambian) {
    casos['https://tienda.test/carrito?' + n + '=1'] = true;
    casos['https://tienda.test/index.php?controller=cart&' + n + '='] = true;
  }
  Object.assign(casos, {
    'https://tienda.test/es/inicio/12-camiseta.html': false,
    'https://tienda.test/es/12-camisetas?page=2': false,
    'https://tienda.test/es/12-camisetas?q=Talla-M&order=product.price.asc': false,
    'https://tienda.test/es/buscar?s=address': false,
    'https://tienda.test/es/x?padd=1': false,
    'https://tienda.test/es/x?tokens=1': false,
  });
  for (const [url, apartada] of Object.entries(casos)) {
    const sale = fuera.some((p) => p.test(url));
    if (!todas.test(url)) fallo('no precarga ' + url);
    else if (sale !== apartada) fallo((apartada ? 'precarga ' : 'aparta ') + url);
  }
  if (todas.test('https://otra.test/x')) fallo('precarga enlaces de otra web');
  const selectores = y.filter((c) => c.not && c.not.selector_matches).map((c) => c.not.selector_matches);
  if (!selectores.includes('[rel~=nofollow]')) fallo('precarga los enlaces nofollow');
}
if (mal) process.exit(1);
console.log(probadas ? 'las reglas de precarga salen enteras y apartan lo que cambia algo'
  : 'las reglas de precarga salen enteras (sin URLPattern en este Node: exclusiones sin probar)');
