-- =====================================================================
-- Fecha de guardia: lo que se carga entre las 00 y las 8 de la mañana
-- (hora de Buenos Aires) queda con la fecha del día anterior, el día en
-- que empezó la guardia.
--
-- - Las observaciones de higiene de manos ya llegan con esa fecha desde la app.
-- - Los controles por ronda (hdm_registros) toman la fecha en la base: un
--   disparador les pone la de la guardia. Si el control se cargó sin señal
--   y se envía después, la app manda la fecha de la guardia en que se cargó
--   (función hdm_guardar_registro_en) y se respeta esa.
-- - Los eventos y las clases no se tocan: la fecha la elige quien carga.
-- Correr entero en el SQL Editor del proyecto hdm-hbee.
-- =====================================================================

create or replace function public.hdm_fecha_guardia(p_momento timestamptz default now())
returns date
language sql
stable
as $$
  select case
    when (p_momento at time zone 'America/Argentina/Buenos_Aires')::time < time '08:00'
      then (p_momento at time zone 'America/Argentina/Buenos_Aires')::date - 1
    else (p_momento at time zone 'America/Argentina/Buenos_Aires')::date
  end
$$;

-- Disparador de los controles: usa la fecha que mandó la app (si es de los últimos 7 días)
-- o, si no mandó ninguna, la de la guardia actual. Una fecha lejana (carga histórica) se respeta.
create or replace function public.hdm_poner_fecha_guardia()
returns trigger
language plpgsql
as $$
declare
  v_local date := (now() at time zone 'America/Argentina/Buenos_Aires')::date;
  v_pedida date;
begin
  begin
    v_pedida := nullif(current_setting('hdm.fecha', true), '')::date;
  exception when others then v_pedida := null;
  end;
  if v_pedida is not null and v_pedida between v_local - 7 and v_local then
    new.fecha := v_pedida;
  elsif new.fecha is null or new.fecha between v_local - 1 and v_local + 1 then
    new.fecha := public.hdm_fecha_guardia(now());
  end if;
  return new;
end;
$$;

-- Las observaciones ya traen su fecha desde la app: no llevan disparador.
drop trigger if exists hdm_fecha_guardia on public.hdm_observaciones;
drop trigger if exists hdm_fecha_guardia on public.hdm_registros;
create trigger hdm_fecha_guardia before insert on public.hdm_registros
  for each row execute function public.hdm_poner_fecha_guardia();

-- Guardar un control con la fecha de la guardia en que se cargó (para lo que se envía después,
-- cuando vuelve la señal). Hace lo mismo que hdm_guardar_registro, con los mismos controles de acceso.
do $$
declare v_tipo text;
begin
  select format_type(t, null) into v_tipo
    from pg_proc p, unnest(p.proargtypes) with ordinality as a(t, i)
   where p.proname = 'hdm_guardar_registro' and p.pronamespace = 'public'::regnamespace
     and p.proargnames[i] = 'p_items'
   limit 1;
  if v_tipo is null then raise exception 'No se encontró hdm_guardar_registro(p_items). Pasale este mensaje a Claude.'; end if;

  execute format($f$
    create or replace function public.hdm_guardar_registro_en(
      p_fecha date, p_bundle text, p_turno text, p_servicio text, p_cama text, p_observacion text, p_items %1$s)
    returns uuid
    language plpgsql
    security invoker
    set search_path to 'public'
    as $b$
    begin
      perform set_config('hdm.fecha', coalesce(p_fecha::text, ''), true);
      return public.hdm_guardar_registro(p_bundle => p_bundle, p_turno => p_turno, p_servicio => p_servicio,
                                         p_cama => p_cama, p_observacion => p_observacion, p_items => p_items);
    end;
    $b$;
  $f$, v_tipo);
end $$;
grant execute on function public.hdm_guardar_registro_en to authenticated;

-- Control: la fecha de la guardia actual y dónde quedó aplicado.
select public.hdm_fecha_guardia() as fecha_de_la_guardia_actual,
       (select string_agg(tgrelid::regclass::text, ', ') from pg_trigger where tgname = 'hdm_fecha_guardia') as disparador_en,
       (select count(*) from pg_proc where proname = 'hdm_guardar_registro_en') as funcion_nueva;
