-- =====================================================================
-- Carga automática desde Kinexa
-- El día 1 de cada mes, a las 10, la base de Kinexa calcula el mes anterior del HBEE
-- y lo manda a esta app por la función hdm_importar_kinexa (protegida con una clave).
--   · Conteos: días de vía aérea artificial, pacientes en ARM y traqueostomizados,
--     pacientes en ARM del hospital, prestaciones (los kinesiólogos se repiten del mes anterior)
--   · Eventos: extubaciones (y no programadas) y decanulaciones
-- Lo cargado o corregido a mano nunca se pisa.
-- Correr entero en el SQL Editor del proyecto hdm-hbee. Se puede correr dos veces.
-- =====================================================================

-- 1. De dónde vino cada carga.
alter table public.hdm_mensual add column if not exists origen text;
alter table public.hdm_eventos add column if not exists origen text;
alter table public.hdm_eventos add column if not exists origen_id text;
create unique index if not exists hdm_eventos_origen_id on public.hdm_eventos (origen_id) where origen_id is not null;

-- 2. Qué indicadores llena Kinexa (la app de carga muestra el cartel).
alter table public.hdm_bundles add column if not exists desde_kinexa boolean not null default false;
update public.hdm_bundles set desde_kinexa = true
 where clave in ('vaa','pac_arm','pac_tqt','arm_paciente','prestaciones','extubacion','extub_np','decan_falla');

-- 3. La clave (solo su huella) y el registro de cada envío. Nadie las lee desde la app.
create table if not exists public.hdm_kinexa_config (clave text primary key, valor text not null);
alter table public.hdm_kinexa_config enable row level security;
revoke all on public.hdm_kinexa_config from anon, authenticated;
insert into public.hdm_kinexa_config (clave, valor) values ('secreto_sha256', '8cfbbfe9dd858e684f6398cc23f1a1159e39955f68b4467a49db34ec3a6893d7')
  on conflict (clave) do update set valor = excluded.valor;

create table if not exists public.hdm_kinexa_log (
  id bigint generated always as identity primary key,
  recibido timestamptz not null default now(),
  periodo text,
  resumen jsonb
);
alter table public.hdm_kinexa_log enable row level security;
revoke all on public.hdm_kinexa_log from anon, authenticated;

