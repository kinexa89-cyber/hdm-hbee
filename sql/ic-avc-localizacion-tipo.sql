-- =====================================================================
-- Control de Infecciones: AVC con localización y tipo de catéter, y más de un
-- AVC por cama (cada uno con su paquete de medidas).
--
-- - Localización (obligatoria): subclavia, femoral, yugular posterior o
--   yugular anterior, derecha o izquierda.
-- - Tipo de catéter (obligatorio): Cook, venoso central o TAM.
-- - No cuentan para el cumplimiento del paquete: sirven para ver el
--   cumplimiento según dónde está y qué catéter es.
-- - Lo cargado antes queda como "sin dato".
--
-- Toca SOLO las tablas y funciones ic_* de Control de Infecciones.
-- Correr entero en el SQL Editor del proyecto hdm-hbee. Se puede correr dos veces.
-- =====================================================================

-- 1. Columnas nuevas.
alter table public.ic_paquetes add column if not exists n            smallint not null default 1;
alter table public.ic_paquetes add column if not exists localizacion text;
alter table public.ic_paquetes add column if not exists tipo_cateter text;

alter table public.ic_paquetes drop constraint if exists ic_paquetes_localizacion_check;
alter table public.ic_paquetes add constraint ic_paquetes_localizacion_check check (localizacion is null or localizacion in
  ('subclavia_d','subclavia_i','femoral_d','femoral_i','yugular_post_d','yugular_post_i','yugular_ant_d','yugular_ant_i'));
alter table public.ic_paquetes drop constraint if exists ic_paquetes_tipo_cateter_check;
alter table public.ic_paquetes add constraint ic_paquetes_tipo_cateter_check check (tipo_cateter is null or tipo_cateter in
  ('cook','venoso_central','tam'));

-- 2. Más de un AVC por cama: la llave pasa a incluir el número de catéter.
do $$
declare r record;
begin
  for r in select conname from pg_constraint
            where conrelid = 'public.ic_paquetes'::regclass and contype = 'u'
              and conname <> 'ic_paquetes_ronda_cama_paquete_n_key'
  loop
    execute format('alter table public.ic_paquetes drop constraint %I', r.conname);
  end loop;
  if not exists (select 1 from pg_constraint where conname = 'ic_paquetes_ronda_cama_paquete_n_key') then
    alter table public.ic_paquetes add constraint ic_paquetes_ronda_cama_paquete_n_key unique (ronda_id, cama, paquete, n);
  end if;
end $$;

-- 3. La ronda armada como la manda la app (para corregir): AVC como lista.
create or replace function public.ic_ronda_json(p_id uuid)
returns jsonb
language sql stable security definer set search_path to 'public'
as $$
  select jsonb_build_object(
    'id', r.id, 'fecha', r.fecha, 'turno', r.turno, 'servicio', r.servicio,
    'observacion', r.observacion,
    'camas', coalesce((select jsonb_agg(jsonb_build_object(
        'cama', c.cama, 'aislamientos', to_jsonb(c.aislamientos),
        'paquetes', coalesce((select jsonb_object_agg(p.paquete,
                     jsonb_strip_nulls(jsonb_build_object('items', p.items, 'flebitis', p.flebitis)))
                     from public.ic_paquetes p where p.ronda_id = r.id and p.cama = c.cama and p.paquete <> 'avc'), '{}'::jsonb)
                    || coalesce((select jsonb_build_object('avc', jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
                           'items', p.items, 'localizacion', p.localizacion, 'tipo', p.tipo_cateter)) order by p.n))
                     from public.ic_paquetes p where p.ronda_id = r.id and p.cama = c.cama and p.paquete = 'avc'
                     having count(*) > 0), '{}'::jsonb))
        order by c.id)
      from public.ic_camas c where c.ronda_id = r.id), '[]'::jsonb))
  from public.ic_rondas r where r.id = p_id
$$;
revoke all on function public.ic_ronda_json(uuid) from public, anon, authenticated;

