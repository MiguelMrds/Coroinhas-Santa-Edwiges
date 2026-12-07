-- =====================================================================
-- Avisos no celular (dezembro/2026). Rodar depois do nome-exibicao.sql
-- e do melhorias.sql.
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
-- Depois publique a Edge Function "avisos-push" (supabase/functions/avisos-push).
--
-- Avisos (o banco chama a função "avisos-push" a cada 5 minutos):
--   Para os COROINHAS (ativam na aba Escala, escolhendo o próprio nome):
--     * sexta 15h: "Inscrições abertas!" (para todos);
--     * véspera: "Você serve amanhã: Domingo 9h · sua função: Naveta"
--       (sábado 15h30 para a missa de sábado, sábado 20h30 para as de domingo);
--     * na hora: "Você entrou na escala!" quando sai da lista de espera.
--   Para a EQUIPE (ativam no painel; o dev liga cada conta ao cadastro de
--   coroinha na aba Dev → "👤 Coroinha"):
--     * sábado 10h: "Faltam coroinhas" se a missa tem menos de 7 inscritos;
--     * sábado 15h: "Defina as funções" e um lembrete (16h para a missa de
--       sábado, 20h para as de domingo) se ainda não foram salvas.
--     Vai para a equipe escalada naquela missa; se ninguém dela tiver conta
--     ligada, vai para os devs.
--   Também: Registrar função mostra quem salvou as funções por último.
--
-- Atenção: este arquivo troca a função promover_lista_espera do melhorias.sql
-- (a mesma regra, mais o aviso). Se rodar o melhorias.sql de novo, rode este depois.
-- =====================================================================

begin;

begin;

-- 1) Conta ligada ao cadastro do coroinha ------------------------------
alter table public.perfis add column if not exists nome text;
alter table public.perfis add column if not exists coroinha_id uuid
  references public.coroinhas(id) on delete set null;

-- 2) Quem mexeu por último nas funções de uma missa ---------------------
create or replace function public.quem_salvou_funcoes(p_data text, p_horarios text[])
returns table (nome text, quando timestamptz)
language sql stable security definer set search_path = public as $$
  select coalesce(p.nome, h.usuario), h.quando
    from historico_alteracoes h
    left join perfis p on p.user_id = h.user_id
   where public.eh_equipe_ativa()
     and h.tabela = 'historico_funcoes'
     and coalesce(h.depois, h.antes) ->> 'data_missa' = p_data
     and coalesce(h.depois, h.antes) ->> 'horario' = any (p_horarios)
   order by h.quando desc
   limit 1;
$$;
revoke execute on function public.quem_salvou_funcoes(text, text[]) from public, anon;
grant execute on function public.quem_salvou_funcoes(text, text[]) to authenticated;

-- 3) Celulares que recebem avisos ----------------------------------------
-- Ninguém lê nem grava direto (sem regras): só pelas funções abaixo e pela
-- Edge Function (chave secreta).
create table if not exists public.push_inscricoes (
  endpoint  text primary key,
  user_id   uuid not null references auth.users(id) on delete cascade,
  p256dh    text not null,
  auth      text not null,
  criado_em timestamptz not null default now()
);
alter table public.push_inscricoes enable row level security;

create or replace function public.salvar_push(p_endpoint text, p_p256dh text, p_auth text) returns void
language sql security definer set search_path = public as $$
  insert into push_inscricoes (endpoint, user_id, p256dh, auth)
  select p_endpoint, auth.uid(), p_p256dh, p_auth
   where public.eh_equipe_ativa()
  on conflict (endpoint) do update
    set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth;
$$;

create or replace function public.remover_push(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from push_inscricoes where endpoint = p_endpoint and user_id = auth.uid();
$$;

revoke execute on function public.salvar_push(text, text, text) from public, anon;
revoke execute on function public.remover_push(text) from public, anon;
grant execute on function public.salvar_push(text, text, text) to authenticated;
grant execute on function public.remover_push(text) to authenticated;

-- 4) Chaves dos avisos (criadas sozinhas pela Edge Function) e avisos já mandados
create table if not exists public.push_config (
  id            int primary key default 1 check (id = 1),
  vapid_publico text,
  vapid_privado text,
  segredo       text not null default replace(gen_random_uuid()::text, '-', '')
);
alter table public.push_config enable row level security;
insert into public.push_config (id) values (1) on conflict do nothing;

