-- =====================================================================
-- Actividad académica: una carga por cada clase dictada
-- Correr entero en el SQL Editor del proyecto hdm-hbee.
-- =====================================================================

-- 1. El tipo nuevo 'actividad' tiene que estar permitido en hdm_bundles.
--    Si hay una restricción sobre "tipo", se rehace sumando 'actividad'.
do $$
declare r record; v_tipos text;
begin
  for r in select conname from pg_constraint
            where conrelid = 'public.hdm_bundles'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.hdm_bundles drop constraint %I', r.conname);
  end loop;
  select string_agg(quote_literal(t), ',') into v_tipos
    from (select distinct tipo as t from public.hdm_bundles where tipo is not null
          union select 'actividad') x;
  execute format('alter table public.hdm_bundles add constraint hdm_bundles_tipo_check check (tipo in (%s))', v_tipos);
end $$;

-- 1b. Lo mismo para los campos de un indicador: hace falta el tipo 'area'.
do $$
declare r record; v_tipos text;
begin
  for r in select conname from pg_constraint
            where conrelid = 'public.hdm_bundle_items'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.hdm_bundle_items drop constraint %I', r.conname);
  end loop;
  select string_agg(quote_literal(t), ',') into v_tipos
    from (select distinct tipo as t from public.hdm_bundle_items where tipo is not null
          union select 'area') x;
  execute format('alter table public.hdm_bundle_items add constraint hdm_bundle_items_tipo_check check (tipo in (%s))', v_tipos);
end $$;

-- 2. Tabla de clases.
create table if not exists public.hdm_actividades (
  id            uuid primary key default gen_random_uuid(),
  bundle        text not null references public.hdm_bundles(clave),
  observador_id uuid not null default auth.uid(),
  fecha         date not null,
  docente       text not null,
  clase         text not null,
  modalidad     text not null check (modalidad in ('presencial','virtual')),
  formato       text not null check (formato in ('teorica','taller')),
  area          text not null,
  hubo_externos boolean not null default false,
  externos      text[],
  creado        timestamptz not null default now()
);
create index if not exists hdm_actividades_bundle_fecha on public.hdm_actividades(bundle, fecha);

alter table public.hdm_actividades enable row level security;
-- Cada uno ve lo suyo; los administradores, todo. Se escribe solo por la función de abajo.
drop policy if exists hdm_actividades_propias on public.hdm_actividades;
create policy hdm_actividades_propias on public.hdm_actividades
  for select to authenticated
  using (observador_id = auth.uid()
         or exists (select 1 from public.hdm_observadores o where o.id = auth.uid() and o.es_admin));

-- 3. Guardar una clase (con los mismos controles que los demás indicadores).
create or replace function public.hdm_guardar_actividad(
  p_bundle text, p_fecha date, p_docente text, p_clase text,
  p_modalidad text, p_formato text, p_area text, p_externos text[] default null)
returns uuid
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_id uuid;
  v_ext text[];
begin
  if not exists (select 1 from public.hdm_observadores where id = auth.uid() and activo) then
    raise exception 'Tu usuario no está activo.';
  end if;
  if not exists (select 1 from public.hdm_accesos where observador_id = auth.uid() and bundle = p_bundle) then
    raise exception 'No tenés acceso a este indicador.';
  end if;
  if not exists (select 1 from public.hdm_bundles where clave = p_bundle and activo and tipo = 'actividad') then
    raise exception 'Ese indicador no existe o no es por clase.';
  end if;

  if p_fecha is null then raise exception 'Falta la fecha.'; end if;
  if p_fecha > current_date then raise exception 'Esa fecha todavía no llegó.'; end if;
  if coalesce(trim(p_docente), '') = '' then raise exception 'Falta quién dio la clase.'; end if;
  if coalesce(trim(p_clase), '') = '' then raise exception 'Falta el nombre de la clase.'; end if;
  if p_modalidad not in ('presencial','virtual') then raise exception 'Falta si fue presencial o virtual.'; end if;
  if p_formato not in ('teorica','taller') then raise exception 'Falta si fue clase teórica o taller.'; end if;
  if not exists (select 1 from public.hdm_bundle_items
                  where bundle = p_bundle and clave = p_area and tipo = 'area' and activo) then
    raise exception 'Falta el área.';
  end if;

  -- Nombres de oyentes: sin vacíos ni espacios de más.
  select array_agg(n) into v_ext
    from (select trim(x) as n from unnest(coalesce(p_externos, '{}')) x) y
   where n <> '';

  insert into public.hdm_actividades
    (bundle, observador_id, fecha, docente, clase, modalidad, formato, area, hubo_externos, externos)
  values (p_bundle, auth.uid(), p_fecha, trim(p_docente), trim(p_clase),
          p_modalidad, p_formato, p_area, v_ext is not null, v_ext)
  returning id into v_id;
  return v_id;
