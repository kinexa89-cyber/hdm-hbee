-- =====================================================================
-- Planilla de indicadores de UTI 2026 (enero a noviembre) volcada en la app
--
--  1. Sector "UTI (A + B + C)": lo que se carga con un solo número para toda la terapia.
--     En el tablero entra en "UTI (A + B + C)" y en "Todos", nunca en una UTI suelta.
--  2. Seis indicadores nuevos de la planilla, mensuales y para la UTI entera:
--     proyectos de investigación, retraso del alta, mortalidad real, ocupación de camas,
--     giro cama y pacientes sin criterio de UTI.
--  3. Los resultados 2026 de la planilla, recalculados desde numerador y denominador,
--     cargados como UTI (A + B + C) y marcados con origen = 'planilla_uti'.
--     Los meses sin dato quedan sin cargar. NO se tocan: barotrauma y NAVM (usan los días de
--     ARM de la app), falla de extubación (gana lo ya cargado), SAPS II y APACHE II (pendientes).
--
-- Correr entero en el SQL Editor del proyecto hdm-hbee. Se puede correr dos veces sin problema.
-- Para deshacer el histórico:
--   delete from hdm_eventos where origen = 'planilla_uti';
--   delete from hdm_mensual where origen = 'planilla_uti';   -- sus ítems se borran en cascada si la FK lo tiene; si no, borrarlos antes
-- =====================================================================

do $$
declare
  v_cols  text;
  v_nuevo jsonb;
  v_base  text;
