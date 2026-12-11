-- =====================================================================
-- Control de Infecciones: se sacan el lavado de manos y la presión del cuff
-- (los dos se miden en sus propios indicadores).
--
-- Toca SOLO las tablas ic_* de Control de Infecciones. El indicador de
-- higiene de manos (hdm_observaciones) y el bundle NAVM de kinesio NO se tocan.
--
-- - Cuff: deja de relevarse en el paquete AVM. Se saca de las rondas ya
--   cargadas y el cumplimiento del AVM se recalcula sin él.
-- - Lavado de manos: se borra lo cargado en las rondas de Control de Infecciones.
--   Si una ronda tenía solo lavado de manos (ninguna cama), se borra entera.
--   Todo lo que se borra queda copiado en hdm_correcciones.
-- - Por si algún teléfono sigue con la versión vieja de la app (o con algo
--   cargado sin señal), la base descarta sola el cuff y el lavado de manos.
--
-- Correr entero en el SQL Editor del proyecto hdm-hbee. Se puede correr dos veces.
-- =====================================================================

-- 1. El cuff deja de relevarse (no se borra la medida: queda dada de baja).
update public.ic_items set activo = false where paquete = 'avm' and clave = 'cuff';

-- 2. Copia de lo que se va a tocar.
insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
select 'ic_paquetes', p.id::text, 'infecciones', r.observador_id,
       'Se sacó la presión del cuff del paquete AVM', to_jsonb(p)
  from public.ic_paquetes p join public.ic_rondas r on r.id = p.ronda_id
 where p.paquete = 'avm' and p.items ? 'cuff';

insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
select 'ic_rondas', r.id::text, 'infecciones', r.observador_id,
       'Se sacó el lavado de manos de Control de Infecciones', to_jsonb(r)
  from public.ic_rondas r
 where r.hdm is not null and r.hdm <> '{}'::jsonb;

-- 3. AVM sin cuff, con el cumplimiento (todo o nada) recalculado.
update public.ic_paquetes
   set items  = items - 'cuff',
       cumple = not exists (select 1 from jsonb_each(items - 'cuff') e where e.value = 'false'::jsonb)
 where paquete = 'avm' and items ? 'cuff';

-- 4. Lavado de manos fuera de las rondas; las que quedan sin ninguna cama se borran.
delete from public.ic_rondas r
 where r.hdm is not null and r.hdm <> '{}'::jsonb
   and not exists (select 1 from public.ic_camas c where c.ronda_id = r.id);
update public.ic_rondas set hdm = '{}'::jsonb where hdm is not null and hdm <> '{}'::jsonb;

-- 5. Blindaje: lo que llegue de una app vieja se limpia solo.
create or replace function public.ic_paquetes_limpiar()
returns trigger
language plpgsql
as $$
begin
  -- Solo quedan las medidas activas del paquete; el cumplimiento se calcula sobre ellas.
  new.items := coalesce((select jsonb_object_agg(e.key, e.value)
                           from jsonb_each(coalesce(new.items, '{}'::jsonb)) e
                          where exists (select 1 from public.ic_items i
                                         where i.paquete = new.paquete and i.clave = e.key and i.activo)),
                        '{}'::jsonb);
  new.cumple := not exists (select 1 from jsonb_each(new.items) e where e.value = 'false'::jsonb);
  return new;
end;
$$;
drop trigger if exists ic_paquetes_limpiar on public.ic_paquetes;
create trigger ic_paquetes_limpiar before insert or update on public.ic_paquetes
  for each row execute function public.ic_paquetes_limpiar();

create or replace function public.ic_rondas_sin_manos()
returns trigger
language plpgsql
as $$
begin
  new.hdm := '{}'::jsonb;
  return new;
end;
$$;
drop trigger if exists ic_rondas_sin_manos on public.ic_rondas;
create trigger ic_rondas_sin_manos before insert or update on public.ic_rondas
  for each row execute function public.ic_rondas_sin_manos();

-- 6. Texto del indicador en la app.
update public.hdm_bundles
   set descripcion = 'Ronda cama por cama: paquetes de medidas de AVM, AVC, AVP y sonda vesical. Los resultados son privados.'
 where clave = 'infecciones';

-- 7. Cómo quedó (tiene que dar todo en cero).
select (select count(*) from public.ic_paquetes where items ? 'cuff')                 as avm_con_cuff,
       (select count(*) from public.ic_rondas where hdm <> '{}'::jsonb)               as rondas_con_lavado,
       (select count(*) from public.ic_items where clave = 'cuff' and activo)         as cuff_activo;
