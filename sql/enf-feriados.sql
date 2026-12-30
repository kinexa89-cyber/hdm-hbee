-- =====================================================================
-- Enfermería: feriados y asuetos que marca el administrador desde Ajustes
-- (asuetos municipales, días que el hospital da como feriado, puentes).
-- Esos días los turnos son SADOFE 1 y SADOFE 2.
--
-- Cómo se instala: pegar TODO en el SQL Editor de Supabase y tocar Run.
-- Se puede correr más de una vez. Necesita sql/enfermeria.sql ya instalado.
-- =====================================================================

alter table public.enf_feriados add column if not exists nombre text;
alter table public.enf_feriados add column if not exists nacional boolean not null default false;

-- Los nacionales: siempre SADOFE, no se pueden quitar.
insert into public.enf_feriados (fecha) select n.fecha from (values ('2027-01-01'::date,'Año Nuevo'), ('2027-02-08','Carnaval'), ('2027-02-09','Carnaval'),
               ('2027-03-24','Día de la Memoria'), ('2027-03-26','Viernes Santo'), ('2027-04-02','Malvinas'),
               ('2027-05-01','Día del Trabajador'), ('2027-05-25','Revolución de Mayo'), ('2027-06-20','Belgrano'),
               ('2027-06-21','Güemes'), ('2027-07-09','Independencia'), ('2027-08-16','San Martín'),
               ('2027-10-11','Diversidad Cultural'), ('2027-11-20','Soberanía Nacional'),
               ('2027-12-08','Inmaculada Concepción'), ('2027-12-25','Navidad')) as n(fecha, nombre) on conflict do nothing;
update public.enf_feriados f set nombre = coalesce(f.nombre, n.nombre), nacional = true
  from (values ('2027-01-01'::date,'Año Nuevo'), ('2027-02-08','Carnaval'), ('2027-02-09','Carnaval'),
               ('2027-03-24','Día de la Memoria'), ('2027-03-26','Viernes Santo'), ('2027-04-02','Malvinas'),
               ('2027-05-01','Día del Trabajador'), ('2027-05-25','Revolución de Mayo'), ('2027-06-20','Belgrano'),
               ('2027-06-21','Güemes'), ('2027-07-09','Independencia'), ('2027-08-16','San Martín'),
               ('2027-10-11','Diversidad Cultural'), ('2027-11-20','Soberanía Nacional'),
               ('2027-12-08','Inmaculada Concepción'), ('2027-12-25','Navidad')) as n(fecha, nombre)
 where f.fecha = n.fecha;

-- En un feriado nacional no se aceptan turnos de día hábil (los fines de semana ya estaban).
create or replace function public.enf_turno_feriado()
returns trigger
language plpgsql security definer set search_path to 'public'
as $function$
begin
  if new.turno not like 'SADOFE%' and exists (select 1 from public.enf_feriados where fecha = new.fecha and nacional) then
    raise exception 'Es feriado nacional: los turnos son SADOFE 1 y SADOFE 2.';
  end if;
  return new;
end;
$function$;
revoke all on function public.enf_turno_feriado() from public, anon, authenticated;
drop trigger if exists enf_turno_feriado on public.enf_valoraciones;
create trigger enf_turno_feriado before insert on public.enf_valoraciones
  for each row execute function public.enf_turno_feriado();

-- La lista, para que la app sugiera el turno correcto.
create or replace function public.enf_feriados_lista()
returns jsonb
language sql stable security definer set search_path to 'public'
as $$
  select case when not public.enf_puede_cargar() then null else
    coalesce((select jsonb_agg(jsonb_build_object('fecha', fecha, 'nombre', nombre) order by fecha) from public.enf_feriados), '[]'::jsonb) end
$$;
revoke all on function public.enf_feriados_lista() from public, anon;
grant execute on function public.enf_feriados_lista() to authenticated;

-- Marcar un día (o cambiarle el nombre). Devuelve cuántas camas ya se habían cargado ese día con turnos de día hábil.
create or replace function public.enf_feriado_poner(p_fecha date, p_nombre text)
returns integer
language plpgsql security definer set search_path to 'public'
as $function$
begin
  if not exists (select 1 from public.hdm_observadores where id = auth.uid() and activo and es_admin) then
    raise exception 'Solo un administrador puede marcar feriados.';
  end if;
  if p_fecha is null then raise exception 'Falta la fecha.'; end if;
  if coalesce(trim(p_nombre), '') = '' then raise exception 'Falta el motivo.'; end if;
  insert into public.enf_feriados (fecha, nombre) values (p_fecha, left(trim(p_nombre), 80))
    on conflict (fecha) do update set nombre = excluded.nombre;
  return (select count(*) from public.enf_valoraciones where fecha = p_fecha and turno not like 'SADOFE%');
end;
$function$;
revoke all on function public.enf_feriado_poner(date, text) from public, anon;
grant execute on function public.enf_feriado_poner(date, text) to authenticated;

create or replace function public.enf_feriado_sacar(p_fecha date)
returns text
language plpgsql security definer set search_path to 'public'
as $function$
begin
  if not exists (select 1 from public.hdm_observadores where id = auth.uid() and activo and es_admin) then
    raise exception 'Solo un administrador puede sacar feriados.';
  end if;
  if exists (select 1 from public.enf_feriados where fecha = p_fecha and nacional) then
    raise exception 'Es feriado nacional: no se puede quitar.';
  end if;
  delete from public.enf_feriados where fecha = p_fecha;
  return 'Feriado quitado';
end;
$function$;
revoke all on function public.enf_feriado_sacar(date) from public, anon;
grant execute on function public.enf_feriado_sacar(date) to authenticated;

notify pgrst, 'reload schema';

-- Cómo quedó.
select count(*) as feriados, count(*) filter (where nacional) as nacionales from public.enf_feriados;
