-- Local Prosegur · ajustes del 23/12/2026 tras revisar la carta impresa
--   · Postres del local: ensalada de frutas $3.500, yogur con granola y frutas $4.500, fruta del día $1.500
--   · La empanada de calabaza y queso sale de la caja
-- Se puede volver a correr.
with nuevos(nombre, precio, orden, foto) as (values
  ('Ensalada de frutas',           3500::numeric, 1, '1631718051263-c567dca19362'),
  ('Yogur con granola y frutas',   4500, 2, '1550594645-25c5bd703258'),
  ('Fruta del día',                1500, 3, '1766837228383-bbac22bb56c2')
)
insert into public.caja_productos(local, origen, nombre, categoria, grupo, tipo, precio_base, orden, activo, en_app, img)
select 'prosegur', 'local', n.nombre, 'Postres', 'Postres', 'postre', n.precio, n.orden, true, true,
       'https://images.unsplash.com/photo-' || n.foto || '?w=600&h=450&fit=crop&q=70&auto=format'
from nuevos n
where not exists (select 1 from public.caja_productos p where p.local = 'prosegur' and p.origen = 'local' and p.nombre = n.nombre);

update public.caja_productos set activo = false, actualizado = now()
 where local = 'prosegur' and origen = 'local' and nombre = 'Empanada de calabaza y queso' and activo;
