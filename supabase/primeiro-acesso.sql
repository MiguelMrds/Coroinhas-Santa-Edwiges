-- =====================================================================
-- Primeiro acesso: a pessoa entra com um código e cria a própria senha
-- (dezembro/2026). Rodar depois do contas.sql.
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- Como funciona:
--   * Na aba Dev você cadastra só o usuário. O site mostra um código de
--     6 números para mandar à pessoa.
--   * Ela entra na Equipe com o usuário e o código. Antes de qualquer
--     coisa, o site pede para ela criar a senha dela.
--   * "Novo código" na aba Dev serve para quem esqueceu a senha.
-- =====================================================================

begin;

-- true = ainda está com o código; precisa criar a senha
alter table public.perfis add column if not exists trocar_senha boolean not null default false;

-- A pessoa avisa que já criou a senha (só mexe na própria conta)
create or replace function public.senha_criada() returns void
language sql security definer set search_path = public as $$
  update perfis set trocar_senha = false where user_id = auth.uid() and trocar_senha;
$$;

revoke execute on function public.senha_criada() from public, anon;
grant execute on function public.senha_criada() to authenticated;

commit;
