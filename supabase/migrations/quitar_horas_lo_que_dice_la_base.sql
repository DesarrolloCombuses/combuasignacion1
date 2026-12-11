-- Quita "Lo que dice la base" de Mi base > Aprobar horas (20261211090000_horas_lo_que_dice_la_base.sql). No toca ninguna marca.
drop function if exists public.afiliados_horas_lo_de_la_base(jsonb, text);
notify pgrst, 'reload schema';
