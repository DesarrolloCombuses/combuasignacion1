-- Contabilidad de las novedades del biométrico (CombuAsigna · Portal de Afiliados), 30-nov-2026.
--
-- Pedido: "las novedades que pone las bases deben de ir a contabilidad; las que son relevantes y no son autorizadas
-- deben ser identificadas por el sistema para que sean corregidas por contabilidad; un portal para contabilidad y
-- verificar que contabilidad dé el OK".
--
-- Cómo queda (lo decidió el usuario el 30-nov):
--   1. Al revisar una novedad de Mi base · Por revisar, la base elige AUTORIZO o NO AUTORIZO y escribe la nota.
--   2. La base tiene plazo hasta las 12 m del día siguiente (al día en que apareció la novedad). Después ya no la
--      puede cambiar y, si no la revisó, pasa a contabilidad como SIN AUTORIZAR.
--   3. Contabilidad ve en su página todas las novedades de todas las bases. "Por corregir" = las NO AUTORIZADAS y
--      las SIN AUTORIZAR, ya vencido el plazo de la base. Las corrige y les da OK (una o varias a la vez).
--   4. La base ve en Mi base si contabilidad ya dio el OK.
--   Rige para las novedades desde afiliados_novedades_rige_desde(); las de antes quedan como estaban (solo nota).
--
-- Quién puede qué (lo decide la base de datos, no la página):
--   - Cuenta de base: revisa y decide solo las de su base, solo dentro del plazo.
--   - Cuentas de contabilidad (tabla contabilidad_cuentas; se llenan aparte, no van en este archivo público): ven
--     todas las bases y dan o quitan el OK.
--   - Administrador de CombuAsigna: ve la página de contabilidad, pero no da OK.
--   - Cualquier otra cuenta: nada.
--
-- Cambia: afiliados_novedades_base (ahora llama a afiliados_novedades_base_de, que hace lo mismo y además trae la
-- decisión, el plazo y el OK de contabilidad) y afiliados_revisar_novedad (recibe la decisión).
-- Agrega: 1 columna (decision) en afiliados_novedades_revision, 2 tablas y 7 funciones.
-- Para quitarlo todo: supabase/migrations/quitar_contabilidad_novedades.sql (en la misma carpeta).

begin;

-- ---------------------------------------------------------------------------------------------------------------
-- 1. La decisión de la base.
alter table public.afiliados_novedades_revision
  add column if not exists decision text check (decision in ('autoriza', 'no_autoriza'));

-- 2. Las cuentas de contabilidad. Sin políticas: nadie la lee ni la escribe desde la página.
create table if not exists public.contabilidad_cuentas (
  email      text primary key check (email = lower(btrim(email)) and email like '%_@_%'),
  activo     boolean not null default true,
  creado_en  timestamptz not null default now()
);
alter table public.contabilidad_cuentas enable row level security;
revoke all on table public.contabilidad_cuentas from anon, authenticated;

-- 3. El OK de contabilidad: uno por novedad (tipo + clave, igual que la revisión de la base).
create table if not exists public.contabilidad_novedades_ok (
  id           bigint generated always as identity primary key,
  base         text not null,
  fecha        date not null,
  tipo         text not null,
  clave        text not null,
  dni          text,
  nombre       text,
  estado_base  text not null check (estado_base in ('no_autoriza', 'sin_autorizar')),
  nota         text check (nota is null or char_length(nota) <= 500),
  ok_por       text not null,
  ok_uid       uuid not null,
  ok_en        timestamptz not null default now(),
  unique (tipo, clave)
);
create index if not exists contabilidad_novedades_ok_fecha_base on public.contabilidad_novedades_ok (fecha, base);
alter table public.contabilidad_novedades_ok enable row level security;
revoke all on table public.contabilidad_novedades_ok from anon, authenticated;

-- 4. Desde qué día rige la regla (las novedades de antes quedan como estaban).
create or replace function public.afiliados_novedades_rige_desde()
returns date
language sql
immutable
as $function$
  select date '2026-12-01';
