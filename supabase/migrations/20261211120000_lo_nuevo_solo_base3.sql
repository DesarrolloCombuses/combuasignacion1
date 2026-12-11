-- CombuAsigna 2.16.1 · Lo nuevo de Mi base (Estadísticas, El carro, Lo que dice la base) SOLO para la Base 3.
-- Pedido del usuario (11-dic-2026): "lo nuevo que tiene base 3 solo lo debe de ejecutar base 3, ni base 4 ni
-- ninguno de ellos debe de tener esto".
-- Quién: las bases que están en aprobacion_bases (hoy solo 'BASE 3', esté prendida o apagada la aprobación).
-- 1) afiliados_base_con_lo_nuevo(p_base): la pantalla pregunta si muestra la pestaña Estadísticas.
-- 2) afiliados_estadisticas_base, afiliados_horas_carro y afiliados_horas_lo_de_la_base: las mismas que
--    estaban corriendo (md5 revisado) + al principio "si la base no está en aprobacion_bases, no contesta" (42501).
--    Aprobar horas ya era solo de la Base 3 (afiliados_horas_base solo trae marcas con base_aprueba de esa base y
--    afiliados_aprobar_jornada solo deja aprobar a la cuenta de la base dueña de la marca).
-- Se puede correr dos veces. Se quita con quitar_lo_nuevo_solo_base3.sql. Va en una sola transacción.

begin;

create or replace function public.afiliados_base_con_lo_nuevo(p_base text default null)
 returns boolean
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_base text := public.afiliados_base_de_la_cuenta(p_base);
begin
  return exists (select 1 from public.aprobacion_bases b where b.base_nombre = v_base);
end;
$function$;

revoke all on function public.afiliados_base_con_lo_nuevo(text) from public, anon;
grant execute on function public.afiliados_base_con_lo_nuevo(text) to authenticated;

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
  -- 11-dic-2026: solo para las bases que estan en aprobacion_bases (hoy solo la Base 3).
  if not exists (select 1 from public.aprobacion_bases b where b.base_nombre = v_base) then
    raise exception 'Esta parte es solo para la Base 3.' using errcode = '42501';
  end if;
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

create or replace function public.afiliados_horas_carro(p_jornadas jsonb, p_base text default null)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_base text := public.afiliados_base_de_la_cuenta(p_base);
  v_hoy  date := (now() at time zone 'America/Bogota')::date;
  v_res  jsonb;
