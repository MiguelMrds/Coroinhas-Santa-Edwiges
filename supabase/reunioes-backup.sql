-- =====================================================================
-- Reuniões com presença + backup semanal (dezembro/2026).
-- Rodar depois do contas-extras.sql. Depois publique a Edge Function
-- "backup" (supabase/functions/backup).
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- O que faz:
--   1. Reuniões: a equipe marca a data em Equipe → Avisos. Os coroinhas
--      recebem notificação na hora e um lembrete 1 dia antes; a reunião
--      aparece no topo do site. Depois a equipe marca quem foi.
--   2. Conquistas: missas desde a última falta (para a ficha de cada coroinha).
--   3. Backup: toda segunda às 3h a Edge Function "backup" copia as tabelas
--      para um arquivo no armazenamento "backups" (só o dev baixa, na aba Dev).
--      Ficam os 12 últimos.
-- =====================================================================

begin;

-- 1) Reuniões --------------------------------------------------------------
create table if not exists public.eventos (
  id         uuid primary key default gen_random_uuid(),
  titulo     text not null,
  local      text,
  descricao  text,
  inicio     timestamptz not null,
  notificar  boolean not null default true,
  lembrado   boolean not null default false,  -- lembrete de 1 dia antes já saiu
  criado_em  timestamptz not null default now()
);
-- quem foi (uma linha por coroinha presente)
create table if not exists public.evento_presencas (
  evento_id   uuid not null references public.eventos(id) on delete cascade,
  coroinha_id uuid not null references public.coroinhas(id) on delete cascade,
  primary key (evento_id, coroinha_id)
);

do $$
declare t text; p record;
begin
  foreach t in array array['eventos', 'evento_presencas'] loop
    execute format('alter table public.%I enable row level security', t);
    for p in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', p.policyname, t);
    end loop;
    execute format('create policy "todos leem" on public.%I for select using (true)', t);
    execute format('create policy "equipe grava" on public.%I for all to authenticated
                    using (public.eh_equipe_ativa()) with check (public.eh_equipe_ativa())', t);
  end loop;
end $$;

-- Texto de quando é a reunião: "sáb 13/12 às 14h"
create or replace function public.texto_quando(p timestamptz) returns text
language sql stable as $$
  select (array['dom', 'seg', 'ter', 'qua', 'qui', 'sex', 'sáb'])[extract(dow from l)::int + 1]
         || ' ' || to_char(l, 'DD/MM') || ' às ' || to_char(l, 'FMHH24') || 'h'
         || case when extract(minute from l) > 0 then to_char(l, 'MI') else '' end
  from (select p at time zone 'America/Sao_Paulo' as l) x;
$$;

-- Reunião nova: notificação para todos os coroinhas (fila do contas-extras.sql)
create or replace function public.notificar_evento() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.notificar and new.inicio > now() then
    insert into push_avisos_fila (todos, titulo, corpo, url)
    values (true, '📅 ' || new.titulo,
            texto_quando(new.inicio) || coalesce(' · ' || nullif(btrim(new.local), ''), '')
            || coalesce('. ' || nullif(btrim(new.descricao), ''), '') || '. Contamos com você!',
            './?abrir=mural');
  end if;
  return null;
end $$;
drop trigger if exists eventos_notificar on public.eventos;
create trigger eventos_notificar after insert on public.eventos
  for each row execute function public.notificar_evento();

-- Lembrete 1 dia antes (o relógio do banco chama a cada 15 min)
create or replace function public.lembrar_eventos() returns void
language plpgsql security definer set search_path = public as $$
declare e record;
begin
  for e in update eventos set lembrado = true
            where not lembrado and notificar and inicio > now() and inicio <= now() + interval '24 hours'
              and criado_em < now() - interval '2 hours'   -- criada agora: a notificação de "nova" já basta
        returning * loop
    insert into push_avisos_fila (todos, titulo, corpo, url)
    values (true, '⏰ Amanhã: ' || e.titulo,
            texto_quando(e.inicio) || coalesce(' · ' || nullif(btrim(e.local), ''), '') || '. Não esqueça!',
            './?abrir=mural');
  end loop;
end $$;
revoke execute on function public.lembrar_eventos() from public, anon, authenticated;

create extension if not exists pg_cron;
select cron.unschedule('lembrete-eventos') where exists (select 1 from cron.job where jobname = 'lembrete-eventos');
select cron.schedule('lembrete-eventos', '*/15 * * * *', 'select public.lembrar_eventos()');

-- 2) Número das conquistas que o site não consegue ler sozinho ------------
-- Missas seguidas sem falta (as faltas só a equipe vê; aqui sai só a contagem).
-- Todos podem ver: as conquistas aparecem na ficha de cada coroinha.
drop function if exists public.meus_numeros();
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

-- 3) Backup semanal -------------------------------------------------------
insert into storage.buckets (id, name, public) values ('backups', 'backups', false)
on conflict (id) do update set public = false;

drop policy if exists "backups: dev lê" on storage.objects;
create policy "backups: dev lê" on storage.objects for select to authenticated
  using (bucket_id = 'backups' and public.eh_dev());

create extension if not exists pg_net;
select cron.unschedule('backup-semanal') where exists (select 1 from cron.job where jobname = 'backup-semanal');
-- segunda 3h de Brasília = 6h UTC
select cron.schedule('backup-semanal', '0 6 * * 1', $cron$
  select net.http_post(
    url     := 'https://gehccrknzobcurclbnpt.supabase.co/functions/v1/backup',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      -- chave pública do site (a mesma que está no index.html)
      'Authorization', 'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImdlaGNjcmtuem9iY3VyY2xibnB0Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzkyOTA1ODksImV4cCI6MjA5NDg2NjU4OX0.7cb1EbKn_XtOTM6PkxxoktQV7qGtYQ7kd_okJ9jhUVA',
      'x-segredo', (select segredo from public.push_config where id = 1)),
    body    := '{"acao":"semanal"}'::jsonb,
    timeout_milliseconds := 60000);
$cron$);

commit;

-- Para conferir:
--   select * from public.eventos order by inicio desc;
--   select jobname, schedule from cron.job;
