-- 10-dic-2026: Mi base > Aprobar horas. La Base 3 aprueba (o corrige y aprueba) las
-- entradas y salidas de sus conductores; al aprobar, CombuAsigna las manda a Buk.
--
-- NECESITA ANTES la migracion del biometrico 20261210150000_aprobacion_horas_base.sql
-- (tabla aprobacion_bases y las columnas aprobacion_base, base_aprueba... de asistencias).
--
-- Reglas (decididas por el usuario el 10-dic):
--   * Solo la cuenta de la base (baseN@combuses.com.co) aprueba, y solo las de su base.
--     El administrador puede ver, no aprobar.
--   * Sin aprobar, la marca se queda esperando (no hay plazo que la mande sola a Buk).
--   * Regla de los 15 min: la ENTRADA corregida no puede quedar antes de 15 min de su hora
--     programada, salvo que el conductor de verdad haya llegado antes: entonces no puede
--     quedar antes de su marca real. Sin turno programado, no puede quedar antes de la
--     marca real. Ejemplo, turno 05:00: marco 04:50 -> se puede corregir hasta 04:45;
--     marco 04:20 (con motivo) -> se puede aprobar 04:20 o correrla mas tarde, nunca antes.
--   * La SALIDA corregida no puede quedar despues de la hora a la que el conductor de
--     verdad marco la salida (marco 13:05 -> se puede bajar a 13:00, nunca subir a 13:20).
--   * La salida corregida tiene que quedar despues de la entrada y sin pasar 16 h (Buk
--     rechaza mas). Ninguna hora corregida puede quedar en el futuro.
--   * Toda correccion lleva una nota. La hora que marco el conductor queda guardada
--     (fecha_marcada/hora_marcada) y el historial en asistencias_aprobaciones.
--   * Una salida no se aprueba antes que su entrada (Buk necesita primero la entrada).
--   * Aprobada es definitiva: ya va para Buk, y en Buk no se puede borrar.
--
-- Se puede correr dos veces. Se quita con quitar_aprobar_horas_mi_base.sql.

-- Minutos antes de la hora programada que se aceptan sin motivo (la misma regla del biometrico).
create or replace function public.afiliados_horas_minutos_antes()
 returns integer
 language sql
 immutable
as $function$ select 15 $function$;

-- La hora mas temprana a la que la base puede dejar una entrada.
create or replace function public.afiliados_horas_limite_entrada(p_id uuid)
 returns timestamp
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select case
           when a.fecha_programada is null or a.hora_programada is null
             then coalesce(a.fecha_marcada + a.hora_marcada, a.fecha + a.hora)
           else least(coalesce(a.fecha_marcada + a.hora_marcada, a.fecha + a.hora),
                      a.fecha_programada + a.hora_programada
                        - make_interval(mins => public.afiliados_horas_minutos_antes()))
         end
    from public.asistencias a
   where a.id = p_id
$function$;

-- La salida que cierra una entrada: la marca siguiente de la persona, si es salida.
create or replace function public.afiliados_horas_salida_de(p_entrada uuid)
 returns uuid
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select case when n.sentido = 'salida' then n.id end
    from public.asistencias e
    cross join lateral (
      select a.id, a.sentido
        from public.asistencias a
       where a.colaborador_id = e.colaborador_id
         and a.id <> e.id
         and (a.fecha + a.hora, a.created_at) > (e.fecha + e.hora, e.created_at)
       order by a.fecha + a.hora, a.created_at
       limit 1
    ) n
   where e.id = p_entrada
$function$;

-- La entrada que abre una salida: la marca anterior de la persona, si es entrada.
create or replace function public.afiliados_horas_entrada_de(p_salida uuid)
 returns uuid
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select case when p.sentido = 'entrada' then p.id end
    from public.asistencias s
    cross join lateral (
      select a.id, a.sentido
        from public.asistencias a
       where a.colaborador_id = s.colaborador_id
         and a.id <> s.id
         and (a.fecha + a.hora, a.created_at) < (s.fecha + s.hora, s.created_at)
       order by a.fecha + a.hora desc, a.created_at desc
       limit 1
    ) p
   where s.id = p_salida
