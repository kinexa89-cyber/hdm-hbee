-- =====================================================================
-- Control de Infecciones: paquetes de medidas (AVM, AVC, AVP, sonda vesical)
-- y lavado de manos, relevados en rondas cama por cama.
--
-- - Los datos son privados: NO se ven en el tablero público. Se leen solo
--   desde infecciones.html con la clave que pone un administrador en Ajustes.
-- - Se carga desde la app con el indicador "Paquetes de medidas · Control de
--   Infecciones"; el administrador da el acceso a cada persona en Ajustes.
-- - Se corrige igual que lo demás: cada uno lo suyo de los últimos 60 días,
--   un administrador cualquier ronda. Lo que se borra queda en hdm_correcciones.
--
-- Correr entero en el SQL Editor del proyecto hdm-hbee. Se puede correr dos veces.
-- Después correr sql/control-infecciones-historico.sql (la planilla de oct 2025 a nov 2026).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- 0. Control previo: si falta algo de lo que esto usa, se frena acá y no se toca nada.
do $$
declare v_falta text;
begin
  select string_agg(t || '.' || c, ', ') into v_falta
    from (values ('hdm_observadores','id'), ('hdm_observadores','es_admin'), ('hdm_observadores','activo'),
                 ('hdm_observadores','nombre'), ('hdm_accesos','observador_id'), ('hdm_accesos','bundle'),
                 ('hdm_bundles','clave'), ('hdm_bundles','nombre'), ('hdm_bundles','tipo'),
                 ('hdm_bundles','activo'), ('hdm_bundles','orden')) as x(t, c)
   where not exists (select 1 from information_schema.columns
                      where table_schema = 'public' and table_name = x.t and column_name = x.c);
  if v_falta is not null then
    raise exception 'No se instaló nada. Faltan estas columnas: %. Pasale este mensaje a Claude.', v_falta;
  end if;
end $$;

-- Copia de lo que se borra o se corrige (la misma tabla que usa sql/corregir-cargas.sql).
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

-- =====================================================================
-- 1. Tablas
-- =====================================================================

-- Medidas de cada paquete: lo del cartel y lo de la planilla.
-- Para dejar de relevar una medida, poner activo = false (lo ya cargado no se pierde).
create table if not exists public.ic_items (
  paquete  text not null check (paquete in ('avm','avc','avp','sv')),
  clave    text not null,
  texto    text not null,
  orden    integer not null default 0,
  origen   text,                          -- 'cartel', 'planilla' o 'ambos'
  activo   boolean not null default true,
  primary key (paquete, clave)
);

-- Una ronda = un sector, una fecha y un turno.
create table if not exists public.ic_rondas (
  id             uuid primary key default gen_random_uuid(),
  observador_id  uuid not null default auth.uid(),
  fecha          date not null,
  turno          text not null,
  servicio       text not null,
  hdm            jsonb not null default '{}'::jsonb,  -- lavado de manos: {"m1":{"si":2,"no":1}, ...}
  observacion    text,
  creado         timestamptz not null default now(),
  actualizado    timestamptz
);
create index if not exists ic_rondas_fecha on public.ic_rondas(fecha);

-- Cada cama con paciente que se relevó en la ronda (las vacías no se guardan).
create table if not exists public.ic_camas (
  id            bigint generated always as identity primary key,
  ronda_id      uuid not null references public.ic_rondas(id) on delete cascade,
  cama          text not null,
  aislamientos  text[] not null default '{}',
  unique (ronda_id, cama)
);

-- Cada dispositivo que tenía el paciente, con cada medida: true = cumple, false = no cumple.
create table if not exists public.ic_paquetes (
  id        bigint generated always as identity primary key,
  ronda_id  uuid not null references public.ic_rondas(id) on delete cascade,
  cama      text not null,
  paquete   text not null check (paquete in ('avm','avc','avp','sv')),
  items     jsonb not null,
  cumple    boolean not null,          -- todo o nada: cumple solo si cumple todas las medidas
  flebitis  boolean,                   -- solo AVP; es un resultado, no una medida del paquete
  unique (ronda_id, cama, paquete)
);

