-- 10-dic-2026: Mi base > Estadísticas (CombuAsigna 2.16.0).
-- Pedido: "estadisticas de quien llegue tarde, quien ingresa directo y recoge el carro sin trabajar".
-- Por conductor y por día, de un periodo (por defecto los últimos 30 días completos, hasta ayer):
--
--   1. LLEGÓ TARDE: marcó la entrada más de 15 min después de su hora programada (la misma regla de
--      "Llegó tarde" en Novedades). Aparte se cuentan las de 1 a 15 min tarde.
--      Se usa la hora que de verdad marcó el conductor, aunque la base la haya corregido después.
--   2. TRABAJÓ SIN MARCAR ENTRADA ("ingresa directo"): tenía turno con bus, no marcó entrada (ninguna a
--      menos de 6 h de su hora, la misma ventana de "No entró" en Novedades), y ese bus hizo viajes en
--      su turno. No cuenta si otro conductor marcó entrada con ese mismo bus (lo reemplazó).
--      Los turnos DISPONIBLE no cuentan (no tienen bus fijo).
--   3. MUCHO RATO SIN VIAJES ("recoge el carro sin trabajar"): marcó la entrada y su bus pasó más de 60 min
--      sin viajes Y POR FUERA DE LOS PUNTOS (Aeropuerto, Almacentro, Exposiciones, Nutibara, Terminal Norte)
--      antes del primer viaje. El rato en la fila de un punto NO cuenta: es trabajo.
--      El rato se cuenta desde lo último de: su marca, 15 min antes de su hora (lo de antes no es su turno) y,
--      si el bus venía en un viaje (el del relevo), la llegada de ese viaje.
--      Dónde estuvo el bus sale de tarjeta_estancias (GPS de Sonar, desde el 17-nov-2026). OJO: el programa
--      de la tarjeta guarda solo unas 9 h alrededor del relevo de cada bus; de madrugada casi nunca hay. Si
--      sin GPS no se puede saber, el caso sale aparte como "sin GPS" (no se cuenta como falta).
--      También: marcó la entrada y el bus no hizo ningún viaje en todo su turno, aunque sí hizo viajes cerca
--      (12 h antes o después). Si el bus no tiene viajes en todo ese rato (taller, GPS dañado), no se cuenta.
--   Hasta el 3-dic-2026 la flota tenía cruzados los internos 709<->733 y 723<->751: con esos buses, antes
--   de esa fecha, solo se cuenta "llegó tarde" (lo demás depende de los viajes).
--
-- El bus del conductor es el que dice su marca de entrada; si no dice, el de su programación.
-- Los viajes son los de tarjeta_viajes (despachos de Sonar y viajes sin despacho), sin los repetidos ni
-- los que salieron cancelados.
--
-- Quién ve qué: como el resto de Mi base (afiliados_base_de_la_cuenta): la cuenta de base solo su base;
-- el administrador la base que abra. Solo lee: no cambia nada.
-- Probado (solo lectura, en pg_temp) con la Base 3 del 10-nov al 9-dic-2026.
-- Se puede correr dos veces. Se quita con quitar_estadisticas_mi_base.sql.

-- Se arma como texto (execute ... using) para que Postgres la planee con las fechas de verdad: como función
-- "language sql" la planeaba sin saber el periodo y tardaba 17 s en vez de 1,3 s (Base 3, 30 días).
create or replace function public.afiliados_estadisticas_calcular(p_base text, p_desde date, p_hasta date)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_res jsonb;
begin
  execute $consulta$
