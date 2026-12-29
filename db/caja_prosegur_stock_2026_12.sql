-- EASY LUNCH · Local Prosegur — Stock desde la caja (29/12/2026)
--  * Nuevo tipo de movimiento: 'consumo' (consumo del personal). 'merma' = desperdicio.
--  * Columnas nuevas en caja_stock_mov: persona (quién consumió), unidades (lo que se registró, para informes)
--    y precio_unit (precio de lista del producto en ese momento, para valorizar desperdicios y consumos).
--  * Cualquier usuario de la caja puede cargar ingresos, desperdicios y consumos. El conteo (ajuste) sigue siendo
--    del encargado.
--  * Desperdicio o consumo de un producto con receta (cafetería) descuenta también sus insumos, igual que una venta.
--  * Si el producto no tiene control de stock, el movimiento queda registrado para el informe pero no mueve stock.
-- Se puede correr más de una vez.

alter table public.caja_stock_mov add column if not exists persona text not null default '';
alter table public.caja_stock_mov add column if not exists unidades numeric(12,3);
alter table public.caja_stock_mov add column if not exists precio_unit numeric(12,2);

do $$ declare c text; begin
  for c in select conname from pg_constraint
           where conrelid = 'public.caja_stock_mov'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%ingreso%' loop
    execute format('alter table public.caja_stock_mov drop constraint %I', c);
  end loop;
end $$;
alter table public.caja_stock_mov add constraint caja_stock_mov_tipo_check
  check (tipo in ('ingreso','venta','anulacion','ajuste','merma','consumo'));

create index if not exists caja_stock_mov_fecha on public.caja_stock_mov (local, fecha desc);

-- Ingreso de mercadería: ahora lo puede cargar cualquier usuario de la caja
create or replace function public.caja_stock_ingreso(p_token text, p_items jsonb, p_motivo text default '')
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; it jsonb; n int := 0; v_c numeric;
begin
  u := public.caja__permiso(p_token, 'ver');
  if jsonb_typeof(p_items) <> 'array' then raise exception 'Nada para cargar.'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    v_c := nullif(it->>'cantidad', '')::numeric;
    if v_c is null or v_c = 0 then continue; end if;
    if v_c < 0 then raise exception 'Las cantidades de un ingreso tienen que ser positivas (para restar usá desperdicio o conteo).'; end if;
    if nullif(it->>'producto_id', '') is not null then
      if not exists (select 1 from public.caja_productos where id = (it->>'producto_id')::bigint and local = 'prosegur') then raise exception 'Producto inexistente.'; end if;
      insert into public.caja_stock_mov(local, usuario, producto_id, tipo, cantidad, unidades, motivo)
      values ('prosegur', public.caja__quien(u), (it->>'producto_id')::bigint, 'ingreso', v_c, v_c, coalesce(trim(p_motivo), ''));
      update public.caja_productos set control_stock = true where id = (it->>'producto_id')::bigint and not control_stock;
    elsif nullif(it->>'insumo_id', '') is not null then
      if not exists (select 1 from public.caja_insumos where id = (it->>'insumo_id')::bigint and local = 'prosegur') then raise exception 'Insumo inexistente.'; end if;
      insert into public.caja_stock_mov(local, usuario, insumo_id, tipo, cantidad, unidades, motivo)
      values ('prosegur', public.caja__quien(u), (it->>'insumo_id')::bigint, 'ingreso', v_c, v_c, coalesce(trim(p_motivo), ''));
    else continue; end if;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'No pusiste ninguna cantidad.'; end if;
  return json_build_object('cargados', n);
end $$;

-- Desperdicio ('merma') o consumo del personal ('consumo'): [{producto_id | insumo_id, cantidad}]
create or replace function public.caja_stock_baja(p_token text, p_tipo text, p_items jsonb, p_motivo text default '', p_persona text default '')
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; it jsonb; n int := 0; v_c numeric; p public.caja_productos; r record; v_pr numeric;
        v_mot text := coalesce(trim(p_motivo), ''); v_per text := coalesce(trim(p_persona), ''); v_valor numeric := 0;
begin
  u := public.caja__permiso(p_token, 'ver');
  if p_tipo not in ('merma','consumo') then raise exception 'Tipo inválido.'; end if;
  if p_tipo = 'merma' and v_mot = '' then raise exception 'Poné el motivo del desperdicio.'; end if;
  if p_tipo = 'consumo' and v_per = '' then raise exception 'Poné quién lo consumió.'; end if;
  if jsonb_typeof(p_items) <> 'array' then raise exception 'Nada para cargar.'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    v_c := nullif(it->>'cantidad', '')::numeric;
    if v_c is null or v_c = 0 then continue; end if;
    if v_c < 0 then raise exception 'Las cantidades tienen que ser positivas.'; end if;
    if nullif(it->>'producto_id', '') is not null then
      select * into p from public.caja_productos where id = (it->>'producto_id')::bigint and local = 'prosegur';
      if p.id is null then raise exception 'Producto inexistente.'; end if;
      select lista into v_pr from public.caja__precio(p, now());
      insert into public.caja_stock_mov(local, usuario, producto_id, tipo, cantidad, unidades, precio_unit, motivo, persona)
      values ('prosegur', public.caja__quien(u), p.id, p_tipo, case when p.control_stock then -v_c else 0 end, v_c, v_pr, v_mot, v_per);
      v_valor := v_valor + coalesce(v_pr, 0) * v_c;
      for r in select * from public.caja_recetas where producto_id = p.id loop
        insert into public.caja_stock_mov(local, usuario, insumo_id, tipo, cantidad, unidades, motivo, persona)
        values ('prosegur', public.caja__quien(u), r.insumo_id, p_tipo, -(r.cantidad * v_c), r.cantidad * v_c,
                p.nombre || case when v_mot <> '' then ' · ' || v_mot else '' end, v_per);
      end loop;
    elsif nullif(it->>'insumo_id', '') is not null then
      if not exists (select 1 from public.caja_insumos where id = (it->>'insumo_id')::bigint and local = 'prosegur') then raise exception 'Insumo inexistente.'; end if;
      insert into public.caja_stock_mov(local, usuario, insumo_id, tipo, cantidad, unidades, motivo, persona)
      values ('prosegur', public.caja__quien(u), (it->>'insumo_id')::bigint, p_tipo, -v_c, v_c, v_mot, v_per);
    else continue; end if;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'No pusiste ninguna cantidad.'; end if;
  return json_build_object('cargados', n, 'valor', v_valor);