$function$;

-- Una marca como la ve la base.
create or replace function public.afiliados_horas_marca(p_id uuid)
 returns jsonb
 language sql
 stable
 security definer
 set search_path to 'public'
as $function$
  select jsonb_build_object(
           'id', a.id,
           'sentido', a.sentido,
           'fecha', a.fecha,
           'hora', to_char(a.hora, 'HH24:MI:SS'),
           'jornada', coalesce(a.jornada, a.fecha),
           'fecha_marcada', a.fecha_marcada,
           'hora_marcada', to_char(a.hora_marcada, 'HH24:MI:SS'),
           'estado', coalesce(a.aprobacion_base, 'directa'),
           'enviado_buk', coalesce(a.enviado_buk, false),
           'buk_status', a.buk_status,
           'buk_error', a.buk_error,
           'aprobada_por', a.aprobada_por,
           'aprobada_at', a.aprobada_at,
           'nota', a.aprobacion_nota,
           'origen', a.origen,
           'observacion', left(a.observacion, 600),
           'foto', a.foto_path,
           'bus', a.vehiculo_reporte,
           'puntualidad', a.puntualidad,
           'minutos', a.minutos_diferencia,
           'programada', case when a.hora_programada is null then null else jsonb_build_object(
                           'fecha', a.fecha_programada,
                           'hora', to_char(a.hora_programada, 'HH24:MI'),
                           'turno', a.turno_programado,
                           'bus', a.vehiculo_programado) end,
           'limite', case when a.sentido = 'entrada' and a.aprobacion_base = 'pendiente'
                          then to_char(public.afiliados_horas_limite_entrada(a.id), 'YYYY-MM-DD"T"HH24:MI:SS') end,
           -- salida por aprobar: lo mas tarde que puede quedar (la hora a la que de verdad marco)
           'tope', case when a.sentido = 'salida' and a.aprobacion_base = 'pendiente'
                        then to_char(coalesce(a.fecha_marcada + a.hora_marcada, a.fecha + a.hora), 'YYYY-MM-DD"T"HH24:MI:SS') end)
    from public.asistencias a
   where a.id = p_id
$function$;

-- Lo que ve la base: todas las jornadas que esperan su aprobacion (de cualquier dia), las
-- aprobadas que Buk todavia no recibio (ultimos 2 meses, para reenviarlas) y todas las de
-- sus conductores que entraron el dia escogido.
create or replace function public.afiliados_horas_base(p_fecha date default null, p_base text default null)
 returns jsonb
 language plpgsql
 stable
 security definer
 set search_path to 'public'
as $function$
declare
  v_base   text := public.afiliados_base_de_la_cuenta(p_base);
  v_email  text := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  v_hoy    date := (now() at time zone 'America/Bogota')::date;
  v_fecha  date := coalesce(p_fecha, (now() at time zone 'America/Bogota')::date);
  v_activa boolean;
  v_lista  jsonb;
