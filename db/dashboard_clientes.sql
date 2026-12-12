-- =====================================================================
-- EASY LUNCH · Dashboard para clientes (consumos por empresa)
-- Correr UNA vez en Supabase → SQL Editor → New query → Run.
-- Se puede volver a correr sin romper nada (no borra usuarios ni datos).
--
-- Qué guarda:
--  * dash_consumos: una fila por pedido entregado (o programado) YA con las modificaciones aplicadas
--    (la misma cuenta que usa Facturación). La publica Apps Script (Dashboard.gs) desde Modificaciones.
--  * dash_cambios: los cambios cargados (bajas, altas, cambios de plato/día/sede…), para el historial.
--  * dash_empresas: empresas del sistema (id, nombre, grupo, empleados registrados).
--  * dash_usuarios / dash_sesiones: usuarios de los clientes (de una empresa o globales, de varias).
--
-- Seguridad:
--  * Todas las tablas tienen RLS activado y NINGUNA política: con la clave pública no se pueden leer
--    ni escribir directo. Solo a través de las funciones dash_* de abajo.
--  * Un usuario cliente solo recibe los datos de SUS empresas (se controla adentro de la base).
--  * Contraseñas con bcrypt, sesiones de 30 días, bloqueo de 10 min tras 5 intentos fallidos.
--  * Los usuarios cliente los crea un administrador del panel (mismo login del panel: panel_usuarios).
--  * Apps Script publica con una clave propia (dash_config → clave_publicacion), que se guarda en
--    las Propiedades del script como DASH_CLAVE. Al final de este archivo hay un SELECT que la muestra.
-- Requiere que ya esté instalado panel_usuarios.sql (usuarios del panel).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------- tablas
create table if not exists public.dash_config (
  k text primary key,
  v text not null
);

create table if not exists public.dash_empresas (
  id          text primary key,
  nombre      text not null,
  grupo       text not null default '',
  empleados   int  not null default 0,
  prueba      boolean not null default false,
  actualizado timestamptz not null default now()
);

create table if not exists public.dash_consumos (
  id       bigserial primary key,
  fecha    date not null,
  emp_id   text not null,            -- empresa de la persona (a la que se le factura)
  sede_id  text not null default '', -- empresa/sede donde se entregó (cambia con un cambio de sede)
  sede     text not null default '',
  uid      text not null,            -- id de usuario del sistema (o T… si es temporal)
  persona  text not null default '',
  dni      text not null default '',
  plato    text not null default '',
  cat      text not null default '',
  postre   text not null default '',
  bebida   text not null default '',
  estado   text not null default '', -- '' | alta | cambio | dia | sede
  imp      numeric not null default 0, -- importe sin IVA (precios de Facturación; 0 si no hay precio o es feriado)
  feriado  boolean not null default false
);
create index if not exists dash_consumos_emp_fecha on public.dash_consumos (emp_id, fecha);
create index if not exists dash_consumos_sede_fecha on public.dash_consumos (sede_id, fecha);
create index if not exists dash_consumos_fecha on public.dash_consumos (fecha);

create table if not exists public.dash_cambios (
  id       text primary key,          -- id de la modificación (M…)
  creado   timestamptz,
  fecha    date not null,             -- día afectado
  emp_id   text not null,
  uid      text not null default '',
  persona  text not null default '',
  tipo     text not null default '',
  detalle  text not null default '',
  sede_id  text not null default '',  -- sede destino (cambio de sede)
  sede     text not null default '',
  origen   text not null default ''   -- quién lo cargó: Easy Lunch / autogestión
);
create index if not exists dash_cambios_emp_fecha on public.dash_cambios (emp_id, fecha);
create index if not exists dash_cambios_sede_fecha on public.dash_cambios (sede_id, fecha);

