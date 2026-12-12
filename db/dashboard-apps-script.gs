/**
 * EASY LUNCH — Modificaciones de pedidos · DASHBOARD PARA CLIENTES
 * Archivo aparte (no cambia nada de Código.gs). Usa las funciones que ya están en el proyecto:
 * datos_, armarPlanilla_, modsActivas_, empresasPrueba_, norm_, hoyKey_, sumarDias_, keyToDate_, creadoKey_,
 * asegurarHojas_, colBuscar_, y las de Facturación (dbFacturacion_, tiposPostre_, tipoPlato_, grupoFact_,
 * clienteFact_, precioFact_, habilitadoFact_, PRODUCTOS_FACT), y SB_REST / SB_ANON.
 *
 * Qué hace: publica en Supabase (función dash_publicar) los consumos de cada empresa YA con todas las
 * modificaciones aplicadas — la misma cuenta que la planilla y la Facturación — más los cambios cargados.
 * El dashboard de clientes (easylunch-panel.vercel.app/clientes.html) lee de ahí.
 *
 * Instalación (una vez):
 *  1. Correr dashboard_clientes.sql en Supabase. Al final muestra la clave → Configuración del proyecto →
 *     Propiedades del script → agregar DASH_CLAVE con ese valor.
 *  2. Pegar este archivo como Dashboard.gs.
 *  3. En Código.gs, al final de syncRecorridosAutomatico(), agregar UNA línea (igual que la de Producción):
 *       try { if (typeof dashboardDesdeRecorridos_ === 'function') dashboardDesdeRecorridos_(); } catch (e) { console.log('Dashboard: ' + e.message); }
 *  4. Ejecutar probarDashboard (publica de hace 10 días a 14 días adelante y muestra el resultado).
 *  5. Ejecutar cargarHistoricoDashboard para subir la historia (desde DASH_INICIO, por defecto 01/01/2025).
 *     Si tarda mucho, se corta solo y avisa: se vuelve a ejecutar y sigue desde donde quedó.
 *
 * Después se actualiza solo: cada ~30 min (de hoy-10 a hoy+14) y una vez por día los 40 días anteriores
 * (por si se cargó algún cambio tarde).
 */

const DASH_TRAMO = 31;            // días por envío (armarPlanilla_ trabaja con hasta 62)
const DASH_ATRAS = 10;            // ventana que se actualiza seguido: de hoy-10…
const DASH_ADELANTE = 14;         // …a hoy+14 (pedidos programados)
const DASH_ATRAS_DIARIO = 40;     // una vez por día: de hoy-40 a hoy-11
const DASH_CADA_MIN = 28;         // minutos mínimos entre actualizaciones automáticas
const DASH_INICIO_DEF = '2025-01-01';

function dashClave_() {
  const c = (PropertiesService.getScriptProperties().getProperty('DASH_CLAVE') || '').trim();
  if (!c) throw new Error('Falta la propiedad del script DASH_CLAVE (la muestra dashboard_clientes.sql al final).');
  return c;
}

/** Llama a una función de Supabase (rpc). */
function dashRpc_(fn, args) {
  const r = UrlFetchApp.fetch(SB_REST + '/rpc/' + fn, {
    method: 'post', contentType: 'application/json', muteHttpExceptions: true,
    headers: { apikey: SB_ANON, Authorization: 'Bearer ' + SB_ANON },
    payload: JSON.stringify(args)
  });
  const t = r.getContentText();
  if (r.getResponseCode() >= 300) {
    let msg = t;
    try { const j = JSON.parse(t); msg = j.message || j.hint || t; } catch (e) { }
    throw new Error('Supabase (' + fn + ') respondió ' + r.getResponseCode() + ': ' + String(msg).slice(0, 200));
  }
  return t ? JSON.parse(t) : null;
}

