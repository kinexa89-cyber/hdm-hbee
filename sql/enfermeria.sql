-- =====================================================================
-- Valoración de enfermería al inicio del turno · UTI A, B y C
--
-- Qué hace:
--   · Un indicador nuevo ("enfermeria") en la app: cada enfermero, al tomar la guardia,
--     valora cama por cama a sus pacientes. El acceso lo da un administrador en Ajustes.
--   · Los resultados NO son públicos: se ven en enfermeria.html con la clave que pone un
--     administrador en Ajustes (es distinta de la de Control de Infecciones).
--   · No se guarda ningún dato que identifique al paciente: solo sector y cama.
--   · Cada uno corrige lo suyo hasta 60 días; un administrador, todo. Lo que se corrige o
--     se borra queda copiado en hdm_correcciones.
--
-- Cómo se instala: pegar TODO en el SQL Editor de Supabase y tocar Run.
-- Se puede correr más de una vez: no borra nada de lo cargado.
-- Necesita sql/control-infecciones.sql ya instalado (usa hdm_correcciones).
-- Toca SOLO las tablas y funciones enf_* y suma una fila en hdm_bundles.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- 0. Control previo: si falta algo, se frena acá y no se toca nada.
do $$
declare v_falta text;
begin
  select string_agg(t || '.' || c, ', ') into v_falta
    from (values ('hdm_observadores','id'), ('hdm_observadores','es_admin'), ('hdm_observadores','activo'),
                 ('hdm_observadores','nombre'), ('hdm_accesos','observador_id'), ('hdm_accesos','bundle'),
                 ('hdm_bundles','clave'), ('hdm_bundles','nombre'), ('hdm_bundles','tipo'),
                 ('hdm_bundles','activo'), ('hdm_bundles','orden'),
                 ('hdm_correcciones','registro_id'), ('hdm_correcciones','datos')) as x(t, c)
   where not exists (select 1 from information_schema.columns
                      where table_schema = 'public' and table_name = x.t and column_name = x.c);
  if v_falta is not null then
    raise exception 'No se instaló nada. Faltan estas columnas: %. Pasale este mensaje a Claude.', v_falta;
  end if;
end $$;

-- =====================================================================
-- 1. Tablas
-- =====================================================================

