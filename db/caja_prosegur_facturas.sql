-- =====================================================================
-- EASY LUNCH · Local Prosegur — facturación electrónica (ARCA) a través de TusFacturasAPP
-- Correr en Supabase → SQL Editor → Run, DESPUÉS de caja_prosegur_ventas.sql. Se puede volver a correr.
--
-- Cada venta pagada genera una Factura B a consumidor final (o a nombre de quien la pida, con DNI).
-- Si una venta facturada se anula, se emite la Nota de Crédito B asociada.
-- La caja nunca deja de vender: si TusFacturas no responde o se quedó sin cupo, la factura queda
-- "pendiente" y se reintenta sola (la caja revisa cada 5 minutos y hay un botón para reintentar).
-- Las claves de TusFacturas están en Vercel (TUSFACTURAS_APIKEY / APITOKEN / USERTOKEN), nunca acá.
-- =====================================================================

create table if not exists public.caja_facturas (
  id             bigint generated always as identity primary key,
  local          text not null default 'prosegur',
  venta_id       bigint not null references public.caja_ventas(id),
  tipo           text not null check (tipo in ('FACTURA B','NOTA DE CREDITO B')),
  estado         text not null default 'pendiente' check (estado in ('pendiente','emitida','error')),
  punto_venta    text,
  numero         text,
  cae            text,
  cae_vto        text,
  pdf_url        text,
  total          numeric(12,2),
  cliente        jsonb not null default '{}',   -- {documento_tipo, documento_nro, razon_social, email}
  intentos       int not null default 0,
  error          text not null default '',
  respuesta      jsonb,                          -- respuesta de TusFacturas (sin claves)
  mail_enviado   text,
  creado         timestamptz not null default now(),
  emitido        timestamptz,
  ultimo_intento timestamptz,
  unique (venta_id, tipo)
);
create index if not exists caja_facturas_estado on public.caja_facturas (local, estado, creado desc);
alter table public.caja_facturas enable row level security;
revoke all on public.caja_facturas from anon, authenticated;

-- Configuración: arranca APAGADA hasta tener el punto de venta y las claves.
-- {activo, modo: 'todas' | 'a_pedido', punto_venta: '0002', cupo_mensual: 3000, medios: {efectivo, qr, tarjeta}}
-- "medios": qué formas de cobro se facturan (las que no, se cobran sin factura).
insert into public.caja_config(local, clave, valor)
values ('prosegur', 'facturacion', '{"activo":false,"modo":"todas","punto_venta":"","cupo_mensual":3000}')
on conflict (local, clave) do nothing;

-- ---------- datos para armar el comprobante (los pide la función de Vercel con la sesión de la caja) ----------
create or replace function public.caja_factura_datos(p_token text, p_venta bigint)
returns json language plpgsql stable security definer set search_path = public as $$
declare v public.caja_ventas;
begin
  perform public.caja__permiso(p_token, 'ver');
  select * into v from public.caja_ventas where id = p_venta and local = 'prosegur';
  if v.id is null then raise exception 'No encontré la venta.'; end if;
  return json_build_object(
    'config', (select valor from public.caja_config where local = 'prosegur' and clave = 'facturacion'),
    'venta', json_build_object('id', v.id, 'fecha', v.fecha, 'medio', v.medio, 'estado', v.estado, 'subtotal', v.subtotal,
              'descuento', v.descuento, 'total', v.total),
    'items', coalesce((select json_agg(json_build_object('nombre', i.nombre, 'cantidad', i.cantidad, 'precio_unit', i.precio_unit,
              'total', i.total, 'iva', i.iva, 'producto_id', i.producto_id) order by i.id) from public.caja_venta_items i where i.venta_id = v.id), '[]'),
    'facturas', coalesce((select json_agg(row_to_json(f) order by f.id) from public.caja_facturas f where f.venta_id = v.id), '[]'));
end $$;

