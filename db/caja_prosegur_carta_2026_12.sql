-- Local Prosegur · carta de cafetería, salados, empanadas y combos (22/12/2026)
-- Correr después de caja_prosegur.sql y caja_prosegur_ventas.sql (usa la columna combo).
-- Se puede volver a correr: no duplica productos (busca por nombre) ni pisa precios ya cambiados en el panel.
-- Los precios de café y combos son una PROPUESTA: se cambian en Productos y precios.

-- 1) productos del local (origen 'local'): tipo, solapa, nombre, precio, orden, visible
with nuevos(tipo, categoria, nombre, precio, orden, activo) as (values
  ('cafeteria', 'Cafetería', 'Espresso',                               2500::numeric, 1, true),
  ('cafeteria', 'Cafetería', 'Espresso doble',                         3200, 2, true),
  ('cafeteria', 'Cafetería', 'Cortado',                                2800, 3, true),
  ('cafeteria', 'Cafetería', 'Latte',                                  3800, 4, true),
  ('cafeteria', 'Cafetería', 'Flat white',                             4200, 5, true),
  ('cafeteria', 'Cafetería', 'Magic',                                  4200, 6, true),
  ('cafeteria', 'Cafetería', 'Latte saborizado',                       4500, 7, true),
  ('cafeteria', 'Cafetería', 'Leche de almendras (adicional)',          700, 8, true),
  ('cafeteria', 'Cafetería', 'Leche de avena (adicional)',              700, 9, true),
  ('cafeteria', 'Cafetería', 'Shot extra de espresso',                 1000, 10, true),
  -- sabores del latte saborizado: no se venden solos, se eligen dentro del latte
  ('cafeteria', 'Sabores', 'Vainilla',                                 null, 1, false),
  ('cafeteria', 'Sabores', 'Caramelo',                                 null, 2, false),
  ('cafeteria', 'Sabores', 'Avellana',                                 null, 3, false),
  ('otro',      'Salados', 'Tostado de jamón y queso en pan árabe',    6300, 1, true),
  ('otro',      'Salados', 'Medialunas de jamón y queso (x2)',         5300, 2, true),
  ('otro',      'Salados', 'Chipá sándwich de jamón y cheddar',        5500, 3, true),
  ('otro',      'Salados', 'Chipacitos (porción)',                     null, 4, false),   -- falta definir precio con el proveedor
  ('vianda',    'Empanadas', 'Empanada de carne',                      2900, 1, true),
  ('vianda',    'Empanadas', 'Empanada de jamón y queso',              2500, 2, true),
  ('vianda',    'Empanadas', 'Empanada de pollo',                      2500, 3, true),
  ('vianda',    'Empanadas', 'Empanada de calabaza y queso',           2000, 4, true)
)
insert into public.caja_productos(local, origen, nombre, categoria, grupo, tipo, precio_base, orden, activo, en_app)
select 'prosegur', 'local', n.nombre, n.categoria, n.categoria, n.tipo, n.precio, n.orden, n.activo, true
from nuevos n
where not exists (select 1 from public.caja_productos p where p.local = 'prosegur' and p.origen = 'local' and p.nombre = n.nombre);

-- 2) combos: precio fijo; el armado se elige en la caja (una opción por grupo)
create or replace function pg_temp.idp(n text) returns bigint language sql as $$
  select id from public.caja_productos where local = 'prosegur' and nombre = n order by (origen = 'local') desc, id limit 1
$$;
create or replace function pg_temp.g(nom text, nombres text[]) returns jsonb language sql as $$
  select jsonb_build_object('nombre', nom, 'ids', coalesce(jsonb_agg(pg_temp.idp(x) order by o) filter (where pg_temp.idp(x) is not null), '[]'::jsonb))
  from unnest(nombres) with ordinality as t(x, o)
$$;
create or replace function pg_temp.c(nom text, cats text[]) returns jsonb language sql as $$
  select jsonb_build_object('nombre', nom, 'categorias', to_jsonb(cats))
$$;