begin
  -- 1. El sector, como opción de servicio (la app de carga lo ofrece solo en los indicadores que lo tienen).
  insert into public.hdm_opciones (categoria, valor, orden, activo)
  select 'servicio', 'UTI (A + B + C)', o.orden, true
    from public.hdm_opciones o
   where o.categoria = 'servicio' and o.valor = 'UTI C'
     and not exists (select 1 from public.hdm_opciones x where x.categoria = 'servicio' and x.valor = 'UTI (A + B + C)')
   limit 1;

  -- 2. Indicadores nuevos: se copia uno existente del mismo tipo y se cambia lo propio.
  select string_agg(quote_ident(column_name), ',' order by ordinal_position) into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'hdm_bundles'
     and column_name not in ('id', 'creado', 'created_at', 'actualizado', 'updated_at');

  for v_base, v_nuevo in
    select * from (values
      ('vaa', jsonb_build_object('clave','investigacion_uti','nombre','Proyectos de investigación en curso',
         'area','Docencia e investigación','unidad','proyectos','calculo',null,
         'descripcion','Proyectos de investigación en curso en la UTI durante el mes (valor absoluto). Estándar: en aumento.')),
      ('registros_enf', jsonb_build_object('clave','retraso_alta','nombre','Retraso del alta por falta de cama',
         'area','Gestión de camas','sentido','menor_mejor','meta',10,'umbral_oro',5,'umbral_medio',15,
         'descripcion','Pacientes con criterio de alta que siguen en UTI por falta de cama en un área de menor complejidad / pacientes con criterio de alta de UTI. Estándar: 10%.')),
      ('registros_enf', jsonb_build_object('clave','mortalidad_real','nombre','Mortalidad real',
         'area','Resultados','sentido','menor_mejor','meta',20,'umbral_oro',15,'umbral_medio',25,
         'descripcion','Egresos por defunción / total de egresos (altas + defunciones) de la UTI. Estándar: según la mortalidad predicha.')),
      ('registros_enf', jsonb_build_object('clave','ocupacion_camas','nombre','Porcentaje ocupacional de camas',
         'area','Gestión de camas','sentido','mayor_mejor','meta',95,'umbral_oro',98,'umbral_medio',85,
         'descripcion','Días-cama ocupados / días-cama disponibles del mes (camas × días). Estándar: 95%.')),
      ('prestaciones', jsonb_build_object('clave','giro_cama','nombre','Giro cama',
         'area','Gestión de camas','unidad','egresos por cama','meta',3,
         'descripcion','Egresos (o ingresos) del mes / camas de la UTI. Estándar: 3.')),
      ('registros_enf', jsonb_build_object('clave','sin_criterio_uti','nombre','Pacientes internados sin criterio de UTI',
         'area','Gestión de camas','sentido','menor_mejor','meta',2,'umbral_oro',1,'umbral_medio',5,
         'descripcion','Pacientes ingresados sin criterio de UTI / pacientes ingresados en el mes. Estándar: 2%.'))
    ) t(base, nuevo)
  loop
    if not exists (select 1 from public.hdm_bundles where clave = v_nuevo->>'clave') then
      execute format(
        'insert into public.hdm_bundles (%1$s) select %1$s from jsonb_populate_record(null::public.hdm_bundles, $1)', v_cols)
      using (select to_jsonb(b) || jsonb_build_object('activo', true, 'grupo', null, 'desde_kinexa', false,
                    'denominador_bundle', null, 'denominador_items', null, 'fuente_bundle', null, 'fuente_items', null,
                    'sectores', '["UTI (A + B + C)"]'::jsonb,
                    'orden', (select orden from public.hdm_bundles where clave = 'registros_enf'))
                    || v_nuevo
               from public.hdm_bundles b where b.clave = v_base);
    end if;
  end loop;

  -- Lo que se carga cada mes.
  insert into public.hdm_bundle_items (bundle, clave, texto, orden, tipo, activo)
  select x.bundle, x.clave, x.texto, x.orden, 'numero', true
    from (values
      ('investigacion_uti','num','Proyectos de investigación en curso',1),
      ('retraso_alta','num','Pacientes con criterio de alta que siguen en UTI por falta de cama',1),
      ('retraso_alta','den','Pacientes con criterio de alta de UTI',2),
      ('mortalidad_real','num','Egresos por defunción',1),
      ('mortalidad_real','den','Total de egresos (altas + defunciones)',2),
      ('ocupacion_camas','num','Días-cama ocupados',1),
      ('ocupacion_camas','den','Días-cama disponibles (camas × días del mes)',2),
      ('giro_cama','num','Egresos del mes',1),
      ('giro_cama','den','Camas de la UTI',2),
      ('sin_criterio_uti','num','Pacientes ingresados sin criterio de UTI',1),
      ('sin_criterio_uti','den','Pacientes ingresados en el mes',2)
    ) x(bundle, clave, texto, orden)
   where not exists (select 1 from public.hdm_bundle_items i where i.bundle = x.bundle and i.clave = x.clave);
end $$;

