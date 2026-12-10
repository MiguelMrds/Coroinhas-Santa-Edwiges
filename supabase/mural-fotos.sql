-- =====================================================================
-- Mural de fotos da turma (dezembro/2026).
-- Rodar depois do contas-coroinhas.sql.
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- O que faz:
--   * A equipe posta fotos (encontros, festas, procissões) com legenda e
--     marca quem aparece nelas.
--   * Só quem entrou na conta (coroinha ou equipe) vê o mural: as fotos
--     não aparecem para quem só abre o site sem entrar.
--   * O coroinha reage com ❤️ 🙏 😂 🔥 (cada reação uma vez por foto).
--   * A equipe apaga a foto quando quiser (as reações vão junto).
-- =====================================================================

begin;

-- Armazenamento das fotos (separado das fotos de perfil)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos-mural', 'fotos-mural', true, 1048576, array['image/webp', 'image/jpeg', 'image/png'])
on conflict (id) do update
  set public = true, file_size_limit = 1048576, allowed_mime_types = array['image/webp', 'image/jpeg', 'image/png'];

drop policy if exists "mural: todos veem" on storage.objects;
drop policy if exists "mural: equipe lista" on storage.objects;
drop policy if exists "mural: equipe envia" on storage.objects;
drop policy if exists "mural: equipe apaga" on storage.objects;
-- o link público da foto funciona sem regra; esta só deixa a equipe listar e apagar
create policy "mural: equipe lista" on storage.objects for select to authenticated
  using (bucket_id = 'fotos-mural' and public.eh_equipe_ativa());
create policy "mural: equipe envia" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos-mural' and public.eh_equipe_ativa());
create policy "mural: equipe apaga" on storage.objects for delete to authenticated
  using (bucket_id = 'fotos-mural' and public.eh_equipe_ativa());

create table if not exists public.fotos_mural (
  id uuid primary key default gen_random_uuid(),
  url text not null check (url like 'https://gehccrknzobcurclbnpt.supabase.co/storage/v1/object/public/fotos-mural/%'),
  legenda text check (legenda is null or length(legenda) <= 200),
  marcados uuid[] not null default '{}',
  criado_em timestamptz not null default now(),
  criado_por uuid default auth.uid()
);
create index if not exists fotos_mural_criado_em on public.fotos_mural (criado_em desc);

create table if not exists public.fotos_reacoes (
  foto_id uuid not null references public.fotos_mural (id) on delete cascade,
  coroinha_id uuid not null references public.coroinhas (id) on delete cascade,
  emoji text not null check (emoji in ('coracao', 'reza', 'riso', 'fogo')),
  criado_em timestamptz not null default now(),
  primary key (foto_id, coroinha_id, emoji)
);

alter table public.fotos_mural enable row level security;
alter table public.fotos_reacoes enable row level security;

drop policy if exists "fotos_mural: logados veem" on public.fotos_mural;
drop policy if exists "fotos_mural: equipe posta" on public.fotos_mural;
drop policy if exists "fotos_mural: equipe edita" on public.fotos_mural;
drop policy if exists "fotos_mural: equipe apaga" on public.fotos_mural;
create policy "fotos_mural: logados veem" on public.fotos_mural for select to authenticated
  using (public.eh_equipe_ativa() or public.meu_coroinha_id() is not null);
create policy "fotos_mural: equipe posta" on public.fotos_mural for insert to authenticated
  with check (public.eh_equipe_ativa());
create policy "fotos_mural: equipe edita" on public.fotos_mural for update to authenticated
  using (public.eh_equipe_ativa()) with check (public.eh_equipe_ativa());
create policy "fotos_mural: equipe apaga" on public.fotos_mural for delete to authenticated
  using (public.eh_equipe_ativa());

drop policy if exists "fotos_reacoes: logados veem" on public.fotos_reacoes;
create policy "fotos_reacoes: logados veem" on public.fotos_reacoes for select to authenticated
  using (public.eh_equipe_ativa() or public.meu_coroinha_id() is not null);
-- o coroinha só reage pela função abaixo (liga e desliga a reação dele)

create or replace function public.reagir_foto(p_foto_id uuid, p_emoji text) returns boolean
language plpgsql security definer set search_path = public as $$
declare eu uuid := public.meu_coroinha_id();
begin
  if eu is null then raise exception 'Entre na sua conta de coroinha.'; end if;
  if p_emoji not in ('coracao', 'reza', 'riso', 'fogo') then raise exception 'Reação inválida.'; end if;
  delete from fotos_reacoes where foto_id = p_foto_id and coroinha_id = eu and emoji = p_emoji;
  if found then return false; end if;
  insert into fotos_reacoes (foto_id, coroinha_id, emoji) values (p_foto_id, eu, p_emoji);
  return true;
end $$;

revoke execute on function public.reagir_foto(uuid, text) from public, anon;
grant execute on function public.reagir_foto(uuid, text) to authenticated;

commit;
