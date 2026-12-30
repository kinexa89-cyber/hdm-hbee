/* Valoración de enfermería al inicio del turno (UTI): qué se pregunta y con qué opciones.
   Lo usan la app de carga (index.html) y el tablero con clave (enfermeria.html).
   Si acá se agrega una opción, hay que sumarla también en la tabla enf_opciones de la base
   (sql/enfermeria.sql), porque la base rechaza lo que no conoce. */
const ENF = (() => {
  const SINO = [['si', 'Sí'], ['no', 'No']];
  const SINONC = [['si', 'Sí'], ['no', 'No'], ['nc', 'No corresponde']];
  const lados = lista => lista.flatMap(([k, t]) => [[k + '_d', t + ' der.'], [k + '_i', t + ' izq.']]);

  const LOCS = {
    avp: [...lados([['mano', 'Mano'], ['antebrazo', 'Antebrazo'], ['pliegue', 'Pliegue'], ['brazo', 'Brazo'], ['mmii', 'Miembro inferior'], ['yug_ext', 'Yugular externa']])],
    avc: [...lados([['subclavia', 'Subclavia'], ['femoral', 'Femoral'], ['yugular_post', 'Yugular posterior'], ['yugular_ant', 'Yugular anterior']])],
    tam: [...lados([['radial', 'Radial'], ['humeral', 'Humeral'], ['femoral', 'Femoral'], ['pedia', 'Pedia']])],
    hd:  [...lados([['yugular', 'Yugular'], ['femoral', 'Femoral'], ['subclavia', 'Subclavia']])]
  };
  const TIPOS_ACCESO = [['avp', 'AVP'], ['avc', 'AVC'], ['tam', 'Catéter arterial (TAM)'], ['hd', 'Hemodiálisis']];
  const MADDOX = {
    0: 'Sin dolor, eritema, hinchazón ni cordón palpable',
    1: 'Dolor, sin eritema, hinchazón ni cordón palpable',
    2: 'Dolor con eritema o hinchazón, sin cordón palpable',
    3: 'Dolor, eritema, hinchazón y cordón palpable de menos de 6 cm',
    4: 'Dolor, eritema, hinchazón y cordón palpable de más de 6 cm, o pus',
    5: 'Trombosis venosa franca con todos los signos; la infusión puede estar detenida'
  };
  const nums = (a, b) => { const o = []; for(let i = a; i <= b; i++) o.push([String(i), i > 0 && a < 0 ? '+' + i : String(i)]); return o; };

  /* tipo: 'uno' (una opción), 'varios' (una o más; la que figura en "nada" excluye a las otras),
           'lista' (varios elementos, cada uno con sus campos).
     si:   cuándo se pregunta. disp: es un dispositivo, se trae del turno anterior.
     cumple: punto de cumplimiento (Sí / No) que suma en el tablero. */
  const SECCIONES = [
    { clave:'aisl', titulo:'Aislamiento', campos:[
      { k:'aisl', t:'Tipo de aislamiento', tipo:'varios', nada:'no', op:[['no', 'Sin aislamiento'], ['contacto', 'Contacto'], ['expandido', 'Expandido'], ['respiratorio', 'Respiratorio'], ['gotas', 'Gotas'], ['neutropenia', 'Neutropenia']] }
    ]},
    { clave:'neuro', titulo:'Neurológico', campos:[
      { k:'gcs_o', t:'Glasgow · apertura ocular', tipo:'uno', op:[['4', '4 Espontánea'], ['3', '3 A la voz'], ['2', '2 Al dolor'], ['1', '1 Ninguna']] },
      { k:'gcs_v', t:'Glasgow · respuesta verbal', tipo:'uno', op:[['5', '5 Orientado'], ['4', '4 Confuso'], ['3', '3 Inapropiada'], ['2', '2 Sonidos'], ['1', '1 Ninguna'], ['T', 'T Intubado']] },
      { k:'gcs_m', t:'Glasgow · respuesta motora', tipo:'uno', op:[['6', '6 Obedece'], ['5', '5 Localiza'], ['4', '4 Retira'], ['3', '3 Flexión'], ['2', '2 Extensión'], ['1', '1 Ninguna']] },
      { k:'pup_sim', t:'Pupilas · simetría', tipo:'uno', op:[['simetricas', 'Simétricas'], ['anisocoricas', 'Anisocóricas'], ['nv', 'No valorables']] },
      { k:'pup_tam', t:'Pupilas · tamaño', td: d => d.pup_sim === 'anisocoricas' ? 'Pupila derecha · tamaño' : 'Pupilas · tamaño', tipo:'uno', si: d => !!d.pup_sim && d.pup_sim !== 'nv', op:[['mioticas', 'Mióticas'], ['medias', 'Medias'], ['midriaticas', 'Midriáticas']] },
      { k:'pup_tam_i', t:'Pupila izquierda · tamaño', tipo:'uno', si: d => d.pup_sim === 'anisocoricas', op:[['mioticas', 'Miótica'], ['medias', 'Media'], ['midriaticas', 'Midriática']] },
      { k:'pup_react', t:'Pupilas · reactividad', tipo:'uno', si: d => !!d.pup_sim && d.pup_sim !== 'nv', op:[['reactivas', 'Reactivas'], ['lentas', 'Lentas'], ['arreactivas', 'Arreactivas']] },
      { k:'rass', t:'RASS', tipo:'uno', op:[...nums(-5, 4), ['nc', 'No corresponde']] },
      { k:'dolor', t:'Dolor · escala', tipo:'uno', op:[['eva', 'EVA'], ['cpot', 'CPOT'], ['nv', 'No valorable']] },
      { k:'eva', t:'EVA', tipo:'uno', si: d => d.dolor === 'eva', op: nums(0, 10) },
      { k:'cpot', t:'CPOT', tipo:'uno', si: d => d.dolor === 'cpot', op: nums(0, 8) },
      { k:'ndisp', t:'Dispositivo neurológico', tipo:'varios', nada:'no', disp:true, op:[['no', 'Ninguno'], ['dve', 'DVE'], ['pic', 'Sensor de PIC'], ['otro', 'Otro']] }
    ]},
    { clave:'resp', titulo:'Respiratorio', campos:[
      { k:'sop', t:'Soporte respiratorio', tipo:'uno', disp:true, op:[['aa', 'Aire ambiente'], ['canula', 'Cánula nasal'], ['mascara', 'Máscara'], ['cnaf', 'CNAF'], ['vni', 'VNI'], ['tqt', 'TQT sin ARM'], ['avm', 'AVM']] },
      { k:'via', t:'Vía aérea', tipo:'uno', disp:true, si: d => d.sop === 'avm', op:[['tet', 'TET'], ['tqt', 'TQT']] },
      { k:'via_fij', t:'¿Fijación correcta?', tipo:'uno', cumple:'Vía aérea: fijación correcta', si: d => d.sop === 'avm' || d.sop === 'tqt', op: SINO },
      { k:'via_limpia', t:'¿Fijación limpia y en condiciones?', tipo:'uno', cumple:'Vía aérea: fijación limpia', si: d => d.sop === 'avm' || d.sop === 'tqt', op: SINO }
    ]},
    { clave:'cardio', titulo:'Cardiovascular', campos:[
      { k:'drogas', t:'Drogas vasoactivas', tipo:'varios', nada:'no', op:[['no', 'Ninguna'], ['noradrenalina', 'Noradrenalina'], ['vasopresina', 'Vasopresina'], ['adrenalina', 'Adrenalina'], ['dopamina', 'Dopamina'], ['dobutamina', 'Dobutamina'], ['milrinona', 'Milrinona'], ['nitroglicerina', 'Nitroglicerina'], ['nitroprusiato', 'Nitroprusiato'], ['labetalol', 'Labetalol'], ['otra', 'Otra']] },
      { k:'marcapasos', t:'Marcapasos', tipo:'uno', disp:true, op:[['no', 'No'], ['transitorio', 'Transitorio'], ['definitivo', 'Definitivo']] }
    ]},
    { clave:'acc', titulo:'Accesos vasculares', campos:[
      { k:'acc_hay', t:'¿Tiene algún acceso vascular?', tipo:'uno', disp:true, op: SINO },
      { k:'accesos', t:'Acceso', tipo:'lista', disp:true, si: d => d.acc_hay === 'si', otro:'+ Agregar otro acceso', sub:[
        { k:'tipo', t:'Tipo', tipo:'uno', disp:true, op: TIPOS_ACCESO },
        { k:'loc', t:'Localización', tipo:'uno', disp:true, si: a => !!a.tipo, op: a => LOCS[a.tipo] || [] },
        { k:'cur', t:'¿Curación limpia y seca?', tipo:'uno', cumple:'Curación limpia y seca', si: a => !!a.tipo, op: SINO },
        { k:'rot', t:'¿Rotulado?', tipo:'uno', cumple:'Rotulación', si: a => !!a.tipo, op: SINO },
        { k:'comp', t:'Signos de complicaciones', tipo:'varios', nada:'no', si: a => !!a.tipo, op:[['no', 'Ninguno'], ['eritema', 'Eritema'], ['dolor', 'Dolor'], ['edema', 'Edema'], ['secrecion', 'Secreción'], ['hematoma', 'Hematoma o sangrado'], ['infiltracion', 'Infiltración'], ['obstruccion', 'Obstrucción']] },
        { k:'maddox', t:'Maddox', tipo:'uno', si: a => a.tipo === 'avp', op: nums(0, 5), ayuda: a => MADDOX[a.maddox] || '' }
      ]}
    ]},
    { clave:'nutri', titulo:'Abdominal y nutricional', campos:[
      { k:'alim', t:'Alimentación', tipo:'varios', nada:'ayuno', op:[['ayuno', 'Ayuno'], ['oral', 'Oral'], ['enteral', 'Enteral'], ['parenteral', 'Parenteral']] },
      { k:'son_ali', t:'Sonda u otro dispositivo', tipo:'varios', nada:'no', disp:true, op:[['no', 'Ninguno'], ['sng', 'SNG'], ['sog', 'SOG'], ['gastrostomia', 'Gastrostomía'], ['yeyunostomia', 'Yeyunostomía'], ['otro', 'Otro']] },
      { k:'ostomia', t:'Ostomías', tipo:'varios', nada:'no', disp:true, op:[['no', 'No'], ['colostomia', 'Colostomía'], ['ileostomia', 'Ileostomía'], ['otra', 'Otra']] }
    ]},
    { clave:'uri', titulo:'Urinario', campos:[
      { k:'uri', t:'Diuresis', tipo:'uno', disp:true, op:[['espontanea', 'Espontánea'], ['sonda', 'Sonda vesical'], ['anuria', 'Anuria']] },
      { k:'uri_rot', t:'¿Bolsa rotulada?', tipo:'uno', cumple:'Sonda vesical: bolsa rotulada', si: d => d.uri === 'sonda', op: SINO },
      { k:'uri_fij', t:'¿Sonda fijada?', tipo:'uno', cumple:'Sonda vesical: fijada', si: d => d.uri === 'sonda', op: SINO },
      { k:'uri_perm', t:'¿Permeable?', tipo:'uno', cumple:'Sonda vesical: permeable', si: d => d.uri === 'sonda', op: SINO }
    ]},
    { clave:'dren', titulo:'Drenajes', campos:[
      { k:'dren_hay', t:'¿Tiene drenajes?', tipo:'uno', disp:true, op: SINO },
      { k:'drenajes', t:'Drenaje', tipo:'lista', disp:true, si: d => d.dren_hay === 'si', otro:'+ Agregar otro drenaje', sub:[
        { k:'tipo', t:'Tipo', tipo:'uno', disp:true, op:[['pleural', 'Tubo pleural'], ['aspirativo', 'Aspirativo (Hemosuctor, Jackson-Pratt)'], ['laminar', 'Laminar o Penrose'], ['kehr', 'Kehr'], ['percutaneo', 'Percutáneo'], ['otro', 'Otro']] },
        { k:'loc', t:'Localización', tipo:'uno', disp:true, op:[['torax_d', 'Tórax der.'], ['torax_i', 'Tórax izq.'], ['mediastino', 'Mediastino'], ['abdomen', 'Abdomen'], ['craneo', 'Cráneo'], ['cuello', 'Cuello'], ['miembro', 'Miembro'], ['otra', 'Otra']] }
      ]}
    ]},
    { clave:'piel', titulo:'Piel y movilidad', campos:[
      { k:'piel', t:'¿Piel íntegra?', tipo:'uno', op: SINO },
      { k:'lpp_hay', t:'¿Lesiones por presión?', tipo:'uno', si: d => d.piel === 'no', op: SINO },
      { k:'lpp', t:'Lesión por presión', tipo:'lista', si: d => d.piel === 'no' && d.lpp_hay === 'si', otro:'+ Agregar otra lesión', sub:[
        { k:'loc', t:'Localización', tipo:'uno', op:[['sacro', 'Sacro'], ...lados([['talon', 'Talón'], ['trocanter', 'Trocánter'], ['isquion', 'Isquion'], ['oreja', 'Oreja']]), ['occipital', 'Occipital'], ['cara', 'Cara, labio o nariz'], ['otra', 'Otra']] },
        { k:'est', t:'Estadio', tipo:'uno', op:[['1', 'I'], ['2', 'II'], ['3', 'III'], ['4', 'IV'], ['ne', 'No estadificable'], ['tp', 'Tejido profundo']] }
      ]},
      { k:'quir', t:'¿Heridas quirúrgicas?', tipo:'uno', si: d => d.piel === 'no', op: SINO },
      { k:'otras', t:'Otras lesiones', tipo:'varios', nada:'no', si: d => d.piel === 'no', op:[['no', 'Ninguna'], ['humedad', 'Por humedad'], ['escoriacion', 'Escoriación'], ['hematoma', 'Hematoma'], ['quemadura', 'Quemadura'], ['traumatica', 'Traumática'], ['otra', 'Otra']] },
      { k:'pos', t:'Posición del paciente', tipo:'uno', op:[['supino', 'Supino'], ['semisentado', 'Semisentado'], ['lat_d', 'Lateral derecho'], ['lat_i', 'Lateral izquierdo'], ['prono', 'Prono'], ['sillon', 'Sentado en sillón']] }
    ]},
    { clave:'seg', titulo:'Seguridad del paciente', campos:[
      { k:'pulsera', t:'¿Pulsera identificatoria?', tipo:'uno', cumple:'Pulsera identificatoria', op: SINO },
      { k:'barandas', t:'¿Barandas según riesgo?', tipo:'uno', cumple:'Barandas según riesgo', op: SINO },
      { k:'alarmas', t:'¿Alarmas activas?', tipo:'uno', cumple:'Alarmas activas', op: SINO },
      { k:'medic', t:'¿Medicación y soluciones rotuladas?', tipo:'uno', cumple:'Medicación y soluciones rotuladas', op: SINONC },
      { k:'bombas', t:'¿Bombas de infusión identificadas?', tipo:'uno', cumple:'Bombas de infusión identificadas', op: SINONC },
      { k:'colchon', t:'¿Colchón de aire encendido?', tipo:'uno', cumple:'Colchón de aire encendido', op: SINONC }
    ]}
  ];

  /* ---- Turnos: de lunes a viernes, cuatro de 6 h; sábados, domingos y feriados, dos de 12 h ---- */
  const HABILES = ['00 a 06', '06 a 12', '12 a 18', '18 a 00'];
  const SADOFE = ['SADOFE 1', 'SADOFE 2'];
  const NOMBRE_TURNO = { 'SADOFE 1':'SADOFE 1 (00 a 12)', 'SADOFE 2':'SADOFE 2 (12 a 00)' };
  // Feriados nacionales con la fecha en que se gozan (Ley 27.399). Es solo el respaldo: la lista que vale es la de la
  // base (tabla enf_feriados), que el administrador cambia en Ajustes. SADOFE siempre se puede elegir a mano.
  const FERIADOS = ['2027-01-01', '2027-02-08', '2027-02-09', '2027-03-24', '2027-03-26', '2027-04-02', '2027-05-01', '2027-05-25',
                    '2027-06-20', '2027-06-21', '2027-07-09', '2027-08-16', '2027-10-11', '2027-11-20', '2027-12-08', '2027-12-25'];
  // Los nacionales son siempre SADOFE, como los sábados y domingos: no se pueden quitar.
  const NACIONALES = FERIADOS.slice();
  const ponerFeriados = l => FERIADOS.splice(0, FERIADOS.length, ...l);
  const finDeSemana = f => { const [a, m, d] = f.split('-').map(Number); return [0, 6].includes(new Date(a, m - 1, d).getDay()); };
  const siempreSadofe = f => finDeSemana(f) || NACIONALES.includes(f);
  const esSadofe = f => siempreSadofe(f) || FERIADOS.includes(f);
  // El turno que corresponde a una fecha y una hora (0 a 23).
  const turnoDe = (f, h) => esSadofe(f) ? SADOFE[h < 12 ? 0 : 1] : HABILES[Math.floor(h / 6)];

  /* ---- Reglas del formulario ---- */
  const visible = (c, d) => !c.si || c.si(d);
  const opciones = (c, d) => typeof c.op === 'function' ? c.op(d) : c.op;
  const vacio = v => v === undefined || v === null || v === '' || (Array.isArray(v) && !v.length);
  // Lo que falta contestar: [{ seccion, k, i, t }]
  function faltan(d){
    const f = [];
    for(const s of SECCIONES) for(const c of s.campos){
      if(!visible(c, d)) continue;
      if(vacio(d[c.k])){ f.push({ seccion:s.clave, k:c.k, i:null, t:c.t }); continue; }
      if(c.tipo === 'lista') d[c.k].forEach((x, i) => c.sub.forEach(q => {
        if(visible(q, x) && vacio(x[q.k])) f.push({ seccion:s.clave, k:q.k, i, t:`${c.t} ${i + 1} · ${q.t}` });
      }));
    }
    // "Piel no íntegra" tiene que decir por qué.
    if(d.piel === 'no' && d.lpp_hay === 'no' && d.quir === 'no' && Array.isArray(d.otras) && d.otras.includes('no'))
      f.push({ seccion:'piel', k:'piel', i:null, t:'Piel no íntegra: marcá qué lesión tiene' });
    return f;
  }
  // Solo lo que corresponde guardar (sin lo que quedó marcado en preguntas que ya no aplican).
  function limpiar(d){
    const o = {};
    for(const s of SECCIONES) for(const c of s.campos){
      if(!visible(c, d) || vacio(d[c.k])) continue;
      o[c.k] = c.tipo !== 'lista' ? d[c.k]
        : d[c.k].map(x => Object.fromEntries(c.sub.filter(q => visible(q, x) && !vacio(x[q.k])).map(q => [q.k, x[q.k]])));
    }
    if((d.obs_txt || '').trim()) o.obs_txt = d.obs_txt.trim();
    return o;
  }
  // Los dispositivos de una valoración anterior. Devuelve { datos, secciones } con lo que hay que confirmar.
  function dispositivosDe(d){
    const datos = {}, secciones = [];
    const hay = { neuro: d.ndisp && !d.ndisp.includes('no'), resp: d.sop === 'avm' || d.sop === 'tqt',
                  cardio: d.marcapasos && d.marcapasos !== 'no', acc: d.acc_hay === 'si',
                  nutri: (d.son_ali && !d.son_ali.includes('no')) || (d.ostomia && !d.ostomia.includes('no')),
                  uri: d.uri === 'sonda', dren: d.dren_hay === 'si' };
    for(const s of SECCIONES){
      if(!hay[s.clave]) continue;
      secciones.push(s.clave);
      for(const c of s.campos){
        if(!c.disp || vacio(d[c.k])) continue;
        datos[c.k] = c.tipo !== 'lista' ? JSON.parse(JSON.stringify(d[c.k]))
          : d[c.k].map(x => Object.fromEntries(c.sub.filter(q => q.disp && !vacio(x[q.k])).map(q => [q.k, x[q.k]])));
      }
    }
    return { datos, secciones };
  }
  const glasgow = d => vacio(d.gcs_o) || vacio(d.gcs_v) || vacio(d.gcs_m) ? null
    : `${Number(d.gcs_o) + (d.gcs_v === 'T' ? 1 : Number(d.gcs_v)) + Number(d.gcs_m)}${d.gcs_v === 'T' ? 'T' : ''}/15`;
  // Puntos de cumplimiento contestados "No" en una valoración.
  function incumplidos(d){
    const o = [];
    for(const s of SECCIONES) for(const c of s.campos){
      if(c.cumple && d[c.k] === 'no') o.push(c.cumple);
      if(c.tipo === 'lista') (d[c.k] || []).forEach(x => c.sub.forEach(q => {
        if(q.cumple && x[q.k] === 'no') o.push(`${(TIPOS_ACCESO.find(t => t[0] === x.tipo) || ['', ''])[1]}: ${q.cumple.toLowerCase()}`);
      }));
    }
    return o;
  }
  const texto = (c, v, d) => (opciones(c, d || {}).find(o => o[0] === v) || [v, v])[1];

  const rango = (a, b) => Array.from({ length: b - a + 1 }, (_, i) => String(a + i));
  const CAMAS = { 'UTI A': rango(1, 8), 'UTI B': rango(9, 20), 'UTI C': rango(21, 27) };
  return { SECCIONES, LOCS, TIPOS_ACCESO, MADDOX, HABILES, SADOFE, NOMBRE_TURNO, FERIADOS, ponerFeriados, NACIONALES, siempreSadofe, CAMAS,
           finDeSemana, esSadofe, turnoDe, visible, opciones, vacio, faltan, limpiar, dispositivosDe, glasgow, incumplidos, texto };
})();
if(typeof module !== 'undefined') module.exports = ENF;