-- Lo que viene de la planilla de Drive (oct 2025 – nov 2026): una fila por ronda, ya contada.
create table if not exists public.ic_historico (
  id            bigint generated always as identity primary key,
  hoja          text not null,
  fila          integer not null,
  servicio      text not null,
  fecha         date not null,
  turno         text,
  camas         integer not null default 0,
  aislamientos  jsonb not null default '{}'::jsonb,
  -- {"avm":{"pacientes":5,"cumple":3,"fallas":{"cabecera":1,...},"flebitis":0}, ...}
  paquetes      jsonb not null default '{}'::jsonb,
  unique (hoja, fila)
);

-- La clave del tablero de Control de Infecciones (guardada cifrada, nunca en texto).
create table if not exists public.ic_config (
  id              integer primary key default 1 check (id = 1),
  clave_hash      text,
  actualizado     timestamptz,
  actualizado_por uuid
);
insert into public.ic_config (id) values (1) on conflict do nothing;

-- Todo privado: nadie lee ni escribe directo, solo a través de las funciones de abajo.
alter table public.ic_items     enable row level security;
alter table public.ic_rondas    enable row level security;
alter table public.ic_camas     enable row level security;
alter table public.ic_paquetes  enable row level security;
alter table public.ic_historico enable row level security;
alter table public.ic_config    enable row level security;
revoke all on public.ic_rondas, public.ic_camas, public.ic_paquetes, public.ic_historico, public.ic_config
  from anon, authenticated;
-- Las medidas no son datos de pacientes: los usuarios con sesión las pueden leer.
revoke all on public.ic_items from anon;
grant select on public.ic_items to authenticated;
drop policy if exists ic_items_leer on public.ic_items;
create policy ic_items_leer on public.ic_items for select to authenticated using (true);

-- =====================================================================
-- 2. Medidas (cartel + planilla). Lo que dicen igual va una sola vez.
-- =====================================================================
insert into public.ic_items (paquete, clave, texto, orden, origen) values
  ('avm','cabecera',     'Cabecera a 30-45°',                                  1, 'ambos'),
  ('avm','higiene_bucal','Higiene bucal',                                      2, 'ambos'),
  ('avm','cuff',         'Presión del cuff 25-30',                             3, 'cartel'),
  ('avm','filtro',       'Filtro activo, limpio y seco',                       4, 'ambos'),
  ('avm','asp_cerrado',  'Sistema de aspiración cerrado',                      5, 'ambos'),
  ('avm','asp_limpio',   'Sistema cerrado de aspiración limpio y seco',        6, 'ambos'),

  ('avc','curacion',     'Curación limpia y seca',                             1, 'ambos'),
  ('avc','fecha_sitio',  'Fecha de colocación y curación en el sitio',         2, 'ambos'),
  ('avc','valvulas',     'Prolongadores con válvulas autosellantes',           3, 'cartel'),
  ('avc','guias_fecha',  'Guías con fecha de colocación',                      4, 'ambos'),
  ('avc','soluciones',   'Soluciones que se infunden con rótulo y fecha',      5, 'ambos'),

  ('avp','limpia',       'Curación limpia y seca',                             1, 'ambos'),
  ('avp','rotulo',       'Rótulo de colocación en el sitio',                   2, 'ambos'),
  ('avp','sitio_visible','Sitio de punción visible y valorable',               3, 'cartel'),
  ('avp','aposito',      'Apósito transparente',                               4, 'planilla'),
  ('avp','prolongador',  'Prolongador bifurcado',                              5, 'cartel'),
  ('avp','circuito',     'Circuito cerrado',                                   6, 'planilla'),
  ('avp','guias_turno',  'Fecha y turno en las guías',                         7, 'ambos'),

  ('sv','fijada',        'Sonda fijada en la cara interna del muslo',          1, 'ambos'),
  ('sv','cerrado',       'Sistema cerrado de recolección',                     2, 'ambos'),
  ('sv','bolsa_vejiga',  'Bolsa por debajo del nivel de la vejiga',            3, 'ambos'),
  ('sv','bolsa_piso',    'Bolsa sin contacto con el piso',                     4, 'ambos'),
  ('sv','meato',         'Higiene del meato urinario',                         5, 'cartel'),
  ('sv','descarte',      'Elemento de descarte individual',                    6, 'ambos')
