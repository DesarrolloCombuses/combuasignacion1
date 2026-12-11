-- 11-dic-2026: Mi base > Aprobar horas: la salida tiene PISO.
-- Hasta ahora la base podía bajar la salida todo lo que quisiera (solo no después de la hora en que marcó y
-- siempre después de la entrada). Desde ahora no puede quedar ANTES de cuando el conductor de verdad terminó:
--   * entregó el carro en el relevo (GPS de la vista Relevos)              -> no antes de esa hora;
--   * último turno del bus                                                 -> no antes de que el bus llegó del último viaje;
--   * sin ese GPS                                                          -> no antes del fin de su turno programado;
--   * sin turno en la programación con su cédula                           -> sin piso (como antes; la nota es obligatoria).
-- Si eso fue DESPUÉS de la hora en que marcó (marcó antes de entregar), la salida no se puede bajar.
-- Lo demás de afiliados_aprobar_jornada queda IGUAL (copiado de 20261210150000_aprobar_horas_mi_base.sql).
-- Se quita con quitar_piso_salida_aprobar_horas.sql (vuelve a la versión sin piso).

-- El piso de una salida por aprobar: { ts, tipo } con la hora a la que de verdad terminó de trabajar, o null si no
-- hay con qué saberlo. Sale de afiliados_horas_carro (lo mismo que la base ve en "El carro"):
--   relevo  -> entregó el carro en el relevo y el GPS muestra a qué hora;
--   fin     -> último turno del bus (o disponible, con el bus con que marcó): el bus llegó del último viaje
--              (si llegó en menos de 3 h; si no, la llegada no es creíble);
--   turno   -> sin ese GPS: el fin de su turno en la programación.
-- Solo la llama afiliados_aprobar_jornada.
create or replace function public.afiliados_horas_piso_salida(p_entrada uuid, p_salida uuid, p_base text)
 returns jsonb
 language plpgsql
 stable
 set search_path to 'public'
as $function$
declare
  v_c  jsonb;
  v_en jsonb;
  v_v  jsonb;
  v_ts timestamp;
  v_tipo text;
begin
  if p_salida is null then
    return null;
  end if;
  v_c := public.afiliados_horas_carro(jsonb_build_array(jsonb_build_object('e', p_entrada, 's', p_salida)), p_base)
           -> 'carros' -> coalesce(p_entrada, p_salida)::text;
  if v_c is null or v_c -> 'turno' is null then
    return null;
  end if;
  v_en := coalesce(v_c -> 'entrega', '{}'::jsonb);
  v_v := coalesce(v_c -> 'viajes', '{}'::jsonb);
  if v_en ->> 'tipo' = 'relevo' and v_en ->> 'estado' = 'entregado' and nullif(v_en ->> 'entrega', '') is not null then
    v_ts := (v_en ->> 'entrega')::timestamp;
    v_tipo := 'relevo';
  elsif coalesce(v_en ->> 'tipo', 'fin') = 'fin'
        and nullif(v_v ->> 'ultimo', '') is not null and nullif(v_v ->> 'ultimo_llega', '') is not null
        and (v_v ->> 'ultimo_llega')::timestamp - (v_v ->> 'ultimo')::timestamp <= interval '180 minutes' then
    v_ts := (v_v ->> 'ultimo_llega')::timestamp;
    v_tipo := 'fin';
  elsif nullif(v_c -> 'turno' ->> 'hasta', '') is not null then
    v_ts := (v_c -> 'turno' ->> 'hasta')::timestamp;
    v_tipo := 'turno';
  end if;
  if v_ts is null then
    return null;
  end if;
  return jsonb_build_object('ts', to_char(v_ts, 'YYYY-MM-DD"T"HH24:MI'), 'tipo', v_tipo);
end;
$function$;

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
  v_piso      jsonb;
  v_piso_ts   timestamp;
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
      -- 11-dic: el PISO. No se puede bajar más allá de cuando de verdad terminó de trabajar: cuando entregó el
      -- carro en el relevo (GPS); si es el último turno del bus, cuando el bus llegó del último viaje; sin ese GPS,
      -- el fin de su turno. Si eso fue después de la hora en que marcó, no se puede bajar. Sin turno en la
      -- programación no hay piso (la nota sigue siendo obligatoria).
      if v_s_nuevo < v_s_tope then
        begin
          v_piso := public.afiliados_horas_piso_salida(coalesce(e.id, v_ent_par), s.id, v_base);
        exception when others then
          raise exception 'No se pudo revisar a qué hora entregó el carro. Intente otra vez en un momento o apruébela como marcó.'
            using errcode = '55000';
        end;
        v_piso_ts := (v_piso ->> 'ts')::timestamp;
        if v_piso_ts is not null and v_piso_ts >= date_trunc('minute', v_s_tope) then
          raise exception 'Esta salida no se puede bajar: marcó a las % del % y %. Apruébela como marcó.',
            to_char(v_s_tope, 'HH24:MI'), to_char(v_s_tope, 'DD/MM'),
            case v_piso ->> 'tipo'
              when 'relevo' then 'entregó el carro en el relevo a las ' || to_char(v_piso_ts, 'HH24:MI') || ' (GPS)'
              when 'fin' then 'el bus llegó del último viaje a las ' || to_char(v_piso_ts, 'HH24:MI')
              else 'su turno terminaba a las ' || to_char(v_piso_ts, 'HH24:MI') || ' (el GPS no muestra a qué hora entregó el carro)'
            end
            using errcode = '22023';
        end if;
        if v_piso_ts is not null and v_s_nuevo < v_piso_ts then
          raise exception 'La salida no puede quedar antes de las % del %: %.',
            to_char(v_piso_ts, 'HH24:MI'), to_char(v_piso_ts, 'DD/MM'),
            case v_piso ->> 'tipo'
              when 'relevo' then 'a esa hora entregó el carro en el relevo (GPS)'
              when 'fin' then 'a esa hora el bus llegó del último viaje'
              else 'a esa hora terminaba su turno (el GPS no muestra a qué hora entregó el carro)'
            end
            using errcode = '22023';
        end if;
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

revoke all on function public.afiliados_horas_piso_salida(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.afiliados_aprobar_jornada(text, uuid, date, time, uuid, date, time, text) from public, anon;
grant execute on function public.afiliados_aprobar_jornada(text, uuid, date, time, uuid, date, time, text) to authenticated;

notify pgrst, 'reload schema';