create table if not exists public.push_enviados (
  chave      text primary key,          -- 'AAAA-MM-DD|Domingo 9h|fechou'
  enviado_em timestamptz not null default now()
);
alter table public.push_enviados enable row level security;


-- 5) Celulares dos coroinhas (sem login: a pessoa escolhe o próprio nome) --
create table if not exists public.push_coroinhas (
  endpoint    text primary key,
  coroinha_id uuid references public.coroinhas(id) on delete cascade,
  p256dh      text not null,
  auth        text not null,
  criado_em   timestamptz not null default now()
);
alter table public.push_coroinhas enable row level security;

create or replace function public.salvar_push_coroinha(p_endpoint text, p_p256dh text, p_auth text, p_coroinha_id uuid)
returns void language sql security definer set search_path = public as $$
  insert into push_coroinhas (endpoint, coroinha_id, p256dh, auth)
  select p_endpoint, p_coroinha_id, p_p256dh, p_auth
   where p_endpoint like 'https://%'
     and (p_coroinha_id is null or exists (select 1 from coroinhas where id = p_coroinha_id))
  on conflict (endpoint) do update
    set coroinha_id = excluded.coroinha_id, p256dh = excluded.p256dh, auth = excluded.auth;
$$;

create or replace function public.remover_push_coroinha(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from push_coroinhas where endpoint = p_endpoint;
$$;

grant execute on function public.salvar_push_coroinha(text, text, text, uuid) to anon, authenticated;
grant execute on function public.remover_push_coroinha(text) to anon, authenticated;

-- 6) "Você entrou na escala": o gatilho da lista de espera põe o aviso nesta fila
create table if not exists public.push_fila (
  id          bigint generated always as identity primary key,
  coroinha_id uuid not null,
  titulo      text not null,
  corpo       text not null,
  url         text,
  criado_em   timestamptz not null default now()
);
alter table public.push_fila enable row level security;

-- Mesma regra do melhorias.sql + o aviso para quem entrou
create or replace function public.promover_lista_espera() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_prox   public.lista_espera;
  v_qtd    int;
  v_limite int;
  v_nome   text;
begin
  if old.is_equipe is true then return null; end if;

  if tg_table_name = 'escala_inscricoes' then
    perform pg_advisory_xact_lock(hashtext('semanal|' || old.semana_key::text || '|' || old.horario));
    select count(*) into v_qtd from escala_inscricoes
     where semana_key = old.semana_key and horario = old.horario and is_equipe is not true;
    if v_qtd >= 7 then return null; end if;
    select * into v_prox from lista_espera
     where semana_key = old.semana_key::text and horario = old.horario
     order by created_at, id limit 1;
    if found then
      delete from lista_espera where id = v_prox.id;
      insert into escala_inscricoes (semana_key, horario, coroinha_id, is_equipe)
      values (old.semana_key, old.horario, v_prox.coroinha_id, false);
      insert into push_fila (coroinha_id, titulo, corpo, url)
      values (v_prox.coroinha_id, '🎉 Você entrou na escala!',
              'Abriu uma vaga e você saiu da lista de espera: missa de ' || old.horario || '.', './?abrir=minha');
    end if;
  else
    perform pg_advisory_xact_lock(hashtext('especial|' || old.escala_especial_id::text));
    select coalesce(limite, 7), nome into v_limite, v_nome from escala_especial where id = old.escala_especial_id;
    if not found then return null; end if;
    select count(*) into v_qtd from escala_especial_inscricoes
     where escala_especial_id = old.escala_especial_id and is_equipe is not true;
    if v_qtd >= v_limite then return null; end if;
    select * into v_prox from lista_espera
     where escala_especial_id = old.escala_especial_id
     order by created_at, id limit 1;
    if found then
      delete from lista_espera where id = v_prox.id;
      insert into escala_especial_inscricoes (escala_especial_id, coroinha_id, is_equipe)
      values (old.escala_especial_id, v_prox.coroinha_id, false);
      insert into push_fila (coroinha_id, titulo, corpo, url)
      values (v_prox.coroinha_id, '🎉 Você entrou na escala!',
              'Abriu uma vaga e você saiu da lista de espera: ' || coalesce(v_nome, 'outra missa') || '.', './?abrir=minha');
    end if;
  end if;
  return null;
end $$;

