-- Quita Mi base > Estadísticas (20261210180000_estadisticas_mi_base.sql). Solo borra las 2 funciones:
-- no toca ninguna tabla ni ningún dato. La pestaña Estadísticas de CombuAsigna dice "no está disponible".
drop function if exists public.afiliados_estadisticas_base(date, date, text);
drop function if exists public.afiliados_estadisticas_calcular(text, date, date);

notify pgrst, 'reload schema';