-- 4. Guardar una ronda (igual que antes, con AVC en lista, localización y tipo obligatorios).
-- p_camas: [{"cama":"5","aislamientos":["contacto"],
--            "paquetes":{"avm":{"items":{...}},
--                        "avc":[{"items":{...},"localizacion":"subclavia_d","tipo":"cook"}, ...],
--                        "avp":{"items":{...},"flebitis":false}}}]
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
  v_lista    jsonb;
  v_n        integer;
  v_loc      text;
  v_tipo     text;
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

  if jsonb_typeof(coalesce(p_camas, '[]'::jsonb)) <> 'array' then raise exception 'Las camas llegaron mal.'; end if;
  if jsonb_array_length(coalesce(p_camas, '[]'::jsonb)) = 0 then
    raise exception 'La ronda está vacía: marcá al menos una cama con paciente.';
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

    for v_paq, v_lista in select key, value from jsonb_each(coalesce(c->'paquetes', '{}'::jsonb)) loop
      if v_paq not in ('avm','avc','avp','sv') then raise exception 'Cama %: dispositivo desconocido.', v_cama; end if;
      if v_paq = 'avm' and p_servicio not in ('UTI A','UTI B','UTI C','Emergencias') then
        raise exception 'En % no se releva el paquete de AVM.', p_servicio;
      end if;
      -- AVC puede venir como lista (varios catéteres); los demás, uno solo.
      if jsonb_typeof(v_lista) <> 'array' then v_lista := jsonb_build_array(v_lista); end if;
      if v_paq <> 'avc' and jsonb_array_length(v_lista) > 1 then
        raise exception 'Cama %: solo el AVC puede cargarse más de una vez.', v_cama;
      end if;
      v_n := 0;
      for v_items in select value from jsonb_array_elements(v_lista) loop
        v_n := v_n + 1;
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
        v_loc := null; v_tipo := null;
        if v_paq = 'avc' then
          v_loc := nullif(trim(coalesce(v_items->>'localizacion', '')), '');
          v_tipo := nullif(trim(coalesce(v_items->>'tipo', '')), '');
          if v_loc is null or v_tipo is null then
            raise exception 'Cama %: falta la localización o el tipo de catéter del AVC.', v_cama;
          end if;
        end if;
        insert into public.ic_paquetes (ronda_id, cama, paquete, n, items, cumple, flebitis, localizacion, tipo_cateter)
        values (p_id, v_cama, v_paq, v_n, v_items->'items',
                not exists (select 1 from jsonb_each(v_items->'items') e where e.value = 'false'::jsonb),
                case when v_paq = 'avp' then coalesce((v_items->>'flebitis')::boolean, false) end,
                v_loc, v_tipo);
      end loop;
    end loop;
  end loop;
  return p_id;
end;
$function$;
grant execute on function public.ic_guardar_ronda(uuid, date, text, text, jsonb, jsonb, text, boolean) to authenticated;

-- 5. Tablero: AVC con el detalle por localización y por tipo.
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
              -- AVC: catéteres y cuántos cumplen, por localización y por tipo.
              'localizacion', case when p.paquete = 'avc' then coalesce((select jsonb_object_agg(z.k, jsonb_build_object('n', z.n, 'cumple', z.si))
                   from (select coalesce(q.localizacion, 'sin_dato') k, count(*) n, count(*) filter (where q.cumple) si
                           from public.ic_paquetes q where q.ronda_id = r.id and q.paquete = 'avc' group by 1) z), '{}'::jsonb) end,
              'tipo', case when p.paquete = 'avc' then coalesce((select jsonb_object_agg(z.k, jsonb_build_object('n', z.n, 'cumple', z.si))
                   from (select coalesce(q.tipo_cateter, 'sin_dato') k, count(*) n, count(*) filter (where q.cumple) si
                           from public.ic_paquetes q where q.ronda_id = r.id and q.paquete = 'avc' group by 1) z), '{}'::jsonb) end,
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

-- 6. Cómo quedó.
select (select count(*) from information_schema.columns
         where table_name = 'ic_paquetes' and column_name in ('n','localizacion','tipo_cateter')) as columnas_nuevas_3,
       (select count(*) from public.ic_paquetes where paquete = 'avc')                            as avc_cargados,
       (select count(*) from public.ic_paquetes where paquete = 'avc' and localizacion is null)    as avc_sin_dato;