/** Importe sin IVA de un pedido con los precios de Facturación (misma lógica que calcFacturacion_). */
function dashImporte_(ctx, r, empresaFact) {
  if (!ctx.db) return 0;
  const grupo = grupoFact_(empresaFact);
  if (!(grupo in ctx.clientes)) ctx.clientes[grupo] = clienteFact_(ctx.db, grupo, empresaFact);
  const cf = ctx.clientes[grupo];
  if (!cf || !cf.c) return 0;
  const c = cf.c, pr = precioFact_(c, r.f);
  const prod = function (k) { return PRODUCTOS_FACT.filter(function (q) { return q.k === k; })[0]; };
  const especificos = ['factura_postre_liviano', 'factura_postre_casero', 'factura_postre_sintacc'].some(function (k) { return c[k] !== undefined; });
  let imp = 0;
  const tp = tipoPlato_(r.plato, r.categoria, ctx.db.platos_gratis || []);
  if (tp && tp !== 'gratis') {
    let k = tp;
    if (k !== 'plato' && !habilitadoFact_(c, prod(k), pr)) k = 'plato';
    imp += Number(pr[prod(k).precio]) || Number(pr.precio_plato) || 0;
  }
  if (r.postre) {
    let k = /sin\s*tacc|celiac/i.test(r.postre) ? 'postre_sintacc' : (ctx.tpost[norm_(r.postre)] || 'postre_liviano');
    if (!habilitadoFact_(c, prod(k), pr)) k = !especificos && c.factura_postre ? 'postre' : '';
    if (k) imp += Number(pr[prod(k).precio]) || 0;
  }
  if (r.bebida && c.factura_bebida) imp += Number(pr.precio_bebida) || 0;
  return Math.round(imp * 100) / 100;
}

/** Texto del cambio para el historial que ve el cliente. */
function dashDetalle_(m) {
  const fl = function (k) { return k ? k.slice(8, 10) + '/' + k.slice(5, 7) : ''; };
  switch (m.tipo) {
    case TIPOS.BAJA: return m.platoBaja ? 'Baja: ' + m.platoBaja : 'Baja de todo el día';
    case TIPOS.ALTA: return 'Alta: ' + m.productoAlta;
    case TIPOS.CAMBIO_PLATO: return (m.platoBaja ? m.platoBaja + ' → ' : 'Nuevo plato: ') + m.productoAlta;
    case TIPOS.CAMBIO_DIA: return (m.platoBaja || 'Pedido') + ' del ' + fl(m.fechaBaja) + ' pasa al ' + fl(m.fechaAlta) +
      (m.productoAlta && norm_(m.productoAlta) !== norm_(m.platoBaja) ? ' (' + m.productoAlta + ')' : '');
    case TIPOS.CAMBIO_SEDE: return 'Entrega en ' + m.sedeDestino;
    case TIPOS.ADICIONALES: return [m.postreNuevo && (m.postreNuevo === QUITAR ? 'Sin postre' : 'Postre: ' + m.postreNuevo),
      m.bebidaNueva && (m.bebidaNueva === QUITAR ? 'Sin bebida' : 'Bebida: ' + m.bebidaNueva)].filter(String).join(' · ');
    case TIPOS.IMPAGO: return 'Baja por falta de pago: ' + [m.platoBaja, m.postreNuevo, m.bebidaNueva].filter(String).join(' · ');
    default: return m.tipo;
  }
}

