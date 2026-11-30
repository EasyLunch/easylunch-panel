// Facturación electrónica del Local Prosegur con TusFacturasAPP (API v2) · lo atiende /api/caja-sync
// (el plan de Vercel permite 12 funciones, por eso no es una aparte).
//
// POST { token, accion: 'factura_emitir', venta_id, cliente? } → emite la Factura B de una venta (o devuelve la ya emitida)
// POST { token, accion: 'factura_pendientes' }                → reintenta lo pendiente (facturas y notas de crédito), hasta 8 por vez
// POST { token, accion: 'factura_mail', venta_id, email }     → manda al cliente el link a su factura
//
// Claves en Vercel (las carga Pablo, nunca en el código): TUSFACTURAS_APIKEY, TUSFACTURAS_APITOKEN, TUSFACTURAS_USERTOKEN.
// Cada comprobante usa UNA sola petición a TusFacturas (el plan cuenta peticiones).
// La caja nunca se frena: si algo falla, la factura queda "pendiente" con el motivo y se reintenta.

import { enviarMail } from '../api/caja-cierre.js'

const SB = String(process.env.SUPABASE_URL || 'https://xlwcozznliafhouhqjzl.supabase.co').replace(/\/+$/, '').replace(/\/rest\/v1$/, '') + '/rest/v1'
const ANON = process.env.SUPABASE_ANON_KEY ||
  'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Inhsd2NvenpubGlhZmhvdWhxanpsIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODA5NTkwMzAsImV4cCI6MjA5NjUzNTAzMH0.i-GTNnGK_5GMUum_tmUKIiX4NUkmEiJovK_M7BwGFfg'
const TF_URL = process.env.TUSFACTURAS_URL_PRUEBAS || 'https://www.tusfacturas.app/app/api/v2/facturacion/nuevo'

// Valores fijos del comprobante. Se confirman con la cuenta de prueba de TusFacturas (códigos de su tabla de referencia).
const TF = {
  provincia: '1',            // provincia del cliente (código de TusFacturas). Consumidor final: no se informa domicilio real.
  condicion_pago: '201',     // contado
  rubro: 'Gastronomía',
  lista_precios: 'Local Prosegur',
  unidad_medida: '7'         // unidades
}

async function rpc(fn, args) {
  const r = await fetch(`${SB}/rpc/${fn}`, { method: 'POST', headers: { apikey: ANON, Authorization: 'Bearer ' + ANON, 'Content-Type': 'application/json' }, body: JSON.stringify(args || {}) })
  const txt = await r.text()
  let d = null; try { d = txt ? JSON.parse(txt) : null } catch (e) { /* */ }
  if (!r.ok) throw Object.assign(new Error((d && (d.message || d.hint)) || ('Supabase ' + r.status)), { status: r.status, code: 'supabase' })
  return d
}

const r2 = n => Math.round(Number(n) * 100) / 100
const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]))
function fechaAR(iso) {
  const p = new Intl.DateTimeFormat('es-AR', { timeZone: 'America/Argentina/Buenos_Aires', day: '2-digit', month: '2-digit', year: 'numeric' }).formatToParts(new Date(iso || Date.now()))
  const g = t => (p.find(x => x.type === t) || {}).value
  return `${g('day')}/${g('month')}/${g('year')}`
}
function claves() {
  const k = { apikey: process.env.TUSFACTURAS_APIKEY, apitoken: process.env.TUSFACTURAS_APITOKEN, usertoken: process.env.TUSFACTURAS_USERTOKEN }
  return k.apikey && k.apitoken && k.usertoken ? k : null
}

/** Cliente del comprobante: consumidor final, o con DNI/CUIL y nombre si lo pidió. */
export function armarCliente(c) {
  c = c || {}
  const doc = String(c.documento_nro || '').replace(/\D/g, '')
  const nombre = String(c.razon_social || '').trim()
  const email = String(c.email || '').trim()
  const base = { domicilio: '-', provincia: TF.provincia, envia_por_mail: 'N', condicion_pago: TF.condicion_pago, condicion_iva: 'CF', reclama_deuda: 'N', email }
  if (doc.length >= 7 && nombre) return Object.assign(base, { documento_tipo: doc.length === 11 ? 'CUIL' : 'DNI', documento_nro: doc, razon_social: nombre.slice(0, 120) })
  return Object.assign(base, { documento_tipo: 'OTRO', documento_nro: '0', razon_social: 'Consumidor Final' })
}

/**
 * Detalle y total. Los precios de la caja son finales (con IVA): se pasan a precio sin IVA por unidad.
 */
