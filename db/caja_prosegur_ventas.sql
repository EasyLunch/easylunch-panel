-- =====================================================================
-- EASY LUNCH · Local Prosegur — ventas, apertura y cierre de caja, stock
-- Correr en Supabase → SQL Editor → New query → Run, DESPUÉS de db/caja_prosegur.sql.
-- Se puede volver a correr sin romper nada (no borra datos).
--
-- Permisos (mismas tarjetas que caja_prosegur.sql):
--  * Cajero ("prosegur-caja"): abre la caja, vende, registra ingresos/egresos de efectivo y cierra.
--  * Encargado ("prosegur-precios"): además anula ventas, carga ingresos de mercadería y ajustes de stock.
--  * Administrador: todo, más la configuración (mails del cierre, stock mínimo, insumos y recetas).
--
-- El precio de cada venta lo calcula la base de datos con la misma regla que la caja y la pantalla
-- de precios (precio local o de la app, menos el mayor descuento vigente). Si el total que manda la
-- tablet no coincide (porque algo cambió mientras se armaba el ticket) la venta no se registra.
-- =====================================================================

-- ---------- columnas nuevas en productos ----------
alter table public.caja_productos add column if not exists control_stock boolean not null default false;
alter table public.caja_productos add column if not exists stock_minimo numeric(12,3) not null default 0;

-- ---------- tablas ----------
create table if not exists public.caja_config (
  local   text not null default 'prosegur',
  clave   text not null,
  valor   jsonb not null default 'null',
  primary key (local, clave)
);

create table if not exists public.caja_turnos (
  id               bigint generated always as identity primary key,
  local            text not null default 'prosegur',
  abierto          timestamptz not null default now(),
  abierto_por      text not null default '',
  fondo_inicial    numeric(12,2) not null default 0,
  cerrado          timestamptz,
  cerrado_por      text,
  efectivo_contado numeric(12,2),
  notas            text not null default '',
  resumen          jsonb,
  mail_estado      text,              -- 'enviado' · 'error: …' · 'sin destinatarios'
  mail_destinos    text[],
  mail_fecha       timestamptz
);
-- una sola caja abierta por local
create unique index if not exists caja_turnos_un_abierto on public.caja_turnos (local) where cerrado is null;
-- tarjeta (posnet): lo que dice el ticket de cierre del posnet y su foto (data URL de una imagen reducida)
alter table public.caja_turnos add column if not exists posnet_total numeric(12,2);
alter table public.caja_turnos add column if not exists posnet_ops int;
alter table public.caja_turnos add column if not exists posnet_foto text;
alter table public.caja_turnos add column if not exists sin_movimientos boolean not null default false;

create table if not exists public.caja_ventas (
  id           bigint generated always as identity primary key,
  local        text not null default 'prosegur',
  turno_id     bigint not null references public.caja_turnos(id),
  fecha        timestamptz not null default now(),
  usuario      text not null default '',
  medio        text not null check (medio in ('efectivo','qr','tarjeta','otro')),
  estado       text not null default 'pagada' check (estado in ('pagada','anulada')),
  subtotal     numeric(12,2) not null,
  descuento    numeric(12,2) not null default 0,
  total        numeric(12,2) not null,
  recibido     numeric(12,2),
  client_id    text unique,           -- evita registrar dos veces la misma venta (doble toque / reintento)
  anulada_por  text,
  anulada_fecha timestamptz,
  anulada_motivo text
);
-- tarjeta: {tipo: 'debito'|'credito', cupon: '…'} (lo carga el cajero cuando el posnet aprueba el pago)
alter table public.caja_ventas add column if not exists medio_detalle jsonb;
create index if not exists caja_ventas_turno on public.caja_ventas (turno_id);
alter table public.caja_ventas add column if not exists mp_order_id text;

create table if not exists public.caja_venta_items (
  id              bigint generated always as identity primary key,
  venta_id        bigint not null references public.caja_ventas(id) on delete cascade,
  producto_id     bigint references public.caja_productos(id),
  nombre          text not null,
  categoria       text not null default '',
  tipo            text not null default 'otro',
  cantidad        int not null check (cantidad > 0),
  precio_lista    numeric(12,2) not null,
  precio_unit     numeric(12,2) not null,
  descuento_id    bigint,
  descuento_nombre text,
  total           numeric(12,2) not null,
  iva             numeric(5,2) not null default 21
);
create index if not exists caja_venta_items_venta on public.caja_venta_items (venta_id);

create table if not exists public.caja_movimientos (
  id        bigint generated always as identity primary key,
  local     text not null default 'prosegur',
  turno_id  bigint not null references public.caja_turnos(id),
  fecha     timestamptz not null default now(),
  usuario   text not null default '',
  tipo      text not null check (tipo in ('ingreso','egreso')),
  monto     numeric(12,2) not null check (monto > 0),
  motivo    text not null default ''
);

create table if not exists public.caja_insumos (
  id           bigint generated always as identity primary key,
  local        text not null default 'prosegur',
  nombre       text not null,
  unidad       text not null default 'u' check (unidad in ('g','ml','u')),
  stock_minimo numeric(12,3) not null default 0,
  activo       boolean not null default true
);

create table if not exists public.caja_recetas (
  producto_id bigint not null references public.caja_productos(id) on delete cascade,
  insumo_id   bigint not null references public.caja_insumos(id) on delete cascade,
  cantidad    numeric(12,3) not null check (cantidad > 0),
  primary key (producto_id, insumo_id)
);

create table if not exists public.caja_stock_mov (
  id          bigint generated always as identity primary key,
  local       text not null default 'prosegur',
  fecha       timestamptz not null default now(),
  usuario     text not null default '',
  producto_id bigint references public.caja_productos(id),
  insumo_id   bigint references public.caja_insumos(id),
  tipo        text not null check (tipo in ('ingreso','venta','anulacion','ajuste','merma')),
  cantidad    numeric(12,3) not null,      -- positivo suma, negativo resta
  venta_id    bigint,
  motivo      text not null default '',
  check ((producto_id is null) <> (insumo_id is null))
);
create index if not exists caja_stock_mov_prod on public.caja_stock_mov (producto_id);
create index if not exists caja_stock_mov_ins on public.caja_stock_mov (insumo_id);