/** Arma y publica los consumos y cambios entre desde y hasta (hasta DASH_TRAMO días). */
function dashPublicarTramo_(desde, hasta, conEmpresas, ctx) {
  const d = datos_(false, desde);
  const p = armarPlanilla_(desde, hasta);
  const idPorNombre = {};
  Object.keys(d.empresas).forEach(function (id) { idPorNombre[norm_(d.empresas[id])] = id; });
  const feriados = d.feriados || [];
  const extra = p.personasExtra || {};

  // 1) Consumos (lo que salió / sale, con modificaciones aplicadas; sin degustaciones ni eventos)
  const consumos = [];
  p.base.forEach(function (r) {
    const id = String(r.idUsuario || '');
    if (!id || id.indexOf('deg:') === 0) return;
    const pe = d.personas[id] || extra[id];
    if (!pe) return;
    const empFact = String(r.empresaFact || r.empresa || pe.empresa || '').trim();
    const empId = String(idPorNombre[norm_(empFact)] || pe.idEmpresa || '');
    if (!empId) return;
    const sede = String(r.empresa || empFact).trim();
    const fer = feriados.indexOf(r.f) >= 0;
    consumos.push({
      f: r.f, e: empId, s: String(idPorNombre[norm_(sede)] || ''), sn: sede, u: id,
      p: ((pe.nombre || '') + ' ' + (pe.apellido || '')).trim(), d: String(pe.dni || ''),
      pl: r.plato || '', c: r.categoria || '', po: r.postre || '', b: r.bebida || '',
      st: r.tipoCambio || (r.agregado ? 'alta' : ''),
      i: fer ? 0 : dashImporte_(ctx, r, empFact), fe: fer
    });
  });

  // 2) Cambios cargados (historial): por el día afectado
  const prueba = empresasPrueba_();
  const cambios = [], idsVistos = {};
  ctx.mods.forEach(function (m) {
    if (m.tipo === TIPOS.PAGO) return;
    const f = m.fechaBaja || m.fechaAlta;
    if (!f || f < desde || f > hasta) return;
    const pe = d.personas[m.idUsuario] || {};
    const empNom = String(pe.empresa || m.empresa || '').trim();
    if (prueba[empNom]) return;
    const empId = String(pe.idEmpresa || m.idEmpresa || idPorNombre[norm_(empNom)] || '').replace(/^'/, '');
    if (!empId) return;
    const ck = creadoKey_(m.creado);
    // dos cambios guardados en el mismo segundo pueden tener el mismo ID: se distinguen con un sufijo
    let idC = String(m.id);
    if (idsVistos[idC]) idC += '_' + (++idsVistos[m.id]); else idsVistos[idC] = 1;
    cambios.push({
      id: idC, cr: ck ? ck.replace(' ', 'T') + ':00-03:00' : '', f: f, e: empId, u: String(m.idUsuario || ''),
      p: ((pe.nombre || m.nombre || '') + ' ' + (pe.apellido || m.apellido || '')).trim(),
      t: m.tipo, det: dashDetalle_(m),
      s: m.tipo === TIPOS.CAMBIO_SEDE ? String(m.idSedeDestino || idPorNombre[norm_(m.sedeDestino)] || '').replace(/^'/, '') : '',
      sn: m.tipo === TIPOS.CAMBIO_SEDE ? String(m.sedeDestino || '') : '',
      o: ctx.origen[m.id] || 'Easy Lunch'
    });
  });

  // 3) Empresas (nombre, grupo de facturación, empleados registrados)
  let empresas = null;
  if (conEmpresas) {
    const cuenta = {};
    Object.keys(d.personas).forEach(function (k) {
      const x = d.personas[k];
      if (!x.baja && !x.temporal && x.idEmpresa) cuenta[x.idEmpresa] = (cuenta[x.idEmpresa] || 0) + 1;
    });
    empresas = Object.keys(d.empresas).map(function (id) {
      const n = String(d.empresas[id] || '').trim();
      return { id: id, n: n, g: grupoFact_(n), emp: cuenta[id] || 0, pr: !!prueba[n] };
    }).filter(function (e) { return e.n; });
  }

  const res = dashRpc_('dash_publicar', { p_clave: dashClave_(), p_desde: desde, p_hasta: hasta,
    p_consumos: consumos, p_cambios: cambios, p_empresas: empresas });
  return { desde: desde, hasta: hasta, consumos: res.consumos, cambios: res.cambios };
}

/** Contexto que se arma una vez por ejecución (precios, tipos de postre, cambios y su origen). */
function dashContexto_() {
  let db = null, tpost = {};
  try { db = dbFacturacion_(); } catch (e) { console.log('Dashboard sin importes: ' + e.message); }
  try { tpost = tiposPostre_(); } catch (e) { }
  const origen = {};
  try {
    const sh = asegurarHojas_();
    const c = colBuscar_(sh, 'Origen');
    if (c && sh.getLastRow() > 1) {
      const ids = sh.getRange(2, 1, sh.getLastRow() - 1, 1).getDisplayValues();
      const ori = sh.getRange(2, c, sh.getLastRow() - 1, 1).getDisplayValues();
      ids.forEach(function (r, i) {
        const o = String(ori[i][0] || '').trim();
        if (r[0] && o) origen[r[0]] = /web|cliente|app|autoges|ultimo|último/i.test(o) ? 'Autogestión' : 'Easy Lunch';
      });
    }
  } catch (e) { }
  return { db: db, tpost: tpost, clientes: {}, mods: modsActivas_(), origen: origen };
}

/** Publica un rango largo en tramos. Devuelve el resumen. */
function dashPublicarRango_(desde, hasta, ctx) {
  ctx = ctx || dashContexto_();
  const out = [];
  let a = desde, primera = true;
  while (a <= hasta) {
    const b = sumarDias_(a, DASH_TRAMO - 1) < hasta ? sumarDias_(a, DASH_TRAMO - 1) : hasta;
    out.push(dashPublicarTramo_(a, b, primera, ctx));
    primera = false;
    a = sumarDias_(b, 1);
  }
  return out;
}

/** Ventana de todos los días: de hoy-10 a hoy+14. */
function publicarDashboardAhora() {
  const hoy = hoyKey_();
  const r = dashPublicarRango_(sumarDias_(hoy, -DASH_ATRAS), sumarDias_(hoy, DASH_ADELANTE));
  PropertiesService.getScriptProperties().setProperty('DASH_ULTIMA', String(Date.now()));
  return r;
}

/** Para probar desde el editor: publica la ventana de todos los días y muestra cuántas filas subió. */
function probarDashboard() {
  dashClave_();
  const r = publicarDashboardAhora();
  r.forEach(function (x) { Logger.log(x.desde + ' a ' + x.hasta + ': ' + x.consumos + ' consumos, ' + x.cambios + ' cambios'); });
  Logger.log('Listo. Abrí easylunch-panel.vercel.app/clientes.html para verlo.');
}

/**
 * Sube la historia desde DASH_INICIO (propiedad del script, por defecto 2025-01-01) hasta hoy+14.
 * Si se acerca al límite de tiempo de Apps Script, se corta y guarda por dónde iba: ejecutala de nuevo y sigue.
 * Para empezar de cero: borrá la propiedad DASH_CURSOR.
 */
function cargarHistoricoDashboard() {
  const props = PropertiesService.getScriptProperties();
  const t0 = Date.now();
  const inicio = /^\d{4}-\d{2}-\d{2}$/.test(props.getProperty('DASH_INICIO') || '') ? props.getProperty('DASH_INICIO') : DASH_INICIO_DEF;
  let a = props.getProperty('DASH_CURSOR') || inicio;
  const fin = sumarDias_(hoyKey_(), DASH_ADELANTE);
  // los datos largos del sistema se traen una sola vez y se reusan para todos los tramos
  const grande = datos_(false, a);
  const ctx = dashContexto_();
  let primera = true, total = 0;
  while (a <= fin) {
    if (Date.now() - t0 > 4.5 * 60 * 1000) {
      props.setProperty('DASH_CURSOR', a);
      Logger.log('Se cortó por tiempo en ' + a + ' (' + total + ' consumos subidos en esta pasada). EJECUTALA DE NUEVO y sigue desde ahí.');
      return;
    }
    const b = sumarDias_(a, DASH_TRAMO - 1) < fin ? sumarDias_(a, DASH_TRAMO - 1) : fin;
    if (typeof DATOS_LARGO_MEMO === 'object' && !DATOS_LARGO_MEMO[a]) DATOS_LARGO_MEMO[a] = grande;
    const r = dashPublicarTramo_(a, b, primera, ctx);
    Logger.log(r.desde + ' a ' + r.hasta + ': ' + r.consumos + ' consumos, ' + r.cambios + ' cambios');
    total += r.consumos;
    primera = false;
    a = sumarDias_(b, 1);
  }
  props.deleteProperty('DASH_CURSOR');
  props.setProperty('DASH_ULTIMA', String(Date.now()));
  Logger.log('Historia completa desde ' + inicio + '. Total en esta pasada: ' + total + ' consumos.');
}

/**
 * La llama syncRecorridosAutomatico (cada 10 min): cada ~30 min publica la ventana de todos los días y, una vez por
 * día (desde las 3 am), los 40 días anteriores. Si falla, no frena Recorridos.
 */
function dashboardDesdeRecorridos_() {
  const props = PropertiesService.getScriptProperties();
  if (!props.getProperty('DASH_CLAVE')) return;
  const ahora = Date.now();
  const hoy = hoyKey_();
  const hora = Number(Utilities.formatDate(new Date(), TZ, 'H'));
  if (hora >= 3 && props.getProperty('DASH_DIARIO') !== hoy) {
    dashPublicarRango_(sumarDias_(hoy, -DASH_ATRAS_DIARIO), sumarDias_(hoy, -DASH_ATRAS - 1));
    props.setProperty('DASH_DIARIO', hoy);
    return;   // la ventana corta va en la próxima pasada (así no se pasa de tiempo)
  }
  const ult = Number(props.getProperty('DASH_ULTIMA')) || 0;
  if (ahora - ult < DASH_CADA_MIN * 60000) return;
  publicarDashboardAhora();
}