on conflict (paquete, clave) do nothing;

-- =====================================================================
-- 3. El indicador en la app (para dar acceso desde Ajustes) — no sale en el tablero público.
-- =====================================================================
do $$
declare r record; v_tipos text; v_cols text; v_modelo text;
begin
  -- El tipo nuevo 'infecciones' tiene que estar permitido.
  for r in select conname from pg_constraint
            where conrelid = 'public.hdm_bundles'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%tipo%'
  loop
    execute format('alter table public.hdm_bundles drop constraint %I', r.conname);
  end loop;
  select string_agg(quote_literal(t), ',') into v_tipos
    from (select distinct tipo as t from public.hdm_bundles where tipo is not null
          union select 'infecciones') x;
  execute format('alter table public.hdm_bundles add constraint hdm_bundles_tipo_check check (tipo in (%s))', v_tipos);

  if not exists (select 1 from public.hdm_bundles where clave = 'infecciones') then
    select string_agg(quote_ident(column_name), ',' order by ordinal_position) into v_cols
      from information_schema.columns
     where table_schema = 'public' and table_name = 'hdm_bundles'
       and column_name not in ('id', 'creado', 'created_at', 'actualizado', 'updated_at');
    -- Se copia la fila de un indicador que existe (para no adivinar columnas) y se le pisa lo propio.
    select clave into v_modelo from public.hdm_bundles
     order by (clave = 'academica') desc, (tipo = 'checklist') desc, orden limit 1;
    execute format(
      'insert into public.hdm_bundles (%1$s) select %1$s from jsonb_populate_record(null::public.hdm_bundles, $1)', v_cols)
    -- De la fila modelo se vacía lo que la ataría a otro indicador (grupo, cálculos, Kinexa…).
    using (select to_jsonb(b)
                  -- (solo las columnas que aceptan vacío; las obligatorias, como la meta, quedan como en el modelo)
                  || coalesce((select jsonb_object_agg(c.column_name, null) from information_schema.columns c
                                where c.table_schema = 'public' and c.table_name = 'hdm_bundles' and c.is_nullable = 'YES'
                                  and c.column_name in ('grupo','calculo','unidad','denominador_bundle',
                                                        'denominador_items','fuente_bundle','fuente_items')), '{}'::jsonb)
                  || jsonb_strip_nulls(jsonb_build_object(
                       'desde_kinexa', case when to_jsonb(b) ? 'desde_kinexa' then false end,
                       'propio', case when to_jsonb(b) ? 'propio' then false end,
                       'pide_cama', case when to_jsonb(b) ? 'pide_cama' then true end))
                  || jsonb_build_object(
                       'clave', 'infecciones',
                       'nombre', 'Paquetes de medidas · Control de Infecciones',
                       'tipo', 'infecciones', 'activo', true,
                       'orden', (select coalesce(max(orden), 0) + 10 from public.hdm_bundles),
                       'area', 'Control de Infecciones',
                       'descripcion', 'Ronda cama por cama: lavado de manos y paquetes de medidas de AVM, AVC, AVP y sonda vesical. Los resultados son privados.',
                       'sectores', '["UTI A","UTI B","UTI C","Emergencias","UCMM B","UCMM C"]'::jsonb)
             from public.hdm_bundles b where b.clave = v_modelo);
  end if;
end $$;

-- =====================================================================
-- 4. Funciones de la app (con sesión)
-- =====================================================================

-- ¿Puede cargar Control de Infecciones? (los administradores siempre)
create or replace function public.ic_puede_cargar()
returns boolean
language sql stable security definer set search_path to 'public'
as $$
  select exists (select 1 from public.hdm_observadores o where o.id = auth.uid() and o.activo
                   and (o.es_admin or exists (select 1 from public.hdm_accesos a
                                               where a.observador_id = o.id and a.bundle = 'infecciones')))