do $$ declare t text; begin
  foreach t in array array['caja_config','caja_turnos','caja_ventas','caja_venta_items','caja_movimientos','caja_insumos','caja_recetas','caja_stock_mov'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ---------- helpers ----------
create or replace function public.caja__quien(u public.panel_usuarios)
returns text language sql immutable as $$ select coalesce(nullif(u.nombre, ''), u.usuario); $$;

-- Precio de UNA unidad en un momento dado: lista (local o app) menos el mayor descuento vigente.
-- Misma regla que prosegur-comun.js (EL.precioFinal).
create or replace function public.caja__precio(p public.caja_productos, p_ts timestamptz default now())
returns table(lista numeric, final numeric, desc_id bigint, desc_nombre text)
language plpgsql stable security definer set search_path = public as $$
declare
  v_lista numeric := coalesce(p.precio_local, p.precio_base);
  v_loc timestamp := p_ts at time zone 'America/Argentina/Buenos_Aires';
  v_fecha date := v_loc::date; v_dow int := extract(isodow from v_loc)::int; v_hora time := date_trunc('minute', v_loc)::time;
  d public.caja_descuentos; v_m numeric; mejor numeric := 0; v_id bigint; v_nom text;
begin
  if v_lista is null then return query select null::numeric, null::numeric, null::bigint, null::text; return; end if;
  for d in select * from public.caja_descuentos x where x.local = p.local and x.activo order by x.id loop
    if d.desde is not null and v_fecha < d.desde then continue; end if;
    if d.hasta is not null and v_fecha > d.hasta then continue; end if;
    if d.dias is not null and array_length(d.dias, 1) > 0 and not (v_dow = any(d.dias)) then continue; end if;
    if d.hora_desde is not null and v_hora < d.hora_desde then continue; end if;
    if d.hora_hasta is not null and v_hora >= d.hora_hasta then continue; end if;
    if d.alcance = 'categoria' and d.alcance_valor is distinct from p.categoria then continue; end if;
    if d.alcance = 'producto' and d.alcance_valor is distinct from p.id::text then continue; end if;
    v_m := case when d.tipo = 'porcentaje' then v_lista * d.valor / 100 else least(v_lista, d.valor) end;
    if v_m > mejor then mejor := v_m; v_id := d.id; v_nom := d.nombre; end if;
  end loop;
  return query select v_lista, round(v_lista - mejor, 2), v_id, v_nom;
end $$;

create or replace function public.caja__turno_abierto(p_local text)
returns public.caja_turnos language sql stable security definer set search_path = public as $$
  select * from public.caja_turnos where local = p_local and cerrado is null limit 1;
$$;

-- Totales de un turno (abierto o cerrado)
create or replace function public.caja__resumen(p_turno bigint)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.caja_turnos; r jsonb; v_ef numeric; v_ing numeric; v_egr numeric;
begin
  select * into t from public.caja_turnos where id = p_turno;
  if t.id is null then return null; end if;
  select coalesce(sum(total) filter (where medio = 'efectivo'), 0) into v_ef from public.caja_ventas where turno_id = t.id and estado = 'pagada';
  select coalesce(sum(monto) filter (where tipo = 'ingreso'), 0), coalesce(sum(monto) filter (where tipo = 'egreso'), 0)
    into v_ing, v_egr from public.caja_movimientos where turno_id = t.id;
  r := jsonb_build_object(
    'turno', t.id, 'abierto', t.abierto, 'abierto_por', t.abierto_por, 'cerrado', t.cerrado, 'cerrado_por', t.cerrado_por,
    'fondo_inicial', t.fondo_inicial,
    'tickets', (select count(*) from public.caja_ventas where turno_id = t.id and estado = 'pagada'),
    'total', (select coalesce(sum(total), 0) from public.caja_ventas where turno_id = t.id and estado = 'pagada'),
    'subtotal', (select coalesce(sum(subtotal), 0) from public.caja_ventas where turno_id = t.id and estado = 'pagada'),
    'descuentos', (select coalesce(sum(descuento), 0) from public.caja_ventas where turno_id = t.id and estado = 'pagada'),
    'unidades', (select coalesce(sum(i.cantidad), 0) from public.caja_venta_items i join public.caja_ventas v on v.id = i.venta_id where v.turno_id = t.id and v.estado = 'pagada'),
    'por_medio', coalesce((select jsonb_object_agg(medio, jsonb_build_object('tickets', n, 'total', tot)) from
                   (select medio, count(*) n, sum(total) tot from public.caja_ventas where turno_id = t.id and estado = 'pagada' group by medio) x), '{}'),
    'anuladas', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'fecha', fecha, 'total', total, 'por', anulada_por, 'motivo', anulada_motivo) order by fecha)
                   from public.caja_ventas where turno_id = t.id and estado = 'anulada'), '[]'),
    'por_categoria', coalesce((select jsonb_agg(jsonb_build_object('categoria', categoria, 'unidades', u, 'total', tot) order by tot desc) from
                   (select i.categoria, sum(i.cantidad) u, sum(i.total) tot from public.caja_venta_items i join public.caja_ventas v on v.id = i.venta_id
                    where v.turno_id = t.id and v.estado = 'pagada' group by i.categoria) x), '[]'),
    'productos', coalesce((select jsonb_agg(jsonb_build_object('nombre', nombre, 'unidades', u, 'total', tot) order by u desc, tot desc) from
                   (select i.nombre, sum(i.cantidad) u, sum(i.total) tot from public.caja_venta_items i join public.caja_ventas v on v.id = i.venta_id
                    where v.turno_id = t.id and v.estado = 'pagada' group by i.nombre) x), '[]'),
    'por_hora', coalesce((select jsonb_agg(jsonb_build_object('hora', h, 'tickets', n, 'total', tot) order by h) from
                   (select extract(hour from fecha at time zone 'America/Argentina/Buenos_Aires')::int h, count(*) n, sum(total) tot
                    from public.caja_ventas where turno_id = t.id and estado = 'pagada' group by 1) x), '[]'),
    'descuentos_aplicados', coalesce((select jsonb_agg(jsonb_build_object('nombre', descuento_nombre, 'unidades', u, 'monto', m) order by m desc) from
                   (select i.descuento_nombre, sum(i.cantidad) u, sum((i.precio_lista - i.precio_unit) * i.cantidad) m from public.caja_venta_items i
                    join public.caja_ventas v on v.id = i.venta_id where v.turno_id = t.id and v.estado = 'pagada' and i.descuento_nombre is not null
                    group by i.descuento_nombre) x), '[]'),
    'movimientos', coalesce((select jsonb_agg(jsonb_build_object('fecha', fecha, 'tipo', tipo, 'monto', monto, 'motivo', motivo, 'usuario', usuario) order by fecha)
                   from public.caja_movimientos where turno_id = t.id), '[]'),
    'tarjeta_tipos', coalesce((select jsonb_object_agg(tp, jsonb_build_object('tickets', n, 'total', tot)) from
                   (select coalesce(medio_detalle->>'tipo', 'sin dato') tp, count(*) n, sum(total) tot from public.caja_ventas
                    where turno_id = t.id and estado = 'pagada' and medio = 'tarjeta' group by 1) x), '{}'),
    'tarjeta_total', (select coalesce(sum(total), 0) from public.caja_ventas where turno_id = t.id and estado = 'pagada' and medio = 'tarjeta'),
    'tarjeta_tickets', (select count(*) from public.caja_ventas where turno_id = t.id and estado = 'pagada' and medio = 'tarjeta'),
    'posnet_total', t.posnet_total, 'posnet_ops', t.posnet_ops, 'posnet_foto', t.posnet_foto is not null,
    'posnet_diferencia', case when t.posnet_total is null then null else t.posnet_total -
                   (select coalesce(sum(total), 0) from public.caja_ventas where turno_id = t.id and estado = 'pagada' and medio = 'tarjeta') end,
    'sin_movimientos', t.sin_movimientos or (not exists (select 1 from public.caja_ventas where turno_id = t.id)
                   and not exists (select 1 from public.caja_movimientos where turno_id = t.id)),
    'ventas_efectivo', v_ef, 'ingresos', v_ing, 'egresos', v_egr,
    'efectivo_esperado', t.fondo_inicial + v_ef + v_ing - v_egr,
    'efectivo_contado', t.efectivo_contado,
    'diferencia', case when t.efectivo_contado is null then null else t.efectivo_contado - (t.fondo_inicial + v_ef + v_ing - v_egr) end,
    'notas', t.notas);
  return r;