-- Desarma una valoración en claves para contar: 'pulsera|si', 'aisl|contacto', 'acc|avp|cur|no', 'lpp|est|2'…
create or replace function public.enf_claves(d jsonb) returns setof text
language sql immutable as $$
  select 'pac'
  union all
  select e.key || '|' || (e.value #>> '{}') from jsonb_each(d) e
   where jsonb_typeof(e.value) = 'string' and e.key <> 'obs_txt'
  union all
  select e.key || '|' || (a #>> '{}') from jsonb_each(d) e,
         jsonb_array_elements(case when jsonb_typeof(e.value) = 'array' then e.value else '[]'::jsonb end) a
   where jsonb_typeof(a) = 'string'
  union all
  select 'gcs|' || case when n >= 13 then '13-15' when n >= 9 then '9-12' else '3-8' end
    from (select (d->>'gcs_o')::int + case when d->>'gcs_v' = 'T' then 1 else (d->>'gcs_v')::int end + (d->>'gcs_m')::int as n) g
   where n is not null
  union all
  select x from jsonb_array_elements(coalesce(d->'accesos', '[]'::jsonb)) a,
         lateral (select 'acc|' || (a->>'tipo') as x
                  union all select 'acc|' || (a->>'tipo') || '|' || f.key || '|' || (f.value #>> '{}')
                              from jsonb_each(a) f where jsonb_typeof(f.value) = 'string' and f.key <> 'tipo'
                  union all select 'acc|' || (a->>'tipo') || '|comp|' || c
                              from jsonb_array_elements_text(coalesce(a->'comp', '[]'::jsonb)) c) y
  union all
  select x from (values ('lpp'), ('drenajes')) l(n), jsonb_array_elements(coalesce(d->l.n, '[]'::jsonb)) a,
         lateral (select l.n || '_n' as x
                  union all select l.n || '|' || f.key || '|' || (f.value #>> '{}') from jsonb_each(a) f) y
$$;

-- Lo mismo en una lista: queda guardada con cada valoración, así el tablero solo cuenta.
create or replace function public.enf_lista_claves(d jsonb, p_vacia boolean) returns text[]
language sql immutable as $$
  select case when p_vacia then array['total','vacia'] else array['total'] || array(select public.enf_claves(d)) end
$$;

-- Una valoración = una cama, una fecha y un turno. "vacia" = la cama no tenía paciente.
create table if not exists public.enf_valoraciones (
  id             uuid primary key,
  observador_id  uuid not null default auth.uid(),
  fecha          date not null,
  turno          text not null check (turno in ('00 a 06','06 a 12','12 a 18','18 a 00','SADOFE 1','SADOFE 2')),
  servicio       text not null check (servicio in ('UTI A','UTI B','UTI C')),
  cama           text not null,
  vacia          boolean not null default false,
  datos          jsonb not null default '{}'::jsonb,
  claves         text[] generated always as (public.enf_lista_claves(datos, vacia)) stored,
  creado         timestamptz not null default now(),
  actualizado    timestamptz,
  unique (fecha, turno, servicio, cama)
);
create index if not exists enf_valoraciones_cama on public.enf_valoraciones (servicio, cama, fecha);

-- Opciones que acepta cada pregunta (las mismas de enfermeria-def.js).
create table if not exists public.enf_opciones (
  campo text not null,
  valor text not null,
  primary key (campo, valor)
);

-- Feriados: esos días los turnos son SADOFE 1 y 2. Los puentes que salgan por decreto se agregan acá.
create table if not exists public.enf_feriados (
  fecha  date primary key
);

-- La clave del tablero (guardada cifrada, nunca en texto) y los intentos fallidos.
create table if not exists public.enf_config (
  id              integer primary key default 1 check (id = 1),
  clave_hash      text,
  actualizado     timestamptz,
  actualizado_por uuid
);
insert into public.enf_config (id) values (1) on conflict do nothing;
create table if not exists public.enf_intentos (
  id  bigint generated always as identity primary key,
  en  timestamptz not null default now()
);

-- Todo privado: nadie lee ni escribe directo, solo a través de las funciones de abajo.
alter table public.enf_valoraciones enable row level security;
alter table public.enf_opciones     enable row level security;
alter table public.enf_feriados     enable row level security;
alter table public.enf_config       enable row level security;
alter table public.enf_intentos     enable row level security;
revoke all on public.enf_valoraciones, public.enf_opciones, public.enf_feriados, public.enf_config, public.enf_intentos
  from anon, authenticated;

insert into public.enf_opciones (campo, valor) values
  ('aisl','no'), ('aisl','contacto'), ('aisl','expandido'), ('aisl','respiratorio'), ('aisl','gotas'),
  ('aisl','neutropenia'), ('gcs_o','4'), ('gcs_o','3'), ('gcs_o','2'), ('gcs_o','1'),
  ('gcs_v','5'), ('gcs_v','4'), ('gcs_v','3'), ('gcs_v','2'), ('gcs_v','1'),
  ('gcs_v','T'), ('gcs_m','6'), ('gcs_m','5'), ('gcs_m','4'), ('gcs_m','3'),
  ('gcs_m','2'), ('gcs_m','1'), ('pup_sim','simetricas'), ('pup_sim','anisocoricas'), ('pup_sim','nv'),
  ('pup_tam','mioticas'), ('pup_tam','medias'), ('pup_tam','midriaticas'), ('pup_tam_i','mioticas'), ('pup_tam_i','medias'),
  ('pup_tam_i','midriaticas'), ('pup_react','reactivas'), ('pup_react','lentas'), ('pup_react','arreactivas'), ('rass','-5'),
  ('rass','-4'), ('rass','-3'), ('rass','-2'), ('rass','-1'), ('rass','0'),
  ('rass','1'), ('rass','2'), ('rass','3'), ('rass','4'), ('rass','nc'),
  ('dolor','eva'), ('dolor','cpot'), ('dolor','nv'), ('eva','0'), ('eva','1'),
  ('eva','2'), ('eva','3'), ('eva','4'), ('eva','5'), ('eva','6'),
  ('eva','7'), ('eva','8'), ('eva','9'), ('eva','10'), ('cpot','0'),
  ('cpot','1'), ('cpot','2'), ('cpot','3'), ('cpot','4'), ('cpot','5'),
  ('cpot','6'), ('cpot','7'), ('cpot','8'), ('ndisp','no'), ('ndisp','dve'),
  ('ndisp','pic'), ('ndisp','otro'), ('sop','aa'), ('sop','canula'), ('sop','mascara'),
  ('sop','cnaf'), ('sop','vni'), ('sop','tqt'), ('sop','avm'), ('via','tet'),
  ('via','tqt'), ('via_fij','si'), ('via_fij','no'), ('via_limpia','si'), ('via_limpia','no'),
  ('drogas','no'), ('drogas','noradrenalina'), ('drogas','vasopresina'), ('drogas','adrenalina'), ('drogas','dopamina'),
  ('drogas','dobutamina'), ('drogas','milrinona'), ('drogas','nitroglicerina'), ('drogas','nitroprusiato'), ('drogas','labetalol'),
  ('drogas','otra'), ('marcapasos','no'), ('marcapasos','transitorio'), ('marcapasos','definitivo'), ('acc_hay','si'),
  ('acc_hay','no'), ('accesos.tipo','avp'), ('accesos.tipo','avc'), ('accesos.tipo','tam'), ('accesos.tipo','hd'),
  ('accesos.loc.avp','mano_d'), ('accesos.loc.avp','mano_i'), ('accesos.loc.avp','antebrazo_d'), ('accesos.loc.avp','antebrazo_i'), ('accesos.loc.avp','pliegue_d'),
  ('accesos.loc.avp','pliegue_i'), ('accesos.loc.avp','brazo_d'), ('accesos.loc.avp','brazo_i'), ('accesos.loc.avp','mmii_d'), ('accesos.loc.avp','mmii_i'),
  ('accesos.loc.avp','yug_ext_d'), ('accesos.loc.avp','yug_ext_i'), ('accesos.loc.avc','subclavia_d'), ('accesos.loc.avc','subclavia_i'), ('accesos.loc.avc','femoral_d'),
  ('accesos.loc.avc','femoral_i'), ('accesos.loc.avc','yugular_post_d'), ('accesos.loc.avc','yugular_post_i'), ('accesos.loc.avc','yugular_ant_d'), ('accesos.loc.avc','yugular_ant_i'),
  ('accesos.loc.tam','radial_d'), ('accesos.loc.tam','radial_i'), ('accesos.loc.tam','humeral_d'), ('accesos.loc.tam','humeral_i'), ('accesos.loc.tam','femoral_d'),
  ('accesos.loc.tam','femoral_i'), ('accesos.loc.tam','pedia_d'), ('accesos.loc.tam','pedia_i'), ('accesos.loc.hd','yugular_d'), ('accesos.loc.hd','yugular_i'),
  ('accesos.loc.hd','femoral_d'), ('accesos.loc.hd','femoral_i'), ('accesos.loc.hd','subclavia_d'), ('accesos.loc.hd','subclavia_i'), ('accesos.cur','si'),
  ('accesos.cur','no'), ('accesos.rot','si'), ('accesos.rot','no'), ('accesos.comp','no'), ('accesos.comp','eritema'),
  ('accesos.comp','dolor'), ('accesos.comp','edema'), ('accesos.comp','secrecion'), ('accesos.comp','hematoma'), ('accesos.comp','infiltracion'),
  ('accesos.comp','obstruccion'), ('accesos.maddox','0'), ('accesos.maddox','1'), ('accesos.maddox','2'), ('accesos.maddox','3'),
  ('accesos.maddox','4'), ('accesos.maddox','5'), ('alim','ayuno'), ('alim','oral'), ('alim','enteral'),
  ('alim','parenteral'), ('son_ali','no'), ('son_ali','sng'), ('son_ali','sog'), ('son_ali','gastrostomia'),
  ('son_ali','yeyunostomia'), ('son_ali','otro'), ('ostomia','no'), ('ostomia','colostomia'), ('ostomia','ileostomia'),
  ('ostomia','otra'), ('uri','espontanea'), ('uri','sonda'), ('uri','anuria'), ('uri_rot','si'),
  ('uri_rot','no'), ('uri_fij','si'), ('uri_fij','no'), ('uri_perm','si'), ('uri_perm','no'),
  ('dren_hay','si'), ('dren_hay','no'), ('drenajes.tipo','pleural'), ('drenajes.tipo','aspirativo'), ('drenajes.tipo','laminar'),
  ('drenajes.tipo','kehr'), ('drenajes.tipo','percutaneo'), ('drenajes.tipo','otro'), ('drenajes.loc','torax_d'), ('drenajes.loc','torax_i'),
  ('drenajes.loc','mediastino'), ('drenajes.loc','abdomen'), ('drenajes.loc','craneo'), ('drenajes.loc','cuello'), ('drenajes.loc','miembro'),
  ('drenajes.loc','otra'), ('piel','si'), ('piel','no'), ('lpp_hay','si'), ('lpp_hay','no'),
  ('lpp.loc','sacro'), ('lpp.loc','talon_d'), ('lpp.loc','talon_i'), ('lpp.loc','trocanter_d'), ('lpp.loc','trocanter_i'),
  ('lpp.loc','isquion_d'), ('lpp.loc','isquion_i'), ('lpp.loc','oreja_d'), ('lpp.loc','oreja_i'), ('lpp.loc','occipital'),
  ('lpp.loc','cara'), ('lpp.loc','otra'), ('lpp.est','1'), ('lpp.est','2'), ('lpp.est','3'),
  ('lpp.est','4'), ('lpp.est','ne'), ('lpp.est','tp'), ('quir','si'), ('quir','no'),
  ('otras','no'), ('otras','humedad'), ('otras','escoriacion'), ('otras','hematoma'), ('otras','quemadura'),
  ('otras','traumatica'), ('otras','otra'), ('pos','supino'), ('pos','semisentado'), ('pos','lat_d'),
  ('pos','lat_i'), ('pos','prono'), ('pos','sillon'), ('pulsera','si'), ('pulsera','no'),
  ('barandas','si'), ('barandas','no'), ('alarmas','si'), ('alarmas','no'), ('medic','si'),
  ('medic','no'), ('medic','nc'), ('bombas','si'), ('bombas','no'), ('bombas','nc'),
  ('colchon','si'), ('colchon','no'), ('colchon','nc')
on conflict do nothing;

insert into public.enf_feriados (fecha) values
  ('2027-01-01'), ('2027-02-08'), ('2027-02-09'), ('2027-03-24'), ('2027-03-26'), ('2027-04-02'),
  ('2027-05-01'), ('2027-05-25'), ('2027-06-20'), ('2027-06-21'), ('2027-07-09'), ('2027-08-16'),
  ('2027-10-11'), ('2027-11-20'), ('2027-12-08'), ('2027-12-25')
on conflict do nothing;

-- =====================================================================
-- 2. El indicador en la app (para dar acceso desde Ajustes) — no sale en el tablero público.
-- =====================================================================
do $$
declare r record; v_tipos text; v_cols text; v_modelo text;
begin
  for r in select conname from pg_constraint
            where conrelid = 'public.hdm_bundles'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.hdm_bundles drop constraint %I', r.conname);
  end loop;
  select string_agg(quote_literal(t), ',') into v_tipos
    from (select distinct tipo as t from public.hdm_bundles where tipo is not null
          union select unnest(array['checklist','evento','tasa','mensual','actividad','infecciones','enfermeria'])) x;
  execute format('alter table public.hdm_bundles add constraint hdm_bundles_tipo_check check (tipo in (%s))', v_tipos);

  if not exists (select 1 from public.hdm_bundles where clave = 'enfermeria') then
    select string_agg(quote_ident(column_name), ',' order by ordinal_position) into v_cols
      from information_schema.columns
     where table_schema = 'public' and table_name = 'hdm_bundles'
       and column_name not in ('id', 'creado', 'created_at', 'actualizado', 'updated_at');
    -- Se copia la fila de un indicador que existe (para no adivinar columnas) y se le pisa lo propio.
    select clave into v_modelo from public.hdm_bundles
     order by (clave = 'infecciones') desc, (tipo = 'checklist') desc, orden limit 1;
    execute format(
      'insert into public.hdm_bundles (%1$s) select %1$s from jsonb_populate_record(null::public.hdm_bundles, $1)', v_cols)
    using (select to_jsonb(b)
                  || coalesce((select jsonb_object_agg(c.column_name, null) from information_schema.columns c
                                where c.table_schema = 'public' and c.table_name = 'hdm_bundles' and c.is_nullable = 'YES'
                                  and c.column_name in ('grupo','calculo','unidad','denominador_bundle',
                                                        'denominador_items','fuente_bundle','fuente_items')), '{}'::jsonb)
                  || jsonb_strip_nulls(jsonb_build_object(
                       'desde_kinexa', case when to_jsonb(b) ? 'desde_kinexa' then false end,
                       'propio', case when to_jsonb(b) ? 'propio' then false end,
                       'pide_cama', case when to_jsonb(b) ? 'pide_cama' then true end))
                  || jsonb_build_object(
                       'clave', 'enfermeria',
                       'nombre', 'Valoración de enfermería al inicio del turno',
                       'tipo', 'enfermeria', 'activo', true,
                       'orden', (select coalesce(max(orden), 0) + 10 from public.hdm_bundles),
                       'area', 'Enfermería',
                       'descripcion', 'Valoración de cada paciente al tomar la guardia, cama por cama. Los resultados son privados.',
                       'sectores', '["UTI A","UTI B","UTI C"]'::jsonb)
             from public.hdm_bundles b where b.clave = v_modelo);
  end if;
end $$;

-- =====================================================================
-- 3. Ayudas internas
-- =====================================================================

create or replace function public.enf_puede_cargar()
returns boolean
language sql stable security definer set search_path to 'public'
as $$
  select exists (select 1 from public.hdm_observadores o where o.id = auth.uid() and o.activo
                   and (o.es_admin or exists (select 1 from public.hdm_accesos a
                                               where a.observador_id = o.id and a.bundle = 'enfermeria')))
$$;
revoke all on function public.enf_puede_cargar() from public, anon;
grant execute on function public.enf_puede_cargar() to authenticated;

create or replace function public.enf_ahora() returns timestamp
language sql stable as $$ select (now() at time zone 'America/Argentina/Buenos_Aires') $$;

-- Cuándo empieza y cuánto dura cada turno (hora de Argentina, fecha de calendario).
create or replace function public.enf_inicio(p_fecha date, p_turno text) returns timestamp
language sql immutable as $$
  select p_fecha + case p_turno when '06 a 12' then interval '6 hours' when '12 a 18' then interval '12 hours'
                                when '18 a 00' then interval '18 hours' when 'SADOFE 2' then interval '12 hours'
                                else interval '0' end
$$;
create or replace function public.enf_fin(p_fecha date, p_turno text) returns timestamp
language sql immutable as $$
  select public.enf_inicio(p_fecha, p_turno) + case when p_turno like 'SADOFE%' then interval '12 hours' else interval '6 hours' end
$$;

create or replace function public.enf_camas(p_servicio text) returns setof text
language sql immutable as $$
  select g::text from generate_series(case p_servicio when 'UTI A' then 1 when 'UTI B' then 9 when 'UTI C' then 21 end,
                                      case p_servicio when 'UTI A' then 8 when 'UTI B' then 20 when 'UTI C' then 27 end) g
$$;

-- Revisa una valoración: devuelve qué está mal, o null si está completa.
create or replace function public.enf_error(d jsonb) returns text
language plpgsql stable security definer set search_path to 'public'
as $function$
declare
  v_k text; v_v jsonb; e jsonb; q record; v_lista text; v_falta text;
  v_req text[] := array['aisl','gcs_o','gcs_v','gcs_m','pup_sim','rass','dolor','ndisp','sop','drogas','marcapasos','acc_hay',
                        'alim','son_ali','ostomia','uri','dren_hay','piel','pos',
                        'pulsera','barandas','alarmas','medic','bombas','colchon'];
begin
  if jsonb_typeof(d) is distinct from 'object' then return 'los datos llegaron mal'; end if;
  if length(coalesce(d->>'obs_txt', '')) > 1000 then return 'la observación es demasiado larga'; end if;

  -- Lo que depende de otra respuesta.
  if d->>'pup_sim' <> 'nv' then v_req := v_req || array['pup_tam','pup_react']; end if;
  if d->>'pup_sim' = 'anisocoricas' then v_req := v_req || array['pup_tam_i']; end if;
  if d->>'dolor' in ('eva','cpot') then v_req := v_req || array[d->>'dolor']; end if;
  if d->>'sop' = 'avm' then v_req := v_req || array['via']; end if;
  if d->>'sop' in ('avm','tqt') then v_req := v_req || array['via_fij','via_limpia']; end if;
  if d->>'uri' = 'sonda' then v_req := v_req || array['uri_rot','uri_fij','uri_perm']; end if;
  if d->>'acc_hay' = 'si' then v_req := v_req || array['accesos']; end if;
  if d->>'dren_hay' = 'si' then v_req := v_req || array['drenajes']; end if;
  if d->>'piel' = 'no' then v_req := v_req || array['lpp_hay','quir','otras']; end if;
  if d->>'piel' = 'no' and d->>'lpp_hay' = 'si' then v_req := v_req || array['lpp']; end if;
  select string_agg(r, ', ') into v_falta from unnest(v_req) r
   where not (d ? r) or d->r in ('null'::jsonb, '""'::jsonb, '[]'::jsonb);
  if v_falta is not null then return 'falta contestar: ' || v_falta; end if;

  for v_k, v_v in select key, value from jsonb_each(d) loop
    if v_k = 'obs_txt' then continue; end if;
    if not (v_k = any(v_req)) then return 'sobra un dato: ' || v_k; end if;
    if v_k in ('accesos','drenajes','lpp') then
      if jsonb_typeof(v_v) <> 'array' then return 'lista mal armada: ' || v_k; end if;
      for e in select * from jsonb_array_elements(v_v) loop
        if jsonb_typeof(e) <> 'object' then return 'lista mal armada: ' || v_k; end if;
        v_lista := case v_k when 'accesos' then 'tipo,loc,cur,rot,comp' || case when e->>'tipo' = 'avp' then ',maddox' else '' end
                            when 'drenajes' then 'tipo,loc' else 'loc,est' end;
        if exists (select 1 from unnest(string_to_array(v_lista, ',')) r where not (e ? r) or e->r in ('null'::jsonb, '""'::jsonb, '[]'::jsonb)) then
          return 'falta completar un elemento de ' || v_k;
        end if;
        for q in select key, value from jsonb_each(e) loop
          if not (q.key = any(string_to_array(v_lista, ','))) then return 'sobra un dato en ' || v_k; end if;
          if q.key = 'comp' then
            if jsonb_typeof(q.value) <> 'array' or exists (select 1 from jsonb_array_elements(q.value) x
                 where not exists (select 1 from public.enf_opciones o where o.campo = 'accesos.comp' and o.valor = x #>> '{}'))
              then return 'opción desconocida en complicaciones'; end if;
          elsif jsonb_typeof(q.value) <> 'string' or not exists (select 1 from public.enf_opciones o
                  where o.campo = v_k || '.' || q.key || case when v_k = 'accesos' and q.key = 'loc' then '.' || (e->>'tipo') else '' end
                    and o.valor = q.value #>> '{}') then
            return 'opción desconocida en ' || v_k || ' (' || q.key || ')';
          end if;
        end loop;
      end loop;
    elsif v_k in ('aisl','ndisp','drogas','alim','son_ali','ostomia','otras') then
      if jsonb_typeof(v_v) <> 'array' or exists (select 1 from jsonb_array_elements(v_v) x
           where not exists (select 1 from public.enf_opciones o where o.campo = v_k and o.valor = x #>> '{}'))
        then return 'opción desconocida en ' || v_k; end if;
    elsif jsonb_typeof(v_v) <> 'string' or not exists (select 1 from public.enf_opciones o where o.campo = v_k and o.valor = v_v #>> '{}') then
      return 'opción desconocida en ' || v_k;
    end if;
  end loop;
  return null;
end;
$function$;

-- Turnos que correspondía cargar entre dos fechas, ya terminados, desde la primera valoración de cada UTI.
-- Sábados, domingos, feriados (y cualquier día en que la mayoría cargó SADOFE) tienen dos turnos; el resto, cuatro.
create or replace function public.enf_turnos_esperados(p_desde date, p_hasta date)
returns table(servicio text, fecha date, turno text)
language sql stable security definer set search_path to 'public'
as $$
  with inicio as (
    select v.servicio, min(public.enf_inicio(v.fecha, v.turno)) as desde from public.enf_valoraciones v group by 1
  ), dias as (
    select g::date as fecha from generate_series(p_desde::timestamp, p_hasta::timestamp, interval '1 day') g
  ), tipo as (
    select d.fecha, extract(isodow from d.fecha) >= 6
                    or exists (select 1 from public.enf_feriados f where f.fecha = d.fecha)
                    or coalesce((select count(*) filter (where v.turno like 'SADOFE%') > count(*) filter (where v.turno not like 'SADOFE%')
                                   from public.enf_valoraciones v where v.fecha = d.fecha), false) as sadofe
      from dias d
  )
  select i.servicio, t.fecha, x.turno
    from inicio i cross join tipo t
    cross join lateral unnest(case when t.sadofe then array['SADOFE 1','SADOFE 2']
                                   else array['00 a 06','06 a 12','12 a 18','18 a 00'] end) x(turno)
   where public.enf_inicio(t.fecha, x.turno) >= i.desde and public.enf_fin(t.fecha, x.turno) <= public.enf_ahora()
$$;

revoke all on function public.enf_ahora(), public.enf_inicio(date, text), public.enf_fin(date, text), public.enf_camas(text),
  public.enf_error(jsonb), public.enf_claves(jsonb), public.enf_lista_claves(jsonb, boolean), public.enf_turnos_esperados(date, date) from public, anon, authenticated;

-- =====================================================================
-- 4. Funciones de la app (con sesión)
-- =====================================================================

-- Cómo está un sector en un turno: qué camas ya se cargaron y qué tenía cada una en su valoración anterior (hasta 48 h).
create or replace function public.enf_estado(p_fecha date, p_turno text, p_servicio text)
returns jsonb
language plpgsql stable security definer set search_path to 'public'
as $function$
declare v_admin boolean; v_ini timestamp := public.enf_inicio(p_fecha, p_turno);
        v_hoy date := public.enf_ahora()::date;
begin
  if not public.enf_puede_cargar() then raise exception 'No tenés acceso a la valoración de enfermería.'; end if;
  select es_admin into v_admin from public.hdm_observadores where id = auth.uid();
  return jsonb_build_object(
    'cargadas', coalesce((
      select jsonb_agg(jsonb_build_object('id', v.id, 'cama', v.cama, 'vacia', v.vacia, 'quien', o.nombre,
               'mio', v.observador_id = auth.uid(), 'creado', v.creado,
               'puede', v_admin or (v.observador_id = auth.uid() and v.fecha >= v_hoy - 60),
               'datos', v.datos))
        from public.enf_valoraciones v left join public.hdm_observadores o on o.id = v.observador_id
       where v.fecha = p_fecha and v.turno = p_turno and v.servicio = p_servicio), '[]'::jsonb),
    'previas', coalesce((
      select jsonb_agg(jsonb_build_object('cama', u.cama, 'fecha', u.fecha, 'turno', u.turno, 'vacia', u.vacia, 'datos', u.datos))
        from (select distinct on (v.cama) v.* from public.enf_valoraciones v
               where v.servicio = p_servicio and v.fecha between p_fecha - 3 and p_fecha
                 and public.enf_inicio(v.fecha, v.turno) < v_ini
                 and public.enf_inicio(v.fecha, v.turno) >= v_ini - interval '48 hours'
               order by v.cama, public.enf_inicio(v.fecha, v.turno) desc) u), '[]'::jsonb));
end;
$function$;
revoke all on function public.enf_estado(date, text, text) from public, anon;
grant execute on function public.enf_estado(date, text, text) to authenticated;

-- Guardar una cama. p_id lo genera el teléfono: si se reenvía (sin señal), no se duplica.
-- p_corrige = true reemplaza una ya guardada (la anterior queda copiada en hdm_correcciones).
create or replace function public.enf_guardar(
  p_id uuid, p_fecha date, p_turno text, p_servicio text, p_cama text,
  p_vacia boolean, p_datos jsonb, p_corrige boolean default false)
returns uuid
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_admin boolean;
  v_previa public.enf_valoraciones;
  v_otra   public.enf_valoraciones;
  v_quien  text;
  v_mal    text;
  v_datos  jsonb := case when coalesce(p_vacia, false) then '{}'::jsonb else coalesce(p_datos, '{}'::jsonb) end;
  v_hoy    date := public.enf_ahora()::date;
begin
  select es_admin into v_admin from public.hdm_observadores where id = auth.uid() and activo;
  if v_admin is null then raise exception 'Tu usuario no está activo.'; end if;
  if not public.enf_puede_cargar() then raise exception 'No tenés acceso a la valoración de enfermería.'; end if;
  if p_id is null or p_fecha is null then raise exception 'Faltan datos de la valoración.'; end if;

  select * into v_previa from public.enf_valoraciones where id = p_id;
  if found and not coalesce(p_corrige, false) then
    if v_previa.observador_id = auth.uid() then return p_id; end if;   -- un reenvío: ya estaba
    raise exception 'Esa valoración ya existe.';
  end if;
  if coalesce(p_corrige, false) then
    if v_previa.id is null then raise exception 'Esa valoración ya no existe.'; end if;
    if not v_admin then
      if v_previa.observador_id is distinct from auth.uid() then raise exception 'Solo podés corregir tus valoraciones.'; end if;
      if v_previa.fecha < v_hoy - 60 then raise exception 'Tiene más de 60 días: pedile a un administrador que la corrija.'; end if;
    end if;
    if (v_previa.fecha, v_previa.turno, v_previa.servicio, v_previa.cama)
       is distinct from (p_fecha, p_turno, p_servicio, p_cama) then
      raise exception 'Al corregir no se cambia la cama ni el turno: borrala y cargala de nuevo.';
    end if;
  end if;

  if p_turno is null or p_turno not in ('00 a 06','06 a 12','12 a 18','18 a 00','SADOFE 1','SADOFE 2') then raise exception 'Ese turno no existe.'; end if;
  if extract(isodow from p_fecha) >= 6 and p_turno not like 'SADOFE%' then raise exception 'Los fines de semana los turnos son SADOFE 1 y SADOFE 2.'; end if;
  if public.enf_inicio(p_fecha, p_turno) > public.enf_ahora() + interval '1 hour' then raise exception 'Ese turno todavía no empezó.'; end if;
  if not v_admin and not coalesce(p_corrige, false) and p_fecha < v_hoy - 7 then
    raise exception 'Pasaron más de 7 días: pedile a un administrador que la cargue.';
  end if;
  if p_cama is null or p_servicio is null or not exists (select 1 from public.enf_camas(p_servicio) c where c = p_cama) then
    raise exception 'La cama % no es de %.', p_cama, p_servicio;
  end if;
  if not coalesce(p_vacia, false) then
    v_mal := public.enf_error(v_datos);
    if v_mal is not null then raise exception 'Cama %: %.', p_cama, v_mal; end if;
  end if;

  if coalesce(p_corrige, false) then
    insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
    values ('enf_valoraciones', p_id::text, 'enfermeria', v_previa.observador_id, 'corregida', to_jsonb(v_previa) - 'claves');
    update public.enf_valoraciones set vacia = coalesce(p_vacia, false), datos = v_datos, actualizado = now() where id = p_id;
    return p_id;
  end if;

  select * into v_otra from public.enf_valoraciones
   where fecha = p_fecha and turno = p_turno and servicio = p_servicio and cama = p_cama;
  if found then
    -- La habían marcado vacía y entró un paciente: la valoración nueva la reemplaza.
    if v_otra.vacia and not coalesce(p_vacia, false) then
      insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
      values ('enf_valoraciones', v_otra.id::text, 'enfermeria', v_otra.observador_id, 'estaba vacía: ingresó un paciente', to_jsonb(v_otra) - 'claves');
      delete from public.enf_valoraciones where id = v_otra.id;
    else
      select nombre into v_quien from public.hdm_observadores where id = v_otra.observador_id;
      raise exception 'La cama % ya la cargó % en ese turno.', p_cama, coalesce(v_quien, 'otra persona');
    end if;
  end if;
  insert into public.enf_valoraciones (id, observador_id, fecha, turno, servicio, cama, vacia, datos)
  values (p_id, auth.uid(), p_fecha, p_turno, p_servicio, p_cama, coalesce(p_vacia, false), v_datos);
  return p_id;
exception when unique_violation then
  raise exception 'La cama % ya se cargó en ese turno.', p_cama;
end;
$function$;
revoke all on function public.enf_guardar(uuid, date, text, text, text, boolean, jsonb, boolean) from public, anon;
grant execute on function public.enf_guardar(uuid, date, text, text, text, boolean, jsonb, boolean) to authenticated;

create or replace function public.enf_borrar(p_id uuid)
returns text
language plpgsql security definer set search_path to 'public'
as $function$
declare v_admin boolean; v_r public.enf_valoraciones;
begin
  select es_admin into v_admin from public.hdm_observadores where id = auth.uid() and activo;
  if v_admin is null or not public.enf_puede_cargar() then raise exception 'No tenés acceso a la valoración de enfermería.'; end if;
  select * into v_r from public.enf_valoraciones where id = p_id;
  if not found then raise exception 'Esa valoración ya no existe.'; end if;
  if not v_admin then
    if v_r.observador_id is distinct from auth.uid() then raise exception 'Solo podés borrar tus valoraciones.'; end if;
    if v_r.fecha < public.enf_ahora()::date - 60 then raise exception 'Tiene más de 60 días: pedile a un administrador que la borre.'; end if;
  end if;
  insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
  values ('enf_valoraciones', p_id::text, 'enfermeria', v_r.observador_id, 'borrada', to_jsonb(v_r) - 'claves');
  delete from public.enf_valoraciones where id = p_id;
  return 'Valoración borrada';
end;
$function$;
revoke all on function public.enf_borrar(uuid) from public, anon;
grant execute on function public.enf_borrar(uuid) to authenticated;

-- Para la tarjeta de la app y para Ajustes.
create or replace function public.enf_resumen()
returns jsonb
language sql stable security definer set search_path to 'public'
as $$
  select case when not public.enf_puede_cargar() then null else jsonb_build_object(
    'hoy', (select count(*) from public.enf_valoraciones where observador_id = auth.uid() and fecha = public.enf_ahora()::date),
    'total', (select count(*) from public.enf_valoraciones),
    'clave', (select clave_hash is not null from public.enf_config where id = 1)) end
$$;
revoke all on function public.enf_resumen() from public, anon;
grant execute on function public.enf_resumen() to authenticated;

create or replace function public.enf_set_clave(p_clave text)
returns text
language plpgsql security definer set search_path to 'public', 'extensions'
as $function$
begin
  if not exists (select 1 from public.hdm_observadores where id = auth.uid() and activo and es_admin) then
    raise exception 'Solo un administrador puede cambiar la clave.';
  end if;
  if length(coalesce(p_clave, '')) < 8 then raise exception 'La clave tiene que tener al menos 8 caracteres.'; end if;
  update public.enf_config set clave_hash = crypt(p_clave, gen_salt('bf', 10)),
         actualizado = now(), actualizado_por = auth.uid() where id = 1;
  return 'Clave guardada';
end;
$function$;
revoke all on function public.enf_set_clave(text) from public, anon;
grant execute on function public.enf_set_clave(text) to authenticated;

-- =====================================================================
-- 5. Tablero (sin sesión, con clave)
-- =====================================================================

-- Después de 10 claves equivocadas en 15 minutos se frena por un rato.
create or replace function public.enf_clave_ok(p_clave text)
returns boolean
language plpgsql security definer set search_path to 'public', 'extensions'
as $function$
declare v_hash text;
begin
  delete from public.enf_intentos where en < now() - interval '1 day';
  if (select count(*) from public.enf_intentos where en > now() - interval '15 minutes') >= 10 then
    raise exception 'Demasiados intentos con clave equivocada. Probá de nuevo en 15 minutos.';
  end if;
  select clave_hash into v_hash from public.enf_config where id = 1;
  if v_hash is null then raise exception 'Todavía no hay clave: la pone un administrador en Ajustes de la app.'; end if;
  if coalesce(p_clave, '') <> '' and crypt(p_clave, v_hash) = v_hash then return true; end if;
  insert into public.enf_intentos default values;
  perform pg_sleep(1);
  return false;
end;
$function$;
revoke all on function public.enf_clave_ok(text) from public, anon, authenticated;

-- Conteos por UTI y turno entre dos fechas (el tablero pide de a un mes como máximo).
create or replace function public.enf_tablero(p_clave text, p_desde date, p_hasta date)
returns jsonb
language plpgsql security definer set search_path to 'public'
as $function$
begin
  if not public.enf_clave_ok(p_clave) then return jsonb_build_object('error', 'Clave incorrecta.'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 31 then
    return jsonb_build_object('error', 'Período inválido.');
  end if;
  return jsonb_build_object(
    'grupos', coalesce((
      select jsonb_agg(jsonb_build_object('servicio', g.servicio, 'turno', g.turno, 'c', g.c)) from (
        select k.servicio, k.turno, jsonb_object_agg(k.clave, k.n) as c
          from (select v.servicio, v.turno, x.clave, count(*) as n
                  from public.enf_valoraciones v cross join lateral unnest(v.claves) x(clave)
                 where v.fecha between p_desde and p_hasta group by 1, 2, 3) k
         group by 1, 2) g), '[]'::jsonb),
    'cobertura', coalesce((
      select jsonb_agg(jsonb_build_object('servicio', q.servicio, 'turno', q.turno, 'esperadas', q.esperadas, 'hechas', q.hechas)) from (
        select e.servicio, e.turno,
               sum((select count(*) from public.enf_camas(e.servicio)))::integer as esperadas,
               sum((select count(*) from public.enf_valoraciones v
                     where v.fecha = e.fecha and v.turno = e.turno and v.servicio = e.servicio))::integer as hechas
          from public.enf_turnos_esperados(p_desde, p_hasta) e group by 1, 2) q), '[]'::jsonb));
end;
$function$;
revoke all on function public.enf_tablero(text, date, date) from public;
grant execute on function public.enf_tablero(text, date, date) to anon, authenticated;

-- Estado actual: la última valoración de cada cama (hasta 48 h) y las camas sin cargar de los últimos turnos.
create or replace function public.enf_actual(p_clave text)
returns jsonb
language plpgsql security definer set search_path to 'public'
as $function$
declare v_ahora timestamp := public.enf_ahora();
begin
  if not public.enf_clave_ok(p_clave) then return jsonb_build_object('error', 'Clave incorrecta.'); end if;
  return jsonb_build_object(
    'desde', (select min(fecha) from public.enf_valoraciones),
    'camas', coalesce((
      select jsonb_agg(jsonb_build_object('servicio', u.servicio, 'cama', u.cama, 'fecha', u.fecha, 'turno', u.turno,
                                          'vacia', u.vacia, 'quien', o.nombre, 'creado', u.creado, 'datos', u.datos))
        from (select distinct on (v.servicio, v.cama) v.* from public.enf_valoraciones v
               where v.fecha >= v_ahora::date - 3 and public.enf_inicio(v.fecha, v.turno) >= v_ahora - interval '48 hours'
               order by v.servicio, v.cama, public.enf_inicio(v.fecha, v.turno) desc) u
        left join public.hdm_observadores o on o.id = u.observador_id), '[]'::jsonb),
    'faltantes', coalesce((
      select jsonb_agg(jsonb_build_object('servicio', e.servicio, 'fecha', e.fecha, 'turno', e.turno,
               'total', (select count(*) from public.enf_camas(e.servicio)),
               'faltan', (select coalesce(jsonb_agg(c order by c::integer), '[]'::jsonb) from public.enf_camas(e.servicio) c
                           where not exists (select 1 from public.enf_valoraciones v where v.fecha = e.fecha and v.turno = e.turno
                                               and v.servicio = e.servicio and v.cama = c)))
             order by public.enf_inicio(e.fecha, e.turno) desc, e.servicio)
        from public.enf_turnos_esperados(v_ahora::date - 3, v_ahora::date) e), '[]'::jsonb));
end;
$function$;
revoke all on function public.enf_actual(text) from public;
grant execute on function public.enf_actual(text) to anon, authenticated;

-- Valoraciones una por una, para el Excel.
create or replace function public.enf_detalle(p_clave text, p_desde date, p_hasta date)
returns jsonb
language plpgsql security definer set search_path to 'public'
as $function$
begin
  if not public.enf_clave_ok(p_clave) then return jsonb_build_object('error', 'Clave incorrecta.'); end if;
  if p_desde is null or p_hasta is null or p_hasta < p_desde or p_hasta - p_desde > 31 then
    return jsonb_build_object('error', 'Período inválido.');
  end if;
  return jsonb_build_object('filas', coalesce((
    select jsonb_agg(jsonb_build_object('fecha', v.fecha, 'turno', v.turno, 'servicio', v.servicio, 'cama', v.cama,
                                        'vacia', v.vacia, 'quien', o.nombre, 'creado', v.creado, 'datos', v.datos)
                     order by public.enf_inicio(v.fecha, v.turno), v.servicio, v.cama::integer)
      from public.enf_valoraciones v left join public.hdm_observadores o on o.id = v.observador_id
     where v.fecha between p_desde and p_hasta), '[]'::jsonb));
end;
$function$;
revoke all on function public.enf_detalle(text, date, date) from public;
grant execute on function public.enf_detalle(text, date, date) to anon, authenticated;

notify pgrst, 'reload schema';

-- 6. Cómo quedó.
select (select count(*) from public.enf_opciones)                                   as opciones,
       (select count(*) from public.enf_feriados)                                   as feriados,
       (select count(*) from public.hdm_bundles where clave = 'enfermeria')         as indicador,
       (select count(*) from public.enf_valoraciones)                               as valoraciones;