$$;
grant execute on function public.ic_puede_cargar() to authenticated;

-- Ronda de un sector, armada como la manda la app (sirve para corregirla).
create or replace function public.ic_ronda_json(p_id uuid)
returns jsonb
language sql stable security definer set search_path to 'public'
as $$
  select jsonb_build_object(
    'id', r.id, 'fecha', r.fecha, 'turno', r.turno, 'servicio', r.servicio, 'hdm', r.hdm,
    'observacion', r.observacion,
    'camas', coalesce((select jsonb_agg(jsonb_build_object(
        'cama', c.cama, 'aislamientos', to_jsonb(c.aislamientos),
        'paquetes', coalesce((select jsonb_object_agg(p.paquete,
                     jsonb_strip_nulls(jsonb_build_object('items', p.items, 'flebitis', p.flebitis)))
                     from public.ic_paquetes p where p.ronda_id = r.id and p.cama = c.cama), '{}'::jsonb))
        order by c.id)
      from public.ic_camas c where c.ronda_id = r.id), '[]'::jsonb))
  from public.ic_rondas r where r.id = p_id
$$;
revoke all on function public.ic_ronda_json(uuid) from public, anon, authenticated;

-- Guardar una ronda. p_id lo genera el teléfono: si se reenvía (sin señal), no se duplica.
-- p_corrige = true reemplaza una ronda ya guardada (la anterior queda copiada en hdm_correcciones).
-- p_camas: [{"cama":"5","aislamientos":["contacto"],
--            "paquetes":{"avm":{"items":{"cabecera":true,...}},"avp":{"items":{...},"flebitis":false}}}]
-- p_hdm:   {"m1":{"si":2,"no":1},"m2":{...},...,"m5":{...}}
create or replace function public.ic_guardar_ronda(
  p_id uuid, p_fecha date, p_turno text, p_servicio text, p_camas jsonb,
  p_hdm jsonb default '{}'::jsonb, p_observacion text default null, p_corrige boolean default false)
returns uuid
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_admin    boolean;
  v_previa   public.ic_rondas;
  v_existe   boolean;
  v_sectores jsonb;
  c          jsonb;
  v_cama     text;
  v_aisl     text[];
  v_paq      text;
  v_items    jsonb;
  v_hdm      jsonb := '{}'::jsonb;
  v_m        text;
  v_si       integer;
  v_no       integer;
  v_vistas   text[] := '{}';
  v_hoy      date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
