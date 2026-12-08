-- =====================================================================
-- Pacientes en ARM y pacientes traqueostomizados, por sector y por mes
-- Hacen falta para la hoja "Kinesio" del Excel:
--   · Días de ARM por paciente en Emergencias / UTI A / UTI B / UTI C (trimestral)
--   · Decanulación no programada (sobre pacientes traqueostomizados del mes)
-- Correr entero en el SQL Editor del proyecto hdm-hbee. Se puede correr dos veces sin problema.
-- =====================================================================

do $$
declare
  v_cols text;
  v_cols_acc text;
  v_nuevo jsonb;
begin
  -- Columnas de hdm_bundles que se copian (las automáticas quedan afuera).
  select string_agg(quote_ident(column_name), ',' order by ordinal_position) into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'hdm_bundles'
     and column_name not in ('id', 'creado', 'created_at', 'actualizado', 'updated_at');

  -- Se copian de "Días de vía aérea artificial" (misma área, mismo tipo de carga) y se les cambia lo propio.
  for v_nuevo in
    select x from (values
      (jsonb_build_object(
         'clave', 'pac_arm', 'nombre', 'Pacientes en ARM', 'unidad', 'pacientes',
         'descripcion', 'Pacientes distintos que estuvieron en ARM (TET o TQT) durante el mes, en cada sector.',
         'sectores', '["UTI A","UTI B","UTI C","Emergencias"]'::jsonb,
         'orden', (select orden from public.hdm_bundles where clave = 'vaa'))),
      (jsonb_build_object(
         'clave', 'pac_tqt', 'nombre', 'Pacientes traqueostomizados', 'unidad', 'pacientes',
         'descripcion', 'Pacientes distintos con traqueostomía durante el mes, en cada sector.',
         'sectores', '["UTI A","UTI B","UTI C","Emergencias","UCMM B","UCMM C"]'::jsonb,
         'orden', (select orden from public.hdm_bundles where clave = 'vaa')))
    ) t(x)
  loop
    if not exists (select 1 from public.hdm_bundles where clave = v_nuevo->>'clave') then
      execute format(
        'insert into public.hdm_bundles (%1$s) select %1$s from jsonb_populate_record(null::public.hdm_bundles, $1)', v_cols)
      using (select to_jsonb(b) || v_nuevo || jsonb_build_object('activo', true, 'calculo', null,
                    'denominador_bundle', null, 'denominador_items', null, 'fuente_bundle', null, 'fuente_items', null)
               from public.hdm_bundles b where b.clave = 'vaa');
    end if;
  end loop;

  -- Un solo número por sector y por mes.
  insert into public.hdm_bundle_items (bundle, clave, texto, orden, tipo, activo)
  select 'pac_arm', 'num', 'Pacientes en ARM en el mes', 1, 'numero', true
   where not exists (select 1 from public.hdm_bundle_items where bundle = 'pac_arm' and clave = 'num');
  insert into public.hdm_bundle_items (bundle, clave, texto, orden, tipo, activo)
  select 'pac_tqt', 'num', 'Pacientes con traqueostomía en el mes', 1, 'numero', true
   where not exists (select 1 from public.hdm_bundle_items where bundle = 'pac_tqt' and clave = 'num');

  -- Los cargan los mismos que hoy cargan los días de vía aérea artificial.
  select string_agg(quote_ident(column_name), ',' order by ordinal_position) into v_cols_acc
    from information_schema.columns
   where table_schema = 'public' and table_name = 'hdm_accesos'
     and column_name not in ('id', 'creado', 'created_at');
  execute format(
    'insert into public.hdm_accesos (%1$s)
     select %1$s from (
       select (jsonb_populate_record(null::public.hdm_accesos, to_jsonb(a) || jsonb_build_object(''bundle'', n.clave))).*
         from public.hdm_accesos a cross join (values (''pac_arm''), (''pac_tqt'')) n(clave)
        where a.bundle = ''vaa''
          and not exists (select 1 from public.hdm_accesos x where x.observador_id = a.observador_id and x.bundle = n.clave)
     ) z', v_cols_acc);
end $$;

-- Control: tienen que aparecer los dos, con su campo y cuántas personas los pueden cargar.
select b.clave, b.nombre, b.tipo, b.sectores,
       (select string_agg(i.texto, ', ') from public.hdm_bundle_items i where i.bundle = b.clave) as campo,
       (select count(*) from public.hdm_accesos a where a.bundle = b.clave) as acceso
  from public.hdm_bundles b where b.clave in ('pac_arm', 'pac_tqt');
