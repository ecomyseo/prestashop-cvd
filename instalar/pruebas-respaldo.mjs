// Pruebas del respaldo de cvd.js (la versión anterior que puede servir durante unos segundos tras un cambio de datos), con
// Node y una memoria compartida de pega. node pruebas-respaldo.mjs MODULO_CON_RESPALDO_120 MODULO_CON_RESPALDO_0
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
let ahora = 5000000;
Date.now = () => ahora;
const seg = (n) => {
    ahora += n * 1000;
};

const con = (await import(pathToFileURL(process.argv[2]).href)).default;
const sin = (await import(pathToFileURL(process.argv[3]).href)).default;
let mal = 0;

function igual(que, sale, esperado) {
    if (sale !== esperado) {
        console.log(`${que}: sale «${sale}» y tocaba «${esperado}»`);
        mal++;
    }
}

function peticion(args) {
    return {args, headersIn: {}, headersOut: {}, codigo: 0, cuerpo: '', return(c, t) { this.codigo = c; this.cuerpo = t || ''; }};
}
const pedir = (m, f, args) => { const r = peticion(args || {}); m[f](r); return r; };
const poner = (m, v, motivo = '') => pedir(m, 'poner', {v, m: motivo}).codigo;
const resp = (m) => m.respaldo(peticion({}));
const ver = (m) => m.version(peticion({}));
const nac = (m) => ver(m).split('.').slice(-1)[0];
const estado = (m) => JSON.parse(pedir(m, 'estado').cuerpo);

// --- Con respaldo de 120 s.
datos.clear();
igual('ponemos la primera', poner(con, 'a1'), 204);
igual('la primera no tiene anterior', resp(con), '');
seg(1);
poner(con, 'a1');
igual('el latido no apunta nada', resp(con), '');
seg(1);
poner(con, 'b2');
const n = nac(con);
igual('el primer cambio apunta la anterior', resp(con), `a1.${n}`);
igual('la versión nueva es la nueva', ver(con), `b2.${n}`);
igual('el estado lo cuenta', estado(con).respaldo, `a1.${n}`);
igual('y el resumen, lo que le queda', JSON.parse(pedir(con, 'resumen').cuerpo).respaldo_quedan_s, 120);
seg(10);
poner(con, 'c3');
igual('otro cambio de la racha no la sustituye', resp(con), `a1.${n}`);
igual('y la versión es la última', ver(con), `c3.${n}`);
seg(100);
poner(con, 'c3');
igual('a los 110 s sigue valiendo', resp(con), `a1.${n}`);
seg(15);
poner(con, 'c3');
igual('a los 125 s de la racha ya no', resp(con), '');
seg(1);
poner(con, 'd4');
igual('un cambio nuevo, fuera de la ventana, apunta la última', resp(con), `c3.${n}`);
seg(5);
igual('sin latido no hay respaldo', resp(con), '');
poner(con, 'd4');
igual('con el latido otra vez, sí', resp(con), `c3.${n}`);
pedir(con, 'apagar');
igual('apagar quita el respaldo', resp(con), '');
seg(1);
poner(con, 'e5');
igual('tras apagar, la primera versión no apunta nada', resp(con), '');
igual('y su estado tampoco', estado(con).respaldo, '');
// El mismo valor repetido por el vigilante (eco, latido) no es un cambio.
seg(1);
poner(con, 'e5');
poner(con, 'e5');
igual('repetir la versión no apunta nada', resp(con), '');
// La versión del respaldo con el formato de la clave del borde: valor.nacimiento.
seg(1);
poner(con, 'f6');
igual('el formato es el de la clave de la caché', /^e5\.[0-9a-z]+$/.test(resp(con)), true);

// Un cambio solo de un grupo de fichas no abre respaldo ni mueve la ventana del general.
datos.clear();
poner(con, 'a1');
seg(1);
poner(con, 'a1');
igual('cambiar un grupo', pedir(con, 'grupos', {v: '3:z9'}).codigo, 204);
igual('un cambio de grupo no abre respaldo', resp(con), '');
seg(1);
poner(con, 'b2');
const antesDelGrupo = resp(con);
pedir(con, 'grupos', {v: '3:y8'});
igual('ni toca el respaldo del cambio general', resp(con), antesDelGrupo);

for (const motivo of ['datos,comercial', 'hora', 'inicio', 'datos,tablas']) {
    datos.clear();
    poner(con, 'uno', 'inicio');
    poner(con, 'dos', 'datos');
    igual('un cambio ordinario abre la ventana', resp(con).startsWith('uno.'), true);
    poner(con, 'tres', motivo);
    igual(motivo + ' cierra el respaldo anterior', resp(con), '');
    poner(con, 'tres', motivo);
    igual(motivo + ' no abre respaldo al confirmar el latido', resp(con), '');
    poner(con, 'cuatro', 'datos');
    igual('solo se puede respaldar con una versión posterior al cambio crítico', resp(con).startsWith('tres.'), true);
}

// --- Con respaldo apagado (0).
datos.clear();
poner(sin, 'a1');
seg(1);
poner(sin, 'b2');
igual('apagado: nunca hay respaldo', resp(sin), '');
igual('apagado: el estado no lo ve', estado(sin).respaldo, '');
igual('apagado: la versión sigue siendo la nueva', ver(sin).startsWith('b2.'), true);

if (mal > 0) {
    process.exit(1);
}
console.log('cvd.js: respaldo, todo bien');
