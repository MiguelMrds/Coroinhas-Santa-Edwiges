-- =====================================================================
-- Contas dos coroinhas (dezembro/2026). Rodar depois do avisos-push.sql.
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
-- Depois publique a Edge Function "contas-coroinha" e publique de novo a
-- "avisos-push" (ela passou a respeitar as preferências de aviso).
--
-- Como funciona:
--   * Na aba "Eu", o coroinha escolhe o nome dele na lista e cria uma senha. A conta já nasce ligada ao
--     cadastro que existe (nome, foto, cargo, histórico...).
--   * Logado, ele troca a própria foto, os telefones e escolhe quais avisos
--     quer receber. Nome, nascimento e cargo continuam só com a equipe.
--   * Conta de coroinha NÃO é conta da equipe: não mexe em escala, funções
--     nem cadastros. Inscrever-se na escala continua sem precisar de conta.
--   * Esqueceu a senha: o dev apaga a conta na aba Dev e ele cria de novo.
-- =====================================================================

begin;

-- 1) Papel "coroinha" ----------------------------------------------------
alter table public.perfis add column if not exists nome text;
alter table public.perfis add column if not exists coroinha_id uuid
  references public.coroinhas(id) on delete set null;
alter table public.perfis drop constraint if exists perfis_papel_check;
alter table public.perfis add constraint perfis_papel_check check (papel in ('dev', 'equipe', 'coroinha'));

-- um cadastro de coroinha tem no máximo uma conta de coroinha
create unique index if not exists perfis_conta_coroinha_uk on public.perfis (coroinha_id) where papel = 'coroinha';

-- IMPORTANTE: conta de coroinha não pode gravar como equipe
create or replace function public.eh_equipe_ativa() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from perfis where user_id = auth.uid() and ativo and papel in ('dev', 'equipe'));
$$;

-- Conta nova: as de coroinha (c-<id>@coroinhas.app) já nascem como "coroinha"
create or replace function public.novo_usuario_perfil() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfis (user_id, usuario, papel)
  values (new.id, public.usuario_do_email(new.email, new.id),
          case when new.email ~ '^c-[0-9a-f-]{36}@coroinhas\.app$' then 'coroinha' else 'equipe' end)
  on conflict do nothing;
  return new;
end $$;

-- 2) O coroinha logado mexe só no próprio cadastro -----------------------
create or replace function public.meu_coroinha_id() returns uuid
language sql stable security definer set search_path = public as $$
  select coroinha_id from perfis where user_id = auth.uid() and papel = 'coroinha' and ativo;
$$;

create or replace function public.atualizar_meus_telefones(p_telefone text, p_telefone_responsavel text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set telefone = nullif(left(btrim(coalesce(p_telefone, '')), 20), ''),
         telefone_responsavel = nullif(left(btrim(coalesce(p_telefone_responsavel, '')), 20), '')
   where id = public.meu_coroinha_id();
$$;

-- só aceita foto guardada no próprio armazenamento do site (ou null = tirar a foto)
create or replace function public.definir_minha_foto(p_url text) returns void
language sql security definer set search_path = public as $$
  update coroinhas
     set foto_url = case
       when p_url is null then null
       when p_url like 'https://gehccrknzobcurclbnpt.supabase.co/storage/v1/object/public/fotos-coroinhas/%' then p_url
       else foto_url end
   where id = public.meu_coroinha_id();
$$;

-- 3) Quais avisos o coroinha quer receber --------------------------------
create table if not exists public.coroinha_prefs (
  coroinha_id   uuid primary key references public.coroinhas(id) on delete cascade,
  aviso_abertas boolean not null default true,   -- inscrições abertas
  aviso_vespera boolean not null default true,   -- véspera da missa
  aviso_espera  boolean not null default true    -- saiu da lista de espera
);
alter table public.coroinha_prefs enable row level security;

create or replace function public.minhas_preferencias() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'aviso_abertas', coalesce(p.aviso_abertas, true),
    'aviso_vespera', coalesce(p.aviso_vespera, true),
    'aviso_espera',  coalesce(p.aviso_espera, true))
  from (select public.meu_coroinha_id() as id) eu
  left join coroinha_prefs p on p.coroinha_id = eu.id
  where eu.id is not null;