export function armarDetalle(items) {
  // Los precios de la caja son finales (IVA incluido). TusFacturas maneja el precio unitario sin IVA con 3 decimales
  // y redondea a 2 recién los totales: se elige el precio sin IVA de 3 decimales que, con IVA, más se acerca al precio final.
  let total = 0
  const r3 = n => Math.round(n * 1000) / 1000
  const detalle = items.map((it, i) => {
    const alic = Number(it.iva) || 21
    const cant = Number(it.cantidad) || 1
    const final = Number(it.precio_unit)
    const f = 1 + alic / 100
    const base = r3(final / f)
    let sinIva = base
    for (const c of [r3(base - 0.001), r3(base + 0.001)]) if (Math.abs(c * f - final) < Math.abs(sinIva * f - final)) sinIva = c
    total += sinIva * cant * f
    return {
      cantidad: cant, afecta_stock: 'N', bonificacion_porcentaje: 0, leyenda: '',
      producto: {
        descripcion: String(it.nombre || 'Producto').slice(0, 200), codigo: 'PROS' + (it.producto_id || ('L' + i)),
        unidad_bulto: 1, lista_precios: TF.lista_precios, precio_unitario_sin_iva: sinIva, alicuota: alic,
        unidad_medida: TF.unidad_medida, actualiza_precio: 'N', rg5329: 'N'
      }
    }
  })
  return { detalle, total: r2(total) }
}

export function armarComprobante(datos, tipo, cliente, asociada) {
  const cfg = datos.config || {}
  const { detalle, total } = armarDetalle(datos.items || [])
  const comp = {
    fecha: fechaAR(), vencimiento: fechaAR(), tipo, operacion: 'V', punto_venta: String(cfg.punto_venta || ''), moneda: 'PES', cotizacion: 1,
    external_reference: 'ELPROS-' + (tipo === 'FACTURA B' ? 'V' : 'NC') + datos.venta.id, tags: ['Local Prosegur'],
    rubro: TF.rubro, rubro_grupo_contable: TF.rubro, detalle, bonificacion: 0, leyenda_gral: ' ',
    percepciones_iibb: 0, percepciones_iva: 0, exentos: 0, impuestos_internos: 0, total
  }
  if (tipo === 'NOTA DE CREDITO B' && asociada) {
    comp.comprobantes_asociados = [{ tipo_comprobante: 'FACTURA B', punto_venta: asociada.punto_venta, numero: asociada.numero, comprobante_fecha: fechaAR(asociada.emitido || asociada.creado), cuit: String(cfg.cuit || process.env.TUSFACTURAS_CUIT || '30719230934').replace(/\D/g, '') }]
  }
  return { cliente: armarCliente(cliente), comprobante: comp }
}

/** Respuesta de TusFacturas → lo que guardamos. */
export function leerRespuesta(d) {
  d = d || {}
  const err = String(d.error || '').toUpperCase() === 'S' || (Array.isArray(d.errores) && d.errores.length && !d.cae)
  if (err || !d.cae) {
    const msg = (Array.isArray(d.errores) ? d.errores.join(' · ') : '') || d.rta || d.message || 'TusFacturas no devolvió CAE'
    return { estado: 'error', error: String(msg).slice(0, 500) }
  }
  const nro = String(d.comprobante_nro || d.numero || '')
  return {
    estado: 'emitida', cae: String(d.cae), cae_vto: String(d.vencimiento_cae || d.cae_vencimiento || ''),
    numero: nro.includes('-') ? nro.split('-').pop() : nro, punto_venta: nro.includes('-') ? nro.split('-')[0] : undefined,
    pdf_url: d.comprobante_pdf_url || d.comprobante_ticket_url || null, error: ''
  }
}

/** Emite un comprobante (factura o nota de crédito) de una venta. Devuelve la fila guardada. */
export async function emitir(token, ventaId, tipo, cliente) {
  const datos = await rpc('caja_factura_datos', { p_token: token, p_venta: ventaId })
  const cfg = datos.config || {}
  const ya = (datos.facturas || []).find(f => f.tipo === tipo)
  if (ya && ya.estado === 'emitida') return ya
  const factura = (datos.facturas || []).find(f => f.tipo === 'FACTURA B')
  if (tipo === 'NOTA DE CREDITO B' && !(factura && factura.estado === 'emitida')) throw new Error('Esa venta no tiene factura emitida.')
  if (tipo === 'FACTURA B' && datos.venta.estado !== 'pagada') throw new Error('La venta está anulada.')
  const cli = cliente || (ya && ya.cliente) || (factura && factura.cliente) || {}
  const guardar = d => rpc('caja_factura_guardar', { p_token: token, p_venta: ventaId, p_tipo: tipo, p_datos: d })
  // apagada: no se deja nada pendiente (al prenderla se factura solo desde ese momento)
  if (!cfg.activo) return { venta_id: ventaId, tipo, estado: 'sin_factura', error: 'La facturación está apagada (Configuración → Cierres de caja → Facturación).' }
  if (tipo === 'FACTURA B' && cfg.medios && cfg.medios[datos.venta.medio] === false && !cliente) {
    return { venta_id: ventaId, tipo, estado: 'sin_factura', error: 'Los cobros con ' + datos.venta.medio + ' no se facturan (Configuración).' }
  }
  if (!cfg.punto_venta) return guardar({ estado: 'pendiente', cliente: cli, error: 'Falta el número de punto de venta.' })
  const k = claves()
  if (!k) return guardar({ estado: 'pendiente', cliente: cli, error: 'Faltan las claves de TusFacturas en Vercel.' })

  const cuerpo = armarComprobante(datos, tipo, cli, factura)
  let d, txt = ''
  try {
    const r = await fetch(TF_URL, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(Object.assign({}, k, cuerpo)), signal: AbortSignal.timeout(25000) })
    txt = await r.text()
    try { d = JSON.parse(txt) } catch (e) { d = { error: 'S', errores: ['Respuesta no válida de TusFacturas (' + r.status + '): ' + txt.slice(0, 200)] } }
  } catch (e) {
    return guardar({ estado: 'pendiente', intento: true, cliente: cli, total: cuerpo.comprobante.total, error: 'No se pudo conectar con TusFacturas: ' + String(e.message || e).slice(0, 200) })
  }
  const res = leerRespuesta(d)
  return guardar(Object.assign({ intento: true, cliente: cli, total: cuerpo.comprobante.total, punto_venta: cuerpo.comprobante.punto_venta, respuesta: d }, res))
}