end $$;

-- Stock actual de productos con control y de insumos
create or replace function public.caja__stock_bajo(p_local text)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x->>'nombre'), '[]') from (
    select jsonb_build_object('nombre', p.nombre, 'stock', coalesce(s.st, 0), 'minimo', p.stock_minimo, 'unidad', 'u') x
    from public.caja_productos p left join (select producto_id, sum(cantidad) st from public.caja_stock_mov group by producto_id) s on s.producto_id = p.id
    where p.local = p_local and p.control_stock and (p.origen = 'local' or p.en_app) and p.activo and coalesce(s.st, 0) <= p.stock_minimo
    union all
    select jsonb_build_object('nombre', i.nombre, 'stock', coalesce(s.st, 0), 'minimo', i.stock_minimo, 'unidad', i.unidad)
    from public.caja_insumos i left join (select insumo_id, sum(cantidad) st from public.caja_stock_mov group by insumo_id) s on s.insumo_id = i.id
    where i.local = p_local and i.activo and coalesce(s.st, 0) <= i.stock_minimo
  ) q;
$$;

-- ---------- caja: turno ----------
create or replace function public.caja_turno_estado(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos;
begin
  u := public.caja__permiso(p_token, 'ver');
  t := public.caja__turno_abierto('prosegur');
  if t.id is null then return json_build_object('abierto', false); end if;
  return json_build_object('abierto', true, 'resumen', public.caja__resumen(t.id));
end $$;

create or replace function public.caja_turno_abrir(p_token text, p_fondo numeric)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos;
begin
  u := public.caja__permiso(p_token, 'ver');
  if coalesce(p_fondo, 0) < 0 then raise exception 'El fondo inicial no puede ser negativo.'; end if;
  if (public.caja__turno_abierto('prosegur')).id is not null then raise exception 'La caja ya está abierta.'; end if;
  insert into public.caja_turnos(local, abierto_por, fondo_inicial) values ('prosegur', public.caja__quien(u), coalesce(p_fondo, 0)) returning * into t;
  return json_build_object('abierto', true, 'resumen', public.caja__resumen(t.id));
end $$;

create or replace function public.caja_movimiento(p_token text, p_tipo text, p_monto numeric, p_motivo text)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos;
begin
  u := public.caja__permiso(p_token, 'ver');
  t := public.caja__turno_abierto('prosegur');
  if t.id is null then raise exception 'La caja está cerrada.'; end if;
  if p_tipo not in ('ingreso','egreso') then raise exception 'Tipo inválido.'; end if;
  if coalesce(p_monto, 0) <= 0 then raise exception 'Poné el monto.'; end if;
  if coalesce(trim(p_motivo), '') = '' then raise exception 'Poné el motivo (ej.: pago a proveedor, cambio).'; end if;
  insert into public.caja_movimientos(local, turno_id, usuario, tipo, monto, motivo) values ('prosegur', t.id, public.caja__quien(u), p_tipo, p_monto, trim(p_motivo));
  return json_build_object('abierto', true, 'resumen', public.caja__resumen(t.id));
end $$;

drop function if exists public.caja_turno_cerrar(text, numeric, text);
create or replace function public.caja_turno_cerrar(p_token text, p_efectivo_contado numeric, p_notas text default '',
  p_posnet_total numeric default null, p_posnet_ops int default null, p_posnet_foto text default null)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos; r jsonb; v_tarj int;
begin
  u := public.caja__permiso(p_token, 'ver');
  t := public.caja__turno_abierto('prosegur');
  if t.id is null then raise exception 'La caja ya está cerrada.'; end if;
  if p_efectivo_contado is null or p_efectivo_contado < 0 then raise exception 'Contá el efectivo de la caja y escribí el total.'; end if;
  select count(*) into v_tarj from public.caja_ventas where turno_id = t.id and estado = 'pagada' and medio = 'tarjeta';
  if v_tarj > 0 and (p_posnet_total is null or p_posnet_total < 0) then
    raise exception 'Hubo cobros con tarjeta: sacá el cierre del posnet y escribí el total que dice el ticket.';
  end if;
  if p_posnet_foto is not null and (p_posnet_foto !~ '^data:image/(jpeg|png|webp);base64,' or length(p_posnet_foto) > 700000) then
    raise exception 'La foto del ticket del posnet no es válida o es muy grande.';
  end if;
  update public.caja_turnos set cerrado = now(), cerrado_por = public.caja__quien(u), efectivo_contado = p_efectivo_contado,
         notas = coalesce(trim(p_notas), ''), posnet_total = p_posnet_total, posnet_ops = p_posnet_ops, posnet_foto = p_posnet_foto
  where id = t.id;
  r := public.caja__resumen(t.id) || jsonb_build_object('stock_bajo', public.caja__stock_bajo('prosegur'));
  update public.caja_turnos set resumen = r where id = t.id;
  return json_build_object('turno', t.id, 'resumen', r);
end $$;

-- Día sin movimientos: la caja no se abrió. Deja registrado el día (turno abierto y cerrado en el acto, sin ventas)
-- para que salga el informe "Sin movimientos".
create or replace function public.caja_dia_sin_movimientos(p_token text, p_notas text default '')
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; v_id bigint; r jsonb;
begin
  u := public.caja__permiso(p_token, 'ver');
  if (public.caja__turno_abierto('prosegur')).id is not null then
    raise exception 'La caja está abierta: cerrala con "Cerrar caja".';
  end if;
  insert into public.caja_turnos(local, abierto, abierto_por, fondo_inicial, cerrado, cerrado_por, efectivo_contado, notas, sin_movimientos)
  values ('prosegur', now(), public.caja__quien(u), 0, now(), public.caja__quien(u), 0, coalesce(trim(p_notas), ''), true)
  returning id into v_id;
  r := public.caja__resumen(v_id) || jsonb_build_object('stock_bajo', public.caja__stock_bajo('prosegur'));
  update public.caja_turnos set resumen = r where id = v_id;
  return json_build_object('turno', v_id, 'resumen', r);
end $$;

-- Foto del ticket del posnet de un cierre (para verla en el panel)
create or replace function public.caja_turno_foto_posnet(p_token text, p_turno bigint)
returns text language plpgsql stable security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'encargado');
  return (select posnet_foto from public.caja_turnos where id = p_turno and local = 'prosegur');
end $$;

-- Resumen de un turno (para el mail o para verlo de nuevo)
create or replace function public.caja_turno_resumen(p_token text, p_id bigint)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos;
begin
  u := public.caja__permiso(p_token, 'ver');
  select * into t from public.caja_turnos where id = p_id and local = 'prosegur';
  if t.id is null then raise exception 'No encontré ese cierre.'; end if;
  -- el cajero solo puede ver el cierre que acaba de hacer (últimas 12 h); el resto es del encargado
  if not (u.es_admin or 'prosegur-precios' = any(u.tarjetas)) and (t.cerrado is null or t.cerrado < now() - interval '12 hours') then
    raise exception 'Tu usuario no tiene permiso para ver ese cierre.';
  end if;
  return json_build_object('turno', t.id, 'resumen', coalesce(t.resumen, public.caja__resumen(t.id)),
                           'mail_estado', t.mail_estado, 'mail_destinos', t.mail_destinos, 'mail_fecha', t.mail_fecha,
                           'destinatarios', (select valor from public.caja_config where local = 'prosegur' and clave = 'mail_cierre'));