create table if not exists public.dash_usuarios (
  id               uuid primary key default gen_random_uuid(),
  email            text not null unique,
  nombre           text not null default '',
  pass_hash        text not null,
  tipo             text not null default 'empresa' check (tipo in ('empresa', 'global')),
  empresas         text[] not null default '{}',  -- ids de empresa que puede ver
  todas            boolean not null default false, -- global con acceso a todas las empresas
  ver_importes     boolean not null default true,
  activo           boolean not null default true,
  nota             text not null default '',
  intentos         int not null default 0,
  bloqueado_hasta  timestamptz,
  ultimo_ingreso   timestamptz,
  ingresos         int not null default 0,
  debe_cambiar     boolean not null default true,  -- primera vez: se le pide elegir su contraseña
  creado           timestamptz not null default now(),
  actualizado      timestamptz not null default now()
);

create table if not exists public.dash_sesiones (
  token      text primary key,
  usuario_id uuid not null references public.dash_usuarios(id) on delete cascade,
  creada     timestamptz not null default now(),
  vence      timestamptz not null default now() + interval '30 days'
);

alter table public.dash_config   enable row level security;
alter table public.dash_empresas enable row level security;
alter table public.dash_consumos enable row level security;
alter table public.dash_cambios  enable row level security;
alter table public.dash_usuarios enable row level security;
alter table public.dash_sesiones enable row level security;
revoke all on public.dash_config, public.dash_empresas, public.dash_consumos, public.dash_cambios,
              public.dash_usuarios, public.dash_sesiones from anon, authenticated;

-- clave para que Apps Script publique (se genera una sola vez)
insert into public.dash_config(k, v) values ('clave_publicacion', encode(extensions.gen_random_bytes(24), 'hex'))
on conflict (k) do nothing;

-- ---------------------------------------------------------------- helpers internos
create or replace function public.dash__empresas_json(p_ids text[], p_todas boolean)
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', e.id, 'nombre', e.nombre, 'grupo', e.grupo, 'empleados', e.empleados)
                  order by e.grupo, e.nombre), '[]'::json)
  from public.dash_empresas e
  where not e.prueba and (p_todas or e.id = any(coalesce(p_ids, '{}')));
$$;

create or replace function public.dash__info(u public.dash_usuarios)
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'id', u.id, 'email', u.email, 'nombre', u.nombre, 'tipo', u.tipo, 'empresas', u.empresas,
    'todas', u.todas, 'ver_importes', u.ver_importes, 'activo', u.activo, 'nota', u.nota,
    'ultimo_ingreso', u.ultimo_ingreso, 'ingresos', u.ingresos, 'debe_cambiar', u.debe_cambiar, 'creado', u.creado);
$$;

create or replace function public.dash__nueva_sesion(p_id uuid)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare t text;
begin
  t := encode(extensions.gen_random_bytes(32), 'hex');
  insert into public.dash_sesiones(token, usuario_id) values (t, p_id);
  delete from public.dash_sesiones where vence < now();
  update public.dash_usuarios set ultimo_ingreso = now(), ingresos = ingresos + 1, intentos = 0, bloqueado_hasta = null where id = p_id;
  return t;
end $$;

create or replace function public.dash__usuario_de(p_token text)
returns public.dash_usuarios language sql stable security definer set search_path = public as $$
  select u.* from public.dash_sesiones s
  join public.dash_usuarios u on u.id = s.usuario_id
  where s.token = p_token and s.vence > now() and u.activo
  limit 1;
$$;