end;
$function$;
grant execute on function public.hdm_guardar_actividad(text, date, text, text, text, text, text, text[]) to authenticated;

-- 4. Lo que lee el tablero público (sin quién lo cargó).
create or replace view public.hdm_publico_actividades as
select a.bundle, a.fecha, to_char(a.fecha, 'YYYY-MM') as periodo,
       'Todo el servicio'::text as servicio,
       a.docente, a.clase, a.modalidad, a.formato,
       a.area, i.texto as area_texto, i.orden as area_orden,
       a.hubo_externos, a.externos, a.creado
  from public.hdm_actividades a
  left join public.hdm_bundle_items i on i.bundle = a.bundle and i.clave = a.area and i.tipo = 'area';
grant select on public.hdm_publico_actividades to anon, authenticated;

-- 5. El indicador pasa a ser por clase, con sus áreas.
update public.hdm_bundles
   set tipo = 'actividad', calculo = null, unidad = 'clases',
       descripcion = 'Una carga por cada clase dictada en el servicio.'
 where clave = 'academica';

delete from public.hdm_bundle_items where bundle = 'academica';
insert into public.hdm_bundle_items (bundle, clave, texto, orden, tipo, activo) values
  ('academica', 'respiratorio',  'Respiratorio',  1, 'area', true),
  ('academica', 'neurologia',    'Neurología',    2, 'area', true),
  ('academica', 'traumatologia', 'Traumatología', 3, 'area', true),
  ('academica', 'investigacion', 'Investigación', 4, 'area', true),
  ('academica', 'pediatria',     'Pediatría',     5, 'area', true);

-- 6. "Empezar de cero" en Ajustes también tiene que saber borrar clases.
create or replace function public.hdm_reiniciar_bundle(p_bundle text, p_confirmacion text)
 returns text
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_tipo text;
  v_n    integer;
begin
  if not exists (select 1 from public.hdm_observadores
                  where id = auth.uid() and es_admin and activo) then
    raise exception 'Solo un administrador activo puede reiniciar los datos.';
  end if;

  if upper(trim(coalesce(p_confirmacion, ''))) <> 'BORRAR TODO' then
    raise exception 'La frase de confirmación no coincide.';
  end if;

  select tipo into v_tipo from public.hdm_bundles where clave = p_bundle;

  -- El WHERE también hace falta acá: Supabase rechaza los DELETE sin filtro.
  if v_tipo = 'mensual' then
    select count(*) into v_n from public.hdm_mensual where bundle = p_bundle;
    delete from public.hdm_mensual where bundle = p_bundle;
    return v_n || case when v_n = 1 then ' mes borrado.' else ' meses borrados.' end;
  elsif v_tipo in ('evento', 'tasa') then
    select count(*) into v_n from public.hdm_eventos where bundle = p_bundle;
    delete from public.hdm_eventos where bundle = p_bundle;
    return v_n || case when v_n = 1 then ' evento borrado.' else ' eventos borrados.' end;
  elsif v_tipo = 'actividad' then
    select count(*) into v_n from public.hdm_actividades where bundle = p_bundle;
    delete from public.hdm_actividades where bundle = p_bundle;
    return v_n || case when v_n = 1 then ' clase borrada.' else ' clases borradas.' end;
  else
    select count(*) into v_n from public.hdm_registros where bundle = p_bundle;
    delete from public.hdm_registros where bundle = p_bundle;
    return v_n || case when v_n = 1 then ' registro borrado.' else ' registros borrados.' end;
  end if;
end;
$function$;

-- Control: tiene que mostrar el indicador con tipo 'actividad' y las 5 áreas.
select b.clave, b.nombre, b.tipo, b.unidad,
       (select string_agg(texto, ', ' order by orden) from public.hdm_bundle_items i
         where i.bundle = b.clave and i.tipo = 'area') as areas
  from public.hdm_bundles b where b.clave = 'academica';