begin
  if v_fecha < v_hoy - 62 or v_fecha > v_hoy then
    raise exception 'Escoja un día entre hace dos meses y hoy.' using errcode = '22023';
  end if;

  select exists (select 1 from public.aprobacion_bases b where b.base_nombre = v_base and b.activa)
    into v_activa;

  with marcas as (
    select a.id, a.sentido, a.colaborador_id, a.fecha, a.aprobacion_base,
           (a.aprobacion_base = 'aprobada' and not coalesce(a.enviado_buk, false) and a.fecha >= v_hoy - 62) as sin_buk
      from public.asistencias a
     where a.base_aprueba = v_base
       and (a.aprobacion_base = 'pendiente'
            or (a.aprobacion_base = 'aprobada' and not coalesce(a.enviado_buk, false) and a.fecha >= v_hoy - 62)
            or a.fecha between v_fecha - 1 and v_fecha + 1)
  ),
  jornadas as (
    -- entradas pendientes, sin llegar a Buk o del dia
    select m.id as entrada, public.afiliados_horas_salida_de(m.id) as salida
      from marcas m
     where m.sentido = 'entrada'
       and (m.aprobacion_base = 'pendiente' or m.sin_buk or m.fecha = v_fecha)
    union
    -- salidas pendientes, sin llegar a Buk o del dia, con su entrada (aunque esa ya este en Buk)
    select public.afiliados_horas_entrada_de(m.id), m.id
      from marcas m
     where m.sentido = 'salida'
       and (m.aprobacion_base = 'pendiente' or m.sin_buk or m.fecha = v_fecha)
  ),
  armadas as (
    select j.entrada, j.salida,
           public.afiliados_horas_marca(j.entrada) as e,
           public.afiliados_horas_marca(j.salida) as s
      from (select distinct on (coalesce(entrada, salida)) entrada, salida
              from jornadas
             order by coalesce(entrada, salida), salida nulls last) j
  )
  select coalesce(jsonb_agg(x.j order by x.pendiente desc, x.fecha, x.hora, x.nombre), '[]'::jsonb)
    into v_lista
    from (
      select jsonb_build_object(
               'clave', coalesce(ar.entrada, ar.salida),
               'nombre', c.nombre,
               'dni', c.dni,
               'entrada', ar.e,
               'salida', ar.s,
               'pendiente', coalesce(ar.e ->> 'estado' = 'pendiente', false)
                            or coalesce(ar.s ->> 'estado' = 'pendiente', false),
               'del_dia', coalesce((ar.e ->> 'fecha')::date, (ar.s ->> 'fecha')::date) = v_fecha,
               'sin_buk', coalesce(ar.e ->> 'estado' = 'aprobada' and not (ar.e ->> 'enviado_buk')::boolean, false)
                          or coalesce(ar.s ->> 'estado' = 'aprobada' and not (ar.s ->> 'enviado_buk')::boolean, false),
               'horas', case when ar.e is not null and ar.s is not null then round(
                          extract(epoch from (((ar.s ->> 'fecha')::date + (ar.s ->> 'hora')::time)
                                             - ((ar.e ->> 'fecha')::date + (ar.e ->> 'hora')::time))) / 3600.0, 2) end
             ) as j,
             coalesce(ar.e ->> 'estado' = 'pendiente', false) or coalesce(ar.s ->> 'estado' = 'pendiente', false) as pendiente,
             coalesce(ar.e ->> 'fecha', ar.s ->> 'fecha') as fecha,
             coalesce(ar.e ->> 'hora', ar.s ->> 'hora') as hora,
             c.nombre
        from armadas ar
        join public.asistencias a0 on a0.id = coalesce(ar.entrada, ar.salida)
        join public.colaboradores c on c.id = a0.colaborador_id
    ) x;

  return jsonb_build_object(
    'ok', true,
    'base', v_base,
    'fecha', v_fecha,
    'hoy', v_hoy,
    'activa', v_activa,
    'puede_aprobar', v_email ~ '^base\s*[0-9]+@combuses\.com\.co$',
    'minutos_antes', public.afiliados_horas_minutos_antes(),
    'jornadas', v_lista,
    'pendientes', (select count(*) from jsonb_array_elements(v_lista) x where (x ->> 'pendiente')::boolean));
end;
$function$;

-- Aprobar (y si hace falta corregir) una jornada: su entrada, su salida o las dos.
-- p_*_fecha y p_*_hora en null = se aprueba como la marco el conductor.
-- Devuelve las marcas que hay que mandar a Buk, en orden (primero la entrada).
create or replace function public.afiliados_aprobar_jornada(
  p_base          text,
  p_entrada       uuid,
  p_entrada_fecha date,
  p_entrada_hora  time,
  p_salida        uuid,
  p_salida_fecha  date,
  p_salida_hora   time,
  p_nota          text)
 returns jsonb
 language plpgsql
 volatile
 security definer
 set search_path to 'public'