with
-- Hasta el 3-dic-2026 la flota tenía cruzados los internos 709<->733 y 723<->751 (sus viajes quedaron a nombre
-- del otro bus): con esos buses, antes de esa fecha, lo que depende de los viajes no se mide.
cz as (select array['709', '733', '723', '751']::text[] as buses, date '2026-12-03' as hasta),
-- Turnos programados de la base en el periodo.
t as (
  select pt.id, pt.fecha, pt.turno, pt.entrada_ts,
         coalesce(pt.salida_ts, pt.entrada_ts + interval '10 hours') as salida_ts,
         pt.dni,
         nullif(regexp_replace(trim(coalesce(pt.vehiculo, '')), '^0+', ''), '') as bus,
         upper(coalesce(pt.puesto, '')) as puesto,
         coalesce(c.nombre, pt.nombre_programacion) as nombre
    from public.programacion_turnos pt
    left join lateral (select c.nombre from public.colaboradores c where c.dni = pt.dni
                        order by c.updated_at desc nulls last limit 1) c on true
   where pt.fecha between $2 and $3
     and public.afiliados_base_canonica(pt.base) = $1
     and pt.entrada_ts is not null
     and nullif(trim(coalesce(pt.dni, '')), '') is not null
),
-- Marcas del periodo (de todos: hace falta saber si otro marcó con el mismo bus), con la hora que de verdad
-- marcó el conductor y el número del bus.
m as (
  select a.id, a.sentido, c.dni,
         coalesce(a.fecha_marcada + a.hora_marcada, a.fecha + a.hora) as ts,
         case when a.fecha_marcada is not null then a.fecha + a.hora end as corregida,
         nullif(regexp_replace(split_part(trim(coalesce(nullif(trim(a.vehiculo_reporte), ''), a.vehiculo_programado, '')), ' ', 1),
                               '^0+', ''), '') as bus
    from public.asistencias a
    join public.colaboradores c on c.id = a.colaborador_id
   where a.fecha between $2 - 1 and $3 + 2
),
-- La entrada de cada turno: la más cercana a su hora, a menos de 6 h (como "No entró" en Novedades).
te as (
  select distinct on (t.id) t.id, e.ts as e_ts, e.corregida as e_corregida, e.bus as e_bus
    from t
    join m e on e.sentido = 'entrada' and e.dni = t.dni
            and e.ts between t.entrada_ts - interval '6 hours' and t.entrada_ts + interval '6 hours'
   order by t.id, abs(extract(epoch from (e.ts - t.entrada_ts)))
),
tm as (
  select t.*, te.e_ts, te.e_corregida,
         coalesce(te.e_bus, t.bus) as bus_real,
         case when te.e_ts is not null then floor(extract(epoch from (te.e_ts - t.entrada_ts)) / 60)::int end as min_tarde,
         (coalesce(te.e_bus, t.bus) = any(cz.buses) and t.fecha < cz.hasta) as cruzado
    from t left join te on te.id = t.id
    cross join cz
),
-- Su salida: la primera después de su entrada (o de 3 h antes de su hora, si no marcó entrada), hasta 20 h.
sal as (
  select tm.id, min(s.ts) as s_ts
    from tm
    join m s on s.sentido = 'salida' and s.dni = tm.dni
            and s.ts > coalesce(tm.e_ts, tm.entrada_ts - interval '3 hours')
            and s.ts <= coalesce(tm.e_ts, tm.entrada_ts) + interval '20 hours'
   group by tm.id
),
-- Viajes de los buses de la base.
v as (
  select nullif(regexp_replace(trim(x.interno), '^0+', ''), '') as bus,
         (coalesce(x.arranco_en, x.despacho_en) at time zone 'America/Bogota') as sale,
         (x.llego_en at time zone 'America/Bogota') as llega
    from public.tarjeta_viajes x
   where x.dia between $2 - 1 and $3 + 1
     and x.repetido_de is null
     and not coalesce(x.salio_cancelado, false)
     and coalesce(x.arranco_en, x.despacho_en) is not null
     and nullif(regexp_replace(trim(x.interno), '^0+', ''), '') in (select bus_real from tm where bus_real is not null
                                                                    union select bus from tm where bus is not null)
),
-- Viajes del bus cerca del turno (12 h antes o después): si el bus no trabajó en todo ese rato (taller, GPS
-- dañado...) no hay con qué medir.
cerca as materialized (
  select tm.id, count(*) as n
    from tm
    join v on v.bus = tm.bus_real
          and v.sale between tm.entrada_ts - interval '12 hours' and tm.salida_ts + interval '12 hours'
   group by tm.id
),
-- 2. Trabajó sin marcar entrada: su bus hizo viajes en su turno y nadie más marcó entrada con ese bus.
sin_entrada as materialized (
  select tm.id, tm.bus, tm.entrada_ts, tm.salida_ts
    from tm
   where tm.e_ts is null and tm.bus is not null and tm.puesto <> 'DISPONIBLE' and not tm.cruzado
     and not exists (select 1 from m o
                      where o.sentido = 'entrada' and o.bus = tm.bus and o.dni <> tm.dni
                        and o.ts between tm.entrada_ts - interval '3 hours' and tm.salida_ts)
),
sin_marca as materialized (
  select se.id, count(*) as viajes, min(v.sale) as primer, max(v.sale) as ultimo
    from sin_entrada se
    join v on v.bus = se.bus and v.sale >= se.entrada_ts and v.sale < se.salida_ts
   group by se.id
),
-- 3. Mucho rato sin viajes. Los viajes del bus alrededor de su turno.
ev as materialized (
  select tm.id, v.sale, v.llega
    from tm
    join v on v.bus = tm.bus_real
          and v.sale between tm.e_ts - interval '6 hours' and greatest(tm.salida_ts, tm.e_ts) + interval '6 hours'
   where tm.e_ts is not null
),
-- Si el bus venía en un viaje cuando marcó (salió más de 15 min antes y no había llegado), queda libre al llegar.
ocupado as (
  select ev.id, max(ev.llega) as hasta
    from ev join tm on tm.id = ev.id
   where ev.sale < tm.e_ts - interval '15 minutes' and ev.llega > tm.e_ts
   group by ev.id
),
-- Desde cuándo se cuenta: lo último de su marca, 15 min antes de su hora y la llegada del viaje que venía.
libre as materialized (
  select x.id, x.libre, case when x.s_ts > x.libre then x.s_ts else x.salida_ts end as fin, x.s_ts
    from (select tm.id, tm.salida_ts, sa.s_ts,
                 greatest(tm.e_ts, tm.entrada_ts - interval '15 minutes', coalesce(o.hasta, tm.e_ts)) as libre
            from tm
            left join ocupado o on o.id = tm.id
            left join sal sa on sa.id = tm.id
           where tm.e_ts is not null) x
),
primero as materialized (
  select l.id, min(ev.sale) as primer, count(*) as viajes
    from libre l
    join ev on ev.id = l.id and ev.sale >= l.libre - interval '15 minutes' and ev.sale <= greatest(l.fin, l.libre)
   group by l.id
),
r as materialized (
  select tm.*, sm.viajes as sm_viajes, sm.primer as sm_primer, sm.ultimo as sm_ultimo,
         l.libre, l.fin, l.s_ts, p.primer, p.viajes,
         (not tm.cruzado and ce.n is not null) as con_datos,
         case when p.primer is not null then greatest(0, floor(extract(epoch from (p.primer - l.libre)) / 60))::int end as espera,
         -- hasta dónde se mira dónde estuvo el bus: hasta el primer viaje o, si no hubo, hasta el fin del turno
         coalesce(p.primer, greatest(l.fin, l.libre)) as w_fin
    from tm
    left join sin_marca sm on sm.id = tm.id
    left join libre l on l.id = tm.id
    left join primero p on p.id = tm.id
    left join cerca ce on ce.id = tm.id
),
f as materialized (
  select r.*,
         coalesce(r.min_tarde > 15, false) as es_tarde,
         coalesce(r.min_tarde between 1 and 15, false) as es_poco,
         r.sm_viajes is not null as es_sin_marca,
         coalesce(r.espera > 60, false) and r.con_datos as larga,
         (r.e_ts is not null and r.primer is null and r.con_datos) as es_sin_viajes,
         (r.e_ts is not null and not r.con_datos) as es_sin_datos
    from r
),
-- Dónde estuvo el bus en ese rato (solo para las esperas largas y los sin viajes).
est as materialized (
  select nullif(regexp_replace(trim(x.interno), '^0+', ''), '') as bus, x.dia, e.e ->> 0 as punto,
         ((e.e ->> 1)::timestamptz at time zone 'America/Bogota') as llego,
         (coalesce(e.e ->> 2, e.e ->> 1)::timestamptz at time zone 'America/Bogota') as salio
    from public.tarjeta_estancias x
    cross join lateral jsonb_array_elements(coalesce(x.estancias, '[]'::jsonb)) e(e)
   where x.dia between $2 - 1 and $3 + 1
     and nullif(regexp_replace(trim(x.interno), '^0+', ''), '') in (select bus_real from f where larga or es_sin_viajes)
),
-- Las horas que cubre el GPS de cada bus cada día (unas 9 h alrededor de su relevo).
gps as materialized (
  select nullif(regexp_replace(trim(x.interno), '^0+', ''), '') as bus, x.dia,
         (x.desde at time zone 'America/Bogota') as desde, (x.hasta at time zone 'America/Bogota') as hasta
    from public.tarjeta_estancias x
   where x.dia between $2 - 1 and $3 + 1 and coalesce(x.reportes, 0) > 0
     and x.desde is not null and x.hasta is not null
     and nullif(regexp_replace(trim(x.interno), '^0+', ''), '') in (select bus_real from f where larga or es_sin_viajes)
),
-- Los casos que hay que ubicar, y cuánto del rato cubre el GPS y cuánto estuvo el bus en cada punto.
fl as materialized (
  select f.id, f.fecha, f.bus_real, f.libre, f.w_fin from f where f.larga or f.es_sin_viajes
),
cub as (
  select fl.id, floor(sum(greatest(0, extract(epoch from (least(g.hasta, fl.w_fin) - greatest(g.desde, fl.libre))))) / 60)::int as cubierto
    from fl join gps g on g.bus = fl.bus_real and g.dia between fl.fecha - 1 and fl.fecha + 1
   group by fl.id
),
pun as materialized (
  select fl.id, es.punto, sum(greatest(0, extract(epoch from (least(es.salio, fl.w_fin) - greatest(es.llego, fl.libre))))) as seg
    from fl join est es on es.bus = fl.bus_real and es.salio > fl.libre and es.llego < fl.w_fin
   group by fl.id, es.punto
),
donde as materialized (
  select fl.id,
         coalesce(c.cubierto, 0) as cubierto,
         coalesce((select round(sum(p.seg) / 60) from pun p where p.id = fl.id), 0)::int as en_punto,
         (select p.punto from pun p where p.id = fl.id and p.seg >= 60 order by p.seg desc limit 1) as punto,
         greatest(0, floor(extract(epoch from (fl.w_fin - fl.libre)) / 60))::int as rato
    from fl
    left join cub c on c.id = fl.id
),
-- Las reglas finales del punto 3 con el GPS.
g as materialized (
  select f.*, d.cubierto, d.en_punto, d.punto, d.rato,
         greatest(0, d.cubierto - d.en_punto) as por_fuera,
         greatest(0, d.rato - d.cubierto) as sin_gps_min,
         -- confirmado: más de 60 min por fuera de los puntos según el GPS
         (f.larga and greatest(0, d.cubierto - d.en_punto) > 60) as es_espera,
         -- no se sabe: lo que el GPS no cubre alcanza para pasar de 60 min por fuera
         (f.larga and greatest(0, d.cubierto - d.en_punto) <= 60
                  and greatest(0, d.cubierto - d.en_punto) + greatest(0, d.rato - d.cubierto) > 60) as es_sin_gps,
         -- esperó en la fila de un punto: no es falta
         (f.larga and greatest(0, d.cubierto - d.en_punto) + greatest(0, d.rato - d.cubierto) <= 60) as es_fila
    from f
    left join donde d on d.id = f.id
),
-- Cada turno con algo, para el detalle.
casos as materialized (
  select g.dni, g.fecha, g.entrada_ts,
         jsonb_strip_nulls(jsonb_build_object(
           'fecha', g.fecha,
           'turno', g.turno,
           'tipos', to_jsonb(array_remove(array[
                      case when g.es_tarde then 'tarde' end, case when g.es_poco then 'poco' end,
                      case when g.es_sin_marca then 'sin_marca' end, case when g.es_espera then 'espera' end,
                      case when g.es_sin_viajes then 'sin_viajes' end, case when g.es_sin_gps then 'sin_gps' end]::text[], null)),
           'bus', coalesce(g.bus_real, g.bus),
           'puesto', nullif(g.puesto, ''),
           'prog', to_char(g.entrada_ts, 'HH24:MI'),
           'prog_fin', to_char(g.salida_ts, 'HH24:MI'),
           'marco', to_char(g.e_ts, 'HH24:MI'),
           'marco_dia', case when g.e_ts::date <> g.fecha then g.e_ts::date end,
           'corregida', to_char(g.e_corregida, 'HH24:MI'),
           'min_tarde', case when g.min_tarde > 0 then g.min_tarde end,
           'viajes', case when g.es_sin_marca then g.sm_viajes end,
           'primer', to_char(case when g.es_sin_marca then g.sm_primer when g.es_espera or g.es_sin_gps then g.primer end, 'HH24:MI'),
           'ultimo', to_char(case when g.es_sin_marca then g.sm_ultimo end, 'HH24:MI'),
           'desde', case when g.es_espera or g.es_sin_gps or g.es_sin_viajes then to_char(g.libre, 'HH24:MI') end,
           'bus_llego', case when (g.es_espera or g.es_sin_gps or g.es_sin_viajes) and g.libre > g.e_ts + interval '1 minute'
                                  and g.libre > g.entrada_ts - interval '14 minutes' then true end,
           'rato', case when g.es_espera or g.es_sin_gps or g.es_sin_viajes then g.rato end,
           'hasta', case when g.es_sin_viajes then to_char(g.w_fin, 'HH24:MI') end,
           'salida', to_char(g.s_ts, 'HH24:MI'),
           'en_punto', case when g.es_espera or g.es_sin_gps or g.es_sin_viajes then g.en_punto end,
           'punto', case when g.es_espera or g.es_sin_gps or g.es_sin_viajes then g.punto end,
           'por_fuera', case when g.es_espera or g.es_sin_gps or g.es_sin_viajes then g.por_fuera end,
           'sin_gps_min', case when (g.es_espera or g.es_sin_gps or g.es_sin_viajes) and g.sin_gps_min > 0 then g.sin_gps_min end
         )) as j
    from g
   where g.es_tarde or g.es_poco or g.es_sin_marca or g.es_espera or g.es_sin_viajes or g.es_sin_gps
),
por_conductor as materialized (
  select g.dni, max(g.nombre) as nombre,
         count(*) as turnos,
         count(*) filter (where g.e_ts is not null) as con_entrada,
         count(*) filter (where g.es_tarde) as tarde,
         count(*) filter (where g.es_poco) as poco,
         coalesce(sum(g.min_tarde) filter (where g.es_tarde), 0) as min_tarde,
         count(*) filter (where g.es_sin_marca) as sin_marca,
         count(*) filter (where g.es_espera) as espera,
         count(*) filter (where g.es_sin_viajes) as sin_viajes,
         count(*) filter (where g.es_sin_gps) as sin_gps,
         string_agg(distinct coalesce(g.bus_real, g.bus), ' ') as buses
    from g
   group by g.dni
)
select jsonb_build_object(
  'ok', true,
  'base', $1,
  'desde', $2,
  'hasta', $3,
  'reglas', jsonb_build_object('tarde_min', 15, 'espera_min', 60, 'ventana_h', 6),
  'gps_desde', (select min(x.dia) from public.tarjeta_estancias x),
  'cruzados', (select case when $2 < cz.hasta then jsonb_build_object('buses', to_jsonb(cz.buses), 'hasta', cz.hasta) end from cz),
  'resumen', (select jsonb_build_object(
                'turnos', count(*),
                'con_entrada', count(*) filter (where g.e_ts is not null),
                'tarde', count(*) filter (where g.es_tarde),
                'poco', count(*) filter (where g.es_poco),
                'sin_marca', count(*) filter (where g.es_sin_marca),
                'espera', count(*) filter (where g.es_espera),
                'sin_viajes', count(*) filter (where g.es_sin_viajes),
                'sin_gps', count(*) filter (where g.es_sin_gps),
                'fila', count(*) filter (where g.es_fila),
                'sin_datos', count(*) filter (where g.es_sin_datos),
                'conductores', count(distinct g.dni))
              from g),
  'dias', coalesce((select jsonb_agg(jsonb_build_object(
                       'fecha', d.fecha, 'turnos', d.turnos, 'tarde', d.tarde, 'poco', d.poco,
                       'sin_marca', d.sin_marca, 'espera', d.espera, 'sin_viajes', d.sin_viajes, 'sin_gps', d.sin_gps)
                       order by d.fecha)
                     from (select s.d::date as fecha,
                                  count(g.id) as turnos,
                                  count(*) filter (where g.es_tarde) as tarde,
                                  count(*) filter (where g.es_poco) as poco,
                                  count(*) filter (where g.es_sin_marca) as sin_marca,
                                  count(*) filter (where g.es_espera) as espera,
                                  count(*) filter (where g.es_sin_viajes) as sin_viajes,
                                  count(*) filter (where g.es_sin_gps) as sin_gps
                             from generate_series($2, $3, interval '1 day') s(d)
                             left join g on g.fecha = s.d::date
                            group by s.d) d), '[]'::jsonb),
  'conductores', coalesce((select jsonb_agg(jsonb_build_object(
                              'dni', pc.dni, 'nombre', pc.nombre, 'buses', pc.buses,
                              'turnos', pc.turnos, 'con_entrada', pc.con_entrada,
                              'tarde', pc.tarde, 'poco', pc.poco, 'min_tarde', pc.min_tarde,
                              'sin_marca', pc.sin_marca, 'espera', pc.espera, 'sin_viajes', pc.sin_viajes,
                              'sin_gps', pc.sin_gps,
                              'casos', coalesce((select jsonb_agg(c.j order by c.fecha desc, c.entrada_ts desc)
                                                   from casos c where c.dni = pc.dni), '[]'::jsonb))
                            order by (pc.tarde + pc.sin_marca + pc.espera + pc.sin_viajes) desc, pc.sin_gps desc,
                                     pc.poco desc, pc.nombre)
                            from por_conductor pc), '[]'::jsonb)
)
$consulta$ into v_res using p_base, p_desde, p_hasta;
  return v_res;