-- Guarda el resultado de un intento (lo llama la función de Vercel). p_datos: {estado, punto_venta, numero, cae, cae_vto,
-- pdf_url, total, cliente, error, respuesta}
create or replace function public.caja_factura_guardar(p_token text, p_venta bigint, p_tipo text, p_datos jsonb)
returns json language plpgsql security definer set search_path = public as $$
declare f public.caja_facturas;
begin
  perform public.caja__permiso(p_token, 'ver');
  if p_tipo not in ('FACTURA B','NOTA DE CREDITO B') then raise exception 'Tipo de comprobante inválido.'; end if;
  insert into public.caja_facturas(local, venta_id, tipo) values ('prosegur', p_venta, p_tipo)
  on conflict (venta_id, tipo) do nothing;
  update public.caja_facturas set
    estado = case when estado = 'emitida' then 'emitida' else coalesce(p_datos->>'estado', estado) end,
    punto_venta = coalesce(p_datos->>'punto_venta', punto_venta), numero = coalesce(p_datos->>'numero', numero),
    cae = coalesce(p_datos->>'cae', cae), cae_vto = coalesce(p_datos->>'cae_vto', cae_vto), pdf_url = coalesce(p_datos->>'pdf_url', pdf_url),
    total = coalesce(nullif(p_datos->>'total', '')::numeric, total), cliente = coalesce(p_datos->'cliente', cliente),
    error = coalesce(p_datos->>'error', ''), respuesta = coalesce(p_datos->'respuesta', respuesta),
    intentos = intentos + case when p_datos ? 'intento' then 1 else 0 end, ultimo_intento = case when p_datos ? 'intento' then now() else ultimo_intento end,
    emitido = case when p_datos->>'estado' = 'emitida' and emitido is null then now() else emitido end,
    mail_enviado = coalesce(p_datos->>'mail_enviado', mail_enviado)
  where venta_id = p_venta and tipo = p_tipo
  returning * into f;
  return row_to_json(f);
end $$;

-- Lo que falta emitir: facturas de ventas pagadas (si la facturación está activa en modo "todas", o si ya se
-- pidió y quedó pendiente) y notas de crédito de ventas anuladas que tenían factura emitida. Últimos 20 días.
create or replace function public.caja_facturas_pendientes(p_token text, p_limite int default 10)
returns json language plpgsql stable security definer set search_path = public as $$
declare v_cfg jsonb;
begin
  perform public.caja__permiso(p_token, 'ver');
  select valor into v_cfg from public.caja_config where local = 'prosegur' and clave = 'facturacion';
  if coalesce((v_cfg->>'activo')::boolean, false) = false then return '[]'; end if;
  return coalesce((select json_agg(x order by x.fecha) from (
    select v.id venta_id, 'FACTURA B' tipo, v.fecha from public.caja_ventas v
    left join public.caja_facturas f on f.venta_id = v.id and f.tipo = 'FACTURA B'
    where v.local = 'prosegur' and v.estado = 'pagada' and v.fecha > now() - interval '20 days'
      -- solo ventas hechas desde que se prendió la facturación (no factura para atrás)
      and v.fecha >= coalesce(nullif(v_cfg->>'activo_desde', '')::timestamptz, now())
      and coalesce((v_cfg->'medios'->>v.medio)::boolean, true)
      and (f.id is null and coalesce(v_cfg->>'modo', 'todas') = 'todas' or f.estado in ('pendiente','error'))
      and (f.ultimo_intento is null or f.ultimo_intento < now() - interval '4 minutes')
    union all
    select v.id, 'NOTA DE CREDITO B', v.anulada_fecha from public.caja_ventas v
    join public.caja_facturas f on f.venta_id = v.id and f.tipo = 'FACTURA B' and f.estado = 'emitida'
    left join public.caja_facturas nc on nc.venta_id = v.id and nc.tipo = 'NOTA DE CREDITO B'
    where v.local = 'prosegur' and v.estado = 'anulada' and (nc.id is null or nc.estado in ('pendiente','error'))
      and (nc.ultimo_intento is null or nc.ultimo_intento < now() - interval '4 minutes')
    order by 3 limit greatest(1, least(coalesce(p_limite, 10), 30))) x), '[]');
end $$;

-- Para el panel (encargado): comprobantes de un período, uso del cupo y configuración
create or replace function public.caja_facturas_listar(p_token text, p_desde date, p_hasta date)
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'encargado');
  return json_build_object(
    'config', (select valor from public.caja_config where local = 'prosegur' and clave = 'facturacion'),
    'uso_30_dias', (select count(*) from public.caja_facturas where local = 'prosegur' and ultimo_intento > now() - interval '30 days'),
    'intentos_30_dias', (select coalesce(sum(intentos), 0) from public.caja_facturas where local = 'prosegur' and ultimo_intento > now() - interval '30 days'),
    'pendientes', (select count(*) from public.caja_facturas where local = 'prosegur' and estado <> 'emitida'),
    'lista', coalesce((select json_agg(json_build_object('id', f.id, 'venta_id', f.venta_id, 'tipo', f.tipo, 'estado', f.estado,
        'punto_venta', f.punto_venta, 'numero', f.numero, 'cae', f.cae, 'pdf_url', f.pdf_url, 'total', coalesce(f.total, v.total),
        'cliente', f.cliente, 'error', f.error, 'intentos', f.intentos, 'creado', f.creado, 'emitido', f.emitido, 'mail_enviado', f.mail_enviado,
        'venta_fecha', v.fecha, 'venta_estado', v.estado) order by f.creado desc)
      from public.caja_facturas f join public.caja_ventas v on v.id = f.venta_id
      where f.local = 'prosegur' and (v.fecha at time zone 'America/Argentina/Buenos_Aires')::date between p_desde and p_hasta), '[]'));
