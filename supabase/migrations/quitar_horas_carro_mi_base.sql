-- Quita "El carro" de Mi base > Aprobar horas (20261210210000_horas_carro_mi_base.sql). No toca ninguna marca.
drop function if exists public.afiliados_horas_carro(jsonb, text);
drop function if exists public.afiliados_horas_hora_cerca(timestamp, text);
notify pgrst, 'reload schema';