$$;

create or replace function public.salvar_minhas_preferencias(p_abertas boolean, p_vespera boolean, p_espera boolean) returns void
language sql security definer set search_path = public as $$
  insert into coroinha_prefs (coroinha_id, aviso_abertas, aviso_vespera, aviso_espera)
  select public.meu_coroinha_id(), coalesce(p_abertas, true), coalesce(p_vespera, true), coalesce(p_espera, true)
   where public.meu_coroinha_id() is not null
  on conflict (coroinha_id) do update
    set aviso_abertas = excluded.aviso_abertas, aviso_vespera = excluded.aviso_vespera, aviso_espera = excluded.aviso_espera;
$$;

revoke execute on function public.meu_coroinha_id() from public, anon;
revoke execute on function public.atualizar_meus_telefones(text, text) from public, anon;
revoke execute on function public.definir_minha_foto(text) from public, anon;
revoke execute on function public.minhas_preferencias() from public, anon;
revoke execute on function public.salvar_minhas_preferencias(boolean, boolean, boolean) from public, anon;
grant execute on function public.meu_coroinha_id() to authenticated;
grant execute on function public.atualizar_meus_telefones(text, text) to authenticated;
grant execute on function public.definir_minha_foto(text) to authenticated;
grant execute on function public.minhas_preferencias() to authenticated;
grant execute on function public.salvar_minhas_preferencias(boolean, boolean, boolean) to authenticated;

-- 4) Contas criadas (a Edge Function aceita no máximo 40 contas novas por hora)
create table if not exists public.conta_tentativas (
  id          bigint generated always as identity primary key,
  coroinha_id uuid not null,
  quando      timestamptz not null default now()
);
alter table public.conta_tentativas enable row level security;

-- 5) Fotos: a equipe envia qualquer foto; o coroinha só a dele ("<id>.jpg")
-- Troca as regras antigas do armazenamento "fotos-coroinhas" por estas.
do $$
declare p record;
begin
  for p in select policyname from pg_policies
            where schemaname = 'storage' and tablename = 'objects'
              and (coalesce(qual, '') || coalesce(with_check, '')) like '%fotos-coroinhas%' loop
    execute format('drop policy %I on storage.objects', p.policyname);
  end loop;
end $$;

-- o site grava as fotos já comprimidas (240x240, WebP ou JPEG, ~10 KB):
-- aceita só imagem e no máximo 200 KB por foto
update storage.buckets
   set file_size_limit = 204800, allowed_mime_types = array['image/webp', 'image/jpeg', 'image/png']
 where id = 'fotos-coroinhas';

create policy "fotos: todos veem" on storage.objects for select
  using (bucket_id = 'fotos-coroinhas');
create policy "fotos: equipe envia" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos-coroinhas' and public.eh_equipe_ativa());
create policy "fotos: equipe troca" on storage.objects for update to authenticated
  using (bucket_id = 'fotos-coroinhas' and public.eh_equipe_ativa())
  with check (bucket_id = 'fotos-coroinhas' and public.eh_equipe_ativa());
create policy "fotos: equipe apaga" on storage.objects for delete to authenticated
  using (bucket_id = 'fotos-coroinhas' and public.eh_equipe_ativa());
create policy "fotos: coroinha envia a dele" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos-coroinhas' and name = public.meu_coroinha_id()::text || '.jpg');
create policy "fotos: coroinha troca a dele" on storage.objects for update to authenticated
  using (bucket_id = 'fotos-coroinhas' and name = public.meu_coroinha_id()::text || '.jpg')
  with check (bucket_id = 'fotos-coroinhas' and name = public.meu_coroinha_id()::text || '.jpg');

commit;

-- Para conferir:
--   select usuario, nome, papel, coroinha_id from public.perfis order by papel, nome;
--   select policyname, cmd from pg_policies where schemaname = 'storage' and tablename = 'objects';