$function$;

-- ---------------------------------------------------------------------------------------------------------------
-- 5. Las novedades de un día y una base, SIN revisar la cuenta (la revisan las funciones que la llaman). Es la misma
-- consulta de antes, más: cuándo aparece cada novedad, el plazo de la base, la decisión y el OK de contabilidad.
create or replace function public.afiliados_novedades_base_de(p_fecha date, p_base text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $function$
declare
  v_base   text := public.afiliados_base_canonica(p_base);
  v_ahora  timestamp := (now() at time zone 'America/Bogota');
  v_hoy    date := (now() at time zone 'America/Bogota')::date;
  v_fecha  date := coalesce(p_fecha, (now() at time zone 'America/Bogota')::date);
  v_motivo constant text := '^(ENTRADA ANTES DE TIEMPO|CAMBIO DE TURNO|(ENTRADA|SALIDA) [0-9]{1,2}:[0-9]{2} vs programada|Jornada de [0-9.,]+ h|Salida manual|⚠)';
  v_res    jsonb;
  v_rige   boolean;
begin
  if v_base !~ '^BASE [0-9]+$' then
    raise exception 'Base no válida.' using errcode = '22023';
  end if;
  v_rige := v_fecha >= public.afiliados_novedades_rige_desde();
  if v_fecha < v_hoy - 62 or v_fecha > v_hoy + 1 then
    raise exception 'Solo se pueden consultar los últimos 2 meses.' using errcode = '22023';
  end if;

  with
  -- Programación del día de esta base.
  prog as (
    select pt.dni, pt.turno, pt.hora_entrada, pt.hora_salida, pt.entrada_ts, pt.salida_ts,
           nullif(trim(pt.vehiculo), '') as vehiculo, upper(coalesce(pt.puesto, '')) as puesto,
           coalesce(c.nombre, pt.nombre_programacion) as nombre
      from public.programacion_turnos pt
      left join lateral (select c.nombre from public.colaboradores c where c.dni = pt.dni
                          order by c.updated_at desc nulls last limit 1) c on true
     where pt.fecha = v_fecha and public.afiliados_base_canonica(pt.base) = v_base
  ),
  -- Marcas cercanas al día (la salida del turno 2 cae al día siguiente) con su base: la de la marca; si viene
  -- vacía, la de su programación de ese día; si tampoco, la base donde más lo programaron en 30 días.
  marcas as (
    select a.id, a.colaborador_id, a.fecha, a.hora, (a.fecha + a.hora) as ts, a.sentido, a.origen,
           a.observacion, a.foto_path, nullif(trim(a.vehiculo_reporte), '') as bus,
           a.vehiculo_programado, a.turno_programado, a.hora_programada, a.minutos_diferencia, a.puntualidad,
           a.punto_operativo, a.fecha_programada, c.dni, c.nombre,
           coalesce(
             nullif(public.afiliados_base_canonica(a.base_operativa), ''),
             (select public.afiliados_base_canonica(pt.base) from public.programacion_turnos pt
               where pt.dni = c.dni and pt.fecha = coalesce(a.fecha_programada, a.fecha)
               order by pt.turno limit 1),
             (select public.afiliados_base_canonica(pt.base) from public.programacion_turnos pt
               where pt.dni = c.dni and pt.fecha between coalesce(a.fecha_programada, a.fecha) - 30
                                                     and coalesce(a.fecha_programada, a.fecha)
               group by 1 order by count(*) desc limit 1)
           ) as base_marca
      from public.asistencias a
      join public.colaboradores c on c.id = a.colaborador_id
     where a.fecha between v_fecha - 1 and v_fecha + 1
  ),
  -- Entradas del día de esta base, cada una con su salida (la siguiente salida antes de otra entrada, < 20 h).
  ent as (
    select e.*, s.id as s_id, s.fecha as s_fecha, s.hora as s_hora, s.origen as s_origen,
           s.observacion as s_obs, s.foto_path as s_foto, s.punto_operativo as s_punto,
           round(extract(epoch from (s.ts - e.ts)) / 3600.0, 1) as horas,
           exists (select 1 from regexp_split_to_table(coalesce(e.observacion, ''), '\s*\|\s*') t(parte)
                    where t.parte ~* v_motivo) as e_tiene_motivo,
           exists (select 1 from regexp_split_to_table(coalesce(s.observacion, ''), '\s*\|\s*') t(parte)
                    where t.parte ~* v_motivo) as s_tiene_motivo,
           (select jsonb_build_object('horas', je.horas, 'motivo', je.motivo)
              from public.jornadas_excedidas je
             where je.entrada_id = e.id or (s.id is not null and je.salida_id = s.id)
             order by je.created_at desc limit 1) as jornada
      from marcas e
      left join lateral (
        select m0.id, m0.fecha, m0.hora, (m0.fecha + m0.hora) as ts, m0.origen, m0.observacion,
               m0.foto_path, m0.punto_operativo
          from public.asistencias m0
         where m0.colaborador_id = e.colaborador_id and m0.sentido = 'salida'
           and m0.fecha between e.fecha and e.fecha + 1
           and (m0.fecha + m0.hora) > e.ts and (m0.fecha + m0.hora) <= e.ts + interval '20 hours'
           and not exists (select 1 from public.asistencias e2
                            where e2.colaborador_id = e.colaborador_id and e2.sentido = 'entrada'
                              and e2.fecha between e.fecha and e.fecha + 1
                              and (e2.fecha + e2.hora) > e.ts and (e2.fecha + e2.hora) < (m0.fecha + m0.hora))
         order by m0.fecha, m0.hora limit 1
      ) s on true
     where e.sentido = 'entrada' and coalesce(e.fecha_programada, e.fecha) = v_fecha and e.base_marca = v_base
  ),
  -- Cada turno programado con la entrada que le corresponde (misma regla del Verificador: ±6 h).
  prog_ent as (
    select p.*, x.id as entrada_id, x.hora as entrada_hora,
           case
             when x.id is not null then 'entro'
             when p.entrada_ts is null then 'sin_hora'
             -- pasadas 6 h ya no se le une ninguna entrada (misma ventana del Verificador)
             when v_ahora >= p.entrada_ts + interval '6 hours' then 'no_entro'
             when v_ahora >= p.entrada_ts + interval '15 minutes' then 'tarde'
             when v_ahora >= p.entrada_ts - interval '60 minutes' then 'proximo'
             else 'despues' end as estado
      from prog p
      left join lateral (
        select a.id, a.hora from public.asistencias a
          join public.colaboradores c2 on c2.id = a.colaborador_id
         where c2.dni = p.dni and a.sentido = 'entrada'
           and a.fecha between v_fecha - 1 and v_fecha + 1
           and p.entrada_ts is not null
           and abs(extract(epoch from ((a.fecha + a.hora) - p.entrada_ts))) <= 6 * 3600
         order by abs(extract(epoch from ((a.fecha + a.hora) - p.entrada_ts))) limit 1
      ) x on true
  ),
  -- Lo que la base tiene que revisar (B). La jornada de más de 16 h ya incluye lo que escribió al salir.
  por_revisar as (
    select 'motivo'::text as tipo, e.id::text as clave, e.id as ref, 'entrada'::text as de, e.dni, e.nombre, e.ts as orden,
           e.ts as aparece
      from ent e where e.e_tiene_motivo
    union all
    select 'motivo', e.s_id::text, e.id, 'salida', e.dni, e.nombre, (e.s_fecha + e.s_hora), (e.s_fecha + e.s_hora)
      from ent e where e.s_id is not null and e.s_tiene_motivo and e.jornada is null
    union all
    select 'tarde', e.id::text, e.id, 'entrada', e.dni, e.nombre, e.ts, e.ts
      from ent e where e.puntualidad = 'tarde' and not e.e_tiene_motivo
    union all
    select 'no_entro', p.dni || '|' || v_fecha::text || '|' || coalesce(p.turno::text, ''), null::uuid, null, p.dni, p.nombre, p.entrada_ts,
           p.entrada_ts + interval '15 minutes'
      from prog_ent p where p.puesto <> 'DISPONIBLE' and p.estado in ('tarde', 'no_entro')
    union all
    select 'sin_cerrar', e.id::text, e.id, 'entrada', e.dni, e.nombre, e.ts, e.ts + interval '12 hours'
      from ent e where e.s_id is null and v_ahora - e.ts > interval '12 hours'
    union all
    select 'jornada_larga', e.id::text, e.id, 'entrada', e.dni, e.nombre, e.ts,
           coalesce(e.s_fecha + e.s_hora, e.ts + interval '16 hours')
      from ent e where e.jornada is not null
  )
  select jsonb_build_object(
    'ok', true,
    'base', v_base,
    'fecha', v_fecha,
    'es_hoy', v_fecha = v_hoy,
    'ahora', to_char(v_ahora, 'YYYY-MM-DD"T"HH24:MI:SS'),
    'rige', v_rige,
    'rige_desde', public.afiliados_novedades_rige_desde(),

    'entradas', coalesce((select jsonb_agg(jsonb_build_object(
        'id', e.id, 'fecha', e.fecha, 'hora', to_char(e.hora, 'HH24:MI'),
        'nombre', e.nombre, 'dni', e.dni, 'bus', e.bus, 'bus_prog', e.vehiculo_programado,
        'turno', e.turno_programado, 'hora_prog', to_char(e.hora_programada, 'HH24:MI'),
        'dif', e.minutos_diferencia, 'puntualidad', e.puntualidad,
        'origen', e.origen, 'punto', e.punto_operativo, 'foto', e.foto_path,
        'motivos', (select jsonb_agg(t.parte) from regexp_split_to_table(coalesce(e.observacion, ''), '\s*\|\s*') t(parte)
                     where t.parte ~* v_motivo),
        'salida', case when e.s_id is null then null else jsonb_build_object(
            'id', e.s_id, 'fecha', e.s_fecha, 'hora', to_char(e.s_hora, 'HH24:MI'), 'origen', e.s_origen,
            'punto', e.s_punto, 'foto', e.s_foto,
            'motivos', (select jsonb_agg(t.parte) from regexp_split_to_table(coalesce(e.s_obs, ''), '\s*\|\s*') t(parte)
                         where t.parte ~* v_motivo)) end,
        'horas', e.horas,
        'abierta_horas', case when e.s_id is null then round(extract(epoch from (v_ahora - e.ts)) / 3600.0, 1) end,
        'jornada_excedida', e.jornada
      ) order by e.ts) from ent e), '[]'::jsonb),

    'programados', coalesce((select jsonb_agg(jsonb_build_object(
        'dni', p.dni, 'nombre', p.nombre, 'turno', p.turno,
        'hora_entrada', to_char(p.hora_entrada, 'HH24:MI'), 'hora_salida', to_char(p.hora_salida, 'HH24:MI'),
        'bus', p.vehiculo, 'puesto', p.puesto,
        'entrada_id', p.entrada_id, 'entrada_hora', to_char(p.entrada_hora, 'HH24:MI'),
        'estado', p.estado,
        'minutos', case when p.entrada_ts is not null
                        then round(extract(epoch from (v_ahora - p.entrada_ts)) / 60.0)::int end
      ) order by p.entrada_ts nulls last, p.turno, p.nombre) from prog_ent p), '[]'::jsonb),

    -- estado (desde que rige): en_plazo = la base todavía puede revisarla; después del plazo: autoriza,
    -- no_autoriza o sin_autorizar (no la revisó). Contabilidad corrige las no_autoriza y sin_autorizar.
    'por_revisar', coalesce((select jsonb_agg(jsonb_build_object(
        'tipo', r.tipo, 'clave', r.clave, 'ref', r.ref, 'de', r.de, 'dni', r.dni, 'nombre', r.nombre,
        'revision', case when v.id is null then null else jsonb_build_object('nota', v.nota, 'por', v.revisado_por,
                                               'en', to_char(v.revisado_en at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'),
                                               'veces', v.veces, 'decision', v.decision) end,
        'rige', v_rige,
        'aparece', to_char(r.aparece, 'YYYY-MM-DD"T"HH24:MI'),
        'plazo', case when v_rige then to_char(r.plazo, 'YYYY-MM-DD"T"HH24:MI') end,
        'cerrada', v_rige and v_ahora >= r.plazo,
        'estado', case when not v_rige then null
                       when v_ahora < r.plazo then 'en_plazo'
                       when v.decision = 'autoriza' then 'autoriza'
                       when v.decision = 'no_autoriza' then 'no_autoriza'
                       else 'sin_autorizar' end,
        'contabilidad', case when o.id is null then null else jsonb_build_object('por', o.ok_por,
                                               'en', to_char(o.ok_en at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'),
                                               'nota', o.nota, 'estado_base', o.estado_base) end
      ) order by r.orden nulls last, r.tipo)
        from (select pr.*, (greatest(coalesce(pr.aparece, v_fecha::timestamp)::date, v_fecha) + 1) + time '12:00' as plazo
                from por_revisar pr) r
        left join public.afiliados_novedades_revision v on v.tipo = r.tipo and v.clave = r.clave
        left join public.contabilidad_novedades_ok o on o.tipo = r.tipo and o.clave = r.clave), '[]'::jsonb),

    'estados_personal', coalesce((select jsonb_agg(jsonb_build_object('nombre', n.nombre, 'estado', upper(trim(n.estado)))
                                                   order by upper(trim(n.estado)), n.nombre)
        from public.novedades n
       where n.fecha = v_fecha and public.afiliados_base_canonica(n.base) = v_base), '[]'::jsonb)
  ) into v_res;

  return v_res;
end;
$function$;

-- Lo que ve la base (igual que antes: la cuenta decide qué base se ve).
create or replace function public.afiliados_novedades_base(p_fecha date default null, p_base text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $function$
declare
  v_base text := public.afiliados_base_de_la_cuenta(p_base);
begin
  return public.afiliados_novedades_base_de(p_fecha, v_base) || jsonb_build_object(
    'puede_revisar', v_base = 'BASE ' || coalesce(substring(lower(coalesce(auth.jwt() ->> 'email', ''))
                                                           from '^base\s*([0-9]+)@combuses\.com\.co$'), '-'));
end;
$function$;

-- ---------------------------------------------------------------------------------------------------------------
-- 6. La base revisa una novedad: AUTORIZO / NO AUTORIZO + nota (5 a 500 letras). Solo la cuenta de la base, solo
-- novedades de su base que de verdad estén por revisar, y (desde que rige) solo dentro del plazo.
drop function if exists public.afiliados_revisar_novedad(date, text, text, text);
create or replace function public.afiliados_revisar_novedad(p_fecha date, p_tipo text, p_clave text, p_nota text,
                                                            p_decision text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_email text := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  v_nota  text := btrim(regexp_replace(coalesce(p_nota, ''), '\s+', ' ', 'g'));
  v_dec   text := nullif(lower(btrim(coalesce(p_decision, ''))), '');
  v_datos jsonb;
  v_item  jsonb;
  v_fila  public.afiliados_novedades_revision;
begin
  if auth.uid() is null then
    raise exception 'Inicie sesión para revisar.' using errcode = '42501';
  end if;
  if v_email !~ '^base\s*[0-9]+@combuses\.com\.co$' then
    raise exception 'Solo la cuenta de la base puede revisar sus novedades.' using errcode = '42501';
  end if;
  if v_dec is not null and v_dec not in ('autoriza', 'no_autoriza') then
    raise exception 'Elija Autorizo o No autorizo.' using errcode = '22023';
  end if;
  if char_length(v_nota) < 5 then
    raise exception 'Escriba qué se hizo (mínimo 5 letras).' using errcode = '22023';
  end if;
  if char_length(v_nota) > 500 then
    raise exception 'La nota es muy larga (máximo 500 letras).' using errcode = '22023';
  end if;

  v_datos := public.afiliados_novedades_base(p_fecha, null);
  select x into v_item from jsonb_array_elements(v_datos -> 'por_revisar') x
   where x ->> 'tipo' = p_tipo and x ->> 'clave' = p_clave limit 1;
  if v_item is null then
    raise exception 'Esa novedad ya no está por revisar en su base (actualice la página).' using errcode = '22023';
  end if;
  if coalesce((v_item ->> 'rige')::boolean, false) then
    if coalesce((v_item ->> 'cerrada')::boolean, false) then
      raise exception 'Ya pasó el plazo de la base (12 m del día siguiente): esta novedad ya está en contabilidad.'
        using errcode = '22023';
    end if;
    if v_dec is null then
      raise exception 'Elija si autoriza o no autoriza la novedad. Si no ve los botones, actualice la página (Ctrl+Shift+R).'
        using errcode = '22023';
    end if;
  end if;

  insert into public.afiliados_novedades_revision (base, fecha, tipo, clave, dni, nombre, nota, decision,
                                                   revisado_por, revisado_uid)
  values (v_datos ->> 'base', (v_datos ->> 'fecha')::date, p_tipo, p_clave, v_item ->> 'dni', v_item ->> 'nombre',
          v_nota, v_dec, v_email, auth.uid())
  on conflict (tipo, clave) do update
    set nota = excluded.nota,
        decision = coalesce(excluded.decision, public.afiliados_novedades_revision.decision),
        revisado_por = excluded.revisado_por, revisado_uid = excluded.revisado_uid,
        revisado_en = now(), veces = public.afiliados_novedades_revision.veces + 1
  returning * into v_fila;

  return jsonb_build_object('ok', true, 'tipo', v_fila.tipo, 'clave', v_fila.clave,
    'revision', jsonb_build_object('nota', v_fila.nota, 'por', v_fila.revisado_por,
                                   'en', to_char(v_fila.revisado_en at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'),
                                   'veces', v_fila.veces, 'decision', v_fila.decision));
end;
$function$;

-- ---------------------------------------------------------------------------------------------------------------
-- 7. Quién es la cuenta para la página de contabilidad: 'contabilidad' o 'admin' (solo mira). Si no, corta.
create or replace function public.contabilidad_quien()
returns text
language plpgsql
stable
security definer
set search_path = public
as $function$
declare
  v_email text := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  v_admin boolean := false;
begin
  if auth.uid() is null then
    raise exception 'Inicie sesión.' using errcode = '42501';
  end if;
  if exists (select 1 from public.contabilidad_cuentas c where c.email = v_email and c.activo) then
    return 'contabilidad';
  end if;
  -- el administrador de CombuAsigna: afiliados_base_de_la_cuenta le deja abrir cualquier base (a una cuenta de base
  -- siempre le devuelve la suya, y a las demás cuentas las corta)
  begin
    v_admin := public.afiliados_base_de_la_cuenta('1') <> public.afiliados_base_de_la_cuenta('2');
  exception when others then
    v_admin := false;
  end;
  if v_admin then
    return 'admin';
  end if;
  raise exception 'Esta página es solo para contabilidad.' using errcode = '42501';
end;
$function$;

-- ---------------------------------------------------------------------------------------------------------------
-- 8. Las novedades de todas las bases entre dos fechas (máximo 31 días), desde que rige la regla.
create or replace function public.contabilidad_novedades(p_desde date default null, p_hasta date default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $function$
declare
  v_quien text := public.contabilidad_quien();
  v_hoy   date := (now() at time zone 'America/Bogota')::date;
  v_desde date;
  v_hasta date;
  v_items jsonb := '[]'::jsonb;
  v_bases text[];
  v_d     jsonb;
  f       date;
  b       text;
begin
  v_hasta := least(coalesce(p_hasta, v_hoy), v_hoy);
  v_desde := greatest(coalesce(p_desde, v_hasta - 6), public.afiliados_novedades_rige_desde(), v_hoy - 62);
  if v_hasta - v_desde > 30 then
    raise exception 'Escoja máximo 31 días.' using errcode = '22023';
  end if;

  select coalesce(array_agg(x.base order by nullif(regexp_replace(x.base, '\D', '', 'g'), '')::int), '{}')
    into v_bases
    from (select distinct public.afiliados_base_canonica(pt.base) as base
            from public.programacion_turnos pt
           where pt.fecha between v_desde - 30 and v_hasta) x
   where x.base ~ '^BASE [0-9]+$';

  if v_hasta >= v_desde then
    for f in select g::date from generate_series(v_desde, v_hasta, interval '1 day') g loop
      foreach b in array v_bases loop
        v_d := public.afiliados_novedades_base_de(f, b);
        v_items := v_items || coalesce((
          select jsonb_agg(r || jsonb_build_object(
                   'fecha', f, 'base', b,
                   'entrada', (select (e - 'foto') || jsonb_build_object('salida',
                                        case when jsonb_typeof(e -> 'salida') = 'object' then (e -> 'salida') - 'foto' end)
                                 from jsonb_array_elements(v_d -> 'entradas') e
                                where e ->> 'id' = r ->> 'ref' limit 1),
                   'programado', case when r ->> 'tipo' = 'no_entro' then
                                   (select p from jsonb_array_elements(v_d -> 'programados') p
                                     where p ->> 'dni' = r ->> 'dni'
                                       and coalesce(p ->> 'turno', '') = split_part(r ->> 'clave', '|', 3) limit 1) end)
                 order by r ->> 'tipo', r ->> 'clave')
            from jsonb_array_elements(v_d -> 'por_revisar') r
           where coalesce((r ->> 'rige')::boolean, false)), '[]'::jsonb);
      end loop;
    end loop;
  end if;

  return jsonb_build_object(
    'ok', true,
    'quien', v_quien,
    'puede_dar_ok', v_quien = 'contabilidad',
    'desde', v_desde,
    'hasta', v_hasta,
    'rige_desde', public.afiliados_novedades_rige_desde(),
    'ahora', to_char(now() at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI:SS'),
    'bases', to_jsonb(v_bases),
    'items', v_items);
end;
$function$;

-- ---------------------------------------------------------------------------------------------------------------
-- 9. Contabilidad da el OK a una o varias novedades: [{fecha, base, tipo, clave}, ...] + nota opcional.
-- Solo a las que de verdad están por corregir (se recalculan aquí, no se cree lo que mande la página).
create or replace function public.contabilidad_dar_ok(p_items jsonb, p_nota text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_quien  text := public.contabilidad_quien();
  v_email  text := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  v_nota   text := nullif(btrim(regexp_replace(coalesce(p_nota, ''), '\s+', ' ', 'g')), '');
  v_hoy    date := (now() at time zone 'America/Bogota')::date;
  v_cache  jsonb := '{}'::jsonb;
  v_guard  int := 0;
  v_malas  jsonb := '[]'::jsonb;
  v_it     jsonb;
  v_fecha  date;
  v_base   text;
  v_llave  text;
  v_d      jsonb;
  v_x      jsonb;
begin
  if v_quien <> 'contabilidad' then
    raise exception 'Solo las cuentas de contabilidad dan el OK.' using errcode = '42501';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'No hay novedades para dar OK.' using errcode = '22023';
  end if;
  if jsonb_array_length(p_items) > 500 then
    raise exception 'Máximo 500 novedades a la vez.' using errcode = '22023';
  end if;
  if char_length(coalesce(v_nota, '')) > 500 then
    raise exception 'La nota es muy larga (máximo 500 letras).' using errcode = '22023';
  end if;

  for v_it in select x from jsonb_array_elements(p_items) x loop
    begin
      v_fecha := (v_it ->> 'fecha')::date;
    exception when others then
      v_fecha := null;
    end;
    v_base := public.afiliados_base_canonica(v_it ->> 'base');
    if v_fecha is null or v_fecha < greatest(public.afiliados_novedades_rige_desde(), v_hoy - 62) or v_fecha > v_hoy
       or v_base !~ '^BASE [0-9]+$' then
      v_malas := v_malas || jsonb_build_array(v_it || jsonb_build_object('por', 'fecha o base no válida'));
      continue;
    end if;
    v_llave := v_fecha::text || '|' || v_base;
    v_d := v_cache -> v_llave;
    if v_d is null then
      v_d := public.afiliados_novedades_base_de(v_fecha, v_base) -> 'por_revisar';
      v_cache := v_cache || jsonb_build_object(v_llave, v_d);
    end if;
    select y into v_x from jsonb_array_elements(v_d) y
     where y ->> 'tipo' = v_it ->> 'tipo' and y ->> 'clave' = v_it ->> 'clave' limit 1;
    if v_x is null or coalesce(v_x ->> 'estado', '') not in ('no_autoriza', 'sin_autorizar') then
      v_malas := v_malas || jsonb_build_array(v_it || jsonb_build_object('por',
        case when v_x is null then 'ya no está en las novedades'
             when v_x ->> 'estado' = 'en_plazo' then 'la base todavía está en su plazo'
             when v_x ->> 'estado' = 'autoriza' then 'la base la autorizó'
             else 'no está por corregir' end));
      continue;
    end if;
    insert into public.contabilidad_novedades_ok (base, fecha, tipo, clave, dni, nombre, estado_base, nota, ok_por, ok_uid)
    values (v_base, v_fecha, v_x ->> 'tipo', v_x ->> 'clave', v_x ->> 'dni', v_x ->> 'nombre', v_x ->> 'estado',
            v_nota, v_email, auth.uid())
    on conflict (tipo, clave) do update
      set nota = excluded.nota, estado_base = excluded.estado_base, ok_por = excluded.ok_por,
          ok_uid = excluded.ok_uid, ok_en = now();
    v_guard := v_guard + 1;
  end loop;

  return jsonb_build_object('ok', true, 'guardadas', v_guard, 'no_guardadas', v_malas,
                            'en', to_char(now() at time zone 'America/Bogota', 'YYYY-MM-DD"T"HH24:MI'), 'por', v_email);
end;
$function$;

-- 10. Contabilidad quita un OK (si lo dio por error).
create or replace function public.contabilidad_quitar_ok(p_tipo text, p_clave text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_quien text := public.contabilidad_quien();
  v_n     int;
begin
  if v_quien <> 'contabilidad' then
    raise exception 'Solo las cuentas de contabilidad quitan el OK.' using errcode = '42501';
  end if;
  delete from public.contabilidad_novedades_ok o where o.tipo = p_tipo and o.clave = p_clave;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'quitadas', v_n);
end;
$function$;

-- ---------------------------------------------------------------------------------------------------------------
-- Permisos: la página solo llama a las de la base y a las 3 de contabilidad; las internas no las llama nadie.
revoke all on function public.afiliados_novedades_rige_desde() from public, anon;
revoke all on function public.afiliados_novedades_base_de(date, text) from public, anon, authenticated;
revoke all on function public.afiliados_novedades_base(date, text) from public, anon;
revoke all on function public.afiliados_revisar_novedad(date, text, text, text, text) from public, anon;
revoke all on function public.contabilidad_quien() from public, anon, authenticated;
revoke all on function public.contabilidad_novedades(date, date) from public, anon;
revoke all on function public.contabilidad_dar_ok(jsonb, text) from public, anon;
revoke all on function public.contabilidad_quitar_ok(text, text) from public, anon;
grant execute on function public.afiliados_novedades_base(date, text) to authenticated;
grant execute on function public.afiliados_revisar_novedad(date, text, text, text, text) to authenticated;
grant execute on function public.contabilidad_novedades(date, date) to authenticated;
grant execute on function public.contabilidad_dar_ok(jsonb, text) to authenticated;
grant execute on function public.contabilidad_quitar_ok(text, text) to authenticated;

commit;