-- 3a. Indicadores por caso: un caso por paciente del mes (día 15), sin cama ni turno.
--     Los del numerador cuentan como lo que mide el indicador (cumple, o el evento adverso si es "menor es mejor").
with datos(bundle, periodo, num, den) as (values
    ('prono_sdra','2026-01',8,8),
    ('prono_sdra','2026-02',7,7),
    ('prono_sdra','2026-03',4,4),
    ('prono_sdra','2026-04',5,5),
    ('prono_sdra','2026-05',5,5),
    ('prono_sdra','2026-06',3,3),
    ('prono_sdra','2026-07',6,6),
    ('pic_tec','2026-01',6,6),
    ('pic_tec','2026-02',4,4),
    ('pic_tec','2026-03',6,6),
    ('pic_tec','2026-04',7,7),
    ('pic_tec','2026-05',2,2),
    ('pic_tec','2026-06',4,4),
    ('pic_tec','2026-07',5,5),
    ('pic_tec','2026-08',4,4),
    ('pic_tec','2026-09',3,3),
    ('pic_tec','2026-10',1,1),
    ('mortalidad_tec','2026-01',3,6),
    ('mortalidad_tec','2026-02',0,4),
    ('mortalidad_tec','2026-03',1,6),
    ('mortalidad_tec','2026-04',1,6),
    ('mortalidad_tec','2026-05',0,2),
    ('mortalidad_tec','2026-06',0,3),
    ('mortalidad_tec','2026-07',3,3),
    ('mortalidad_tec','2026-08',1,4),
    ('mortalidad_tec','2026-09',1,3),
    ('mortalidad_tec','2026-10',0,1),
    ('dauci_despertar','2026-01',5,13),
    ('dauci_despertar','2026-02',8,16),
    ('dauci_despertar','2026-03',6,23),
    ('dauci_despertar','2026-04',6,18),
    ('dauci_despertar','2026-05',3,9),
    ('dauci_despertar','2026-06',4,10),
    ('dauci_despertar','2026-07',5,14),
    ('dauci_despertar','2026-08',7,25),
    ('dauci_despertar','2026-09',4,18),
    ('dauci_despertar','2026-10',4,19),
    ('pas_acv','2026-01',8,16),
    ('pas_acv','2026-02',2,2),
    ('pas_acv','2026-03',1,1),
    ('pas_acv','2026-04',0,1),
    ('pas_acv','2026-05',1,2),
    ('pas_acv','2026-06',1,1),
    ('pas_acv','2026-07',3,3),
    ('pas_acv','2026-08',2,2),
    ('pas_acv','2026-09',2,2),
    ('pas_acv','2026-10',3,3),
    ('pas_acv','2026-11',2,2),
    ('atb_sepsis','2026-01',16,16),
    ('atb_sepsis','2026-02',5,5),
    ('atb_sepsis','2026-03',5,8),
    ('atb_sepsis','2026-04',7,7),
    ('atb_sepsis','2026-05',6,8),
    ('atb_sepsis','2026-06',4,4),
    ('atb_sepsis','2026-07',7,8),
    ('atb_sepsis','2026-08',9,14),
    ('atb_sepsis','2026-09',7,7),
    ('atb_sepsis','2026-10',14,14),
    ('atb_sepsis','2026-11',9,9),
    ('donante_real','2026-01',10,11),
    ('donante_real','2026-02',7,7),
    ('donante_real','2026-03',8,8),
    ('donante_real','2026-04',6,6),
    ('donante_real','2026-05',10,10),
    ('donante_real','2026-06',2,2),
    ('donante_real','2026-07',9,9),
    ('donante_real','2026-08',7,10),
    ('donante_real','2026-09',1,2),
    ('donante_real','2026-10',3,3),
    ('donante_real','2026-11',8,8),
    ('donante_tejidos','2026-01',1,11),
    ('donante_tejidos','2026-02',3,3),
    ('donante_tejidos','2026-03',5,15),
    ('donante_tejidos','2026-04',2,8),
    ('donante_tejidos','2026-05',3,5),
    ('donante_tejidos','2026-06',1,13),
    ('donante_tejidos','2026-07',3,17),
    ('donante_tejidos','2026-08',5,5),
    ('donante_tejidos','2026-09',2,3),
    ('donante_tejidos','2026-10',1,9),
    ('donante_tejidos','2026-11',2,10),
    ('monit_donante','2026-01',11,11),
    ('monit_donante','2026-02',6,7),
    ('monit_donante','2026-03',8,8),
    ('monit_donante','2026-04',6,6),
    ('monit_donante','2026-05',10,10),
    ('monit_donante','2026-06',2,2),
    ('monit_donante','2026-07',9,9),
    ('monit_donante','2026-08',10,10),
    ('monit_donante','2026-09',2,2),
    ('monit_donante','2026-10',3,3),
    ('monit_donante','2026-11',8,8),
    ('protocolo_let','2026-01',2,2),
    ('protocolo_let','2026-02',3,3),
    ('protocolo_let','2026-03',3,3),
    ('protocolo_let','2026-04',2,2),
    ('protocolo_let','2026-05',2,2),
    ('protocolo_let','2026-06',4,4),
    ('protocolo_let','2026-07',1,1),
    ('protocolo_let','2026-08',2,2),
    ('protocolo_let','2026-09',1,1),
    ('protocolo_let','2026-10',3,3),
    ('protocolo_let','2026-11',2,2)
),
adm as (select id from public.hdm_observadores where es_admin and activo order by (dni = '34407792') desc, created_at limit 1),
casos as (
  select d.bundle, d.periodo, g.i, (g.i <= d.num) as en_num, b.sentido
    from datos d join public.hdm_bundles b on b.clave = d.bundle
    cross join lateral generate_series(1, d.den) g(i)
)
insert into public.hdm_eventos (bundle, observador_id, fecha, turno, servicio, cama, exito, motivo, observacion, origen, origen_id)
select c.bundle, (select id from adm), (c.periodo || '-15')::date,
       (select valor from public.hdm_opciones where categoria = 'turno' and activo order by orden limit 1),
       'UTI (A + B + C)', null,
       case when c.sentido = 'menor_mejor' then not c.en_num else c.en_num end,
       null, 'Planilla de indicadores UTI 2026', 'planilla_uti',
       'planilla_uti:' || c.bundle || ':' || c.periodo || ':' || c.i
  from casos c
 where not exists (select 1 from public.hdm_eventos e where e.origen_id = 'planilla_uti:' || c.bundle || ':' || c.periodo || ':' || c.i);

