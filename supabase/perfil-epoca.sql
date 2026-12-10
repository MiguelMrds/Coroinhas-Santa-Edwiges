-- =====================================================================
-- Perfil personalizado: moldura da foto, frase, cor, fundo e medalhas em destaque (dezembro/2026).
-- Rodar depois do contas-coroinhas.sql.
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- O que faz:
--   * O coroinha logado escolhe uma moldura para a foto (o site libera
--     conforme as medalhas) e escreve uma frase ou santo de devoção.
--   * Aparecem para todos: na lista, na escala, na ficha...
--   * A equipe pode apagar a frase de qualquer um (na ficha do coroinha).
--   * Cor e fundo da capa do perfil (aba Eu e ficha) e até 3 medalhas em destaque.
-- As medalhas de época (Natal, Páscoa...) são calculadas no site: não precisam de SQL.
-- =====================================================================

begin;

alter table public.coroinhas add column if not exists moldura text;
alter table public.coroinhas add column if not exists frase text;
alter table public.coroinhas drop constraint if exists coroinhas_moldura_check;
alter table public.coroinhas add constraint coroinhas_moldura_check
  check (moldura is null or moldura in ('ambar', 'luz', 'sol', 'aurora', 'advento', 'natal', 'pascoa', 'padroeira'));
alter table public.coroinhas drop constraint if exists coroinhas_frase_check;
alter table public.coroinhas add constraint coroinhas_frase_check check (frase is null or length(frase) <= 80);

create or replace function public.salvar_minha_moldura(p_moldura text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set moldura = case when p_moldura in ('ambar', 'luz', 'sol', 'aurora', 'advento', 'natal', 'pascoa', 'padroeira')
                        then p_moldura else null end
   where id = public.meu_coroinha_id();
$$;

create or replace function public.salvar_minha_frase(p_frase text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set frase = nullif(left(regexp_replace(btrim(coalesce(p_frase, '')), '\s+', ' ', 'g'), 80), '')
   where id = public.meu_coroinha_id();
$$;

revoke execute on function public.salvar_minha_moldura(text) from public, anon;
revoke execute on function public.salvar_minha_frase(text) from public, anon;
grant execute on function public.salvar_minha_moldura(text) to authenticated;
grant execute on function public.salvar_minha_frase(text) to authenticated;

-- Cor e fundo da capa do perfil, e até 3 medalhas em destaque ("vitrine")
alter table public.coroinhas add column if not exists cor text;
alter table public.coroinhas add column if not exists fundo text;
alter table public.coroinhas add column if not exists destaques text;
alter table public.coroinhas drop constraint if exists coroinhas_cor_check;
alter table public.coroinhas add constraint coroinhas_cor_check
  check (cor is null or cor in ('azul', 'verde', 'vinho', 'roxo', 'rosa', 'turquesa', 'laranja', 'grafite', 'ouro', 'arco'));
alter table public.coroinhas drop constraint if exists coroinhas_fundo_check;
alter table public.coroinhas add constraint coroinhas_fundo_check
  check (fundo is null or fundo in ('raios', 'cruzes', 'ondas', 'liturgico', 'vitral', 'ceu', 'natal', 'pascoa'));
alter table public.coroinhas drop constraint if exists coroinhas_destaques_check;
alter table public.coroinhas add constraint coroinhas_destaques_check
  check (destaques is null or destaques ~ '^[a-z:]{1,20}(,[a-z:]{1,20}){0,2}$');

create or replace function public.salvar_minha_cor(p_cor text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set cor = case when p_cor in ('azul', 'verde', 'vinho', 'roxo', 'rosa', 'turquesa', 'laranja', 'grafite', 'ouro', 'arco')
                    then p_cor else null end
   where id = public.meu_coroinha_id();
$$;

create or replace function public.salvar_meu_fundo(p_fundo text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set fundo = case when p_fundo in ('raios', 'cruzes', 'ondas', 'liturgico', 'vitral', 'ceu', 'natal', 'pascoa')
                      then p_fundo else null end
   where id = public.meu_coroinha_id();
$$;

create or replace function public.salvar_meus_destaques(p_destaques text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set destaques = case when p_destaques ~ '^[a-z:]{1,20}(,[a-z:]{1,20}){0,2}$' then p_destaques else null end
   where id = public.meu_coroinha_id();
$$;

revoke execute on function public.salvar_minha_cor(text) from public, anon;
revoke execute on function public.salvar_meu_fundo(text) from public, anon;
revoke execute on function public.salvar_meus_destaques(text) from public, anon;
grant execute on function public.salvar_minha_cor(text) to authenticated;
grant execute on function public.salvar_meu_fundo(text) to authenticated;
grant execute on function public.salvar_meus_destaques(text) to authenticated;

commit;
