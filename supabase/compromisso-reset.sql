-- Compromisso recomeça: só conta missas a partir do dia em que a equipe
-- começou a marcar faltas (a primeira falta registrada no sistema).
create or replace function public.numeros_conquistas(p_coroinha_id uuid) returns json
language sql stable security definer set search_path = public as $$
  with inicio as (select coalesce(min(f.data_missa)::text, (now() at time zone 'America/Sao_Paulo')::date::text) as d from faltas f),
       ultima_falta as (select max(f.data_missa)::text as d from faltas f where f.coroinha_id = p_coroinha_id)
  select json_build_object(
    'sem_faltas', (select count(distinct h.data_missa::text || h.horario) from historico_funcoes h, inicio i, ultima_falta u
                    where h.coroinha_id = p_coroinha_id
                      and h.data_missa::text >= i.d
                      and (u.d is null or h.data_missa::text > u.d)));
$$;
grant execute on function public.numeros_conquistas(uuid) to anon, authenticated;

-- zera o nível guardado do Compromisso para ninguém receber aviso de "subiu" errado
delete from public.medalhas_niveis where medalha = 'escudo';
