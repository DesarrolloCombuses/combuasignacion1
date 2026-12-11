-- Quita Mi base > Aprobar horas (20261210150000_aprobar_horas_mi_base.sql).
-- Despues se puede correr quitar_aprobacion_horas_base.sql del biometrico.
-- Lo que la base ya aprobo queda guardado en asistencias y en asistencias_aprobaciones.

drop function if exists public.afiliados_aprobar_jornada(text, uuid, date, time, uuid, date, time, text);
drop function if exists public.afiliados_horas_base(date, text);
drop function if exists public.afiliados_horas_marca(uuid);
drop function if exists public.afiliados_horas_entrada_de(uuid);
drop function if exists public.afiliados_horas_salida_de(uuid);
drop function if exists public.afiliados_horas_limite_entrada(uuid);
drop function if exists public.afiliados_horas_minutos_antes();

notify pgrst, 'reload schema';
