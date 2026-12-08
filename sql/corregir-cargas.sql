-- =====================================================================
-- Corregir cargas: cada uno puede borrar lo que cargó en los últimos
-- 60 días; un administrador, cualquier carga de cualquier fecha.
-- Lo borrado no se pierde: queda copiado en hdm_correcciones, con quién y cuándo.
-- Correr entero en el SQL Editor del proyecto hdm-hbee.
-- =====================================================================

-- 0. Control previo: si a alguna tabla le falta una columna que esto usa, se frena acá
--    y no se toca nada. El mensaje dice qué falta.
do $$
declare v_falta text;
begin
  select string_agg(t || '.' || c, ', ') into v_falta
    from (values
      ('hdm_observaciones','id'), ('hdm_observaciones','observador_id'), ('hdm_observaciones','fecha'),
      ('hdm_observaciones','servicio'), ('hdm_observaciones','cama'), ('hdm_observaciones','estamento'),
      ('hdm_observaciones','turno'), ('hdm_observaciones','created_at'),
      ('hdm_eventos','id'), ('hdm_eventos','observador_id'), ('hdm_eventos','bundle'), ('hdm_eventos','fecha'),
      ('hdm_eventos','servicio'), ('hdm_eventos','cama'), ('hdm_eventos','turno'), ('hdm_eventos','exito'),
      ('hdm_eventos','motivo'), ('hdm_eventos','creado'),
      ('hdm_registros','id'), ('hdm_registros','observador_id'), ('hdm_registros','bundle'), ('hdm_registros','fecha'),
      ('hdm_registros','servicio'), ('hdm_registros','cama'), ('hdm_registros','turno'), ('hdm_registros','creado'),
      ('hdm_actividades','id'), ('hdm_actividades','observador_id'), ('hdm_actividades','fecha'), ('hdm_actividades','creado'),
      ('hdm_actividades','bundle'), ('hdm_actividades','clase'), ('hdm_actividades','docente'),
      ('hdm_accesos','observador_id'), ('hdm_accesos','bundle'), ('hdm_bundles','tipo'), ('hdm_bundles','propio'),
      ('hdm_observadores','es_admin'), ('hdm_observadores','activo'), ('hdm_observadores','nombre')
    ) as x(t, c)
   where not exists (select 1 from information_schema.columns
                      where table_schema = 'public' and table_name = x.t and column_name = x.c);
  if v_falta is not null then
    raise exception 'No se instaló nada. Faltan estas columnas: %. Pasale este mensaje a Claude.', v_falta;
  end if;
end $$;

-- 1. Copia de todo lo que se borra.
create table if not exists public.hdm_correcciones (
  id            bigint generated always as identity primary key,
  tabla         text not null,
  registro_id   text not null,
  bundle        text,
  cargado_por   uuid,
  borrado_por   uuid not null default auth.uid(),
  borrado_en    timestamptz not null default now(),
  motivo        text,
  datos         jsonb not null
);
alter table public.hdm_correcciones enable row level security;
drop policy if exists hdm_correcciones_admin on public.hdm_correcciones;
create policy hdm_correcciones_admin on public.hdm_correcciones
  for select to authenticated
  using (exists (select 1 from public.hdm_observadores o where o.id = auth.uid() and o.es_admin));

-- 2. Las cargas de un indicador, de la más nueva a la más vieja.
--    p_todos (solo administradores) trae también las de los demás, con su nombre.
drop function if exists public.hdm_mis_cargas(text, integer, boolean);
create or replace function public.hdm_mis_cargas(p_bundle text, p_dias integer default 60, p_todos boolean default false)
returns table(tabla text, id text, fecha date, creado timestamptz, turno text, servicio text, cama text,
              estamento text, exito boolean, motivo text, clase text, docente text,
              quien text, mio boolean, puede_borrar boolean)
language plpgsql
security definer
set search_path to 'public'
as $function$
#variable_conflict use_column
declare
  v_admin boolean;
  v_tipo  text;
  v_propio boolean;
  v_desde date := current_date - greatest(coalesce(p_dias, 60), 1);