export function mailFactura(f, venta) {
  const nro = (f.punto_venta ? f.punto_venta + '-' : '') + (f.numero || '')
  const html = `<div style="font-family:Arial,Helvetica,sans-serif;max-width:560px;margin:0 auto;color:#111">
  <div style="background:#0f172a;color:#fff;padding:18px 22px;border-radius:12px 12px 0 0"><div style="font-size:13px;opacity:.8">Easy Lunch · Local Prosegur</div>
  <div style="font-size:21px;font-weight:700;margin-top:4px">Tu ${f.tipo === 'FACTURA B' ? 'factura' : 'nota de crédito'}</div></div>
  <div style="border:1px solid #e5e7eb;border-top:0;padding:18px 22px;border-radius:0 0 12px 12px">
  <p style="margin:0 0 10px">¡Gracias por tu compra! Acá tenés tu comprobante electrónico.</p>
  <p style="margin:0 0 14px;font-size:14px;color:#475569">${esc(f.tipo)} N.º ${esc(nro)} · Total $ ${esc(Number(f.total || (venta && venta.total) || 0).toLocaleString('es-AR', { minimumFractionDigits: 2 }))} · CAE ${esc(f.cae || '')}</p>
  ${f.pdf_url ? `<a href="${esc(f.pdf_url)}" style="display:inline-block;background:#16a34a;color:#fff;text-decoration:none;padding:12px 20px;border-radius:10px;font-weight:700">Ver / descargar el comprobante</a>` : ''}
  </div></div>`
  return { html, text: `Tu comprobante ${f.tipo} N.º ${nro}${f.pdf_url ? ': ' + f.pdf_url : ''}` }
}

export const ACCIONES_FACTURA = ['factura_emitir', 'factura_pendientes', 'factura_mail']

export async function facturaHandler(req, res, body) {
  const token = String(body.token || '')
  const J = (s, d) => res.status(s).json(d)
  try {
    if (!token) return J(401, { error: 'sesion', message: 'Volvé a ingresar al panel.' })
    if (body.accion === 'factura_emitir') {
      const f = await emitir(token, Number(body.venta_id), 'FACTURA B', body.cliente || null)
      return J(200, { ok: true, factura: f })
    }
    if (body.accion === 'factura_pendientes') {
      const lista = await rpc('caja_facturas_pendientes', { p_token: token, p_limite: 8 })
      const hechos = []
      for (const p of lista || []) {
        try { const f = await emitir(token, p.venta_id, p.tipo, null); hechos.push({ venta_id: p.venta_id, tipo: p.tipo, estado: f.estado, error: f.error }) }
        catch (e) { hechos.push({ venta_id: p.venta_id, tipo: p.tipo, estado: 'error', error: String(e.message || e) }) }
      }
      return J(200, { ok: true, hechos })
    }
    if (body.accion === 'factura_mail') {
      const email = String(body.email || '').trim()
      if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return J(400, { message: 'Revisá el mail.' })
      const datos = await rpc('caja_factura_datos', { p_token: token, p_venta: Number(body.venta_id) })
      const f = (datos.facturas || []).find(x => x.tipo === 'FACTURA B')
      if (!f || f.estado !== 'emitida') return J(400, { message: 'La factura todavía no está emitida.' })
      const { html, text } = mailFactura(f, datos.venta)
      const error = await enviarMail({ to: [email], subject: 'Tu factura · Easy Lunch Local Prosegur', html, text })
      if (error) return J(502, { message: 'No se pudo mandar el mail: ' + error })
      await rpc('caja_factura_guardar', { p_token: token, p_venta: Number(body.venta_id), p_tipo: 'FACTURA B', p_datos: { mail_enviado: email } })
      return J(200, { ok: true })
    }
    return J(400, { message: 'Acción desconocida.' })
  } catch (e) {
    return J(e.code === 'supabase' && e.status === 400 ? 400 : 502, { error: e.code || 'error', message: String((e && e.message) || e) })
  }
}