as $function$
declare
  v_email     text := lower(trim(coalesce(auth.jwt() ->> 'email', '')));
  v_base      text;
  v_ahora     timestamp := (now() at time zone 'America/Bogota')::timestamp;
  v_nota      text := nullif(trim(coalesce(p_nota, '')), '');
  e           public.asistencias%rowtype;
  s           public.asistencias%rowtype;
  v_previa    public.asistencias%rowtype;
  v_e_ts      timestamp;
  v_e_nuevo   timestamp;
  v_e_lim     timestamp;
  v_e_cambia  boolean := false;
  v_s_ts      timestamp;
  v_s_nuevo   timestamp;
  v_s_cambia  boolean := false;
  v_s_tope    timestamp;
  v_ent_final timestamp;
  v_jornada   date;
  v_sal_par   uuid;
  v_ent_par   uuid;
  v_dni       text;
  v_obra      text;
  v_marcas    jsonb := '[]'::jsonb;
begin
  if auth.uid() is null then
    raise exception 'Inicie sesión.' using errcode = '42501';
  end if;
  if v_email !~ '^base\s*[0-9]+@combuses\.com\.co$' then
    raise exception 'Solo la cuenta de la base aprueba las horas.' using errcode = '42501';
  end if;
  v_base := public.afiliados_base_de_la_cuenta(p_base);   -- la base de la cuenta, pida la que pida
  if p_entrada is null and p_salida is null then
    raise exception 'No hay marcas para aprobar.' using errcode = '22023';
  end if;

  -- La entrada --------------------------------------------------------------------------
  if p_entrada is not null then
    select * into e from public.asistencias where id = p_entrada for update;
    if e.id is null or e.sentido <> 'entrada' then
      raise exception 'Esa entrada no existe.' using errcode = '22023';
    end if;
    if e.base_aprueba is distinct from v_base then
      raise exception 'Esa marca no es de su base.' using errcode = '42501';
    end if;
    if e.aprobacion_base is distinct from 'pendiente' then
      raise exception 'Esa entrada ya fue aprobada.' using errcode = '22023';
    end if;
    v_e_ts := e.fecha + e.hora;
    v_e_nuevo := coalesce(p_entrada_fecha, e.fecha) + coalesce(p_entrada_hora, e.hora);
    v_e_cambia := v_e_nuevo <> v_e_ts;
    v_e_lim := public.afiliados_horas_limite_entrada(e.id);
    if v_e_cambia then
      if v_e_nuevo < v_e_lim then
        raise exception 'La entrada no puede quedar antes de las % del %: %.',
          to_char(v_e_lim, 'HH24:MI'), to_char(v_e_lim, 'DD/MM'),
          case when e.hora_programada is null
               then 'no tiene turno programado, así que no puede quedar antes de lo que marcó'
               when v_e_lim < e.fecha_programada + e.hora_programada
                              - make_interval(mins => public.afiliados_horas_minutos_antes())
               then 'es la hora a la que de verdad marcó'
               else 'son ' || public.afiliados_horas_minutos_antes() || ' min antes de su turno de las '
                    || to_char(e.hora_programada, 'HH24:MI')
          end
          using errcode = '22023';
      end if;
      if v_e_nuevo > v_ahora then
        raise exception 'La entrada no puede quedar en una hora que todavía no ha pasado.' using errcode = '22023';
      end if;
      if abs(extract(epoch from v_e_nuevo - v_e_ts)) > 16 * 3600 then
        raise exception 'Esa corrección mueve la entrada más de 16 horas. Revise la fecha.' using errcode = '22023';
      end if;
    end if;
    v_sal_par := public.afiliados_horas_salida_de(e.id);
  end if;

  -- La salida ---------------------------------------------------------------------------
  if p_salida is not null then
    select * into s from public.asistencias where id = p_salida for update;
    if s.id is null or s.sentido <> 'salida' then
      raise exception 'Esa salida no existe.' using errcode = '22023';
    end if;
    if s.base_aprueba is distinct from v_base then
      raise exception 'Esa marca no es de su base.' using errcode = '42501';
    end if;
    if s.aprobacion_base is distinct from 'pendiente' then
      raise exception 'Esa salida ya fue aprobada.' using errcode = '22023';
    end if;
    v_ent_par := public.afiliados_horas_entrada_de(s.id);
    if e.id is not null then
      if v_sal_par is distinct from s.id then
        raise exception 'Esa salida no es la de esta entrada.' using errcode = '22023';
      end if;
      v_ent_final := v_e_nuevo;
      v_jornada := v_e_nuevo::date;
    elsif v_ent_par is not null then
      select * into v_previa from public.asistencias where id = v_ent_par;
      if v_previa.aprobacion_base = 'pendiente' then
        raise exception 'Primero apruebe la entrada de esta jornada: Buk necesita la entrada antes que la salida.'
          using errcode = '22023';
      end if;
      v_ent_final := v_previa.fecha + v_previa.hora;
      v_jornada := coalesce(v_previa.jornada, v_previa.fecha);
    end if;
    v_s_ts := s.fecha + s.hora;
    v_s_nuevo := coalesce(p_salida_fecha, s.fecha) + coalesce(p_salida_hora, s.hora);
    v_s_cambia := v_s_nuevo <> v_s_ts;
    v_s_tope := coalesce(s.fecha_marcada + s.hora_marcada, v_s_ts);
    if v_ent_final is not null and v_s_nuevo <= v_ent_final then
      raise exception 'La salida tiene que quedar después de la entrada (% del %).',
        to_char(v_ent_final, 'HH24:MI'), to_char(v_ent_final, 'DD/MM') using errcode = '22023';
    end if;
    if v_s_cambia then
      if v_s_nuevo > v_s_tope then
        raise exception 'La salida no puede quedar después de las % del %: es la hora a la que de verdad marcó la salida.',
          to_char(v_s_tope, 'HH24:MI'), to_char(v_s_tope, 'DD/MM') using errcode = '22023';
      end if;
      if v_s_nuevo > v_ahora then
        raise exception 'La salida no puede quedar en una hora que todavía no ha pasado.' using errcode = '22023';
      end if;
      if v_ent_final is not null and v_s_nuevo - v_ent_final > interval '16 hours' then
        raise exception 'Con esa hora la jornada pasa de 16 h y Buk no la acepta.' using errcode = '22023';
      end if;
    end if;
  elsif v_e_cambia and v_sal_par is not null then
    -- Se aprueba solo la entrada pero la jornada ya tiene salida: no puede quedar despues.
    select * into s from public.asistencias where id = v_sal_par;
    if v_e_nuevo >= s.fecha + s.hora then
      raise exception 'La entrada tiene que quedar antes de su salida (% del %).',
        to_char(s.hora, 'HH24:MI'), to_char(s.fecha, 'DD/MM') using errcode = '22023';
    end if;
    s := null;
  end if;

  if (v_e_cambia or v_s_cambia) and coalesce(length(v_nota), 0) < 5 then
    raise exception 'Escriba por qué corrige la hora (mínimo 5 letras).' using errcode = '22023';
  end if;

  -- Guardar -----------------------------------------------------------------------------
  if e.id is not null then
    update public.asistencias
       set fecha_marcada   = case when v_e_cambia then e.fecha end,
           hora_marcada    = case when v_e_cambia then e.hora end,
           fecha           = v_e_nuevo::date,
           hora            = v_e_nuevo::time,
           jornada         = case when v_e_cambia then v_e_nuevo::date else jornada end,
           aprobacion_base = 'aprobada',
           aprobada_por    = v_email,
           aprobada_at     = now(),
           aprobacion_nota = v_nota
     where id = e.id;
    insert into public.asistencias_aprobaciones
      (asistencia_id, base, accion, fecha_antes, hora_antes, fecha_despues, hora_despues, limite_entrada, nota, cuenta)
    values
      (e.id, v_base, case when v_e_cambia then 'corregida' else 'aprobada' end, e.fecha, e.hora,
       v_e_nuevo::date, v_e_nuevo::time, v_e_lim, v_nota, v_email);
    -- La salida de la jornada (aunque se apruebe despues) queda con la jornada de su entrada.
    if v_e_cambia and v_sal_par is not null then
      update public.asistencias
         set jornada = v_e_nuevo::date
       where id = v_sal_par
         and aprobacion_base = 'pendiente';
    end if;
  end if;

  if s.id is not null then
    update public.asistencias
       set fecha_marcada   = case when v_s_cambia then s.fecha end,
           hora_marcada    = case when v_s_cambia then s.hora end,
           fecha           = v_s_nuevo::date,
           hora            = v_s_nuevo::time,
           jornada         = coalesce(v_jornada, jornada),
           aprobacion_base = 'aprobada',
           aprobada_por    = v_email,
           aprobada_at     = now(),
           aprobacion_nota = v_nota
     where id = s.id;
    insert into public.asistencias_aprobaciones
      (asistencia_id, base, accion, fecha_antes, hora_antes, fecha_despues, hora_despues, nota, cuenta)
    values
      (s.id, v_base, case when v_s_cambia then 'corregida' else 'aprobada' end, s.fecha, s.hora,
       v_s_nuevo::date, v_s_nuevo::time, v_nota, v_email);
  end if;

  -- Lo que hay que mandar a Buk, en orden ------------------------------------------------
  select regexp_replace(coalesce(c.dni, ''), '[^0-9]', '', 'g')
    into v_dni
    from public.colaboradores c
   where c.id = coalesce(e.colaborador_id, s.colaborador_id);
  -- La obra de Buk con la que se aceptó su última marca (la función Edge prueba otra si falla).
  select a.buk_respuesta ->> 'obra_id_usado'
    into v_obra
    from public.asistencias a
   where a.colaborador_id = coalesce(e.colaborador_id, s.colaborador_id)
     and a.enviado_buk
     and coalesce(a.buk_respuesta ->> 'obra_id_usado', '') <> ''
   order by a.fecha desc, a.hora desc
   limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
           'asistencia_id', a.id,
           'sentido', a.sentido,
           'fecha', a.fecha,
           'hora', to_char(a.hora, 'HH24:MI:SS'),
           'jornada', coalesce(a.jornada, a.fecha),
           'dni_colaborador', v_dni,
           'obra_id', v_obra) order by case a.sentido when 'entrada' then 0 else 1 end), '[]'::jsonb)
    into v_marcas
    from public.asistencias a
   where a.id in (e.id, s.id);

  return jsonb_build_object('ok', true, 'base', v_base, 'marcas', v_marcas);
end;
$function$;

-- Permisos: las de adentro no se llaman desde afuera; las dos de la pantalla solo con sesion.
revoke all on function public.afiliados_horas_minutos_antes() from public, anon, authenticated;
revoke all on function public.afiliados_horas_limite_entrada(uuid) from public, anon, authenticated;
revoke all on function public.afiliados_horas_salida_de(uuid) from public, anon, authenticated;
revoke all on function public.afiliados_horas_entrada_de(uuid) from public, anon, authenticated;
revoke all on function public.afiliados_horas_marca(uuid) from public, anon, authenticated;
revoke all on function public.afiliados_horas_base(date, text) from public, anon;
revoke all on function public.afiliados_aprobar_jornada(text, uuid, date, time, uuid, date, time, text) from public, anon;
grant execute on function public.afiliados_horas_base(date, text) to authenticated;
grant execute on function public.afiliados_aprobar_jornada(text, uuid, date, time, uuid, date, time, text) to authenticated;

notify pgrst, 'reload schema';