-- 7) Quais avisos mandar agora (a Edge Function chama a cada 5 min) -------
drop function if exists public.avisos_funcoes_pendentes();

-- Contas da equipe escalada na missa; sem ninguém ligado, os devs
create or replace function public.contas_equipe_da_missa(p_semana date, p_horario text) returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select array_agg(distinct p.user_id)
       from escala_inscricoes i join perfis p on p.coroinha_id = i.coroinha_id and p.ativo
      where i.semana_key::text = to_char(p_semana, 'YYYY-MM-DD') and i.horario = p_horario and i.is_equipe),
    (select array_agg(p.user_id) from perfis p where p.papel = 'dev' and p.ativo),
    '{}');
$$;
revoke execute on function public.contas_equipe_da_missa(date, text) from public, anon, authenticated;

-- Cada aviso sai uma vez só: já fica marcado em push_enviados.
--   user_ids        → celulares das contas da equipe (push_inscricoes)
--   coroinha_ids    → celulares desses coroinhas (push_coroinhas)
--   todos_coroinhas → todos os celulares de coroinhas
create or replace function public.avisos_pendentes()
returns table (chave text, titulo text, corpo text, url text, tag text,
               user_ids uuid[], coroinha_ids uuid[], todos_coroinhas boolean)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  t      timestamp := now() at time zone 'America/Sao_Paulo';
  sexta  date := (now() at time zone 'America/Sao_Paulo')::date
                 - ((extract(dow from now() at time zone 'America/Sao_Paulo')::int - 5 + 7) % 7);
  sk     text;
  abre   timestamp;
  fecha  timestamp;
  m      record;
  f      record;
  v_dia  text;
  v_n    int;
  v_etapa text;
  v_chave text;
  v_hoje  text;