-- Quién pide los datos: un usuario cliente, o un administrador del panel (ve todas las empresas, "ver como").
-- Devuelve {modo, nombre, email, empresas (ids) | null = todas, ver_importes, debe_cambiar}
create or replace function public.dash__acceso(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
declare u public.dash_usuarios; a public.panel_usuarios;
begin
  if coalesce(p_token, '') = '' then return null; end if;
  u := public.dash__usuario_de(p_token);
  if u.id is not null then
    return json_build_object('modo', 'cliente', 'nombre', u.nombre, 'email', u.email, 'tipo', u.tipo,
      'todas', u.todas, 'empresas', case when u.todas then null else to_json(u.empresas) end,
      'ver_importes', u.ver_importes, 'debe_cambiar', u.debe_cambiar);
  end if;
  a := public.panel__usuario_de(p_token);
  if a.id is not null and a.es_admin then
    return json_build_object('modo', 'admin', 'nombre', coalesce(nullif(a.nombre, ''), a.usuario), 'email', a.usuario,
      'tipo', 'global', 'todas', true, 'empresas', null, 'ver_importes', true, 'debe_cambiar', false);
  end if;
  return null;
end $$;

-- Un cambio de sede entrante (gente de otra empresa que ese día comió en mi sede) solo se muestra si las dos
-- empresas son del mismo grupo (ej. Promecor Ocampo → Promecor Uruguay). Entre empresas distintas no se ven nombres.
create or replace function public.dash__mismo_grupo(a text, b text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.dash_empresas x join public.dash_empresas y on y.id = b
                where x.id = a and x.grupo <> '' and x.grupo = y.grupo);
$$;

-- ---------------------------------------------------------------- públicas (dashboard)
create or replace function public.dash_login(p_email text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare u public.dash_usuarios;
begin
  select * into u from public.dash_usuarios where email = lower(trim(coalesce(p_email, '')));
  if u.id is null then return json_build_object('error', 'Email o contraseña incorrectos.'); end if;
  if u.bloqueado_hasta is not null and u.bloqueado_hasta > now() then
    return json_build_object('error', 'Demasiados intentos. Probá de nuevo en unos minutos.');
  end if;
  if u.pass_hash <> extensions.crypt(coalesce(p_pass, ''), u.pass_hash) then
    update public.dash_usuarios
       set intentos = intentos + 1,
           bloqueado_hasta = case when intentos + 1 >= 5 then now() + interval '10 minutes' else null end
     where id = u.id;
    return json_build_object('error', 'Email o contraseña incorrectos.');
  end if;
  if not u.activo then return json_build_object('error', 'Este usuario está deshabilitado. Escribinos a info@easylunch.com.ar.'); end if;
  return json_build_object('token', public.dash__nueva_sesion(u.id));
end $$;

-- Datos de la sesión: quién es, qué empresas puede ver y cuándo se actualizaron los datos.
create or replace function public.dash_sesion(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
declare acc json; ids text[];
begin
  acc := public.dash__acceso(p_token);
  if acc is null then return null; end if;
  if (acc->>'todas')::boolean then ids := null;
  else select coalesce(array_agg(x), '{}') into ids from json_array_elements_text(acc->'empresas') x; end if;
  return (acc::jsonb || jsonb_build_object(
    'lista', public.dash__empresas_json(ids, (acc->>'todas')::boolean),
    'actualizado', (select v from public.dash_config where k = 'actualizado'),
    'desde_datos', (select min(fecha) from public.dash_consumos),
    'hoy', to_char((now() at time zone 'America/Argentina/Buenos_Aires')::date, 'YYYY-MM-DD')))::json;
end $$;

create or replace function public.dash_logout(p_token text)
returns void language sql security definer set search_path = public as $$
  delete from public.dash_sesiones where token = p_token;
$$;

create or replace function public.dash_cambiar_pass(p_token text, p_actual text, p_nueva text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare u public.dash_usuarios;
begin
  u := public.dash__usuario_de(p_token);
  if u.id is null then raise exception 'Sesión vencida. Volvé a ingresar.'; end if;
  if u.pass_hash <> extensions.crypt(coalesce(p_actual, ''), u.pass_hash) then
    return json_build_object('error', 'La contraseña actual no es correcta.');
  end if;
  if length(coalesce(p_nueva, '')) < 8 then return json_build_object('error', 'La contraseña nueva tiene que tener al menos 8 caracteres.'); end if;
  update public.dash_usuarios set pass_hash = extensions.crypt(p_nueva, extensions.gen_salt('bf')), debe_cambiar = false, actualizado = now()
   where id = u.id;
  delete from public.dash_sesiones where usuario_id = u.id and token <> p_token;
  return json_build_object('ok', true);
end $$;

-- Consumos y cambios de las empresas elegidas entre dos fechas (como máximo ~2 años por consulta).
-- Para que viaje liviano, los textos repetidos van en diccionarios:
--   personas: [[uid, nombre, dni, emp_id]]  ·  textos: [texto, …]  ·  sedes: [[id, nombre]]
--   filas: [fecha 'YYYY-MM-DD', persona#, plato#, cat#, postre#, bebida#, sede#, estado, importe, feriado(0/1), emp_id]
--   (# = posición en el diccionario; -1 = vacío)
create or replace function public.dash_datos(p_token text, p_empresas text[], p_desde date, p_hasta date)
returns json language plpgsql stable security definer set search_path = public as $$
declare acc json; permitidas text[]; ids text[]; ver_imp boolean; res json;
begin
  acc := public.dash__acceso(p_token);
  if acc is null then raise exception 'Sesión vencida. Volvé a ingresar.'; end if;
  if p_desde is null or p_hasta is null then raise exception 'Elegí el período.'; end if;
  if p_hasta < p_desde then raise exception 'El período está al revés.'; end if;
  if p_hasta - p_desde > 800 then raise exception 'El período puede ser de hasta 2 años.'; end if;
  ver_imp := coalesce((acc->>'ver_importes')::boolean, false);

  if (acc->>'todas')::boolean then
    select coalesce(array_agg(id), '{}') into permitidas from public.dash_empresas where not prueba;
  else
    select coalesce(array_agg(x), '{}') into permitidas from json_array_elements_text(acc->'empresas') x;
  end if;
  ids := array(select unnest(coalesce(p_empresas, permitidas)) intersect select unnest(permitidas));
  if coalesce(array_length(ids, 1), 0) = 0 then raise exception 'No tenés acceso a esa empresa.'; end if;

  with base as (
    -- lo que se le factura a la empresa (gente suya, se haya entregado donde se haya entregado)
    -- + lo que se entregó en sus sedes a gente de otra empresa (cambio de sede entrante)
    select c.* from public.dash_consumos c
     where c.fecha between p_desde and p_hasta
       and (c.emp_id = any(ids) or (c.sede_id = any(ids) and public.dash__mismo_grupo(c.emp_id, c.sede_id)))
  ),
  pers as (
    select uid, max(persona) persona, max(dni) dni, max(emp_id) emp_id,
           (row_number() over (order by max(persona), uid)) - 1 i
      from base group by uid
  ),
  txt as (
    select t, (row_number() over (order by t)) - 1 i from (
      select plato t from base union select cat from base union select postre from base union select bebida from base) z
     where t <> ''
  ),
  sed as (
    select sede_id, max(sede) sede, (row_number() over (order by max(sede), sede_id)) - 1 i
      from base where sede_id <> '' group by sede_id
  ),
  filas as (
    select b.fecha, json_build_array(to_char(b.fecha, 'YYYY-MM-DD'), p.i,
             coalesce(t1.i, -1), coalesce(t2.i, -1), coalesce(t3.i, -1), coalesce(t4.i, -1), coalesce(s.i, -1),
             b.estado, case when ver_imp then b.imp else 0 end, case when b.feriado then 1 else 0 end, b.emp_id) f
      from base b
      join pers p on p.uid = b.uid
      left join txt t1 on t1.t = b.plato and b.plato <> ''
      left join txt t2 on t2.t = b.cat and b.cat <> ''
      left join txt t3 on t3.t = b.postre and b.postre <> ''
      left join txt t4 on t4.t = b.bebida and b.bebida <> ''
      left join sed s on s.sede_id = b.sede_id
  )
  select json_build_object(
    'desde', p_desde, 'hasta', p_hasta, 'empresas', ids, 'ver_importes', ver_imp,
    'personas', (select coalesce(json_agg(json_build_array(uid, persona, dni, emp_id) order by i), '[]'::json) from pers),
    'textos',   (select coalesce(json_agg(t order by i), '[]'::json) from txt),
    'sedes',    (select coalesce(json_agg(json_build_array(sede_id, sede) order by i), '[]'::json) from sed),
    'filas',    (select coalesce(json_agg(f order by fecha), '[]'::json) from filas),
    'cambios',  (select coalesce(json_agg(json_build_array(to_char(x.fecha, 'YYYY-MM-DD'), x.persona, x.tipo, x.detalle,
                     x.sede, x.origen, to_char(x.creado at time zone 'America/Argentina/Buenos_Aires', 'YYYY-MM-DD HH24:MI'), x.emp_id, x.uid)
                     order by x.fecha desc, x.creado desc), '[]'::json)
                   from public.dash_cambios x
                  where x.fecha between p_desde and p_hasta
                    and (x.emp_id = any(ids) or (x.sede_id = any(ids) and public.dash__mismo_grupo(x.emp_id, x.sede_id)))),
    'actualizado', (select v from public.dash_config where k = 'actualizado')
  ) into res;
  return res;
end $$;

-- ---------------------------------------------------------------- administrador (con la sesión del panel)
create or replace function public.dash_admin_listar(p_token text)
returns json language plpgsql stable security definer set search_path = public as $$
begin
  perform public.panel__admin_de(p_token);
  return json_build_object(
    'usuarios', coalesce((select json_agg(public.dash__info(u) order by u.activo desc, u.nombre, u.email) from public.dash_usuarios u), '[]'::json),
    'empresas', coalesce((select json_agg(json_build_object('id', e.id, 'nombre', e.nombre, 'grupo', e.grupo, 'empleados', e.empleados, 'prueba', e.prueba)
                          order by e.nombre) from public.dash_empresas e), '[]'::json),
    'actualizado', (select v from public.dash_config where k = 'actualizado'),
    'filas', (select count(*) from public.dash_consumos),
    'desde_datos', (select min(fecha) from public.dash_consumos),
    'hasta_datos', (select max(fecha) from public.dash_consumos));
end $$;

-- p_id null = crear. p_pass vacío al editar = no cambia la contraseña (si se cambia, se le pide elegir una nueva al entrar).
create or replace function public.dash_admin_guardar(
  p_token text, p_id uuid, p_email text, p_nombre text, p_pass text, p_tipo text,
  p_empresas text[], p_todas boolean, p_ver_importes boolean, p_activo boolean, p_nota text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare
  u public.dash_usuarios;
  v_email text := lower(trim(coalesce(p_email, '')));
  v_tipo text := case when p_tipo = 'global' then 'global' else 'empresa' end;
  v_emp text[] := array(select distinct trim(x) from unnest(coalesce(p_empresas, '{}')) x where trim(x) <> '');
begin
  perform public.panel__admin_de(p_token);
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'El email no es válido.'; end if;
  if exists(select 1 from public.dash_usuarios where email = v_email and id is distinct from p_id) then
    raise exception 'Ya existe un usuario con el email %.', v_email;
  end if;
  if v_tipo = 'empresa' and coalesce(array_length(v_emp, 1), 0) <> 1 then
    raise exception 'Un usuario de empresa tiene que tener exactamente una empresa (para varias, elegí "Global").';
  end if;
  if v_tipo = 'global' and not coalesce(p_todas, false) and coalesce(array_length(v_emp, 1), 0) = 0 then
    raise exception 'Elegí al menos una empresa o tildá "Todas".';
  end if;

  if p_id is null then
    if length(coalesce(p_pass, '')) < 8 then raise exception 'La contraseña tiene que tener al menos 8 caracteres.'; end if;
    insert into public.dash_usuarios(email, nombre, pass_hash, tipo, empresas, todas, ver_importes, activo, nota, debe_cambiar)
    values (v_email, trim(coalesce(p_nombre, '')), extensions.crypt(p_pass, extensions.gen_salt('bf')), v_tipo, v_emp,
            v_tipo = 'global' and coalesce(p_todas, false), coalesce(p_ver_importes, true), coalesce(p_activo, true),
            trim(coalesce(p_nota, '')), true)
    returning * into u;
  else
    select * into u from public.dash_usuarios where id = p_id;
    if u.id is null then raise exception 'No encontré ese usuario.'; end if;
    if coalesce(p_pass, '') <> '' and length(p_pass) < 8 then raise exception 'La contraseña tiene que tener al menos 8 caracteres.'; end if;
    update public.dash_usuarios set
      email = v_email, nombre = trim(coalesce(p_nombre, '')), tipo = v_tipo, empresas = v_emp,
      todas = v_tipo = 'global' and coalesce(p_todas, false),
      ver_importes = coalesce(p_ver_importes, ver_importes), activo = coalesce(p_activo, activo), nota = trim(coalesce(p_nota, '')),
      pass_hash = case when coalesce(p_pass, '') = '' then pass_hash else extensions.crypt(p_pass, extensions.gen_salt('bf')) end,
      debe_cambiar = case when coalesce(p_pass, '') = '' then debe_cambiar else true end,
      intentos = case when coalesce(p_pass, '') = '' then intentos else 0 end,
      bloqueado_hasta = case when coalesce(p_pass, '') = '' then bloqueado_hasta else null end,
      actualizado = now()
    where id = p_id returning * into u;
    if not u.activo or coalesce(p_pass, '') <> '' then delete from public.dash_sesiones where usuario_id = u.id; end if;
  end if;
  return public.dash__info(u);
end $$;

create or replace function public.dash_admin_borrar(p_token text, p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.panel__admin_de(p_token);
  delete from public.dash_usuarios where id = p_id;
end $$;

-- ---------------------------------------------------------------- publicación (Apps Script)
-- Reemplaza los consumos y cambios entre p_desde y p_hasta por los que manda Apps Script.
-- p_consumos: [{f, e, s, sn, u, p, d, pl, c, po, b, st, i, fe}] · p_cambios: [{id, cr, f, e, u, p, t, det, s, sn, o}]
-- p_empresas: [{id, n, g, emp, pr}] (opcional; si viene, actualiza la lista de empresas)
create or replace function public.dash_publicar(p_clave text, p_desde date, p_hasta date,
  p_consumos jsonb, p_cambios jsonb, p_empresas jsonb default null)
returns json language plpgsql security definer set search_path = public as $$
declare n1 int; n2 int;
begin
  if coalesce(p_clave, '') = '' or p_clave is distinct from (select v from public.dash_config where k = 'clave_publicacion') then
    raise exception 'Clave de publicación incorrecta.';
  end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 93 then
    raise exception 'Rango inválido (hasta 93 días por envío).';
  end if;

  if p_empresas is not null and jsonb_typeof(p_empresas) = 'array' and jsonb_array_length(p_empresas) > 0 then
    insert into public.dash_empresas(id, nombre, grupo, empleados, prueba, actualizado)
    select distinct on (x->>'id') x->>'id', coalesce(x->>'n', ''), coalesce(x->>'g', ''), coalesce((x->>'emp')::int, 0), coalesce((x->>'pr')::boolean, false), now()
      from jsonb_array_elements(p_empresas) x where coalesce(x->>'id', '') <> ''
    on conflict (id) do update set nombre = excluded.nombre, grupo = excluded.grupo, empleados = excluded.empleados,
      prueba = excluded.prueba, actualizado = now();
  end if;

  delete from public.dash_consumos where fecha between p_desde and p_hasta;
  insert into public.dash_consumos(fecha, emp_id, sede_id, sede, uid, persona, dni, plato, cat, postre, bebida, estado, imp, feriado)
  select (x->>'f')::date, coalesce(x->>'e', ''), coalesce(x->>'s', ''), coalesce(x->>'sn', ''), coalesce(x->>'u', ''),
         coalesce(x->>'p', ''), coalesce(x->>'d', ''), coalesce(x->>'pl', ''), coalesce(x->>'c', ''), coalesce(x->>'po', ''),
         coalesce(x->>'b', ''), coalesce(x->>'st', ''), coalesce((x->>'i')::numeric, 0), coalesce((x->>'fe')::boolean, false)
    from jsonb_array_elements(coalesce(p_consumos, '[]'::jsonb)) x
   where (x->>'f')::date between p_desde and p_hasta and coalesce(x->>'e', '') <> '';
  get diagnostics n1 = row_count;

  delete from public.dash_cambios where fecha between p_desde and p_hasta;
  insert into public.dash_cambios(id, creado, fecha, emp_id, uid, persona, tipo, detalle, sede_id, sede, origen)
  select distinct on (x->>'id') x->>'id', nullif(x->>'cr', '')::timestamptz, (x->>'f')::date, coalesce(x->>'e', ''), coalesce(x->>'u', ''),
         coalesce(x->>'p', ''), coalesce(x->>'t', ''), coalesce(x->>'det', ''), coalesce(x->>'s', ''), coalesce(x->>'sn', ''),
         coalesce(x->>'o', '')
    from jsonb_array_elements(coalesce(p_cambios, '[]'::jsonb)) x
   where coalesce(x->>'id', '') <> '' and (x->>'f')::date between p_desde and p_hasta
  on conflict (id) do update set creado = excluded.creado, fecha = excluded.fecha, emp_id = excluded.emp_id, uid = excluded.uid,
    persona = excluded.persona, tipo = excluded.tipo, detalle = excluded.detalle, sede_id = excluded.sede_id,
    sede = excluded.sede, origen = excluded.origen;
  get diagnostics n2 = row_count;

  insert into public.dash_config(k, v) values ('actualizado', to_char(now() at time zone 'America/Argentina/Buenos_Aires', 'YYYY-MM-DD HH24:MI'))
  on conflict (k) do update set v = excluded.v;
  return json_build_object('ok', true, 'consumos', n1, 'cambios', n2);
end $$;

-- ---------------------------------------------------------------- permisos
revoke all on function public.dash__empresas_json(text[], boolean) from public, anon, authenticated;
revoke all on function public.dash__info(public.dash_usuarios) from public, anon, authenticated;
revoke all on function public.dash__nueva_sesion(uuid) from public, anon, authenticated;
revoke all on function public.dash__usuario_de(text) from public, anon, authenticated;
revoke all on function public.dash__acceso(text) from public, anon, authenticated;
revoke all on function public.dash__mismo_grupo(text, text) from public, anon, authenticated;
grant execute on function public.dash_login(text, text) to anon, authenticated;
grant execute on function public.dash_sesion(text) to anon, authenticated;
grant execute on function public.dash_logout(text) to anon, authenticated;
grant execute on function public.dash_cambiar_pass(text, text, text) to anon, authenticated;
grant execute on function public.dash_datos(text, text[], date, date) to anon, authenticated;
grant execute on function public.dash_admin_listar(text) to anon, authenticated;
grant execute on function public.dash_admin_guardar(text, uuid, text, text, text, text, text[], boolean, boolean, boolean, text) to anon, authenticated;
grant execute on function public.dash_admin_borrar(text, uuid) to anon, authenticated;
grant execute on function public.dash_publicar(text, date, date, jsonb, jsonb, jsonb) to anon, authenticated;

notify pgrst, 'reload schema';

-- Clave para Apps Script: copiala y guardala en Modificaciones → Configuración del proyecto →
-- Propiedades del script → DASH_CLAVE
select v as "DASH_CLAVE (copiar en Apps Script)" from public.dash_config where k = 'clave_publicacion';