-- 3b. Bacteriemia por CVC: las bacteriemias como casos y los días de CVC como su denominador.
with datos(periodo, num, dias) as (values
    ('2026-01',3,495),
    ('2026-02',7,408),
    ('2026-03',6,513),
    ('2026-04',4,463),
    ('2026-05',2,386),
    ('2026-06',4,443),
    ('2026-07',3,460),
    ('2026-08',4,460),
    ('2026-09',3,461),
    ('2026-10',3,390),
    ('2026-11',3,433)
),
adm as (select id from public.hdm_observadores where es_admin and activo order by (dni = '34407792') desc, created_at limit 1),
den as (select denominador_bundle as bundle, to_jsonb(denominador_items)->>0 as item
          from public.hdm_bundles where clave = 'bacteriemia_cvc'),
nuevos as (
  insert into public.hdm_mensual (bundle, periodo, servicio, observador_id, origen)
  select den.bundle, d.periodo, 'UTI (A + B + C)', (select id from adm), 'planilla_uti'
    from datos d, den
   where not exists (select 1 from public.hdm_mensual m
                      where m.bundle = den.bundle and m.periodo = d.periodo and m.servicio = 'UTI (A + B + C)')
  returning id, periodo
),
items as (
  insert into public.hdm_mensual_items (mensual_id, item_clave, valor)
  select n.id, den.item, d.dias from nuevos n join datos d using (periodo), den
  returning 1
)
insert into public.hdm_eventos (bundle, observador_id, fecha, turno, servicio, cama, exito, observacion, origen, origen_id)
select 'bacteriemia_cvc', (select id from adm), (d.periodo || '-15')::date,
       (select valor from public.hdm_opciones where categoria = 'turno' and activo order by orden limit 1),
       'UTI (A + B + C)', null, false, 'Planilla de indicadores UTI 2026', 'planilla_uti',
       'planilla_uti:bacteriemia_cvc:' || d.periodo || ':' || g.i
  from datos d cross join lateral generate_series(1, d.num) g(i)
 where not exists (select 1 from public.hdm_eventos e where e.origen_id = 'planilla_uti:bacteriemia_cvc:' || d.periodo || ':' || g.i);