begin
  select es_admin into v_admin from public.hdm_observadores where id = auth.uid() and activo;
  if v_admin is null then raise exception 'Tu usuario no está activo.'; end if;
  if not public.ic_puede_cargar() then raise exception 'No tenés acceso a Control de Infecciones.'; end if;
  if p_id is null then raise exception 'Falta el identificador de la ronda.'; end if;

  select * into v_previa from public.ic_rondas where id = p_id;
  v_existe := found;
  if v_existe and not coalesce(p_corrige, false) then
    -- Ya estaba guardada (un reenvío sin señal): no se duplica.
    if v_previa.observador_id = auth.uid() then return p_id; end if;
    raise exception 'Esa ronda ya existe.';
  end if;
  if v_existe then
    if not v_admin then
      if v_previa.observador_id is distinct from auth.uid() then raise exception 'Solo podés corregir tus rondas.'; end if;
      if v_previa.fecha < v_hoy - 60 then raise exception 'Tiene más de 60 días: pedile a un administrador que la corrija.'; end if;
    end if;
  elsif coalesce(p_corrige, false) then
    raise exception 'Esa ronda ya no existe.';
  end if;

  -- Fecha, turno y sector
  if p_fecha is null then raise exception 'Falta la fecha.'; end if;
  if p_fecha > v_hoy then raise exception 'Esa fecha todavía no llegó.'; end if;
  if not v_admin and p_fecha < v_hoy - 60 then raise exception 'Solo un administrador puede cargar rondas de hace más de 60 días.'; end if;
  if coalesce(trim(p_turno), '') = '' then raise exception 'Falta el turno.'; end if;
  select coalesce(to_jsonb(sectores), '[]'::jsonb) into v_sectores from public.hdm_bundles where clave = 'infecciones';
  if not coalesce(v_sectores ? p_servicio, false) then raise exception 'Ese sector no se releva.'; end if;

  -- Lavado de manos: cinco momentos, cuántos cumplieron y cuántos no.
  for v_m in select unnest(array['m1','m2','m3','m4','m5']) loop
    v_si := greatest(coalesce((p_hdm->v_m->>'si')::integer, 0), 0);
    v_no := greatest(coalesce((p_hdm->v_m->>'no')::integer, 0), 0);
    if v_si + v_no > 0 then v_hdm := v_hdm || jsonb_build_object(v_m, jsonb_build_object('si', v_si, 'no', v_no)); end if;
  end loop;

  if jsonb_typeof(coalesce(p_camas, '[]'::jsonb)) <> 'array' then raise exception 'Las camas llegaron mal.'; end if;
  if jsonb_array_length(coalesce(p_camas, '[]'::jsonb)) = 0 and v_hdm = '{}'::jsonb then
    raise exception 'La ronda está vacía: marcá al menos una cama con paciente o una observación de lavado de manos.';
  end if;

  -- Corrección: se guarda la versión anterior y se vacía para volver a llenarla.
  if v_existe then
    insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
    values ('ic_rondas', p_id::text, 'infecciones', v_previa.observador_id, 'corregida', public.ic_ronda_json(p_id));
    delete from public.ic_camas where ronda_id = p_id;
    delete from public.ic_paquetes where ronda_id = p_id;
    update public.ic_rondas set fecha = p_fecha, turno = trim(p_turno), servicio = p_servicio, hdm = v_hdm,
           observacion = nullif(trim(coalesce(p_observacion, '')), ''), actualizado = now()
     where id = p_id;
  else
    insert into public.ic_rondas (id, observador_id, fecha, turno, servicio, hdm, observacion)
    values (p_id, auth.uid(), p_fecha, trim(p_turno), p_servicio, v_hdm, nullif(trim(coalesce(p_observacion, '')), ''));
  end if;

  for c in select * from jsonb_array_elements(coalesce(p_camas, '[]'::jsonb)) loop
    v_cama := trim(coalesce(c->>'cama', ''));
    if v_cama = '' then raise exception 'Hay una cama sin número.'; end if;
    if v_cama = any(v_vistas) then raise exception 'La cama % está dos veces.', v_cama; end if;
    v_vistas := v_vistas || v_cama;

    select coalesce(array_agg(distinct a order by a), '{}') into v_aisl
      from jsonb_array_elements_text(coalesce(c->'aislamientos', '[]'::jsonb)) a;
    if exists (select 1 from unnest(v_aisl) a where a not in ('contacto','expandido','respiratorio','gotas','neutropenia')) then
      raise exception 'Cama %: tipo de aislamiento desconocido.', v_cama;
    end if;
    insert into public.ic_camas (ronda_id, cama, aislamientos) values (p_id, v_cama, v_aisl);

    for v_paq, v_items in select key, value from jsonb_each(coalesce(c->'paquetes', '{}'::jsonb)) loop
      if v_paq not in ('avm','avc','avp','sv') then raise exception 'Cama %: dispositivo desconocido.', v_cama; end if;
      if v_paq = 'avm' and p_servicio not in ('UTI A','UTI B','UTI C','Emergencias') then
        raise exception 'En % no se releva el paquete de AVM.', p_servicio;
      end if;
      -- Solo medidas que existen, con sí o no.
      if exists (select 1 from jsonb_each(coalesce(v_items->'items', '{}'::jsonb)) e
                  where jsonb_typeof(e.value) <> 'boolean'
                     or not exists (select 1 from public.ic_items i where i.paquete = v_paq and i.clave = e.key)) then
        raise exception 'Cama %: hay una medida que no corresponde.', v_cama;
      end if;
      -- Tienen que venir todas las medidas activas del paquete.
      if exists (select 1 from public.ic_items i where i.paquete = v_paq and i.activo
                    and not (coalesce(v_items->'items', '{}'::jsonb) ? i.clave)) then
        raise exception 'Cama %: falta contestar alguna medida de %.', v_cama, upper(v_paq);
      end if;
      insert into public.ic_paquetes (ronda_id, cama, paquete, items, cumple, flebitis)
      values (p_id, v_cama, v_paq, v_items->'items',
              not exists (select 1 from jsonb_each(v_items->'items') e where e.value = 'false'::jsonb),
              case when v_paq = 'avp' then coalesce((v_items->>'flebitis')::boolean, false) end);
    end loop;
  end loop;
  return p_id;
