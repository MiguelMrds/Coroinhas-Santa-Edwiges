-- =====================================================================
-- Nome de exibição das contas da equipe (dezembro/2026).
-- Rodar depois do primeiro-acesso.sql.
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- Como funciona:
--   * Cada conta ganha um "nome" (ex.: "Miguel Moreira"), que o site mostra
--     no lugar do usuário de login (ex.: "miguelmoreira").
--   * A pessoa escolhe o nome ao criar a primeira senha, ou depois, tocando
--     no "Olá" do painel da Equipe.
--   * O dev pode alterar o nome de qualquer conta na aba Dev (a regra
--     "dev altera perfis" do contas.sql já permite).
-- =====================================================================

begin;

alter table public.perfis add column if not exists nome text;

-- A pessoa muda o próprio nome (só mexe na própria conta; vazio = sem nome)
create or replace function public.definir_meu_nome(p_nome text) returns void
language sql security definer set search_path = public as $$
  update perfis set nome = nullif(left(btrim(coalesce(p_nome, '')), 40), '')
   where user_id = auth.uid();
$$;

revoke execute on function public.definir_meu_nome(text) from public, anon;
grant execute on function public.definir_meu_nome(text) to authenticated;

commit;

-- Para conferir:  select usuario, nome, papel from public.perfis order by usuario;