end $$;

create or replace function public.caja_turno_mail_registrar(p_token text, p_id bigint, p_estado text, p_destinos text[])
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'ver');
  update public.caja_turnos set mail_estado = left(coalesce(p_estado, ''), 300), mail_destinos = p_destinos, mail_fecha = now()
  where id = p_id and local = 'prosegur';
end $$;

create or replace function public.caja_turnos_listar(p_token text, p_limite int default 60)
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'encargado');
  return coalesce((select json_agg(json_build_object('id', t.id, 'abierto', t.abierto, 'abierto_por', t.abierto_por, 'cerrado', t.cerrado,
                     'cerrado_por', t.cerrado_por, 'resumen', coalesce(t.resumen, public.caja__resumen(t.id)), 'mail_estado', t.mail_estado,
                     'mail_destinos', t.mail_destinos, 'mail_fecha', t.mail_fecha) order by t.abierto desc)
                   from (select * from public.caja_turnos where local = 'prosegur' order by abierto desc limit greatest(1, least(coalesce(p_limite, 60), 400))) t), '[]');
end $$;

-- ---------- caja: ventas ----------
-- Combos: producto con grupos de opciones. combo = [{"nombre": "Café", "ids": [12, 13]}, {"nombre": "Ensalada o tarta", "categorias": ["Ensaladas", "Tartas"]}]
--   ids: productos puntuales (pueden estar ocultos en la caja, ej. la fruta) · categorias: cualquier producto visible de esas solapas.
--   El precio es el del combo; el stock y las recetas se descuentan de lo elegido.
alter table public.caja_productos add column if not exists combo jsonb;
create or replace function public.caja__combo_ok(g jsonb, q public.caja_productos)
returns boolean language sql immutable as $$
  select (jsonb_typeof(g->'ids') = 'array' and exists (select 1 from jsonb_array_elements_text(g->'ids') x where x::bigint = q.id))
      or (jsonb_typeof(g->'categorias') = 'array' and q.activo and (q.origen = 'local' or q.en_app) and q.combo is null
          and exists (select 1 from jsonb_array_elements_text(g->'categorias') x where x = q.categoria))