end;
$function$;
grant execute on function public.ic_guardar_ronda(uuid, date, text, text, jsonb, jsonb, text, boolean) to authenticated;

-- Mis rondas (o las de todos, para un administrador), de la más nueva a la más vieja.
create or replace function public.ic_mis_rondas(p_dias integer default 60, p_todos boolean default false)
returns table(id uuid, fecha date, turno text, servicio text, creado timestamptz, actualizado timestamptz,
              camas integer, dispositivos integer, cumplen integer, quien text, mio boolean, puede_corregir boolean,
              detalle jsonb)
language plpgsql stable security definer set search_path to 'public'
as $function$
declare
  v_admin boolean;
  v_hoy date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
begin
  select es_admin into v_admin from public.hdm_observadores where hdm_observadores.id = auth.uid() and activo;
  if v_admin is null or not public.ic_puede_cargar() then raise exception 'No tenés acceso a Control de Infecciones.'; end if;
  p_todos := coalesce(p_todos, false) and v_admin;
  return query
    select r.id, r.fecha, r.turno, r.servicio, r.creado, r.actualizado,
           (select count(*)::integer from public.ic_camas c where c.ronda_id = r.id),
           (select count(*)::integer from public.ic_paquetes p where p.ronda_id = r.id),
           (select count(*)::integer from public.ic_paquetes p where p.ronda_id = r.id and p.cumple),
           o.nombre::text, r.observador_id = auth.uid(),
           v_admin or (r.observador_id = auth.uid() and r.fecha >= v_hoy - 60),
           public.ic_ronda_json(r.id)
      from public.ic_rondas r left join public.hdm_observadores o on o.id = r.observador_id
     where r.fecha >= v_hoy - greatest(coalesce(p_dias, 60), 1)
       and (p_todos or r.observador_id = auth.uid())
     order by r.fecha desc, r.creado desc
     limit 200;
end;
$function$;
grant execute on function public.ic_mis_rondas(integer, boolean) to authenticated;

-- Borrar una ronda (queda copiada en hdm_correcciones).
create or replace function public.ic_borrar_ronda(p_id uuid, p_motivo text default null)
returns text
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_admin boolean;
  v_r public.ic_rondas;
begin
  select es_admin into v_admin from public.hdm_observadores where id = auth.uid() and activo;
  if v_admin is null or not public.ic_puede_cargar() then raise exception 'No tenés acceso a Control de Infecciones.'; end if;
  select * into v_r from public.ic_rondas where id = p_id;
  if not found then raise exception 'Esa ronda ya no existe.'; end if;
  if not v_admin then
    if v_r.observador_id is distinct from auth.uid() then raise exception 'Solo podés borrar tus rondas.'; end if;
    if v_r.fecha < (now() at time zone 'America/Argentina/Buenos_Aires')::date - 60 then
      raise exception 'Tiene más de 60 días: pedile a un administrador que la borre.';
    end if;
  end if;
  insert into public.hdm_correcciones (tabla, registro_id, bundle, cargado_por, motivo, datos)
  values ('ic_rondas', p_id::text, 'infecciones', v_r.observador_id,
          nullif(trim(coalesce(p_motivo, '')), ''), public.ic_ronda_json(p_id));
  delete from public.ic_rondas where id = p_id;
  return 'Ronda borrada';