end $$;

create or replace function public.caja_facturacion_config_guardar(p_token text, p_datos jsonb)
returns json language plpgsql security definer set search_path = public as $$
declare v jsonb; v_pv text; v_ant jsonb;
begin
  perform public.caja__permiso(p_token, 'admin');
  select valor into v_ant from public.caja_config where local = 'prosegur' and clave = 'facturacion';
  v_pv := regexp_replace(coalesce(p_datos->>'punto_venta', ''), '\D', '', 'g');
  if coalesce((p_datos->>'activo')::boolean, false) and v_pv = '' then raise exception 'Para activar la facturación falta el número de punto de venta.'; end if;
  v := jsonb_build_object('activo', coalesce((p_datos->>'activo')::boolean, false),
         'modo', case when p_datos->>'modo' = 'a_pedido' then 'a_pedido' else 'todas' end,
         'punto_venta', case when v_pv = '' then '' else lpad(v_pv, 4, '0') end,
         'cupo_mensual', greatest(0, coalesce(nullif(p_datos->>'cupo_mensual', '')::int, 3000)),
         'medios', jsonb_build_object('efectivo', coalesce((p_datos->'medios'->>'efectivo')::boolean, true),
                                      'qr', coalesce((p_datos->'medios'->>'qr')::boolean, true),
                                      'tarjeta', coalesce((p_datos->'medios'->>'tarjeta')::boolean, true)),
         -- desde cuándo factura: se marca al prenderla (y se mantiene mientras siga prendida)
         'activo_desde', case when coalesce((p_datos->>'activo')::boolean, false) = false then null
                              when coalesce((v_ant->>'activo')::boolean, false) and v_ant->>'activo_desde' is not null then v_ant->>'activo_desde'
                              else to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') end);
  insert into public.caja_config(local, clave, valor) values ('prosegur', 'facturacion', v)
  on conflict (local, clave) do update set valor = excluded.valor;
  return v;
end $$;

-- Estado de facturación de las ventas del turno (para la caja)
create or replace function public.caja_facturas_turno(p_token text, p_turno bigint)
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.caja__permiso(p_token, 'ver');
  return coalesce((select json_object_agg(f.venta_id || '|' || f.tipo, json_build_object('estado', f.estado, 'numero', f.numero,
            'punto_venta', f.punto_venta, 'pdf_url', f.pdf_url, 'error', f.error, 'cae', f.cae))
    from public.caja_facturas f join public.caja_ventas v on v.id = f.venta_id where v.turno_id = p_turno), '{}');
end $$;

-- Para la caja: si se factura y cómo
create or replace function public.caja_facturacion_estado(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  perform public.caja__permiso(p_token, 'ver');
  select valor into v from public.caja_config where local = 'prosegur' and clave = 'facturacion';
  return json_build_object('activo', coalesce((v->>'activo')::boolean, false), 'modo', coalesce(v->>'modo', 'todas'), 'activo_desde', v->>'activo_desde',
    'medios', coalesce(v->'medios', '{"efectivo":true,"qr":true,"tarjeta":true}'));
end $$;
grant execute on function public.caja_facturacion_estado(text) to anon, authenticated;
grant execute on function public.caja_factura_datos(text, bigint) to anon, authenticated;
grant execute on function public.caja_factura_guardar(text, bigint, text, jsonb) to anon, authenticated;
grant execute on function public.caja_facturas_pendientes(text, int) to anon, authenticated;
grant execute on function public.caja_facturas_listar(text, date, date) to anon, authenticated;
grant execute on function public.caja_facturacion_config_guardar(text, jsonb) to anon, authenticated;
grant execute on function public.caja_facturas_turno(text, bigint) to anon, authenticated;

notify pgrst, 'reload schema';