$$;
alter table public.caja_ventas add column if not exists descuento_manual jsonb;   -- {tipo, valor, monto, ids, motivo, usuario}
alter table public.caja_ventas add column if not exists comanda_nro int;          -- número del día para la comanda de cafetería
alter table public.caja_ventas add column if not exists comanda_nombre text;
-- el precio unitario guarda 4 decimales: con un descuento manual repartido, precio × cantidad tiene que dar justo el total de la línea
alter table public.caja_venta_items alter column precio_unit type numeric(14,4);
-- p_items: [{id, cant}] · p_medio: efectivo | qr | tarjeta | otro
-- Calcula las líneas de un ticket con la regla de precio vigente AHORA. p_items: [{id, cant}]
-- Devuelve {lineas: [...], sub, tot}. Falla si algún producto no está disponible o no tiene precio.
create or replace function public.caja__calcular(p_items jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
-- p_items: [{id, cant, dm?}]  o  {items: [...], dman: {tipo: 'pct'|'monto', valor, ids: [id de producto] | null, motivo}}
-- dman = descuento manual del cajero, sobre todo el ticket (ids null) o sobre los productos elegidos.
declare it jsonb; p public.caja_productos; pr record; v_cant int; v_sub numeric := 0; v_tot numeric := 0; lineas jsonb := '[]';
        v_dm numeric; v_man numeric; v_final numeric; v_did bigint; v_dnom text;
        v_items jsonb; v_dman jsonb; v_tipo text; v_val numeric; v_ids bigint[]; v_base numeric := 0; v_n int := 0; v_k int := 0;
        v_monto numeric; v_resto numeric; v_share numeric; l jsonb; nuevas jsonb := '[]'; v_lt numeric; v_txt text; v_info jsonb := null;
        v_nom text; v_el jsonb; v_parts text[]; v_gi int; q public.caja_productos; v_gc int; v_comp jsonb;
begin
  if jsonb_typeof(p_items) = 'object' then v_items := p_items->'items'; v_dman := p_items->'dman'; else v_items := p_items; end if;
  if jsonb_typeof(v_items) is distinct from 'array' or jsonb_array_length(v_items) = 0 then raise exception 'El ticket está vacío.'; end if;
  for it in select * from jsonb_array_elements(v_items) loop
    v_cant := (it->>'cant')::int;
    if v_cant is null or v_cant < 1 or v_cant > 99 then raise exception 'Cantidad inválida.'; end if;
    select * into p from public.caja_productos where id = (it->>'id')::bigint and local = 'prosegur';
    if p.id is null or not p.activo or (p.origen = 'app' and not p.en_app) then
      raise exception 'Hay un producto del ticket que ya no está disponible. Revisá el ticket.';
    end if;
    select * into pr from public.caja__precio(p, now());
    if pr.lista is null then raise exception '"%" no tiene precio.', p.nombre; end if;
    v_final := pr.final; v_did := pr.desc_id; v_dnom := pr.desc_nombre;
    -- Plato del día anterior: el cajero puede aplicar un descuento de hasta 20 % (no se suma a otro descuento: vale el mayor)
    v_dm := coalesce(nullif(it->>'dm', '')::numeric, 0);
    if v_dm <> 0 then
      if not p.sobrante then raise exception 'El descuento de "plato de ayer" solo se puede aplicar a los platos del día anterior.'; end if;
      if v_dm < 0 or v_dm > 20 then raise exception 'El descuento para platos del día anterior es de hasta 20 %%.'; end if;
      v_man := round(pr.lista * (1 - v_dm / 100), 2);
      if v_man < v_final then v_final := v_man; v_did := null; v_dnom := 'Plato de ayer −' || trim(to_char(v_dm, 'FM990')) || '%'; end if;
    end if;
    -- combo: una opción elegida por grupo; el nombre de la línea lleva lo elegido (sale así en la comanda y en la factura)
    v_nom := p.nombre; v_el := null;
    if jsonb_typeof(p.combo) = 'array' and jsonb_array_length(p.combo) > 0 then
      if jsonb_typeof(it->'el') is distinct from 'array' or jsonb_array_length(it->'el') <> jsonb_array_length(p.combo) then
        raise exception 'Elegí las opciones del combo "%".', p.nombre;
      end if;
      v_parts := array[]::text[]; v_comp := '[]'::jsonb;
      for v_gi in 0 .. jsonb_array_length(p.combo) - 1 loop
        select * into q from public.caja_productos where id = nullif(it->'el'->>v_gi, '')::bigint and local = 'prosegur';
        if q.id is null or not public.caja__combo_ok(p.combo->v_gi, q) then
          raise exception 'Una opción del combo "%" ya no está disponible. Volvé a armarlo.', p.nombre;
        end if;
        -- grupo con cantidad (ej. 2 medialunas): sale '2 Medialuna de manteca' y descuenta 2 del stock
        v_gc := greatest(coalesce(nullif(p.combo->v_gi->>'cant', '')::int, 1), 1);
        v_parts := v_parts || (case when v_gc > 1 then v_gc || ' x ' else '' end || trim(split_part(q.nombre, ':', 1)));
        v_comp := v_comp || (select coalesce(jsonb_agg(q.id), '[]'::jsonb) from generate_series(1, v_gc));
      end loop;
      -- promos: 'Promo: Latte + 2 Medialuna de manteca' (el nombre del combo ya describe las opciones); otros (latte saborizado): 'Latte saborizado (Caramelo)'
      v_nom := case when p.categoria = 'Combos' or p.categoria ilike 'promo%' then 'Promo: ' || array_to_string(v_parts, ' + ') else p.nombre || ' (' || array_to_string(v_parts, ' + ') || ')' end;
      v_el := it->'el';
    end if;
    lineas := lineas || (jsonb_build_object('p', p.id, 'nombre', v_nom, 'categoria', p.categoria, 'tipo', p.tipo, 'cant', v_cant, 'lista', pr.lista,
                            'unit', v_final, 'desc_id', v_did, 'desc_nombre', v_dnom, 'total', round(v_final * v_cant, 2), 'iva', p.iva)
                        || case when v_el is null then '{}'::jsonb else jsonb_build_object('el', v_el, 'comp', v_comp) end);
    v_sub := v_sub + pr.lista * v_cant;
    v_tot := v_tot + round(v_final * v_cant, 2);
  end loop;

  -- descuento manual (se reparte entre las líneas elegidas en proporción a su importe; la última se lleva el redondeo)
  if v_dman is not null and jsonb_typeof(v_dman) = 'object' then
    v_tipo := v_dman->>'tipo'; v_val := nullif(v_dman->>'valor', '')::numeric;
    if v_tipo not in ('pct', 'monto') or v_val is null or v_val <= 0 then raise exception 'El descuento no es válido.'; end if;
    if v_tipo = 'pct' and v_val > 100 then raise exception 'El descuento no puede ser mayor a 100 %%.'; end if;
    if jsonb_typeof(v_dman->'ids') = 'array' then
      v_ids := array(select x::bigint from jsonb_array_elements_text(v_dman->'ids') x);
    end if;
    select coalesce(sum((x->>'total')::numeric), 0), count(*) into v_base, v_n
      from jsonb_array_elements(lineas) x where v_ids is null or (x->>'p')::bigint = any(v_ids);
    if v_n = 0 or v_base <= 0 then raise exception 'Elegí a qué productos se aplica el descuento.'; end if;
    v_monto := case when v_tipo = 'pct' then round(v_base * v_val / 100, 2) else least(round(v_val, 2), v_base) end;
    v_txt := 'Descuento ' || case when v_tipo = 'pct' then trim(to_char(v_val, 'FM990.##')) || '%' else public.caja__plata(v_val) end;
    v_resto := v_monto;
    for l in select * from jsonb_array_elements(lineas) loop
      if v_ids is null or (l->>'p')::bigint = any(v_ids) then
        v_k := v_k + 1;
        v_lt := (l->>'total')::numeric;
        v_share := case when v_k = v_n then v_resto else round(v_monto * v_lt / v_base, 2) end;
        v_share := least(greatest(v_share, 0), v_lt);
        v_resto := v_resto - v_share;
        l := l || jsonb_build_object('total', v_lt - v_share, 'unit', round((v_lt - v_share) / (l->>'cant')::numeric, 4),
                                     'desc_nombre', case when coalesce(l->>'desc_nombre', '') = '' then v_txt else (l->>'desc_nombre') || ' + ' || v_txt end,
                                     'dman', v_share);
      end if;
      nuevas := nuevas || l;
    end loop;
    lineas := nuevas;
    select coalesce(sum((x->>'total')::numeric), 0) into v_tot from jsonb_array_elements(lineas) x;
    v_info := jsonb_build_object('tipo', v_tipo, 'valor', v_val, 'monto', v_monto - v_resto, 'ids', to_jsonb(v_ids),
                                 'motivo', left(coalesce(trim(v_dman->>'motivo'), ''), 120));
  end if;
  return jsonb_build_object('lineas', lineas, 'sub', round(v_sub, 2), 'tot', round(v_tot, 2)) || case when v_info is null then '{}'::jsonb else jsonb_build_object('dman', v_info) end;
end $$;

-- Inserta una venta ya calculada (líneas con precios congelados) y descuenta stock. Devuelve el id.
create or replace function public.caja__insertar_venta(p_turno bigint, p_usuario text, p_medio text, p_calc jsonb,
                                                       p_recibido numeric, p_client_id text, p_mp_order text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_id bigint; l jsonb; p public.caja_productos; r public.caja_recetas; v_sub numeric := (p_calc->>'sub')::numeric; v_tot numeric := (p_calc->>'tot')::numeric;
        v_pid bigint;
begin
  insert into public.caja_ventas(local, turno_id, usuario, medio, subtotal, descuento, total, recibido, client_id, mp_order_id)
  values ('prosegur', p_turno, coalesce(p_usuario, ''), p_medio, v_sub, v_sub - v_tot, v_tot,
          case when p_medio = 'efectivo' then p_recibido else null end, p_client_id, p_mp_order)
  returning id into v_id;
  for l in select * from jsonb_array_elements(p_calc->'lineas') loop
    insert into public.caja_venta_items(venta_id, producto_id, nombre, categoria, tipo, cantidad, precio_lista, precio_unit, descuento_id, descuento_nombre, total, iva)
    values (v_id, (l->>'p')::bigint, l->>'nombre', l->>'categoria', l->>'tipo', (l->>'cant')::int, (l->>'lista')::numeric, (l->>'unit')::numeric,
            nullif(l->>'desc_id', '')::bigint, l->>'desc_nombre', (l->>'total')::numeric, (l->>'iva')::numeric);
    -- stock: el producto, o en un combo cada cosa elegida
    for v_pid in select (l->>'p')::bigint where not (l ? 'el')
                 union all select x::bigint from jsonb_array_elements_text(case when l ? 'comp' then l->'comp' when l ? 'el' then l->'el' else '[]'::jsonb end) x loop
      select * into p from public.caja_productos where id = v_pid;
      if p.id is null then continue; end if;
      if p.control_stock then
        insert into public.caja_stock_mov(local, usuario, producto_id, tipo, cantidad, venta_id) values ('prosegur', coalesce(p_usuario, ''), p.id, 'venta', -(l->>'cant')::numeric, v_id);
      end if;
      for r in select * from public.caja_recetas where producto_id = p.id loop
        insert into public.caja_stock_mov(local, usuario, insumo_id, tipo, cantidad, venta_id, motivo)
        values ('prosegur', coalesce(p_usuario, ''), r.insumo_id, 'venta', -(r.cantidad * (l->>'cant')::numeric), v_id, p.nombre);
      end loop;
    end loop;
  end loop;
  if p_calc ? 'dman' then
    update public.caja_ventas set descuento_manual = (p_calc->'dman') || jsonb_build_object('usuario', coalesce(p_usuario, '')) where id = v_id;
  end if;
  return v_id;
end $$;

-- p_items: [{id, cant}] · p_medio: efectivo | qr | tarjeta | otro
drop function if exists public.caja_venta_registrar(text, jsonb, text, numeric, numeric, text);
-- p_detalle (tarjeta): {tipo: 'debito'|'credito', cupon: '…'}
create or replace function public.caja_venta_registrar(p_token text, p_items jsonb, p_medio text, p_total_esperado numeric,
                                                       p_recibido numeric default null, p_client_id text default null, p_detalle jsonb default null)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos; c jsonb; v_tot numeric; v_id bigint; ya public.caja_ventas;
begin
  u := public.caja__permiso(p_token, 'ver');
  if p_client_id is not null then
    select * into ya from public.caja_ventas where client_id = p_client_id;
    if ya.id is not null then return json_build_object('id', ya.id, 'total', ya.total, 'repetida', true,
                                                       'vuelto', case when ya.recibido is null then null else ya.recibido - ya.total end); end if;
  end if;
  t := public.caja__turno_abierto('prosegur');
  if t.id is null then raise exception 'La caja está cerrada. Abrila para vender.'; end if;
  if p_medio not in ('efectivo','qr','tarjeta','otro') then raise exception 'Medio de pago inválido.'; end if;
  c := public.caja__calcular(p_items);
  v_tot := (c->>'tot')::numeric;
  if p_total_esperado is null or abs(v_tot - p_total_esperado) > 0.01 then
    raise exception 'Los precios cambiaron mientras armabas el ticket (total actualizado: %). Revisá el ticket y cobrá de nuevo.', public.caja__plata(v_tot);
  end if;
  if p_medio = 'efectivo' and p_recibido is not null and p_recibido < v_tot then raise exception 'El efectivo recibido es menor que el total.'; end if;
  v_id := public.caja__insertar_venta(t.id, public.caja__quien(u), p_medio, c, p_recibido, p_client_id);
  if p_medio = 'tarjeta' then
    update public.caja_ventas set medio_detalle = jsonb_build_object(
      'tipo', case when p_detalle->>'tipo' in ('debito','credito') then p_detalle->>'tipo' else 'sin dato' end,
      'cupon', left(coalesce(trim(p_detalle->>'cupon'), ''), 30)) where id = v_id;
  end if;
  return json_build_object('id', v_id, 'total', v_tot, 'vuelto', case when p_medio = 'efectivo' and p_recibido is not null then p_recibido - v_tot else null end);
end $$;

-- Ventas del turno abierto (o de un turno dado, para el encargado)
create or replace function public.caja_ventas_turno(p_token text, p_turno bigint default null)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.panel_usuarios; v_t bigint;
begin
  u := public.caja__permiso(p_token, 'ver');
  v_t := coalesce(p_turno, (public.caja__turno_abierto('prosegur')).id);
  if p_turno is not null and not (u.es_admin or 'prosegur-precios' = any(u.tarjetas)) and p_turno is distinct from (public.caja__turno_abierto('prosegur')).id then
    raise exception 'Tu usuario no tiene permiso para ver ese turno.';
  end if;
  if v_t is null then return '[]'; end if;
  return coalesce((select json_agg(json_build_object('id', v.id, 'fecha', v.fecha, 'usuario', v.usuario, 'medio', v.medio, 'medio_detalle', v.medio_detalle, 'estado', v.estado,
                     'total', v.total, 'descuento', v.descuento, 'anulada_motivo', v.anulada_motivo, 'anulada_por', v.anulada_por,
                     'comanda_nro', v.comanda_nro, 'comanda_nombre', v.comanda_nombre, 'descuento_manual', v.descuento_manual,
                     'items', (select json_agg(json_build_object('nombre', i.nombre, 'cantidad', i.cantidad, 'precio_unit', i.precio_unit, 'total', i.total,
                                'descuento_nombre', i.descuento_nombre) order by i.id) from public.caja_venta_items i where i.venta_id = v.id)) order by v.fecha desc)
                   from public.caja_ventas v where v.turno_id = v_t), '[]');
end $$;

-- Comanda (cafetería): le da a la venta un número del día (si no tenía) y guarda el nombre que escribe el cajero.
create or replace function public.caja_comanda(p_token text, p_venta bigint, p_nombre text default null)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; v public.caja_ventas; n int;
begin
  u := public.caja__permiso(p_token, 'ver');
  select * into v from public.caja_ventas where id = p_venta and local = 'prosegur' for update;
  if v.id is null then raise exception 'No encontré la venta.'; end if;
  if v.comanda_nro is null then
    perform pg_advisory_xact_lock(hashtext('caja_comanda_prosegur'));
    select coalesce(max(comanda_nro), 0) + 1 into n from public.caja_ventas
     where local = 'prosegur' and (fecha at time zone 'America/Argentina/Buenos_Aires')::date = (now() at time zone 'America/Argentina/Buenos_Aires')::date;
    update public.caja_ventas set comanda_nro = n where id = v.id;
  end if;
  if p_nombre is not null then update public.caja_ventas set comanda_nombre = nullif(left(trim(p_nombre), 40), '') where id = v.id; end if;
  select * into v from public.caja_ventas where id = p_venta;
  return json_build_object('venta', v.id, 'nro', v.comanda_nro, 'nombre', v.comanda_nombre, 'fecha', v.fecha, 'usuario', v.usuario,
                           'items', (select json_agg(json_build_object('cant', i.cantidad, 'nombre', i.nombre, 'categoria', i.categoria) order by i.id)
                                     from public.caja_venta_items i where i.venta_id = v.id));
end $$;
grant execute on function public.caja_comanda(text, bigint, text) to anon, authenticated;

create or replace function public.caja_venta_anular(p_token text, p_id bigint, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; v public.caja_ventas; m public.caja_stock_mov;
begin
  u := public.caja__permiso(p_token, 'encargado');
  if coalesce(trim(p_motivo), '') = '' then raise exception 'Poné el motivo de la anulación.'; end if;
  select * into v from public.caja_ventas where id = p_id and local = 'prosegur' for update;
  if v.id is null then raise exception 'No encontré la venta.'; end if;
  if v.estado = 'anulada' then raise exception 'La venta ya estaba anulada.'; end if;
  if (select cerrado from public.caja_turnos where id = v.turno_id) is not null then raise exception 'Esa venta es de una caja ya cerrada.'; end if;
  update public.caja_ventas set estado = 'anulada', anulada_por = public.caja__quien(u), anulada_fecha = now(), anulada_motivo = trim(p_motivo) where id = v.id;
  for m in select * from public.caja_stock_mov where venta_id = v.id and tipo = 'venta' loop
    insert into public.caja_stock_mov(local, usuario, producto_id, insumo_id, tipo, cantidad, venta_id, motivo)
    values (m.local, public.caja__quien(u), m.producto_id, m.insumo_id, 'anulacion', -m.cantidad, v.id, 'Anulación venta #' || v.id);
  end loop;
end $$;

-- ---------- configuración ----------
create or replace function public.caja_config_leer(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'encargado');
  return coalesce((select json_object_agg(clave, valor) from public.caja_config where local = 'prosegur'), '{}');
end $$;

create or replace function public.caja_config_mail(p_token text, p_destinos text[])
returns json language plpgsql security definer set search_path = public as $$
declare d text; limpios text[] := '{}';
begin
  perform public.caja__permiso(p_token, 'admin');
  foreach d in array coalesce(p_destinos, '{}') loop
    d := lower(trim(d));
    if d = '' then continue; end if;
    if d !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Mail inválido: %', d; end if;
    if not (d = any(limpios)) then limpios := limpios || d; end if;
  end loop;
  if array_length(limpios, 1) > 10 then raise exception 'Máximo 10 direcciones.'; end if;
  insert into public.caja_config(local, clave, valor) values ('prosegur', 'mail_cierre', to_jsonb(limpios))
  on conflict (local, clave) do update set valor = excluded.valor;
  return to_json(limpios);
end $$;

-- ---------- stock ----------
create or replace function public.caja_stock(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.panel_usuarios;
begin
  u := public.caja__permiso(p_token, 'encargado');
  return json_build_object(
    'productos', coalesce((select json_agg(json_build_object('id', p.id, 'nombre', p.nombre, 'categoria', p.categoria, 'tipo', p.tipo, 'origen', p.origen,
                   'en_caja', p.activo and (p.origen = 'local' or p.en_app), 'del_dia', p.del_dia,
                   'control_stock', p.control_stock, 'stock_minimo', p.stock_minimo, 'stock', coalesce(s.st, 0),
                   'receta', (select json_agg(json_build_object('insumo_id', r.insumo_id, 'cantidad', r.cantidad)) from public.caja_recetas r where r.producto_id = p.id))
                   order by p.tipo, p.categoria, p.nombre)
                 from public.caja_productos p left join (select producto_id, sum(cantidad) st from public.caja_stock_mov group by producto_id) s on s.producto_id = p.id
                 where p.local = 'prosegur'), '[]'),
    'insumos', coalesce((select json_agg(json_build_object('id', i.id, 'nombre', i.nombre, 'unidad', i.unidad, 'stock_minimo', i.stock_minimo, 'activo', i.activo,
                   'stock', coalesce(s.st, 0)) order by i.nombre)
                 from public.caja_insumos i left join (select insumo_id, sum(cantidad) st from public.caja_stock_mov group by insumo_id) s on s.insumo_id = i.id
                 where i.local = 'prosegur'), '[]'),
    'movimientos', coalesce((select json_agg(json_build_object('fecha', m.fecha, 'usuario', m.usuario, 'tipo', m.tipo, 'cantidad', m.cantidad, 'motivo', m.motivo,
                   'venta_id', m.venta_id, 'nombre', coalesce(p.nombre, i.nombre), 'unidad', coalesce(i.unidad, 'u')) order by m.fecha desc, m.id desc)
                 from (select * from public.caja_stock_mov where local = 'prosegur' and tipo <> 'venta' order by fecha desc, id desc limit 300) m
                 left join public.caja_productos p on p.id = m.producto_id left join public.caja_insumos i on i.id = m.insumo_id), '[]'));
end $$;

-- Ingreso de mercadería: [{producto_id | insumo_id, cantidad}]
create or replace function public.caja_stock_ingreso(p_token text, p_items jsonb, p_motivo text default '')
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; it jsonb; n int := 0; v_c numeric;
begin
  u := public.caja__permiso(p_token, 'encargado');
  if jsonb_typeof(p_items) <> 'array' then raise exception 'Nada para cargar.'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    v_c := nullif(it->>'cantidad', '')::numeric;
    if v_c is null or v_c = 0 then continue; end if;
    if v_c < 0 then raise exception 'Las cantidades de un ingreso tienen que ser positivas (para restar usá un ajuste o merma).'; end if;
    if nullif(it->>'producto_id', '') is not null then
      if not exists (select 1 from public.caja_productos where id = (it->>'producto_id')::bigint and local = 'prosegur') then raise exception 'Producto inexistente.'; end if;
      insert into public.caja_stock_mov(local, usuario, producto_id, tipo, cantidad, motivo) values ('prosegur', public.caja__quien(u), (it->>'producto_id')::bigint, 'ingreso', v_c, coalesce(trim(p_motivo), ''));
      update public.caja_productos set control_stock = true where id = (it->>'producto_id')::bigint and not control_stock;
    elsif nullif(it->>'insumo_id', '') is not null then
      if not exists (select 1 from public.caja_insumos where id = (it->>'insumo_id')::bigint and local = 'prosegur') then raise exception 'Insumo inexistente.'; end if;
      insert into public.caja_stock_mov(local, usuario, insumo_id, tipo, cantidad, motivo) values ('prosegur', public.caja__quien(u), (it->>'insumo_id')::bigint, 'ingreso', v_c, coalesce(trim(p_motivo), ''));
    else continue; end if;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'No pusiste ninguna cantidad.'; end if;
  return json_build_object('cargados', n);
end $$;

-- Ajuste (conteo real) o merma (se tira/rompe): p_cantidad = stock contado (ajuste) o cantidad perdida (merma)
create or replace function public.caja_stock_ajuste(p_token text, p_producto_id bigint, p_insumo_id bigint, p_tipo text, p_cantidad numeric, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; v_actual numeric; v_delta numeric;
begin
  u := public.caja__permiso(p_token, 'encargado');
  if (p_producto_id is null) = (p_insumo_id is null) then raise exception 'Elegí un producto o un insumo.'; end if;
  if p_tipo not in ('ajuste','merma') then raise exception 'Tipo inválido.'; end if;
  if p_cantidad is null or p_cantidad < 0 then raise exception 'Cantidad inválida.'; end if;
  if coalesce(trim(p_motivo), '') = '' and p_tipo = 'merma' then raise exception 'Poné el motivo de la merma.'; end if;
  select coalesce(sum(cantidad), 0) into v_actual from public.caja_stock_mov where (producto_id = p_producto_id or insumo_id = p_insumo_id);
  v_delta := case when p_tipo = 'ajuste' then p_cantidad - v_actual else -p_cantidad end;
  if v_delta = 0 then return; end if;
  insert into public.caja_stock_mov(local, usuario, producto_id, insumo_id, tipo, cantidad, motivo)
  values ('prosegur', public.caja__quien(u), p_producto_id, p_insumo_id, p_tipo, v_delta,
          coalesce(nullif(trim(p_motivo), ''), case when p_tipo = 'ajuste' then 'Conteo: había ' || trim_scale(v_actual)::text else '' end));
  if p_producto_id is not null then update public.caja_productos set control_stock = true where id = p_producto_id and not control_stock; end if;
end $$;

create or replace function public.caja_stock_config(p_token text, p_producto_id bigint, p_control boolean, p_minimo numeric)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'admin');
  if coalesce(p_minimo, 0) < 0 then raise exception 'El mínimo no puede ser negativo.'; end if;
  update public.caja_productos set control_stock = coalesce(p_control, control_stock), stock_minimo = coalesce(p_minimo, stock_minimo), actualizado = now()
  where id = p_producto_id and local = 'prosegur';
end $$;

create or replace function public.caja_insumo_guardar(p_token text, p_id bigint, p_nombre text, p_unidad text, p_minimo numeric, p_activo boolean default true)
returns json language plpgsql security definer set search_path = public as $$
declare i public.caja_insumos;
begin
  perform public.caja__permiso(p_token, 'admin');
  if coalesce(trim(p_nombre), '') = '' then raise exception 'Falta el nombre del insumo.'; end if;
  if p_unidad not in ('g','ml','u') then raise exception 'Unidad inválida (g, ml o u).'; end if;
  if p_id is null then
    insert into public.caja_insumos(local, nombre, unidad, stock_minimo, activo) values ('prosegur', trim(p_nombre), p_unidad, coalesce(p_minimo, 0), coalesce(p_activo, true)) returning * into i;
  else
    update public.caja_insumos set nombre = trim(p_nombre), unidad = p_unidad, stock_minimo = coalesce(p_minimo, 0), activo = coalesce(p_activo, true)
    where id = p_id and local = 'prosegur' returning * into i;
    if i.id is null then raise exception 'No encontré el insumo.'; end if;
  end if;
  return row_to_json(i);
end $$;

-- Receta de un producto: [{insumo_id, cantidad}] (reemplaza la anterior; lista vacía = sin receta)
create or replace function public.caja_receta_guardar(p_token text, p_producto_id bigint, p_items jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare it jsonb;
begin
  perform public.caja__permiso(p_token, 'admin');
  if not exists (select 1 from public.caja_productos where id = p_producto_id and local = 'prosegur') then raise exception 'No encontré el producto.'; end if;
  delete from public.caja_recetas where producto_id = p_producto_id;
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]')) loop
    if coalesce(nullif(it->>'cantidad', '')::numeric, 0) <= 0 then continue; end if;
    insert into public.caja_recetas(producto_id, insumo_id, cantidad) values (p_producto_id, (it->>'insumo_id')::bigint, (it->>'cantidad')::numeric);
  end loop;
end $$;

-- ---------- retiro de pedidos de la app ----------
create table if not exists public.caja_retiros (
  id            bigint generated always as identity primary key,
  local         text not null default 'prosegur',
  fecha         date not null,
  id_usuario    text not null,              -- usuario de la app de pedidos
  nombre        text not null default '',
  detalle       text not null default '',   -- qué se llevó (plato, postre, bebida)
  entregado     timestamptz not null default now(),
  entregado_por text not null default '',
  unique (local, fecha, id_usuario)
);
alter table public.caja_retiros enable row level security;
revoke all on public.caja_retiros from anon, authenticated;

create or replace function public.caja_retiros_dia(p_token text, p_fecha date)
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'ver');
  return coalesce((select json_agg(json_build_object('id_usuario', id_usuario, 'nombre', nombre, 'entregado', entregado, 'entregado_por', entregado_por) order by entregado)
                   from public.caja_retiros where local = 'prosegur' and fecha = p_fecha), '[]');
end $$;

-- Marca la entrega. Si esa persona ya retiró ese día, no deja entregar de nuevo.
create or replace function public.caja_retiro_marcar(p_token text, p_fecha date, p_id_usuario text, p_nombre text, p_detalle text)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; r public.caja_retiros;
begin
  u := public.caja__permiso(p_token, 'ver');
  if coalesce(trim(p_id_usuario), '') = '' or p_fecha is null then raise exception 'Faltan datos del pedido.'; end if;
  select * into r from public.caja_retiros where local = 'prosegur' and fecha = p_fecha and id_usuario = trim(p_id_usuario);
  if r.id is not null then
    raise exception 'YA RETIRÓ: % se llevó su pedido a las % (entregó %).', r.nombre,
      to_char(r.entregado at time zone 'America/Argentina/Buenos_Aires', 'HH24:MI'), r.entregado_por;
  end if;
  insert into public.caja_retiros(local, fecha, id_usuario, nombre, detalle, entregado_por)
  values ('prosegur', p_fecha, trim(p_id_usuario), left(coalesce(p_nombre, ''), 120), left(coalesce(p_detalle, ''), 400), public.caja__quien(u))
  returning * into r;
  return json_build_object('entregado', r.entregado, 'entregado_por', r.entregado_por);
end $$;

-- Deshacer una entrega marcada por error (encargado)
create or replace function public.caja_retiro_deshacer(p_token text, p_fecha date, p_id_usuario text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'encargado');
  delete from public.caja_retiros where local = 'prosegur' and fecha = p_fecha and id_usuario = trim(p_id_usuario);
end $$;

-- ---------- permisos ----------
revoke all on function public.caja__quien(public.panel_usuarios) from public, anon, authenticated;
revoke all on function public.caja__precio(public.caja_productos, timestamptz) from public, anon, authenticated;
revoke all on function public.caja__turno_abierto(text) from public, anon, authenticated;
revoke all on function public.caja__resumen(bigint) from public, anon, authenticated;
revoke all on function public.caja__stock_bajo(text) from public, anon, authenticated;
revoke all on function public.caja__calcular(jsonb) from public, anon, authenticated;
revoke all on function public.caja__insertar_venta(bigint, text, text, jsonb, numeric, text, text) from public, anon, authenticated;
grant execute on function public.caja_turno_estado(text) to anon, authenticated;
grant execute on function public.caja_turno_abrir(text, numeric) to anon, authenticated;
grant execute on function public.caja_movimiento(text, text, numeric, text) to anon, authenticated;
grant execute on function public.caja_turno_cerrar(text, numeric, text, numeric, int, text) to anon, authenticated;
grant execute on function public.caja_dia_sin_movimientos(text, text) to anon, authenticated;
grant execute on function public.caja_turno_foto_posnet(text, bigint) to anon, authenticated;
grant execute on function public.caja_turno_resumen(text, bigint) to anon, authenticated;
grant execute on function public.caja_turno_mail_registrar(text, bigint, text, text[]) to anon, authenticated;
grant execute on function public.caja_turnos_listar(text, int) to anon, authenticated;
grant execute on function public.caja_venta_registrar(text, jsonb, text, numeric, numeric, text, jsonb) to anon, authenticated;
grant execute on function public.caja_ventas_turno(text, bigint) to anon, authenticated;
grant execute on function public.caja_venta_anular(text, bigint, text) to anon, authenticated;
grant execute on function public.caja_config_leer(text) to anon, authenticated;
grant execute on function public.caja_config_mail(text, text[]) to anon, authenticated;
grant execute on function public.caja_stock(text) to anon, authenticated;
grant execute on function public.caja_stock_ingreso(text, jsonb, text) to anon, authenticated;
grant execute on function public.caja_stock_ajuste(text, bigint, bigint, text, numeric, text) to anon, authenticated;
grant execute on function public.caja_stock_config(text, bigint, boolean, numeric) to anon, authenticated;
grant execute on function public.caja_insumo_guardar(text, bigint, text, text, numeric, boolean) to anon, authenticated;
grant execute on function public.caja_receta_guardar(text, bigint, jsonb) to anon, authenticated;
grant execute on function public.caja_retiros_dia(text, date) to anon, authenticated;
grant execute on function public.caja_retiro_marcar(text, date, text, text, text) to anon, authenticated;
grant execute on function public.caja_retiro_deshacer(text, date, text) to anon, authenticated;

notify pgrst, 'reload schema';