end;
$function$;
grant execute on function public.ic_borrar_ronda(uuid, text) to authenticated;

-- Para la tarjeta de la app: rondas de hoy (de todos) y total cargado.
create or replace function public.ic_resumen(p_fecha date default null)
returns jsonb
language sql stable security definer set search_path to 'public'
as $$
  select case when not public.ic_puede_cargar() then null else jsonb_build_object(
    'hoy', (select count(*) from public.ic_rondas
             where fecha = coalesce(p_fecha, (now() at time zone 'America/Argentina/Buenos_Aires')::date)),
    'rondas', (select count(*) from public.ic_rondas),
    'historico', (select count(*) from public.ic_historico),
    'clave', (select clave_hash is not null from public.ic_config where id = 1)) end
$$;
grant execute on function public.ic_resumen(date) to authenticated;

-- Poner o cambiar la clave del tablero (solo administradores).
create or replace function public.ic_set_clave(p_clave text)
returns text
language plpgsql security definer set search_path to 'public', 'extensions'
as $function$
begin
  if not exists (select 1 from public.hdm_observadores where id = auth.uid() and activo and es_admin) then
    raise exception 'Solo un administrador puede cambiar la clave.';
  end if;
  if length(coalesce(p_clave, '')) < 8 then raise exception 'La clave tiene que tener al menos 8 caracteres.'; end if;
  update public.ic_config set clave_hash = crypt(p_clave, gen_salt('bf', 10)),
         actualizado = now(), actualizado_por = auth.uid() where id = 1;
  return 'Clave guardada';
end;
$function$;
grant execute on function public.ic_set_clave(text) to authenticated;

-- =====================================================================
-- 5. Tablero de Control de Infecciones (sin sesión, con clave)
-- =====================================================================

-- Intentos fallidos de clave: después de 10 en 15 minutos se frena por un rato.
create table if not exists public.ic_intentos (
  id     bigint generated always as identity primary key,
  en     timestamptz not null default now()
);
alter table public.ic_intentos enable row level security;
revoke all on public.ic_intentos from anon, authenticated;

create or replace function public.ic_clave_ok(p_clave text)
returns boolean
language plpgsql security definer set search_path to 'public', 'extensions'
as $function$
declare v_hash text;
begin
  delete from public.ic_intentos where en < now() - interval '1 day';
  if (select count(*) from public.ic_intentos where en > now() - interval '15 minutes') >= 10 then
    raise exception 'Demasiados intentos con clave equivocada. Probá de nuevo en 15 minutos.';
  end if;
  select clave_hash into v_hash from public.ic_config where id = 1;
  if v_hash is null then raise exception 'Todavía no hay clave: la pone un administrador en Ajustes de la app.'; end if;
  if coalesce(p_clave, '') <> '' and crypt(p_clave, v_hash) = v_hash then return true; end if;
  insert into public.ic_intentos default values;
  perform pg_sleep(1);
  return false;
end;
$function$;
revoke all on function public.ic_clave_ok(text) from public, anon, authenticated;