begin
  select ob.es_admin into v_admin from public.hdm_observadores ob where ob.id = auth.uid() and ob.activo;
  if v_admin is null then raise exception 'Tu usuario no está activo.'; end if;
  select b.tipo, coalesce(b.propio, false) into v_tipo, v_propio from public.hdm_bundles b where b.clave = p_bundle;
  if not v_admin and not exists (select 1 from public.hdm_accesos a where a.observador_id = auth.uid() and a.bundle = p_bundle) then
    raise exception 'No tenés acceso a este indicador.';
  end if;
  p_todos := coalesce(p_todos, false) and v_admin;

  if v_propio then
    return query
      select 'observaciones'::text, o.id::text, o.fecha, o.created_at, o.turno::text, o.servicio::text, o.cama::text,
             o.estamento::text, null::boolean, null::text, null::text, null::text,
             p.nombre::text, o.observador_id = auth.uid(),
             v_admin or (o.observador_id = auth.uid() and o.fecha >= current_date - 60)
        from public.hdm_observaciones o left join public.hdm_observadores p on p.id = o.observador_id
       where o.fecha >= v_desde and (p_todos or o.observador_id = auth.uid())
       order by o.created_at desc limit 200;
  elsif v_tipo in ('evento', 'tasa') then
    return query
      select 'eventos'::text, e.id::text, e.fecha, e.creado, e.turno::text, e.servicio::text, e.cama::text,
             null::text, e.exito, e.motivo::text, null::text, null::text,
             p.nombre::text, e.observador_id = auth.uid(),
             v_admin or (e.observador_id = auth.uid() and e.fecha >= current_date - 60)
        from public.hdm_eventos e left join public.hdm_observadores p on p.id = e.observador_id
       where e.bundle = p_bundle and e.fecha >= v_desde and (p_todos or e.observador_id = auth.uid())
       order by e.creado desc limit 200;
  elsif v_tipo = 'actividad' then
    return query
      select 'actividades'::text, a.id::text, a.fecha, a.creado, null::text, null::text, null::text,
             null::text, null::boolean, null::text, a.clase, a.docente,
             p.nombre::text, a.observador_id = auth.uid(),
             v_admin or (a.observador_id = auth.uid() and a.fecha >= current_date - 60)
        from public.hdm_actividades a left join public.hdm_observadores p on p.id = a.observador_id
       where a.bundle = p_bundle and a.fecha >= v_desde and (p_todos or a.observador_id = auth.uid())
       order by a.creado desc limit 200;
  else
    return query
      select 'registros'::text, r.id::text, r.fecha, r.creado, r.turno::text, r.servicio::text, r.cama::text,
             null::text, null::boolean, null::text, null::text, null::text,
             p.nombre::text, r.observador_id = auth.uid(),
             v_admin or (r.observador_id = auth.uid() and r.fecha >= current_date - 60)
        from public.hdm_registros r left join public.hdm_observadores p on p.id = r.observador_id
       where r.bundle = p_bundle and r.fecha >= v_desde and (p_todos or r.observador_id = auth.uid())
       order by r.creado desc limit 200;
  end if;
end;
$function$;
grant execute on function public.hdm_mis_cargas(text, integer, boolean) to authenticated;

-- 3. Borrar una carga. Antes de borrarla se guarda la copia.
create or replace function public.hdm_borrar_carga(p_tabla text, p_id text, p_motivo text default null)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_admin boolean;
  v_fila  jsonb;
  v_dueno uuid;
  v_fecha date;
begin
  select es_admin into v_admin from public.hdm_observadores where id = auth.uid() and activo;
  if v_admin is null then raise exception 'Tu usuario no está activo.'; end if;
  if p_tabla not in ('observaciones', 'eventos', 'registros', 'actividades') then
    raise exception 'No se puede borrar eso.';
  end if;

  execute format('select to_jsonb(t) from public.%I t where t.id::text = $1', 'hdm_' || p_tabla)
    into v_fila using p_id;
  if v_fila is null then raise exception 'Esa carga ya no existe.'; end if;

  v_dueno := (v_fila->>'observador_id')::uuid;
  v_fecha := (v_fila->>'fecha')::date;
  if not v_admin then
    if v_dueno is distinct from auth.uid() then
      raise exception 'Solo podés borrar lo que cargaste vos.';
    end if;
    if v_fecha < current_date - 60 then
      raise exception 'Tiene más de 60 días: pedile a un administrador que la borre.';
    end if;
  end if;

  insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
  values (p_tabla, p_id, v_fila->>'bundle', v_dueno, nullif(trim(coalesce(p_motivo, '')), ''), v_fila);

  execute format('delete from public.%I t where t.id::text = $1', 'hdm_' || p_tabla) using p_id;
  return 'Carga borrada';
end;
$function$;
grant execute on function public.hdm_borrar_carga(text, text, text) to authenticated;

-- Control: tiene que devolver las dos funciones.
select proname from pg_proc where proname in ('hdm_mis_cargas', 'hdm_borrar_carga');
