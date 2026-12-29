-- EASY LUNCH · Local Prosegur — La caja abre con el saldo del cierre anterior (29/12/2026)
--  * Saldo anterior = efectivo contado en el último cierre.
--  * Al abrir, el fondo inicial es ese saldo. Solo el encargado (o un admin) puede abrir con otro monto, y queda anotado.
--  * El día "sin movimientos" arrastra el saldo (antes ponía 0 y cortaba la cadena).
-- Se puede correr más de una vez.

alter table public.caja_turnos add column if not exists fondo_nota text not null default '';

create or replace function public.caja__saldo_anterior(p_local text)
returns numeric language sql stable security definer set search_path = public as $$
  select efectivo_contado from public.caja_turnos
  where local = p_local and cerrado is not null and efectivo_contado is not null
  order by cerrado desc, id desc limit 1;
$$;
revoke all on function public.caja__saldo_anterior(text) from public, anon, authenticated;

create or replace function public.caja_turno_estado(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos;
begin
  u := public.caja__permiso(p_token, 'ver');
  t := public.caja__turno_abierto('prosegur');
  if t.id is null then
    return json_build_object('abierto', false, 'saldo_anterior', public.caja__saldo_anterior('prosegur'),
                             'puede_corregir', u.es_admin or ('prosegur-precios' = any(u.tarjetas)));
  end if;
  return json_build_object('abierto', true, 'resumen', public.caja__resumen(t.id));
end $$;

create or replace function public.caja_turno_abrir(p_token text, p_fondo numeric)
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; t public.caja_turnos; v_ant numeric; v_fondo numeric; v_nota text := '';
begin
  u := public.caja__permiso(p_token, 'ver');
  if coalesce(p_fondo, 0) < 0 then raise exception 'El fondo inicial no puede ser negativo.'; end if;
  if (public.caja__turno_abierto('prosegur')).id is not null then raise exception 'La caja ya está abierta.'; end if;
  v_ant := public.caja__saldo_anterior('prosegur');
  v_fondo := coalesce(p_fondo, v_ant, 0);
  if v_ant is not null and v_fondo <> v_ant then
    if not (u.es_admin or ('prosegur-precios' = any(u.tarjetas))) then
      raise exception 'La caja arranca con el saldo del cierre anterior (%). Si no coincide con lo que hay, avisale al encargado.', public.caja__plata(v_ant);
    end if;
    v_nota := 'Fondo corregido al abrir por ' || public.caja__quien(u) || ': el cierre anterior dejó ' || public.caja__plata(v_ant)
              || ' y se abrió con ' || public.caja__plata(v_fondo) || '.';
  end if;
  insert into public.caja_turnos(local, abierto_por, fondo_inicial, fondo_nota)
  values ('prosegur', public.caja__quien(u), v_fondo, v_nota) returning * into t;
  return json_build_object('abierto', true, 'resumen', public.caja__resumen(t.id));
end $$;

-- Día sin movimientos: arrastra el saldo anterior (fondo = contado = saldo)
create or replace function public.caja_dia_sin_movimientos(p_token text, p_notas text default '')
returns json language plpgsql security definer set search_path = public as $$
declare u public.panel_usuarios; v_id bigint; r jsonb; v_ant numeric;
begin
  u := public.caja__permiso(p_token, 'ver');
  if (public.caja__turno_abierto('prosegur')).id is not null then
    raise exception 'La caja está abierta: cerrala con "Cerrar caja".';
  end if;
  v_ant := coalesce(public.caja__saldo_anterior('prosegur'), 0);
  insert into public.caja_turnos(local, abierto, abierto_por, fondo_inicial, cerrado, cerrado_por, efectivo_contado, notas, sin_movimientos)
  values ('prosegur', now(), public.caja__quien(u), v_ant, now(), public.caja__quien(u), v_ant, coalesce(trim(p_notas), ''), true)
  returning id into v_id;
  r := public.caja__resumen(v_id) || jsonb_build_object('stock_bajo', public.caja__stock_bajo('prosegur'));
  update public.caja_turnos set resumen = r where id = v_id;
  return json_build_object('turno', v_id, 'resumen', r);
end $$;

grant execute on function public.caja_turno_estado(text) to anon, authenticated;
grant execute on function public.caja_turno_abrir(text, numeric) to anon, authenticated;
grant execute on function public.caja_dia_sin_movimientos(text, text) to anon, authenticated;
