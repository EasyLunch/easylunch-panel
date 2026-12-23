-- Local Prosegur · cambios de carta del 23/12/2026 (Pablo)
-- Correr después de caja_prosegur_carta_2026_12.sql. Se puede volver a correr.
--   · Salados: chipá sándwich $6.500, chipacitos $1.000, nuevo tostadas con queso y dulce $6.000
--   · Nueva solapa Dulces
--   · Promos: solo las 4 de desayuno/merienda y las 3 de almuerzo; los combos anteriores quedan ocultos

create or replace function pg_temp.foto(p text) returns text language sql as $$
  select 'https://images.unsplash.com/photo-' || p || '?w=600&h=450&fit=crop&q=70&auto=format'
$$;

-- 1) salados
update public.caja_productos set precio_base = 6500, precio_local = null, actualizado = now()
 where local = 'prosegur' and origen = 'local' and nombre = 'Chipá sándwich de jamón y cheddar';
update public.caja_productos set nombre = 'Chipacitos', precio_base = 1000, precio_local = null, activo = true,
       img = coalesce(nullif(img, ''), pg_temp.foto('1784217066854-f2d84aa49532')), actualizado = now()
 where local = 'prosegur' and origen = 'local' and nombre in ('Chipacitos (porción)', 'Chipacitos');

-- 2) productos nuevos: salados y dulces
with nuevos(tipo, categoria, nombre, precio, orden, foto) as (values
  ('otro',   'Salados', 'Tostadas con queso y dulce',     6000::numeric, 5, '1707569518073-d698b6e83f84'),
  ('postre', 'Dulces',  'Medialuna de manteca',           1500, 1, '1623334044303-241021148842'),
  ('postre', 'Dulces',  'Factura surtida',                1500, 2, '1534432182912-63863115e106'),
  ('postre', 'Dulces',  'Alfajor de maicena',             3500, 3, '1604953781841-004f1848ed3d'),
  ('postre', 'Dulces',  'Budín carrot',                   3500, 4, '1608077554236-1a42e787f790'),
  ('postre', 'Dulces',  'Budín de limón',                 3500, 5, '1534353875273-b5887cc1abf5'),
  ('postre', 'Dulces',  'Cookie con chips de chocolate',  3500, 6, '1782852232674-64bc7f102866')
)
insert into public.caja_productos(local, origen, nombre, categoria, grupo, tipo, precio_base, orden, activo, en_app, img)
select 'prosegur', 'local', n.nombre, n.categoria, n.categoria, n.tipo, n.precio, n.orden, true, true, pg_temp.foto(n.foto)
from nuevos n
where not exists (select 1 from public.caja_productos p where p.local = 'prosegur' and p.origen = 'local' and p.nombre = n.nombre);

-- 3) promos
create or replace function pg_temp.idq(n text) returns bigint language sql as $$
  select id from public.caja_productos where local = 'prosegur' and origen = 'local' and nombre = n order by id limit 1
$$;
create or replace function pg_temp.gq(nom text, nombres text[], cant int default 1) returns jsonb language sql as $$
  select jsonb_build_object('nombre', nom, 'ids', coalesce(jsonb_agg(pg_temp.idq(x) order by o) filter (where pg_temp.idq(x) is not null), '[]'::jsonb))
         || case when cant > 1 then jsonb_build_object('cant', cant) else '{}'::jsonb end
  from unnest(nombres) with ordinality as t(x, o)
$$;
create or replace function pg_temp.cq(nom text, cats text[]) returns jsonb language sql as $$
  select jsonb_build_object('nombre', nom, 'categorias', to_jsonb(cats))
$$;
create or replace function pg_temp.infq() returns jsonb language sql as $$
  select pg_temp.gq('Infusión', array['Espresso','Espresso doble','Cortado','Latte','Flat white','Magic'])
$$;

-- los combos anteriores dejan de venderse (quedan guardados por las ventas que los usaron)
update public.caja_productos set activo = false, actualizado = now()
 where local = 'prosegur' and origen = 'local' and categoria = 'Combos' and activo;

with promos(categoria, nombre, precio, orden, combo, foto) as (values
  ('Promos desayuno y merienda', 'Infusión + 2 medialunas', 7500::numeric, 1,
     jsonb_build_array(pg_temp.infq(), pg_temp.gq('Medialunas', array['Medialuna de manteca'], 2)), '1565252556328-92ee4a9a0983'),
  ('Promos desayuno y merienda', 'Infusión + chipá sándwich o tostado de jamón y queso', 11500, 2,
     jsonb_build_array(pg_temp.infq(), pg_temp.gq('Para acompañar', array['Chipá sándwich de jamón y cheddar','Tostado de jamón y queso en pan árabe'])), '1658238124104-f882e1721570'),
  ('Promos desayuno y merienda', 'Infusión + cookie, alfajor o budín', 8500, 3,
     jsonb_build_array(pg_temp.infq(), pg_temp.gq('Dulce', array['Cookie con chips de chocolate','Alfajor de maicena','Budín carrot','Budín de limón'])), '1467189386127-c4e5e31ee213'),
  ('Promos desayuno y merienda', 'Infusión + tostadas con queso y dulce', 11000, 4,
     jsonb_build_array(pg_temp.infq(), pg_temp.gq('Tostadas', array['Tostadas con queso y dulce'])), '1613255349643-2eb87033fa5d'),
  ('Promos almuerzo', 'Plato del día + bebida', 13500, 1,
     jsonb_build_array(pg_temp.cq('Plato del día', array['Plato del día']), pg_temp.cq('Bebida', array['Bebidas'])), '1726443069397-66cf6ac430cc'),
  ('Promos almuerzo', '3 empanadas', 8500, 2,
     jsonb_build_array(pg_temp.cq('Empanada 1', array['Empanadas']), pg_temp.cq('Empanada 2', array['Empanadas']), pg_temp.cq('Empanada 3', array['Empanadas'])), '1679310249395-ae267ae0d273'),
  ('Promos almuerzo', 'Tarta + bebida', 11000, 3,
     jsonb_build_array(pg_temp.cq('Tarta', array['Tartas']), pg_temp.cq('Bebida', array['Bebidas'])), '1773632996592-e150b9ed5059')
)
insert into public.caja_productos(local, origen, nombre, categoria, grupo, tipo, precio_base, orden, activo, en_app, combo, img)
select 'prosegur', 'local', p.nombre, p.categoria, p.categoria, 'otro', p.precio, p.orden, true, true, p.combo, pg_temp.foto(p.foto)
from promos p
where not exists (select 1 from public.caja_productos x where x.local = 'prosegur' and x.origen = 'local' and x.nombre = p.nombre);
