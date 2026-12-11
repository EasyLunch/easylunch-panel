-- App Platos Gourmet: categoría "Entradas" + primera entrada (Ensalada de rúcula)
-- Correr completo en Supabase > SQL Editor (proyecto easy-lunch). Se puede correr más de una vez.

-- 1) Permitir tipo = 'entrada' en gourmet_platos (si había una restricción que solo aceptaba principal/postre, se reemplaza)
do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
    where conrelid = 'public.gourmet_platos'::regclass and contype = 'c'
      and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.gourmet_platos drop constraint %I', c.conname);
  end loop;
end $$;

alter table public.gourmet_platos
  add constraint gourmet_platos_tipo_check check (tipo in ('principal', 'entrada', 'postre'));

-- 2) Cargar la entrada (precio de lista 8900, neto: el IVA se suma al facturar)
insert into public.gourmet_platos (nombre, tipo, descripcion, ingredientes, precio, orden, activo)
select 'Ensalada de rúcula', 'entrada',
       'Rúcula fresca con queso parmesano en hebras, tomates cherry y mix de semillas.',
       'Rúcula, queso parmesano en hebras, tomates cherry, mix de semillas.',
       8900, 1, true
where not exists (select 1 from public.gourmet_platos where nombre = 'Ensalada de rúcula' and tipo = 'entrada');

-- 3) Habilitarla para todas las empresas gourmet activas
insert into public.gourmet_empresa_platos (empresa_id, plato_id)
select e.id, p.id
from public.gourmet_empresas e
cross join public.gourmet_platos p
where e.activa and p.nombre = 'Ensalada de rúcula' and p.tipo = 'entrada'
  and not exists (select 1 from public.gourmet_empresa_platos x where x.empresa_id = e.id and x.plato_id = p.id);