-- 4. La entrada que usa Kinexa.
create or replace function public.hdm_importar_kinexa(p_secreto text, p_datos jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
declare
  v_hash     text;
  v_obs      uuid;
  m          jsonb;
  ev         jsonb;
  v_id       uuid;
  v_origen   text;
  v_sect     text[];
  v_tipo     text;
  v_valores  jsonb;
  v_prev     numeric;
  v_item     record;
  v_mes      text;
  n_nuevos   int := 0;
  n_act      int := 0;
  n_manual   int := 0;
  e_nuevos   int := 0;
  e_rep      int := 0;
  e_manual   text[] := '{}';
  v_res      jsonb;
begin
  select valor into v_hash from public.hdm_kinexa_config where clave = 'secreto_sha256';
  if v_hash is null or encode(digest(coalesce(p_secreto, ''), 'sha256'), 'hex') <> v_hash then
    raise exception 'No autorizado.';
  end if;

  -- Las cargas quedan a nombre del administrador (el jefe de servicio).
  select id into v_obs from public.hdm_observadores
   where es_admin and activo order by (dni = '34407792') desc, created_at limit 1;

  -- Conteos mensuales
  for m in select value from jsonb_array_elements(coalesce(p_datos->'mensual', '[]'))
  loop
    select sectores into v_sect from public.hdm_bundles
     where clave = m->>'bundle' and activo and tipo = 'mensual';
    if not found then continue; end if;
    if v_sect is not null and not ((m->>'servicio') = any(v_sect)) then continue; end if;

    v_id := null; v_origen := null;
    select id, origen into v_id, v_origen from public.hdm_mensual
     where bundle = m->>'bundle' and periodo = m->>'periodo' and servicio = m->>'servicio';
    if v_id is not null and v_origen is distinct from 'kinexa' then
      n_manual := n_manual + 1;       -- cargado o corregido a mano: no se toca
      continue;
    end if;

    -- Lo que Kinexa no tiene (los kinesiólogos de cada sector) se repite del último mes cargado.
    v_valores := m->'valores';
    for v_item in select i.clave from public.hdm_bundle_items i
                   where i.bundle = m->>'bundle' and i.activo and i.tipo = 'numero' and not (v_valores ? i.clave)
    loop
      select it.valor into v_prev
        from public.hdm_mensual mm join public.hdm_mensual_items it on it.mensual_id = mm.id
       where mm.bundle = m->>'bundle' and mm.servicio = m->>'servicio' and mm.periodo < m->>'periodo'
         and it.item_clave = v_item.clave
       order by mm.periodo desc limit 1;
      if v_prev is not null then v_valores := v_valores || jsonb_build_object(v_item.clave, v_prev); end if;
    end loop;

    if v_id is null then
      insert into public.hdm_mensual (bundle, periodo, servicio, observador_id, origen)
      values (m->>'bundle', m->>'periodo', m->>'servicio', v_obs, 'kinexa')
      returning id into v_id;
      n_nuevos := n_nuevos + 1;
    else
      update public.hdm_mensual set actualizado = now() where id = v_id;
      delete from public.hdm_mensual_items where mensual_id = v_id;
      n_act := n_act + 1;
    end if;
    insert into public.hdm_mensual_items (mensual_id, item_clave, valor)
    select v_id, x.key, (x.value #>> '{}')::numeric
      from jsonb_each(v_valores) x
     where exists (select 1 from public.hdm_bundle_items i
                    where i.bundle = m->>'bundle' and i.clave = x.key and i.activo and i.tipo = 'numero');
  end loop;

  -- Eventos (uno por paciente y día)
  for ev in select value from jsonb_array_elements(coalesce(p_datos->'eventos', '[]'))
  loop
    select tipo, sectores into v_tipo, v_sect from public.hdm_bundles
     where clave = ev->>'bundle' and activo and tipo in ('evento', 'tasa');
    if not found then continue; end if;
    if v_sect is not null and not ((ev->>'servicio') = any(v_sect)) then continue; end if;
    if exists (select 1 from public.hdm_eventos where origen_id = ev->>'clave') then
      e_rep := e_rep + 1; continue;
    end if;
    -- Si ese mes ya tiene casos cargados a mano en este indicador, no se mezclan.
    v_mes := left(ev->>'fecha', 7);
    if exists (select 1 from public.hdm_eventos
                where bundle = ev->>'bundle' and origen is null and to_char(fecha, 'YYYY-MM') = v_mes) then
      if not ((ev->>'bundle') || ' ' || v_mes) = any(e_manual) then
        e_manual := e_manual || ((ev->>'bundle') || ' ' || v_mes);
      end if;
      continue;
    end if;

    insert into public.hdm_eventos
      (bundle, observador_id, fecha, turno, servicio, cama, exito, motivo, reintubacion, observacion, origen, origen_id)
    values (ev->>'bundle', v_obs, (ev->>'fecha')::date, ev->>'turno', ev->>'servicio', nullif(ev->>'cama', ''),
            case when v_tipo = 'tasa' then false else coalesce((ev->>'exito')::boolean, true) end,
            case when exists (select 1 from public.hdm_bundle_items i
                               where i.bundle = ev->>'bundle' and i.clave = ev->>'motivo' and i.tipo = 'motivo')
                 then ev->>'motivo' end,
            case when v_tipo = 'tasa' then coalesce((ev->>'reintubacion')::boolean, false) end,
            'Cargado desde Kinexa', 'kinexa', ev->>'clave');
    e_nuevos := e_nuevos + 1;
  end loop;

  v_res := jsonb_build_object(
    'periodo', p_datos->>'periodo',
    'mensual', jsonb_build_object('nuevos', n_nuevos, 'actualizados', n_act, 'a_mano_sin_tocar', n_manual),
    'eventos', jsonb_build_object('nuevos', e_nuevos, 'ya_estaban', e_rep, 'meses_cargados_a_mano', to_jsonb(e_manual)));
  insert into public.hdm_kinexa_log (periodo, resumen) values (p_datos->>'periodo', v_res);
  return v_res;
end;
$function$;
revoke all on function public.hdm_importar_kinexa(text, jsonb) from public;
grant execute on function public.hdm_importar_kinexa(text, jsonb) to anon;

-- 5. Si corregís a mano un mes que vino de Kinexa, pasa a ser tuyo y Kinexa no lo vuelve a pisar.
do $$
declare v text;
begin
  v := pg_get_functiondef('public.hdm_guardar_mensual(text, text, text, jsonb, boolean)'::regprocedure);
  if position('origen = null' in v) = 0 then
    v := replace(v, 'set observador_id = auth.uid(), actualizado = now()',
                    'set observador_id = auth.uid(), actualizado = now(), origen = null');
    execute v;
  end if;
end $$;

-- Control
select clave, nombre, desde_kinexa from public.hdm_bundles where desde_kinexa order by orden;
