-- =====================================================================
-- Medalhas contando a escala + confirmar presença nas reuniões (dezembro/2026).
-- Rodar depois do reunioes-backup.sql (e do compromisso-reset.sql).
-- Depois publique de novo a Edge Function "medalhas".
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- O que faz:
--   1. Missas da escala: quem estava inscrito numa missa que já aconteceu e
--      não teve falta marcada conta como missa servida nas medalhas, mesmo
--      sem a função registrada.
--   2. O Compromisso passa a contar essas missas também.
--   3. Reuniões: o coroinha logado responde "Vou" ou "Não vou" (com
--      justificativa obrigatória). A equipe vê as respostas na presença.
-- =====================================================================

begin;

-- 1) Missas da escala sem função registrada e sem falta -------------------
-- p_coroinha_id nulo = de todos (a Edge Function "medalhas" usa assim)
create or replace function public.missas_inscritas(p_coroinha_id uuid default null)
returns table (coroinha_id uuid, data_missa text, horario text)
language sql stable security definer set search_path = public as $$
  with todas as (
    select i.coroinha_id,
           (i.semana_key::text::date + case when i.horario like 'Sábado%' then 1 else 2 end) as dia,
           i.horario, public.inicio_missa_semanal(i.semana_key::text, i.horario) as ini
      from escala_inscricoes i
     where p_coroinha_id is null or i.coroinha_id = p_coroinha_id
    union
    select i.coroinha_id, e.data::text::date, e.nome || ' ' || e.horario, null::timestamp
      from escala_especial_inscricoes i join escala_especial e on e.id = i.escala_especial_id
     where e.data is not null and (p_coroinha_id is null or i.coroinha_id = p_coroinha_id)
  )
  select t.coroinha_id, to_char(t.dia, 'YYYY-MM-DD'), t.horario
    from todas t
   -- só missas que já começaram (missa do fim de semana: pela hora; outra missa: no dia)
   where t.dia <= (now() at time zone 'America/Sao_Paulo')::date
     and (t.ini is null or t.ini <= now() at time zone 'America/Sao_Paulo')
     and not exists (select 1 from faltas f
                      where f.coroinha_id = t.coroinha_id and f.data_missa = t.dia and f.horario = t.horario)
     -- já está no histórico de funções (no mesmo horário; nas outras missas, qualquer uma desse dia)
     and not exists (select 1 from historico_funcoes h
                      where h.coroinha_id = t.coroinha_id and h.data_missa::text = to_char(t.dia, 'YYYY-MM-DD')
                        and (h.horario = t.horario
                             or (t.horario not in ('Sábado 17h', 'Domingo 7h', 'Domingo 9h', 'Domingo 17h')
                                 and h.horario not in ('Sábado 17h', 'Domingo 7h', 'Domingo 9h', 'Domingo 17h'))))
   order by 2 desc;
$$;
grant execute on function public.missas_inscritas(uuid) to anon, authenticated;

-- 2) Compromisso: missas seguidas sem falta, contando a escala ------------
create or replace function public.numeros_conquistas(p_coroinha_id uuid) returns json
language sql stable security definer set search_path = public as $$
  with inicio as (select coalesce(min(f.data_missa)::text, (now() at time zone 'America/Sao_Paulo')::date::text) as d from faltas f),
       ultima_falta as (select max(f.data_missa)::text as d from faltas f where f.coroinha_id = p_coroinha_id),
       missas as (select h.data_missa::text as d, h.horario from historico_funcoes h where h.coroinha_id = p_coroinha_id
                  union
                  select m.data_missa, m.horario from public.missas_inscritas(p_coroinha_id) m)
  select json_build_object(
    'sem_faltas', (select count(*) from missas m, inicio i, ultima_falta u
                    where m.d >= i.d and (u.d is null or m.d > u.d)));
$$;
grant execute on function public.numeros_conquistas(uuid) to anon, authenticated;

-- 3) Reuniões: vou / não vou (com justificativa) -------------------------
create table if not exists public.evento_respostas (
  evento_id     uuid not null references public.eventos(id) on delete cascade,
  coroinha_id   uuid not null references public.coroinhas(id) on delete cascade,
  vai           boolean not null,
  justificativa text,
  respondido_em timestamptz not null default now(),
  primary key (evento_id, coroinha_id),
  constraint evento_respostas_justifica check (vai or length(btrim(coalesce(justificativa, ''))) >= 5)
);
alter table public.evento_respostas enable row level security;
drop policy if exists "respostas: equipe e o próprio veem" on public.evento_respostas;
create policy "respostas: equipe e o próprio veem" on public.evento_respostas for select to authenticated
  using (public.eh_equipe_ativa() or coroinha_id = public.meu_coroinha_id());
drop policy if exists "respostas: equipe apaga" on public.evento_respostas;
create policy "respostas: equipe apaga" on public.evento_respostas for delete to authenticated
  using (public.eh_equipe_ativa());
-- o coroinha grava só pela função abaixo

create or replace function public.responder_evento(p_evento_id uuid, p_vai boolean, p_justificativa text default null) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_eu  uuid := meu_coroinha_id();
  v_ini timestamptz;
  v_j   text := nullif(left(btrim(coalesce(p_justificativa, '')), 300), '');
begin
  if v_eu is null then return json_build_object('ok', false, 'erro', 'Entre na sua conta de novo.'); end if;
  select inicio into v_ini from eventos where id = p_evento_id;
  if not found then return json_build_object('ok', false, 'erro', 'Essa reunião não existe mais.'); end if;
  if v_ini <= now() then return json_build_object('ok', false, 'erro', 'A reunião já começou. Fale com a equipe.'); end if;
  if not coalesce(p_vai, false) and length(coalesce(v_j, '')) < 5 then
    return json_build_object('ok', false, 'erro', 'Escreva o motivo de não poder ir.');
  end if;
  insert into evento_respostas (evento_id, coroinha_id, vai, justificativa, respondido_em)
  values (p_evento_id, v_eu, coalesce(p_vai, false), case when p_vai then null else v_j end, now())
  on conflict (evento_id, coroinha_id) do update
    set vai = excluded.vai, justificativa = excluded.justificativa, respondido_em = now();
  return json_build_object('ok', true);
end $$;
revoke execute on function public.responder_evento(uuid, boolean, text) from public, anon;
grant execute on function public.responder_evento(uuid, boolean, text) to authenticated;

-- 4) As medalhas vão subir de uma vez (missas da escala passaram a contar):
-- recomeça os níveis guardados para a função "medalhas" não mandar uma
-- enxurrada de "medalha nova". Na próxima rodada ela só guarda, sem avisar.
delete from public.medalhas_niveis;

commit;

-- Para conferir:
--   select * from public.missas_inscritas() limit 20;
--   select e.titulo, c.nome, r.vai, r.justificativa from public.evento_respostas r
--     join public.eventos e on e.id = r.evento_id join public.coroinhas c on c.id = r.coroinha_id;