begin
  sk    := to_char(sexta, 'YYYY-MM-DD');
  abre  := sexta + time '15:00';
  fecha := (sexta + 1) + time '15:00';

  -- a) "Você entrou na escala" (fila do gatilho; avisos de mais de 1 dia são descartados)
  for f in delete from push_fila returning * loop
    continue when f.criado_em < now() - interval '1 day';
    chave := 'fila|' || f.id; titulo := f.titulo; corpo := f.corpo; url := f.url; tag := 'fila|' || f.id;
    user_ids := '{}'; coroinha_ids := array[f.coroinha_id]; todos_coroinhas := false;
    return next;
  end loop;

  -- b) Inscrições abertas (sexta 15h), para todos os coroinhas
  if t >= abre and t < fecha then
    v_chave := sk || '|abertas';
    if not exists (select 1 from push_enviados e where e.chave = v_chave) then
      insert into push_enviados (chave) values (v_chave);
      chave := v_chave; titulo := '🟢 Inscrições abertas!';
      corpo := 'Já dá para se inscrever nas missas deste fim de semana. As vagas são limitadas!';
      url := './?abrir=escala'; tag := v_chave;
      user_ids := '{}'; coroinha_ids := '{}'; todos_coroinhas := true;
      return next;
    end if;
  end if;

  for m in select * from (values ('Sábado 17h', 1, 17), ('Domingo 7h', 2, 7),
                                 ('Domingo 9h', 2, 9), ('Domingo 17h', 2, 17)) as x(hor, dia, h)
  loop
    continue when t >= (sexta + m.dia) + make_time(m.h, 0, 0);   -- a missa já começou
    v_dia  := to_char(sexta + m.dia, 'YYYY-MM-DD');
    v_hoje := case when m.dia = 1 then 'hoje' else 'amanhã' end;
    select count(*) into v_n from escala_inscricoes i
     where i.semana_key::text = sk and i.horario = m.hor and i.is_equipe is not true;

    -- c) Equipe: poucas inscrições (sábado 10h, enquanto ainda está aberto)
    if t >= (sexta + 1) + time '10:00' and t < fecha and v_n < 7 then
      v_chave := sk || '|' || m.hor || '|vagas';
      if not exists (select 1 from push_enviados e where e.chave = v_chave) then
        insert into push_enviados (chave) values (v_chave);
        chave := v_chave; titulo := '⚠️ Faltam coroinhas: ' || m.hor;
        corpo := 'A missa está com ' || v_n || ' de 7 inscritos. As inscrições fecham hoje às 15h.';
        url := './?abrir=escala-admin'; tag := v_chave;
        user_ids := contas_equipe_da_missa(sexta, m.hor); coroinha_ids := '{}'; todos_coroinhas := false;
        return next;
      end if;
    end if;

    continue when t < fecha or v_n = 0;

    -- d) Equipe: definir as funções (sábado 15h + lembrete), se ainda não foram salvas
    if not exists (select 1 from historico_funcoes hf where hf.data_missa::text = v_dia and hf.horario = m.hor) then
      v_etapa := case when t >= (sexta + 1) + (case when m.dia = 1 then time '16:00' else time '20:00' end)
                      then 'lembrete' else 'fechou' end;
      v_chave := sk || '|' || m.hor || '|' || v_etapa;
      if not exists (select 1 from push_enviados e where e.chave = v_chave) then
        insert into push_enviados (chave) values (v_chave);
        chave := v_chave;
        titulo := case when v_etapa = 'lembrete' then '⏰ Faltam as funções: ' else '✍️ Defina as funções: ' end || m.hor;
        corpo := case when v_etapa = 'lembrete'
                      then 'A missa é ' || v_hoje || ' e as funções ainda não foram salvas.'
                      else 'As inscrições fecharam com ' || v_n || ' coroinha' || case when v_n = 1 then '' else 's' end
                           || '. Sorteie ou escolha as funções.' end;
        url := './?funcoes=' || sk || '|' || replace(m.hor, ' ', '%20'); tag := sk || '|' || m.hor;
        user_ids := contas_equipe_da_missa(sexta, m.hor); coroinha_ids := '{}'; todos_coroinhas := false;
        return next;
      end if;
    end if;

    -- e) Coroinhas: véspera (sábado 15h30 para a missa de sábado, 20h30 para as de domingo)
    if t >= (sexta + 1) + (case when m.dia = 1 then time '15:30' else time '20:30' end) then
      v_chave := sk || '|' || m.hor || '|vespera';
      if not exists (select 1 from push_enviados e where e.chave = v_chave) then
        insert into push_enviados (chave) values (v_chave);
        for f in select i.coroinha_id,
                        (select string_agg(hf.funcao, ', ') from historico_funcoes hf
                          where hf.coroinha_id = i.coroinha_id and hf.data_missa::text = v_dia and hf.horario = m.hor) as funcao
                   from escala_inscricoes i
                  where i.semana_key::text = sk and i.horario = m.hor
                    and exists (select 1 from push_coroinhas pc where pc.coroinha_id = i.coroinha_id)
        loop
          chave := v_chave || '|' || f.coroinha_id;
          titulo := '⛪ Você serve ' || v_hoje || ': ' || m.hor;
          corpo := case when f.funcao is not null and f.funcao <> 'Sem-função' then 'Sua função: ' || f.funcao || '. ' else '' end
                   || 'Chegue com antecedência. Se não puder ir, avise a equipe.';
          url := './?abrir=minha'; tag := v_chave;
          user_ids := '{}'; coroinha_ids := array[f.coroinha_id]; todos_coroinhas := false;
          return next;
        end loop;
      end if;
    end if;
  end loop;
end $$;
revoke execute on function public.avisos_pendentes() from public, anon, authenticated;

-- 8) Relógio: chama a Edge Function a cada 5 minutos ---------------------
create extension if not exists pg_net;
create extension if not exists pg_cron;

select cron.unschedule('avisos-funcoes') where exists (select 1 from cron.job where jobname = 'avisos-funcoes');
select cron.unschedule('avisos-push') where exists (select 1 from cron.job where jobname = 'avisos-push');
select cron.schedule('avisos-push', '*/5 * * * *', $cron$
  select net.http_post(
    url     := 'https://gehccrknzobcurclbnpt.supabase.co/functions/v1/avisos-push',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      -- chave pública do site (a mesma que está no index.html)
      'Authorization', 'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImdlaGNjcmtuem9iY3VyY2xibnB0Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzkyOTA1ODksImV4cCI6MjA5NDg2NjU4OX0.7cb1EbKn_XtOTM6PkxxoktQV7qGtYQ7kd_okJ9jhUVA',
      'x-segredo', (select segredo from public.push_config where id = 1)),
    body    := '{"acao":"verificar"}'::jsonb);
$cron$);

commit;

-- Para conferir:
--   select usuario, nome, coroinha_id from public.perfis order by usuario;
--   select * from public.push_enviados order by enviado_em desc;
--   select * from cron.job_run_details order by start_time desc limit 5;