-- Todo lo que necesita el tablero, con la misma forma para lo de la app y lo de la planilla:
-- una fila por ronda con sus conteos (pacientes, cumplen, fallas y evaluados por medida).
create or replace function public.ic_tablero(p_clave text, p_desde date default null, p_hasta date default null)
returns jsonb
language plpgsql security definer set search_path to 'public'
as $function$
begin
  -- Clave equivocada: se devuelve un error (sin cortar), así el intento fallido queda anotado.
  if not public.ic_clave_ok(p_clave) then return jsonb_build_object('error', 'Clave incorrecta.'); end if;
  return jsonb_build_object(
    'items', (select jsonb_agg(jsonb_build_object('paquete', paquete, 'clave', clave, 'texto', texto,
                                                  'orden', orden, 'activo', activo) order by paquete, orden)
                from public.ic_items),
    'sectores', (select to_jsonb(sectores) from public.hdm_bundles where clave = 'infecciones'),
    'rondas', coalesce((
      select jsonb_agg(x order by x->>'fecha', x->>'servicio') from (
        -- Rondas de la app
        select jsonb_build_object(
          'origen', 'app', 'id', r.id, 'fecha', r.fecha, 'turno', r.turno, 'servicio', r.servicio, 'hdm', r.hdm,
          'camas', (select count(*) from public.ic_camas c where c.ronda_id = r.id),
          'aislamientos', coalesce((select jsonb_object_agg(a, n) from (
              select a, count(*) n from public.ic_camas c, unnest(c.aislamientos) a
               where c.ronda_id = r.id group by a) z), '{}'::jsonb),
          'aislados', (select count(*) from public.ic_camas c where c.ronda_id = r.id and cardinality(c.aislamientos) > 0),
          'paquetes', coalesce((select jsonb_object_agg(p.paquete, jsonb_build_object(
              'pacientes', p.n, 'cumple', p.si, 'flebitis', p.fleb,
              'fallas', coalesce((select jsonb_object_agg(e.key, e.n) from (
                   select e.key, count(*) filter (where e.value = 'false'::jsonb) n
                     from public.ic_paquetes q, jsonb_each(q.items) e
                    where q.ronda_id = r.id and q.paquete = p.paquete group by e.key) e), '{}'::jsonb),
              'evaluados', coalesce((select jsonb_object_agg(e.key, e.n) from (
                   select e.key, count(*) n
                     from public.ic_paquetes q, jsonb_each(q.items) e
                    where q.ronda_id = r.id and q.paquete = p.paquete group by e.key) e), '{}'::jsonb)))
            from (select paquete, count(*) n, count(*) filter (where cumple) si,
                         count(*) filter (where flebitis) fleb
                    from public.ic_paquetes where ronda_id = r.id group by paquete) p), '{}'::jsonb)) x
          from public.ic_rondas r
         where (p_desde is null or r.fecha >= p_desde) and (p_hasta is null or r.fecha <= p_hasta)
        union all
        -- Rondas de la planilla (las medidas que no se relevaban no cuentan como evaluadas)
        select jsonb_build_object(
          'origen', 'planilla', 'id', h.id, 'fecha', h.fecha, 'turno', h.turno, 'servicio', h.servicio, 'hdm', '{}'::jsonb,
          'camas', h.camas, 'aislamientos', h.aislamientos, 'aislados', null,
          'paquetes', coalesce((select jsonb_object_agg(k, v || jsonb_build_object(
              'evaluados', coalesce((select jsonb_object_agg(f, (v->>'pacientes')::integer)
                                       from jsonb_object_keys(v->'fallas') f), '{}'::jsonb)))
            from jsonb_each(h.paquetes) p(k, v)), '{}'::jsonb))
          from public.ic_historico h
         where (p_desde is null or h.fecha >= p_desde) and (p_hasta is null or h.fecha <= p_hasta)
      ) t(x)), '[]'::jsonb));
end;
$function$;
grant execute on function public.ic_tablero(text, date, date) to anon, authenticated;

-- Probar la clave sin bajar datos (pantalla de entrada del tablero).
create or replace function public.ic_probar_clave(p_clave text)
returns boolean
language sql security definer set search_path to 'public'
as $$ select public.ic_clave_ok(p_clave) $$;
grant execute on function public.ic_probar_clave(text) to anon, authenticated;

-- =====================================================================
-- Control: tiene que aparecer el indicador, 24 medidas y las funciones.
-- =====================================================================
select (select nombre from public.hdm_bundles where clave = 'infecciones') as indicador,
       (select count(*) from public.ic_items) as medidas,
       (select string_agg(proname, ', ' order by proname) from pg_proc
         where pronamespace = 'public'::regnamespace and proname like 'ic\_%') as funciones,
       (select clave_hash is not null from public.ic_config) as tiene_clave;