-- 3c. Indicadores mensuales: numerador y denominador de cada mes.
with datos(bundle, periodo, item, valor) as (values
    ('delirium','2026-01','num',87),
    ('delirium','2026-01','den',100),
    ('delirium','2026-02','num',78),
    ('delirium','2026-02','den',96),
    ('delirium','2026-03','num',128),
    ('delirium','2026-03','den',128),
    ('delirium','2026-04','num',131),
    ('delirium','2026-04','den',131),
    ('delirium','2026-05','num',144),
    ('delirium','2026-05','den',144),
    ('delirium','2026-06','num',140),
    ('delirium','2026-06','den',140),
    ('delirium','2026-07','num',127),
    ('delirium','2026-07','den',127),
    ('delirium','2026-08','num',90),
    ('delirium','2026-08','den',90),
    ('delirium','2026-09','num',78),
    ('delirium','2026-09','den',78),
    ('delirium','2026-10','num',126),
    ('delirium','2026-10','den',126),
    ('delirium','2026-11','num',132),
    ('delirium','2026-11','den',132),
    ('profilaxis_tev','2026-01','num',126),
    ('profilaxis_tev','2026-01','den',126),
    ('profilaxis_tev','2026-02','num',122),
    ('profilaxis_tev','2026-02','den',122),
    ('profilaxis_tev','2026-03','num',128),
    ('profilaxis_tev','2026-03','den',128),
    ('profilaxis_tev','2026-04','num',131),
    ('profilaxis_tev','2026-04','den',131),
    ('profilaxis_tev','2026-05','num',144),
    ('profilaxis_tev','2026-05','den',144),
    ('profilaxis_tev','2026-06','num',140),
    ('profilaxis_tev','2026-06','den',140),
    ('profilaxis_tev','2026-07','num',127),
    ('profilaxis_tev','2026-07','den',127),
    ('profilaxis_tev','2026-08','num',95),
    ('profilaxis_tev','2026-08','den',95),
    ('profilaxis_tev','2026-09','num',81),
    ('profilaxis_tev','2026-09','den',81),
    ('profilaxis_tev','2026-10','num',137),
    ('profilaxis_tev','2026-10','den',137),
    ('profilaxis_tev','2026-11','num',135),
    ('profilaxis_tev','2026-11','den',135),
    ('consentimiento','2026-01','num',126),
    ('consentimiento','2026-01','den',126),
    ('consentimiento','2026-02','num',122),
    ('consentimiento','2026-02','den',122),
    ('consentimiento','2026-03','num',128),
    ('consentimiento','2026-03','den',128),
    ('consentimiento','2026-04','num',131),
    ('consentimiento','2026-04','den',131),
    ('consentimiento','2026-05','num',144),
    ('consentimiento','2026-05','den',144),
    ('consentimiento','2026-06','num',140),
    ('consentimiento','2026-06','den',140),
    ('consentimiento','2026-07','num',127),
    ('consentimiento','2026-07','den',127),
    ('consentimiento','2026-08','num',95),
    ('consentimiento','2026-08','den',95),
    ('consentimiento','2026-09','num',81),
    ('consentimiento','2026-09','den',81),
    ('consentimiento','2026-10','num',137),
    ('consentimiento','2026-10','den',137),
    ('consentimiento','2026-11','num',135),
    ('consentimiento','2026-11','den',135),
    ('registros_enf','2026-01','num',23),
    ('registros_enf','2026-01','den',73),
    ('registros_enf','2026-02','num',45),
    ('registros_enf','2026-02','den',80),
    ('registros_enf','2026-03','num',64),
    ('registros_enf','2026-03','den',78),
    ('registros_enf','2026-04','num',52),
    ('registros_enf','2026-04','den',80),
    ('registros_enf','2026-05','num',47),
    ('registros_enf','2026-05','den',83),
    ('registros_enf','2026-06','num',61),
    ('registros_enf','2026-06','den',78),
    ('registros_enf','2026-07','num',40),
    ('registros_enf','2026-07','den',70),
    ('registros_enf','2026-08','num',38),
    ('registros_enf','2026-08','den',71),
    ('registros_enf','2026-09','num',43),
    ('registros_enf','2026-09','den',70),
    ('registros_enf','2026-10','num',38),
    ('registros_enf','2026-10','den',70),
    ('registros_enf','2026-11','num',41),
    ('registros_enf','2026-11','den',70),
    ('investigacion_uti','2026-01','num',1),
    ('investigacion_uti','2026-02','num',1),
    ('investigacion_uti','2026-03','num',1),
    ('investigacion_uti','2026-04','num',1),
    ('investigacion_uti','2026-05','num',1),
    ('investigacion_uti','2026-06','num',1),
    ('investigacion_uti','2026-07','num',1),
    ('investigacion_uti','2026-08','num',1),
    ('investigacion_uti','2026-09','num',1),
    ('investigacion_uti','2026-10','num',1),
    ('investigacion_uti','2026-11','num',1),
    ('retraso_alta','2026-01','num',10),
    ('retraso_alta','2026-01','den',126),
    ('retraso_alta','2026-02','num',14),
    ('retraso_alta','2026-02','den',122),
    ('retraso_alta','2026-03','num',12),
    ('retraso_alta','2026-03','den',128),
    ('retraso_alta','2026-04','num',9),
    ('retraso_alta','2026-04','den',131),
    ('retraso_alta','2026-05','num',0),
    ('retraso_alta','2026-05','den',144),
    ('retraso_alta','2026-06','num',2),
    ('retraso_alta','2026-06','den',140),
    ('retraso_alta','2026-07','num',3),
    ('retraso_alta','2026-07','den',127),
    ('retraso_alta','2026-08','num',15),
    ('retraso_alta','2026-08','den',95),
    ('retraso_alta','2026-09','num',12),
    ('retraso_alta','2026-09','den',81),
    ('retraso_alta','2026-10','num',26),
    ('retraso_alta','2026-10','den',137),
    ('retraso_alta','2026-11','num',11),
    ('retraso_alta','2026-11','den',135),
    ('mortalidad_real','2026-01','num',22),
    ('mortalidad_real','2026-01','den',106),
    ('mortalidad_real','2026-02','num',10),
    ('mortalidad_real','2026-02','den',77),
    ('mortalidad_real','2026-03','num',15),
    ('mortalidad_real','2026-03','den',128),
    ('mortalidad_real','2026-04','num',14),
    ('mortalidad_real','2026-04','den',131),
    ('mortalidad_real','2026-05','num',15),
    ('mortalidad_real','2026-05','den',98),
    ('mortalidad_real','2026-06','num',14),
    ('mortalidad_real','2026-06','den',105),
    ('mortalidad_real','2026-07','num',26),
    ('mortalidad_real','2026-07','den',126),
    ('mortalidad_real','2026-08','num',15),
    ('mortalidad_real','2026-08','den',71),
    ('mortalidad_real','2026-09','num',11),
    ('mortalidad_real','2026-09','den',62),
    ('mortalidad_real','2026-10','num',12),
    ('mortalidad_real','2026-10','den',113),
    ('mortalidad_real','2026-11','num',18),
    ('mortalidad_real','2026-11','den',108),
    ('ocupacion_camas','2026-01','num',713),
    ('ocupacion_camas','2026-01','den',837),
    ('ocupacion_camas','2026-02','num',616),
    ('ocupacion_camas','2026-02','den',756),
    ('ocupacion_camas','2026-03','num',814),
    ('ocupacion_camas','2026-03','den',837),
    ('ocupacion_camas','2026-04','num',702),
    ('ocupacion_camas','2026-04','den',810),
    ('ocupacion_camas','2026-05','num',821),
    ('ocupacion_camas','2026-05','den',837),
    ('ocupacion_camas','2026-06','num',796),
    ('ocupacion_camas','2026-06','den',810),
    ('ocupacion_camas','2026-07','num',801),
    ('ocupacion_camas','2026-07','den',837),
    ('ocupacion_camas','2026-08','num',793),
    ('ocupacion_camas','2026-08','den',837),
    ('ocupacion_camas','2026-09','num',805),
    ('ocupacion_camas','2026-09','den',810),
    ('ocupacion_camas','2026-10','num',811),
    ('ocupacion_camas','2026-10','den',837),
    ('ocupacion_camas','2026-11','num',799),
    ('ocupacion_camas','2026-11','den',810),
    ('giro_cama','2026-01','num',106),
    ('giro_cama','2026-01','den',27),
    ('giro_cama','2026-02','num',77),
    ('giro_cama','2026-02','den',27),
    ('giro_cama','2026-03','num',53),
    ('giro_cama','2026-03','den',27),
    ('giro_cama','2026-04','num',78),
    ('giro_cama','2026-04','den',27),
    ('giro_cama','2026-05','num',98),
    ('giro_cama','2026-05','den',27),
    ('giro_cama','2026-06','num',105),
    ('giro_cama','2026-06','den',27),
    ('giro_cama','2026-07','num',127),
    ('giro_cama','2026-07','den',27),
    ('giro_cama','2026-08','num',71),
    ('giro_cama','2026-08','den',27),
    ('giro_cama','2026-09','num',63),
    ('giro_cama','2026-09','den',27),
    ('giro_cama','2026-10','num',113),
    ('giro_cama','2026-10','den',27),
    ('giro_cama','2026-11','num',108),
    ('giro_cama','2026-11','den',27),
    ('sin_criterio_uti','2026-01','num',1),
    ('sin_criterio_uti','2026-01','den',126),
    ('sin_criterio_uti','2026-02','num',0),
    ('sin_criterio_uti','2026-02','den',122),
    ('sin_criterio_uti','2026-03','num',3),
    ('sin_criterio_uti','2026-03','den',128),
    ('sin_criterio_uti','2026-04','num',1),
    ('sin_criterio_uti','2026-04','den',131),
    ('sin_criterio_uti','2026-05','num',2),
    ('sin_criterio_uti','2026-05','den',144),
    ('sin_criterio_uti','2026-06','num',3),
    ('sin_criterio_uti','2026-06','den',140),
    ('sin_criterio_uti','2026-07','num',13),
    ('sin_criterio_uti','2026-07','den',127),
    ('sin_criterio_uti','2026-08','num',1),
    ('sin_criterio_uti','2026-08','den',95),
    ('sin_criterio_uti','2026-09','num',4),
    ('sin_criterio_uti','2026-09','den',81),
    ('sin_criterio_uti','2026-10','num',10),
    ('sin_criterio_uti','2026-10','den',137),
    ('sin_criterio_uti','2026-11','num',3),
    ('sin_criterio_uti','2026-11','den',135)
),
adm as (select id from public.hdm_observadores where es_admin and activo order by (dni = '34407792') desc, created_at limit 1),
nuevos as (
  insert into public.hdm_mensual (bundle, periodo, servicio, observador_id, origen)
  select distinct d.bundle, d.periodo, 'UTI (A + B + C)', (select id from adm), 'planilla_uti'
    from datos d
   where not exists (select 1 from public.hdm_mensual m
                      where m.bundle = d.bundle and m.periodo = d.periodo and m.servicio = 'UTI (A + B + C)')
  returning id, bundle, periodo
)
insert into public.hdm_mensual_items (mensual_id, item_clave, valor)
select n.id, d.item, d.valor from nuevos n join datos d using (bundle, periodo);

-- Control: lo cargado de la planilla, por indicador.
select bundle, 'casos' as que, count(*) as filas, min(fecha)::text as desde, max(fecha)::text as hasta
  from public.hdm_eventos where origen = 'planilla_uti' group by bundle
union all
select bundle, 'meses', count(*), min(periodo), max(periodo)
  from public.hdm_mensual where origen = 'planilla_uti' group by bundle
order by 1, 2;