end $$;

-- Datos para la pantalla Stock de la caja: productos, insumos, movimientos (sin ventas) y resumen desde p_desde
create or replace function public.caja_stock_caja(p_token text, p_desde date default null)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.panel_usuarios; v_desde date := coalesce(p_desde, (now() at time zone 'America/Argentina/Buenos_Aires')::date - 6);
        v_ts timestamptz;
begin
  u := public.caja__permiso(p_token, 'ver');
  v_ts := v_desde::timestamp at time zone 'America/Argentina/Buenos_Aires';
  return json_build_object(
    'desde', v_desde,
    'encargado', u.es_admin or ('prosegur-precios' = any(u.tarjetas)),
    'productos', coalesce((select json_agg(json_build_object('id', p.id, 'nombre', p.nombre, 'categoria', p.categoria, 'tipo', p.tipo,
                   'control_stock', p.control_stock, 'stock_minimo', p.stock_minimo, 'stock', coalesce(s.st, 0), 'precio', pr.lista,
                   'receta', exists (select 1 from public.caja_recetas r where r.producto_id = p.id))
                   order by p.categoria, p.nombre)
                 from public.caja_productos p
                 cross join lateral public.caja__precio(p, now()) pr
                 left join (select producto_id, sum(cantidad) st from public.caja_stock_mov group by producto_id) s on s.producto_id = p.id
                 where p.local = 'prosegur' and p.activo and (p.origen = 'local' or p.en_app)
                   and coalesce(p.categoria, '') !~* '^(combos|promo)'), '[]'),
    'insumos', coalesce((select json_agg(json_build_object('id', i.id, 'nombre', i.nombre, 'unidad', i.unidad, 'stock_minimo', i.stock_minimo,
                   'stock', coalesce(s.st, 0)) order by i.nombre)
                 from public.caja_insumos i
                 left join (select insumo_id, sum(cantidad) st from public.caja_stock_mov group by insumo_id) s on s.insumo_id = i.id
                 where i.local = 'prosegur' and i.activo), '[]'),
    'movimientos', coalesce((select json_agg(json_build_object('id', m.id, 'fecha', m.fecha, 'usuario', m.usuario, 'tipo', m.tipo,
                   'cantidad', m.cantidad, 'unidades', coalesce(m.unidades, abs(m.cantidad)), 'precio', m.precio_unit,
                   'motivo', m.motivo, 'persona', m.persona, 'nombre', coalesce(p.nombre, i.nombre), 'unidad', coalesce(i.unidad, 'u'),
                   'insumo', m.insumo_id is not null) order by m.fecha desc, m.id desc)
                 from (select * from public.caja_stock_mov
                       where local = 'prosegur' and tipo <> 'venta' and fecha >= v_ts
                         and not (insumo_id is not null and tipo in ('merma','consumo') and exists (
                               select 1 from public.caja_stock_mov x where x.local = 'prosegur' and x.producto_id is not null and x.tipo = caja_stock_mov.tipo
                                 and x.fecha = caja_stock_mov.fecha and x.usuario = caja_stock_mov.usuario))
                       order by fecha desc, id desc limit 400) m
                 left join public.caja_productos p on p.id = m.producto_id
                 left join public.caja_insumos i on i.id = m.insumo_id), '[]'),
    'resumen', coalesce((select json_object_agg(t.tipo, json_build_object('unidades', t.u, 'valor', t.v))
                 from (select tipo, sum(coalesce(unidades, abs(cantidad))) u, sum(coalesce(unidades, abs(cantidad)) * coalesce(precio_unit, 0)) v
                       from public.caja_stock_mov
                       where local = 'prosegur' and fecha >= v_ts and producto_id is not null and tipo in ('merma','consumo')
                       group by tipo) t), '{}'::json));
end $$;

revoke all on function public.caja_stock_baja(text, text, jsonb, text, text) from public;
revoke all on function public.caja_stock_caja(text, date) from public;
grant execute on function public.caja_stock_ingreso(text, jsonb, text) to anon, authenticated;
grant execute on function public.caja_stock_baja(text, text, jsonb, text, text) to anon, authenticated;
grant execute on function public.caja_stock_caja(text, date) to anon, authenticated;