end;
$function$;

-- Lo que llama la pantalla: la base de la cuenta y el periodo (hasta ayer; máximo 62 días; hasta 3 meses atrás).
create or replace function public.afiliados_estadisticas_base(p_desde date default null, p_hasta date default null,
                                                              p_base text default null)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_base  text := public.afiliados_base_de_la_cuenta(p_base);
  v_hoy   date := (now() at time zone 'America/Bogota')::date;
  v_hasta date := least(coalesce(p_hasta, v_hoy - 1), v_hoy - 1);
  v_desde date := coalesce(p_desde, least(coalesce(p_hasta, v_hoy - 1), v_hoy - 1) - 29);
begin
  if v_desde > v_hasta then
    raise exception 'El periodo no es válido: el primer día va después del último.' using errcode = '22023';
  end if;
  if v_hasta - v_desde > 61 then
    raise exception 'Escoja un periodo de máximo 62 días.' using errcode = '22023';
  end if;
  if v_desde < v_hoy - 92 then
    raise exception 'Solo se pueden ver los últimos 3 meses.' using errcode = '22023';
  end if;
  return public.afiliados_estadisticas_calcular(v_base, v_desde, v_hasta) || jsonb_build_object('hoy', v_hoy);
end;
$function$;

revoke all on function public.afiliados_estadisticas_calcular(text, date, date) from public, anon, authenticated;
revoke all on function public.afiliados_estadisticas_base(date, date, text) from public, anon;
grant execute on function public.afiliados_estadisticas_base(date, date, text) to authenticated;

notify pgrst, 'reload schema';
