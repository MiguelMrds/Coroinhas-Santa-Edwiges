-- =====================================================================
-- Medalhas: aviso quando sobe de nível + destaques do mês (dezembro/2026).
-- Rodar depois do reunioes-backup.sql. Depois publique a Edge Function
-- "medalhas" (supabase/functions/medalhas).
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- Como funciona:
--   * Todo dia às 22h a função "medalhas" calcula as medalhas de todos os
--     coroinhas (mesmas regras do site) e guarda o nível de cada uma aqui.
--   * Se alguma subiu, o coroinha recebe uma notificação no celular e ela
--     aparece em "Destaques do mês" na aba Coroinhas.
--   * Na primeira vez só guarda os níveis (ninguém recebe aviso).
-- =====================================================================

begin;

create table if not exists public.medalhas_niveis (
  coroinha_id   uuid not null references public.coroinhas(id) on delete cascade,
  medalha       text not null,           -- igreja, rodizio, chama... (o desenho de cada uma)
  nome          text not null,
  nivel         int  not null default 0, -- 0 = ainda não ganhou; 5 = completa
  subiu_em      timestamptz,             -- última vez que subiu de nível
  atualizado_em timestamptz not null default now(),
  primary key (coroinha_id, medalha)
);
alter table public.medalhas_niveis enable row level security;
drop policy if exists "todos leem" on public.medalhas_niveis;
create policy "todos leem" on public.medalhas_niveis for select using (true);
-- só a Edge Function (chave secreta) grava

create extension if not exists pg_cron;
create extension if not exists pg_net;
select cron.unschedule('medalhas-diario') where exists (select 1 from cron.job where jobname = 'medalhas-diario');
-- todo dia 22h de Brasília = 1h UTC
select cron.schedule('medalhas-diario', '0 1 * * *', $cron$
  select net.http_post(
    url     := 'https://gehccrknzobcurclbnpt.supabase.co/functions/v1/medalhas',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      -- chave pública do site (a mesma que está no index.html)
      'Authorization', 'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImdlaGNjcmtuem9iY3VyY2xibnB0Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzkyOTA1ODksImV4cCI6MjA5NDg2NjU4OX0.7cb1EbKn_XtOTM6PkxxoktQV7qGtYQ7kd_okJ9jhUVA',
      'x-segredo', (select segredo from public.push_config where id = 1)),
    body    := '{"acao":"diario"}'::jsonb,
    timeout_milliseconds := 60000);
$cron$);

commit;

-- Para conferir:
--   select c.nome, m.nome, m.nivel, m.subiu_em from public.medalhas_niveis m
--     join public.coroinhas c on c.id = m.coroinha_id order by m.subiu_em desc nulls last;
