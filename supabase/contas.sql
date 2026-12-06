-- =====================================================================
-- Contas da equipe, papel dev e histórico de alterações (dezembro/2026)
--
-- ANTES DE RODAR:
--   1. Se você ainda não tem uma conta só sua, crie em
--      Authentication → Users → Add user → Create new user:
--        e-mail: SEUUSUARIO@coroinhas.app   (o usuário que você vai digitar no site)
--        senha: a sua   ·   marque "Auto Confirm User"
--   2. Troque SEU_USUARIO lá embaixo (seção 6) pelo seu usuário.
--   3. SQL Editor → colar tudo → Run. Se algo der errado, nada é alterado.
--
-- O que faz:
--   1. Tabela perfis: cada conta com usuário, papel (dev/equipe) e ativo.
--   2. Conta nova ganha perfil "equipe" sozinha.
--   3. Só conta ATIVA grava no banco; só o dev mexe nos perfis.
--   4. Histórico de alterações: quem criou/mudou/apagou o quê e quando.
-- =====================================================================

begin;

-- 1) Perfis -------------------------------------------------------------
create table if not exists public.perfis (
  user_id   uuid primary key references auth.users(id) on delete cascade,
  usuario   text not null unique,
  papel     text not null default 'equipe' check (papel in ('dev', 'equipe')),
  ativo     boolean not null default true,
  criado_em timestamptz not null default now()
);

-- usuário que aparece no site: "miguel@coroinhas.app" vira "miguel"
create or replace function public.usuario_do_email(p_email text, p_id uuid) returns text
language sql immutable as $$
  select case when p_email like '%@coroinhas.app' then split_part(p_email, '@', 1)
              else coalesce(p_email, p_id::text) end;
$$;

-- contas que já existem viram "equipe"
insert into public.perfis (user_id, usuario)
select id, public.usuario_do_email(email, id) from auth.users
on conflict do nothing;

-- 2) Conta nova ganha perfil sozinha ------------------------------------
create or replace function public.novo_usuario_perfil() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfis (user_id, usuario)
  values (new.id, public.usuario_do_email(new.email, new.id))
  on conflict do nothing;
  return new;
end $$;

drop trigger if exists novo_usuario_perfil on auth.users;
create trigger novo_usuario_perfil after insert on auth.users
  for each row execute function public.novo_usuario_perfil();

-- 3) Quem é quem --------------------------------------------------------
create or replace function public.eh_equipe_ativa() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from perfis where user_id = auth.uid() and ativo);
$$;

create or replace function public.eh_dev() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from perfis where user_id = auth.uid() and ativo and papel = 'dev');
$$;

-- 4) Histórico de alterações --------------------------------------------
create table if not exists public.historico_alteracoes (
  id          bigint generated always as identity primary key,
  quando      timestamptz not null default now(),
  user_id     uuid,
  usuario     text,               -- "visitante" = coroinha se inscrevendo/desistindo pelo site
  tabela      text not null,
  acao        text not null,      -- INSERT / UPDATE / DELETE
  registro_id text,
  antes       jsonb,
  depois      jsonb
);
create index if not exists historico_alteracoes_quando_idx on public.historico_alteracoes (quando desc);

create or replace function public.registrar_alteracao() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_user    uuid := auth.uid();
  v_usuario text;
  v_linha   jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
begin
  if v_user is not null then
    select usuario into v_usuario from perfis where user_id = v_user;
  end if;
  insert into historico_alteracoes (user_id, usuario, tabela, acao, registro_id, antes, depois)
  values (v_user, coalesce(v_usuario, case when v_user is not null then '?'
                                           when tg_table_name = 'perfis' then 'sistema'
                                           else 'visitante' end),
          tg_table_name, tg_op, v_linha ->> 'id',
          case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end,
          case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end);
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['coroinhas', 'historico_funcoes', 'escala_inscricoes', 'escala_especial',
                           'escala_especial_inscricoes', 'lista_espera', 'faltas', 'avisos', 'perfis'] loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('drop trigger if exists registrar_alteracao on public.%I', t);
    execute format('create trigger registrar_alteracao after insert or update or delete on public.%I
                    for each row execute function public.registrar_alteracao()', t);
  end loop;
end $$;

-- 5) Permissões ---------------------------------------------------------
-- Tabelas do site: todos leem (como antes); só conta ATIVA grava.
do $$
declare
  t text;
  p record;
begin
  foreach t in array array['coroinhas', 'historico_funcoes', 'historico_funcoes_backup',
                           'escala_inscricoes', 'escala_especial', 'escala_especial_inscricoes',
                           'avisos', 'faltas', 'lista_espera'] loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('alter table public.%I enable row level security', t);
    for p in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', p.policyname, t);
    end loop;
    if t in ('faltas', 'historico_funcoes_backup') then
      execute format('create policy "equipe le" on public.%I for select to authenticated using (public.eh_equipe_ativa())', t);
    else
      execute format('create policy "todos leem" on public.%I for select using (true)', t);
    end if;
    execute format('create policy "equipe grava" on public.%I for all to authenticated
                    using (public.eh_equipe_ativa()) with check (public.eh_equipe_ativa())', t);
  end loop;
end $$;

-- Perfis: cada um vê o seu; o dev vê e altera todos.
alter table public.perfis enable row level security;
drop policy if exists "ver perfil" on public.perfis;
drop policy if exists "dev altera perfis" on public.perfis;
create policy "ver perfil" on public.perfis for select to authenticated
  using (user_id = auth.uid() or public.eh_dev());
create policy "dev altera perfis" on public.perfis for update to authenticated
  using (public.eh_dev()) with check (public.eh_dev());

-- Histórico de alterações: só o dev lê; ninguém grava direto (só o gatilho).
alter table public.historico_alteracoes enable row level security;
drop policy if exists "dev le historico" on public.historico_alteracoes;
create policy "dev le historico" on public.historico_alteracoes for select to authenticated
  using (public.eh_dev());

-- 6) Você vira dev ------------------------------------------------------
-- só o usuário, sem "@coroinhas.app" (se puser o e-mail inteiro, também funciona)
update public.perfis set papel = 'dev'
 where usuario = split_part('miguelmoreira', '@', 1);   -- ← TROQUE AQUI

do $$
begin
  if not exists (select 1 from public.perfis where papel = 'dev') then
    raise exception 'Nenhum dev definido: troque SEU_USUARIO na seção 6 pelo seu usuário e rode de novo. Nada foi alterado.';
  end if;
end $$;

commit;

-- Para conferir:  select usuario, papel, ativo from public.perfis order by usuario;