with combos(nombre, precio, orden, combo) as (values
  ('Desayuno salado',    7600::numeric, 1, jsonb_build_array(pg_temp.g('Café', array['Cortado','Latte']),
                                                             pg_temp.g('Para acompañar', array['Medialunas de jamón y queso (x2)','Chipá sándwich de jamón y cheddar']))),
  ('Desayuno completo', 10500, 2, jsonb_build_array(pg_temp.g('Café', array['Latte','Flat white']),
                                                   pg_temp.g('Tostado', array['Tostado de jamón y queso en pan árabe']),
                                                   pg_temp.g('Fruta', array['Fruta del día']))),
  ('Desayuno liviano',   3600, 3, jsonb_build_array(pg_temp.g('Café', array['Espresso','Cortado']), pg_temp.g('Fruta', array['Fruta del día']))),
  ('Menú del día',      13500, 4, jsonb_build_array(pg_temp.c('Plato del día', array['Plato del día']), pg_temp.c('Bebida', array['Bebidas']),
                                                   pg_temp.g('Fruta', array['Fruta del día']))),
  ('Combo ensalada',    13000, 5, jsonb_build_array(pg_temp.c('Ensalada', array['Ensaladas']), pg_temp.c('Bebida', array['Bebidas']),
                                                   pg_temp.g('Fruta', array['Fruta del día']))),
  ('Combo tarta, sándwich o wrap', 11000, 6, jsonb_build_array(pg_temp.c('Tarta, sándwich o wrap', array['Tartas','Sándwiches y Wraps']),
                                                   pg_temp.c('Bebida', array['Bebidas']), pg_temp.g('Fruta', array['Fruta del día']))),
  ('Combo proteico',    13000, 7, jsonb_build_array(pg_temp.c('Plato', array['Balance and Fit']), pg_temp.g('Agua', array['Agua sin gas','Agua con gas']),
                                                   pg_temp.g('Fruta', array['Fruta del día']))),
  ('Combo empanadas',    6200, 8, jsonb_build_array(pg_temp.c('Empanada 1', array['Empanadas']), pg_temp.c('Empanada 2', array['Empanadas']),
                                                   pg_temp.c('Bebida', array['Bebidas']))),
  ('Merienda dulce',     6800, 9, jsonb_build_array(pg_temp.g('Café', array['Cortado','Latte']),
                                                   pg_temp.g('Dulce', array['Budín Carrot','Budín de Limón','Cookie con chips de chocolate']))),
  ('Merienda alfajor',   6000, 10, jsonb_build_array(pg_temp.g('Café', array['Cortado']), pg_temp.g('Alfajor', array['Alfajor de Maicena']))),
  ('Merienda salada',    8500, 11, jsonb_build_array(pg_temp.g('Café', array['Cortado','Latte']), pg_temp.g('Tostado', array['Tostado de jamón y queso en pan árabe'])))
)
insert into public.caja_productos(local, origen, nombre, categoria, grupo, tipo, precio_base, orden, activo, en_app, combo)
select 'prosegur', 'local', c.nombre, 'Combos', 'Combos', 'otro', c.precio, c.orden, true, true, c.combo
from combos c
where not exists (select 1 from public.caja_productos p where p.local = 'prosegur' and p.origen = 'local' and p.nombre = c.nombre);

-- latte saborizado: se elige el sabor
update public.caja_productos set combo = jsonb_build_array(pg_temp.g('Sabor', array['Vainilla','Caramelo','Avellana']))
where local = 'prosegur' and origen = 'local' and nombre = 'Latte saborizado' and combo is null;

-- 3) postres: fuera de la caja por ahora (siguen disponibles dentro de los combos)
update public.caja_productos set activo = false, actualizado = now() where local = 'prosegur' and categoria = 'Postres' and activo;

-- 4) (22/12) desayunos y meriendas: el nombre es lo que incluyen
update public.caja_productos c set nombre = n.nuevo, actualizado = now()
from (values ('Desayuno salado',   'Cortado o latte + 2 medialunas de jamón y queso o chipá sándwich'),
             ('Desayuno completo', 'Latte o flat white + tostado de jamón y queso + fruta'),
             ('Desayuno liviano',  'Espresso o cortado + fruta del día'),
             ('Merienda dulce',    'Cortado o latte + budín o cookie'),
             ('Merienda alfajor',  'Cortado + alfajor de maicena'),
             ('Merienda salada',   'Cortado o latte + tostado de jamón y queso')) n(viejo, nuevo)
where c.local = 'prosegur' and c.origen = 'local' and c.nombre = n.viejo;
