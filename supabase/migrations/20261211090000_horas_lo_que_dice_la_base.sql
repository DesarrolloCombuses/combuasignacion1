-- 11-dic-2026: Mi base > Aprobar horas > "Lo que dice la base".
-- Pedido: "poner el turno que tenía el carro dentro de la tarjeta, también mirar en novedades si el conductor estaba
-- disponible o cualquier motivo que colocó la base".
-- Para cada jornada que la base revisa se junta lo que LA MISMA BASE escribió:
--   * TURNOS DEL DÍA (programacion_filas, la tabla que la base llena): la fila del bus que manejó ese día, con el
--     turno 1 (CONDUCTOR 1, de INICIA a INICIA 2) y el turno 2 (CONDUCTOR 2, de INICIA 2 a HORA FIN). Se lee de la
--     fila tal cual, no de programacion_turnos, porque allá faltan los conductores cuyo nombre no tiene cédula en el
--     puente nombre→cédula (8-10 dic: 14 de 186 turnos de la Base 3).
--     Si el bus que marcó no es el de su turno, también se dice dónde estaba programado él.
--   * ESTADOS DEL PERSONAL (tabla novedades): el estado que la base le puso ese día (DISPONIBLE, DESCANSO,
--     INCAPACITADO, PERMISO...) a él y a los otros conductores del bus.
--   * NOVEDADES REVISADAS (afiliados_novedades_revision): si la base ya revisó en Mi base > Novedades el motivo, la
--     llegada tarde, etc. de esa entrada o salida: Autorizo / No autorizo y la nota.
-- Los nombres se cruzan con afiliados_clave_nombre (sin tildes y sin importar el orden de las palabras).
-- SOLO LEE. No cambia ninguna marca ni manda nada a Buk. Se quita con quitar_horas_lo_que_dice_la_base.sql.

-- p_jornadas: las mismas que la pantalla muestra: [{"e": id de la entrada o null, "s": id de la salida o null}, ...]
-- La respuesta va por la clave de la jornada (el id de la entrada, o el de la salida si no hay entrada). Solo responde
-- jornadas de conductores de la base de la cuenta: marcas que esa base aprueba, o que aparecen en sus Turnos del día,
-- en su programación o en sus Estados del personal (ese día, el anterior o el siguiente).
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

revoke all on function public.afiliados_horas_lo_de_la_base(jsonb, text) from public, anon;
grant execute on function public.afiliados_horas_lo_de_la_base(jsonb, text) to authenticated;

notify pgrst, 'reload schema';