begin
  -- 11-dic-2026: solo para las bases que estan en aprobacion_bases (hoy solo la Base 3).
  if not exists (select 1 from public.aprobacion_bases b where b.base_nombre = v_base) then
    raise exception 'Esta parte es solo para la Base 3.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(p_jornadas, '[]'::jsonb)) <> 'array' then
    raise exception 'Las jornadas tienen que venir en una lista.' using errcode = '22023';
  end if;
  if jsonb_array_length(coalesce(p_jornadas, '[]'::jsonb)) > 400 then
    raise exception 'Son demasiadas jornadas a la vez (máximo 400).' using errcode = '22023';
  end if;

  with pj as (
    select distinct
           case when x.j ->> 'e' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (x.j ->> 'e')::uuid end as e_id,
           case when x.j ->> 's' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (x.j ->> 's')::uuid end as s_id
      from jsonb_array_elements(coalesce(p_jornadas, '[]'::jsonb)) x(j)
     where jsonb_typeof(x.j) = 'object'
  ),
  -- Cada marca: la hora que DE VERDAD marcó (aunque la hayan corregido), dónde marcó y con qué bus.
  mk as materialized (
    select a.id, a.colaborador_id, a.sentido,
           coalesce(a.fecha_marcada + a.hora_marcada, a.fecha + a.hora) as ts,
           public.afiliados_punto_de_marca(a.punto_operativo, a.latitud, a.longitud) as punto,
           nullif(regexp_replace(split_part(trim(coalesce(a.vehiculo_reporte, '')), ' ', 1), '^0+', ''), '') as bus
      from public.asistencias a
     where a.id in (select pj.e_id from pj where pj.e_id is not null
                    union
                    select pj.s_id from pj where pj.s_id is not null)
  ),
  jm as materialized (
    select distinct on (coalesce(e.id, s.id)) coalesce(e.id, s.id) as clave, c.dni,
           e.ts as e_ts, s.ts as s_ts, e.punto as e_punto, s.punto as s_punto,
           coalesce(e.bus, s.bus) as bus_marca
      from pj
      left join mk e on e.id = pj.e_id and e.sentido = 'entrada'
      left join mk s on s.id = pj.s_id and s.sentido = 'salida'
                    and (pj.e_id is null or s.colaborador_id = e.colaborador_id)
      join public.colaboradores c on c.id = coalesce(e.colaborador_id, s.colaborador_id)
     where coalesce(e.id, s.id) is not null
       and nullif(trim(coalesce(c.dni, '')), '') is not null
     order by coalesce(e.id, s.id), s.id nulls last
  ),
  -- Su turno en la programación DE ESTA BASE: el que empieza más cerca de su entrada (a menos de 6 h), o si no
  -- marcó entrada, el que termina más cerca de su salida.
  tu as materialized (
    select distinct on (jm.clave) jm.*, pt.fecha, pt.turno, pt.entrada_ts, pt.salida_ts,
           nullif(regexp_replace(trim(coalesce(pt.vehiculo, '')), '^0+', ''), '') as bus,
           nullif(upper(trim(coalesce(pt.puesto, ''))), '') as puesto
      from jm
      join public.programacion_turnos pt
        on pt.dni = jm.dni
       and pt.fecha between coalesce(jm.e_ts, jm.s_ts)::date - 1 and coalesce(jm.e_ts, jm.s_ts)::date + 1
       and pt.entrada_ts is not null and pt.salida_ts is not null
       and ((jm.e_ts is not null and pt.entrada_ts between jm.e_ts - interval '6 hours' and jm.e_ts + interval '6 hours')
         or (jm.e_ts is null and pt.salida_ts between jm.s_ts - interval '6 hours' and jm.s_ts + interval '6 hours'))
     where public.afiliados_base_canonica(pt.base) = v_base
       and pt.fecha >= v_hoy - 64
     order by jm.clave,
              abs(extract(epoch from (case when jm.e_ts is not null then pt.entrada_ts - jm.e_ts else pt.salida_ts - jm.s_ts end)))
  ),
  -- Con quién se juntó en el bus: el turno de otro que termina cuando empieza el suyo (se lo entregó) y el que
  -- empieza cuando termina el suyo (lo recibió).
  tp as materialized (
    select tu.*, pv.nombre_programacion as prev_nombre, pv.salida_ts as prev_fin,
           nx.nombre_programacion as next_nombre, nx.entrada_ts as next_ini
      from tu
      left join lateral (
        select o.nombre_programacion, o.salida_ts
          from public.programacion_turnos o
         where tu.bus is not null
           and o.fecha between tu.fecha - 1 and tu.fecha
           and nullif(regexp_replace(trim(coalesce(o.vehiculo, '')), '^0+', ''), '') = tu.bus
           and coalesce(o.dni, '') <> tu.dni
           and o.salida_ts between tu.entrada_ts - interval '45 minutes' and tu.entrada_ts + interval '45 minutes'
         order by abs(extract(epoch from (o.salida_ts - tu.entrada_ts)))
         limit 1) pv on true
      left join lateral (
        select o.nombre_programacion, o.entrada_ts
          from public.programacion_turnos o
         where tu.bus is not null
           and o.fecha between tu.fecha and tu.fecha + 1
           and nullif(regexp_replace(trim(coalesce(o.vehiculo, '')), '^0+', ''), '') = tu.bus
           and coalesce(o.dni, '') <> tu.dni
           and o.entrada_ts between tu.salida_ts - interval '45 minutes' and tu.salida_ts + interval '45 minutes'
         order by abs(extract(epoch from (o.entrada_ts - tu.salida_ts)))
         limit 1) nx on true
  ),
  -- Los relevos de esos días, con la misma regla de la vista Relevos (GPS + marcas).
  rel as materialized (
    select f.fecha, x.r
      from (select distinct tp.fecha from tp
             where tp.bus is not null and (tp.prev_fin is not null or tp.next_ini is not null)
               and tp.fecha >= v_hoy - 60) f
      cross join lateral jsonb_array_elements(coalesce(public.afiliados_relevos_base(f.fecha, v_base) -> 'relevos', '[]'::jsonb)) x(r)
  ),
  tr as materialized (
    select tp.*, ri.r as rel_in, ro.r as rel_out
      from tp
      left join lateral (
        select rel.r from rel
         where tp.prev_fin is not null and rel.fecha = tp.fecha
           and rel.r ->> 'interno' = tp.bus
           and rel.r -> 'turnos' -> 't2' ->> 'desde' = to_char(tp.entrada_ts, 'HH24:MI')
           and rel.r -> 'turnos' -> 't2' ->> 'hasta' = to_char(tp.salida_ts, 'HH24:MI')
         limit 1) ri on true
      left join lateral (
        select rel.r from rel
         where tp.next_ini is not null and rel.fecha = tp.fecha
           and rel.r ->> 'interno' = tp.bus
           and rel.r -> 'turnos' -> 't1' ->> 'desde' = to_char(tp.entrada_ts, 'HH24:MI')
           and rel.r -> 'turnos' -> 't1' ->> 'hasta' = to_char(tp.salida_ts, 'HH24:MI')
         limit 1) ro on true
  ),
  -- El GPS del bus en los puntos ese día (unas 9 h alrededor del relevo) y dónde estaba cuando marcó.
  te as materialized (
    select tr.clave, t.estancias, t.desde, t.hasta,
           public.afiliados_carro_en(t.estancias, tr.e_ts at time zone 'America/Bogota', tr.e_punto, t.desde, t.hasta) as en_e,
           public.afiliados_carro_en(t.estancias, tr.s_ts at time zone 'America/Bogota', tr.s_punto, t.desde, t.hasta) as en_s
      from tr
      join public.tarjeta_estancias t on t.dia = tr.fecha and t.interno = tr.bus
     where coalesce(t.reportes, 0) > 0
  ),
  -- El rato en que el carro fue suyo: desde que lo recibió hasta que lo entregó (o hasta su salida, si es el
  -- último turno del bus). Sin GPS del relevo se usa la hora programada del relevo. Si nadie se lo entregó
  -- (primer turno del bus) pero el GPS muestra que el bus llegó a donde marcó DESPUÉS de su marca (lo traía otro),
  -- el carro es suyo desde esa llegada.
  vw as materialized (
    select x.*,
           case when x.in_ts is not null then x.in_ts - interval '2 minutes'
                when x.prev_fin is not null then x.prev_fin - interval '5 minutes'
                when x.llego_ts is not null then x.llego_ts - interval '2 minutes'
                else least(coalesce(x.e_ts, x.entrada_ts), x.entrada_ts) - interval '60 minutes' end as v_ini,
           -- último turno del bus: hasta que marcó la salida (lo que el bus hizo después va aparte, en "siguió")
           case when x.out_ts is not null then x.out_ts
                when x.next_ini is not null then x.next_ini + interval '5 minutes'
                else least(coalesce(x.s_ts + interval '5 minutes', x.salida_ts + interval '4 hours'),
                           coalesce(x.e_ts, x.entrada_ts) + interval '18 hours') end as v_fin,
           -- hasta 2 h después, sin pasar al otro día de trabajo (2:30 a. m.)
           case when x.out_ts is null and x.next_ini is null
                then least(greatest(coalesce(x.s_ts, x.salida_ts), x.salida_ts) + interval '2 hours',
                           x.fecha + 1 + time '02:30') end as v_sigue,
           coalesce(x.bus_marca, x.bus) as bus_viajes
      from (
        select tr.*, te.clave as con_gps, te.estancias, te.desde as gps_desde, te.hasta as gps_hasta, te.en_e, te.en_s,
               case when tr.rel_in ->> 'estado' = 'entregado'
                    then public.afiliados_horas_hora_cerca(tr.entrada_ts, tr.rel_in ->> 'entrega') end as in_ts,
               case when tr.rel_out ->> 'estado' = 'entregado'
                    then public.afiliados_horas_hora_cerca(tr.salida_ts, tr.rel_out ->> 'entrega') end as out_ts,
               case when tr.rel_in is null and tr.prev_fin is null and tr.e_ts is not null
                         and te.en_e ->> 'alli' = 'false' and (te.en_e ->> 'llego_min')::int between 0 and 240
                    then public.afiliados_horas_hora_cerca(tr.e_ts, te.en_e ->> 'llego') end as llego_ts
          from tr
          left join te on te.clave = tr.clave) x
  ),
  dias as materialized (
    select distinct (vw.fecha + g)::date as dia from vw cross join generate_series(-1, 1) g where vw.bus_viajes is not null
  ),
  v as materialized (
    select nullif(regexp_replace(trim(x.interno), '^0+', ''), '') as bus,
           (coalesce(x.arranco_en, x.despacho_en) at time zone 'America/Bogota') as sale,
           (x.llego_en at time zone 'America/Bogota') as llega,
           x.punto_salida, x.punto_llegada
      from public.tarjeta_viajes x
     where x.dia in (select dias.dia from dias)
       and x.repetido_de is null
       and not coalesce(x.salio_cancelado, false)
       and coalesce(x.arranco_en, x.despacho_en) is not null
       and nullif(regexp_replace(trim(x.interno), '^0+', ''), '') in (select vw.bus_viajes from vw where vw.bus_viajes is not null)
  ),
  vj as materialized (
    select vw.clave,
           count(*) filter (where v.sale < vw.v_fin) as n,
           min(v.sale) filter (where v.sale < vw.v_fin) as primero_sale,
           (array_agg(v.punto_salida order by v.sale) filter (where v.sale < vw.v_fin))[1] as primero_de,
           max(v.sale) filter (where v.sale < vw.v_fin) as ultimo_sale,
           (array_agg(v.llega order by v.sale desc) filter (where v.sale < vw.v_fin))[1] as ultimo_llega,
           (array_agg(v.punto_llegada order by v.sale desc) filter (where v.sale < vw.v_fin))[1] as ultimo_a,
           count(*) filter (where v.sale < vw.v_fin and v.sale > vw.salida_ts) as despues_fin,
           -- el bus siguió trabajando después de que marcó la salida (último turno del bus)
           count(*) filter (where v.sale >= vw.v_fin) as sigue_n,
           (array_agg(v.llega order by v.sale desc) filter (where v.sale >= vw.v_fin))[1] as sigue_llega,
           max(v.sale) filter (where v.sale >= vw.v_fin) as sigue_sale
      from vw
      join v on v.bus = vw.bus_viajes and v.sale >= vw.v_ini and v.sale < greatest(vw.v_fin, coalesce(vw.v_sigue, vw.v_fin))
     group by vw.clave
  )
  select coalesce(jsonb_object_agg(vw.clave::text, jsonb_strip_nulls(jsonb_build_object(
    'turno', jsonb_build_object(
        'fecha', vw.fecha, 'n', vw.turno, 'bus', vw.bus, 'puesto', vw.puesto,
        'desde', to_char(vw.entrada_ts, 'YYYY-MM-DD"T"HH24:MI'),
        'hasta', to_char(vw.salida_ts, 'YYYY-MM-DD"T"HH24:MI')),
    'bus_marca', case when vw.bus_marca is distinct from vw.bus then vw.bus_marca end,
    'marcas', jsonb_build_object(
        'entrada', to_char(vw.e_ts, 'YYYY-MM-DD"T"HH24:MI'), 'entrada_en', vw.e_punto,
        'salida', to_char(vw.s_ts, 'YYYY-MM-DD"T"HH24:MI'), 'salida_en', vw.s_punto),
    'recibe', case
        when vw.rel_in is not null then jsonb_build_object(
          'tipo', 'relevo', 'de', vw.rel_in ->> 'entrega_nombre',
          'relevo', to_char(vw.prev_fin, 'YYYY-MM-DD"T"HH24:MI'),
          'estado', vw.rel_in ->> 'estado', 'causa', vw.rel_in ->> 'causa',
          'entrega', to_char(vw.in_ts, 'YYYY-MM-DD"T"HH24:MI'),
          'minutos', (vw.rel_in ->> 'minutos')::int,
          'punto', vw.rel_in ->> 'punto',
          'carro_espero_min', (vw.rel_in ->> 'carro_espero_min')::int,
          'recibe_espero_min', (vw.rel_in ->> 'recibe_espero_min')::int,
          'a_la_hora', vw.rel_in -> 'a_la_hora',
          'aeropuerto_despues_min', (vw.rel_in ->> 'aeropuerto_despues_min')::int)
        when vw.prev_fin is not null then jsonb_build_object(
          'tipo', 'relevo', 'de', vw.prev_nombre, 'relevo', to_char(vw.prev_fin, 'YYYY-MM-DD"T"HH24:MI'), 'estado', 'sin_dato')
        -- primer turno del bus: el GPS dice si el carro estaba donde marcó o si llegó después (lo traía otro)
        when vw.bus is not null then jsonb_build_object(
          'tipo', 'inicio',
          'entrega', to_char(vw.llego_ts, 'YYYY-MM-DD"T"HH24:MI'),
          'punto', case when vw.llego_ts is not null then vw.e_punto end,
          'venia_de', case when vw.llego_ts is not null then coalesce(vw.en_e ->> 'en', vw.en_e ->> 'de') end) end,
    'entrega', case
        when vw.rel_out is not null then jsonb_build_object(
          'tipo', 'relevo', 'a', vw.rel_out ->> 'recibe_nombre',
          'relevo', to_char(vw.salida_ts, 'YYYY-MM-DD"T"HH24:MI'),
          'estado', vw.rel_out ->> 'estado', 'causa', vw.rel_out ->> 'causa',
          'entrega', to_char(vw.out_ts, 'YYYY-MM-DD"T"HH24:MI'),
          'minutos', (vw.rel_out ->> 'minutos')::int,
          'punto', vw.rel_out ->> 'punto',
          'se_fue', to_char(public.afiliados_horas_hora_cerca(vw.salida_ts, vw.rel_out ->> 'salio_del_punto'), 'YYYY-MM-DD"T"HH24:MI'),
          'salida', vw.rel_out ->> 'entrega_salida',
          'salida_min', (vw.rel_out ->> 'entrega_salida_min')::int,
          'a_la_hora', vw.rel_out -> 'a_la_hora',
          'aeropuerto_despues_min', (vw.rel_out ->> 'aeropuerto_despues_min')::int)
        when vw.next_ini is not null then jsonb_build_object(
          'tipo', 'relevo', 'a', vw.next_nombre, 'relevo', to_char(vw.salida_ts, 'YYYY-MM-DD"T"HH24:MI'), 'estado', 'sin_dato')
        when vw.bus is not null then jsonb_build_object('tipo', 'fin') end,
    'viajes', case when vw.bus_viajes is not null then jsonb_build_object(
        'n', coalesce(vj.n, 0),
        'primero', to_char(vj.primero_sale, 'YYYY-MM-DD"T"HH24:MI'), 'primero_de', vj.primero_de,
        'ultimo', to_char(vj.ultimo_sale, 'YYYY-MM-DD"T"HH24:MI'),
        'ultimo_llega', to_char(vj.ultimo_llega, 'YYYY-MM-DD"T"HH24:MI'), 'ultimo_a', vj.ultimo_a,
        'despues_fin', vj.despues_fin,
        'sigue_n', nullif(vj.sigue_n, 0),
        'sigue_hasta', to_char(coalesce(vj.sigue_llega, vj.sigue_sale), 'YYYY-MM-DD"T"HH24:MI'),
        'desde', to_char(vw.v_ini, 'YYYY-MM-DD"T"HH24:MI'), 'hasta', to_char(vw.v_fin, 'YYYY-MM-DD"T"HH24:MI')) end,
    'gps', case when vw.con_gps is not null then jsonb_build_object(
        'desde', to_char(vw.gps_desde at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'),
        'hasta', to_char(vw.gps_hasta at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'),
        'en_entrada', vw.en_e,
        'en_salida', vw.en_s,
        'recorrido', (select jsonb_agg(jsonb_build_array(
                          y.e ->> 0,
                          to_char(((y.e ->> 1)::timestamptz) at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'),
                          case when ((y.e ->> 2)::timestamptz) < vw.gps_hasta - interval '5 minutes'
                               then to_char(((y.e ->> 2)::timestamptz) at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI') end)
                        order by y.n)
                        from jsonb_array_elements(coalesce(vw.estancias, '[]'::jsonb)) with ordinality y(e, n)
                       where ((y.e ->> 2)::timestamptz) >= (vw.v_ini - interval '90 minutes') at time zone 'America/Bogota'
                         and ((y.e ->> 1)::timestamptz) <= (coalesce(vw.v_sigue, vw.v_fin) + interval '90 minutes') at time zone 'America/Bogota')) end
  ))), '{}'::jsonb)
    into v_res
    from vw
    left join vj on vj.clave = vw.clave;

  return jsonb_build_object('ok', true, 'base', v_base, 'carros', v_res);
end;
$function$;

create or replace function public.afiliados_horas_lo_de_la_base(p_jornadas jsonb, p_base text default null)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_base text := public.afiliados_base_de_la_cuenta(p_base);
  v_hoy  date := (now() at time zone 'America/Bogota')::date;
  v_res  jsonb;
begin
  -- 11-dic-2026: solo para las bases que estan en aprobacion_bases (hoy solo la Base 3).
  if not exists (select 1 from public.aprobacion_bases b where b.base_nombre = v_base) then
    raise exception 'Esta parte es solo para la Base 3.' using errcode = '42501';
  end if;
  if jsonb_typeof(coalesce(p_jornadas, '[]'::jsonb)) <> 'array' then
    raise exception 'Las jornadas tienen que venir en una lista.' using errcode = '22023';
  end if;
  if jsonb_array_length(coalesce(p_jornadas, '[]'::jsonb)) > 400 then
    raise exception 'Son demasiadas jornadas a la vez (máximo 400).' using errcode = '22023';
  end if;

  with pj as (
    select distinct
           case when x.j ->> 'e' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (x.j ->> 'e')::uuid end as e_id,
           case when x.j ->> 's' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (x.j ->> 's')::uuid end as s_id
      from jsonb_array_elements(coalesce(p_jornadas, '[]'::jsonb)) x(j)
     where jsonb_typeof(x.j) = 'object'
  ),
  mk as materialized (
    select a.id, a.colaborador_id, a.sentido, a.fecha, a.base_aprueba,
           nullif(regexp_replace(split_part(trim(coalesce(a.vehiculo_reporte, '')), ' ', 1), '^0+', ''), '') as bus
      from public.asistencias a
     where a.id in (select pj.e_id from pj where pj.e_id is not null
                    union
                    select pj.s_id from pj where pj.s_id is not null)
  ),
  -- la jornada: su día (el de la entrada, o el de la salida si no hay entrada), quién es y con qué bus marcó
  jm as materialized (
    select distinct on (coalesce(e.id, s.id)) coalesce(e.id, s.id) as clave, e.id as e_id, s.id as s_id,
           coalesce(e.fecha, s.fecha) as dia, c.dni, c.nombre,
           public.afiliados_clave_nombre(c.nombre) as cl,
           coalesce(e.bus, s.bus) as bus_marca,
           (coalesce(e.base_aprueba, s.base_aprueba) = v_base) as la_aprueba
      from pj
      left join mk e on e.id = pj.e_id and e.sentido = 'entrada'
      left join mk s on s.id = pj.s_id and s.sentido = 'salida'
                    and (pj.e_id is null or s.colaborador_id = e.colaborador_id)
      join public.colaboradores c on c.id = coalesce(e.colaborador_id, s.colaborador_id)
     where coalesce(e.id, s.id) is not null
       and coalesce(e.fecha, s.fecha) >= v_hoy - 64
     order by coalesce(e.id, s.id), s.id nulls last
  ),
  -- Turnos del día de la base, de los días que hacen falta (solo filas con hora o con algún conductor)
  tf as materialized (
    select pf.fecha,
           nullif(regexp_replace(split_part(trim(coalesce(nullif(trim(pf.vehiculo), ''), pf.row_data ->> 'VEH', '')), ' ', 1), '^0+', ''), '') as bus,
           nullif(trim(pf.row_data ->> 'PUESTO'), '') as puesto,
           nullif(trim(pf.row_data ->> 'INICIA'), '') as t1_desde,
           nullif(trim(pf.row_data ->> 'INICIA 2'), '') as t2_desde,
           nullif(trim(pf.row_data ->> 'HORA FIN'), '') as t2_hasta,
           case when upper(trim(coalesce(pf.row_data ->> 'CONDUCTOR 1', ''))) ~ '^(SIN |NO |PENDIENTE)|^$' then null
                else regexp_replace(trim(pf.row_data ->> 'CONDUCTOR 1'), '\s*\[[^\]]*\]\s*$', '') end as c1,
           case when upper(trim(coalesce(pf.row_data ->> 'CONDUCTOR 2', ''))) ~ '^(SIN |NO |PENDIENTE)|^$' then null
                else regexp_replace(trim(pf.row_data ->> 'CONDUCTOR 2'), '\s*\[[^\]]*\]\s*$', '') end as c2
      from public.programacion_filas pf
     where pf.fecha in (select distinct jm.dia from jm)
       and public.afiliados_base_canonica(pf.base) = v_base
  ),
  tfn as materialized (
    select tf.*, public.afiliados_clave_nombre(tf.c1) as c1_cl, public.afiliados_clave_nombre(tf.c2) as c2_cl
      from tf
     where tf.bus is not null and (tf.t1_desde is not null or tf.c1 is not null or tf.c2 is not null)
  ),
  -- Estados del personal de la base en esos días (si hay dos para la misma persona, el último que pusieron)
  ne as materialized (
    select distinct on (n.fecha, public.afiliados_clave_nombre(n.nombre))
           n.fecha, public.afiliados_clave_nombre(n.nombre) as cl, upper(trim(n.estado)) as estado
      from public.novedades n
     where n.fecha in (select distinct jm.dia from jm union select distinct jm.dia - 1 from jm union select distinct jm.dia + 1 from jm)
       and public.afiliados_base_canonica(n.base) = v_base
       and nullif(trim(coalesce(n.estado, '')), '') is not null
     order by n.fecha, public.afiliados_clave_nombre(n.nombre), n.updated_at desc nulls last, n.id desc
  ),
  -- Solo los conductores de esta base
  dela as materialized (
    select jm.*
      from jm
     where jm.la_aprueba
        or exists (select 1 from tfn where tfn.fecha = jm.dia and jm.cl <> '' and jm.cl in (tfn.c1_cl, tfn.c2_cl))
        or exists (select 1 from ne where ne.fecha between jm.dia - 1 and jm.dia + 1 and ne.cl = jm.cl and jm.cl <> '')
        or exists (select 1 from public.programacion_turnos pt
                    where pt.dni = jm.dni and pt.fecha between jm.dia - 1 and jm.dia + 1
                      and public.afiliados_base_canonica(pt.base) = v_base)
  ),
  -- Dónde estaba programado él ese día (en Turnos del día)
  suyo as materialized (
    select distinct on (d.clave) d.clave, t.bus, t.puesto,
           case when d.cl = t.c1_cl then 1 else 2 end as n,
           case when d.cl = t.c1_cl then t.t1_desde else t.t2_desde end as desde,
           case when d.cl = t.c1_cl then t.t2_desde else t.t2_hasta end as hasta
      from dela d
      join tfn t on t.fecha = d.dia and d.cl <> '' and d.cl in (t.c1_cl, t.c2_cl)
     order by d.clave, (t.bus = d.bus_marca) desc, t.t1_desde nulls last
  ),
  -- El bus de la jornada: con el que marcó; si no marcó bus, el de su turno
  jb as materialized (
    select d.*, coalesce(d.bus_marca, su.bus) as bus, su.bus as su_bus, su.n as su_n, su.desde as su_desde,
           su.hasta as su_hasta, su.puesto as su_puesto
      from dela d
      left join suyo su on su.clave = d.clave
  ),
  -- La fila (o filas) de ese bus en Turnos del día
  prog as materialized (
    select jb.clave,
           jsonb_agg(jsonb_build_object(
             'puesto', t.puesto,
             'turnos', jsonb_build_array(
               jsonb_strip_nulls(jsonb_build_object('n', 1, 'desde', t.t1_desde, 'hasta', t.t2_desde, 'nombre', t.c1,
                 'el', (t.c1 is not null and t.c1_cl = jb.cl),
                 'estado', (select ne.estado from ne where ne.fecha = jb.dia and ne.cl = t.c1_cl and t.c1_cl <> ''))),
               jsonb_strip_nulls(jsonb_build_object('n', 2, 'desde', t.t2_desde, 'hasta', t.t2_hasta, 'nombre', t.c2,
                 'el', (t.c2 is not null and t.c2_cl = jb.cl),
                 'estado', (select ne.estado from ne where ne.fecha = jb.dia and ne.cl = t.c2_cl and t.c2_cl <> ''))))
           ) order by t.t1_desde nulls last, t.puesto) as filas
      from jb
      join tfn t on t.fecha = jb.dia and t.bus = jb.bus
     group by jb.clave
  ),
  -- Lo que la base ya revisó en Mi base > Novedades de esa entrada o salida
  rv as materialized (
    select jb.clave,
           jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
             'tipo', r.tipo, 'de', case when r.clave = jb.s_id::text then 'salida' else 'entrada' end,
             'decision', r.decision, 'nota', r.nota,
             'en', to_char(r.revisado_en at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI')))
             order by r.revisado_en) as lista
      from jb
      join public.afiliados_novedades_revision r
        on r.clave in (jb.e_id::text, jb.s_id::text)
       and r.base = v_base
     group by jb.clave
  )
  select coalesce(jsonb_object_agg(jb.clave::text, jsonb_strip_nulls(jsonb_build_object(
    'dia', jb.dia,
    'bus', jb.bus,
    -- su estado en Estados del personal ese día
    'estado', (select ne.estado from ne where ne.fecha = jb.dia and ne.cl = jb.cl and jb.cl <> ''),
    'programa', prog.filas,
    -- dónde estaba programado él, si no es el bus con que marcó
    'suyo', case when jb.su_bus is not null and jb.su_bus is distinct from jb.bus then jsonb_strip_nulls(jsonb_build_object(
        'bus', jb.su_bus, 'n', jb.su_n, 'desde', jb.su_desde, 'hasta', jb.su_hasta, 'puesto', jb.su_puesto)) end,
    'en_turnos', (jb.su_bus is not null),
    'revisiones', rv.lista
  ))), '{}'::jsonb)
    into v_res
    from jb
    left join prog on prog.clave = jb.clave
    left join rv on rv.clave = jb.clave;

  return jsonb_build_object('ok', true, 'base', v_base, 'jornadas', v_res);
end;
$function$;

notify pgrst, 'reload schema';

commit;
