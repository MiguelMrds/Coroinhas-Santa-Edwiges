-- =====================================================================
-- Contas dos coroinhas: extras (dezembro/2026). Rodar depois do
-- contas-coroinhas.sql. Depois publique de novo as Edge Functions
-- "contas-coroinha" e "avisos-push".
--
-- SQL Editor → colar tudo → Run. Pode rodar de novo sem estragar nada.
--
-- O que faz:
--   1. Esqueci a senha: o dev gera um código na aba Dev (a Edge Function
--      faz isso); o coroinha entra com ele e cria uma senha nova.
--   2. Aviso para os devs quando um coroinha cria a conta.
--   3. Desistir sem data de nascimento quando está logado (desistir_logado).
--   4. Missas preferidas: o coroinha marca os horários que costuma poder;
--      recebe aviso quando sobram vagas nelas; a equipe vê quem prefere.
--   5. Pedir troca: depois que as inscrições fecham, quem não pode ir pede
--      troca; os outros recebem aviso e quem aceitar fica no lugar (e com a
--      função, se já tiver sido definida).
--   6. Aviso de feliz aniversário (8h do dia).
--   7. Mural: aviso publicado com "mandar notificação" chega no celular de todos.
--
-- Atenção: este arquivo troca a função "desistir" do melhorias.sql (a mesma
-- regra). Se rodar o melhorias.sql de novo, rode este depois.
-- =====================================================================

begin;

-- 1) Fila de avisos avulsos (para contas da equipe e/ou coroinhas) --------
create table if not exists public.push_avisos_fila (
  id           bigint generated always as identity primary key,
  user_ids     uuid[] not null default '{}',
  coroinha_ids uuid[] not null default '{}',
  titulo       text not null,
  corpo        text not null,
  url          text,
  criado_em    timestamptz not null default now()
);
alter table public.push_avisos_fila add column if not exists todos boolean not null default false; -- todos os coroinhas
alter table public.push_avisos_fila enable row level security;

-- Aviso do mural publicado com "mandar notificação": vai para o celular de todos os coroinhas
alter table public.avisos add column if not exists notificar boolean not null default false;
create or replace function public.notificar_aviso_mural() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.notificar then
    insert into push_avisos_fila (todos, titulo, corpo, url)
    values (true, '📢 Aviso da coordenação',
            case when length(new.texto) > 220 then left(new.texto, 217) || '...' else new.texto end,
            './?abrir=mural');
  end if;
  return null;
end $$;
drop trigger if exists avisos_notificar on public.avisos;
create trigger avisos_notificar after insert on public.avisos
  for each row execute function public.notificar_aviso_mural();

-- 2) Devs avisados quando um coroinha cria a conta ------------------------
create or replace function public.avisar_conta_nova() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_nome text; v_devs uuid[];
begin
  if new.papel = 'coroinha' and new.coroinha_id is not null
     and (tg_op = 'INSERT' or old.coroinha_id is distinct from new.coroinha_id) then
    select nome into v_nome from coroinhas where id = new.coroinha_id;
    select array_agg(user_id) into v_devs from perfis where papel = 'dev' and ativo;
    if v_devs is not null then
      insert into push_avisos_fila (user_ids, titulo, corpo, url)
      values (v_devs, '📲 Conta nova: ' || coalesce(v_nome, 'coroinha'),
              coalesce(v_nome, 'Um coroinha') || ' criou a conta no site. Se não foi ele(a), apague a conta na aba Dev.',
              './');
    end if;
  end if;
  return null;
end $$;
drop trigger if exists perfis_conta_nova on public.perfis;
create trigger perfis_conta_nova after insert or update of coroinha_id on public.perfis
  for each row execute function public.avisar_conta_nova();

-- 3) Desistir: a mesma regra do melhorias.sql, agora também para quem está logado
create or replace function public.desistir_interno(
  p_coroinha_id uuid, p_inscricao_id uuid, p_espera_id uuid
) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_semana text;
  v_esc    public.escala_especial;
  v_eq     boolean;
begin
  if p_espera_id is not null then
    delete from lista_espera where id = p_espera_id and coroinha_id = p_coroinha_id;
    if not found then return json_build_object('ok', false, 'erro', 'Você não está mais nessa lista.'); end if;
    return json_build_object('ok', true);
  end if;

  -- missa da semana?
  select semana_key::text, is_equipe into v_semana, v_eq
    from escala_inscricoes where id = p_inscricao_id and coroinha_id = p_coroinha_id;
  if found then
    if v_eq then return json_build_object('ok', false, 'erro', 'Quem foi colocado pela equipe precisa falar com a equipe.'); end if;
    if semana_aberta_agora() is distinct from v_semana then
      return json_build_object('ok', false, 'erro', 'O prazo para desistir acabou. Peça uma troca ou fale com a equipe.');
    end if;
    delete from escala_inscricoes where id = p_inscricao_id;  -- o gatilho chama o próximo da lista de espera
    return json_build_object('ok', true);
  end if;

  -- outra missa?
  select e.* into v_esc
    from escala_especial_inscricoes i join escala_especial e on e.id = i.escala_especial_id
   where i.id = p_inscricao_id and i.coroinha_id = p_coroinha_id;
  if not found then return json_build_object('ok', false, 'erro', 'Inscrição não encontrada.'); end if;
  select is_equipe into v_eq from escala_especial_inscricoes where id = p_inscricao_id;
  if v_eq then return json_build_object('ok', false, 'erro', 'Quem foi colocado pela equipe precisa falar com a equipe.'); end if;
  if not especial_aberta(v_esc) then
    return json_build_object('ok', false, 'erro', 'O prazo para desistir acabou. Fale com a equipe.');
  end if;
  delete from escala_especial_inscricoes where id = p_inscricao_id;
  return json_build_object('ok', true);
end $$;
revoke execute on function public.desistir_interno(uuid, uuid, uuid) from public, anon, authenticated;

-- Sem conta: confirma pela data de nascimento (como antes)
create or replace function public.desistir(
  p_coroinha_id uuid,
  p_nascimento date,
  p_inscricao_id uuid default null,
  p_espera_id uuid default null
) returns json
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from coroinhas
                 where id = p_coroinha_id and data_nascimento is not null
                   and data_nascimento::text = p_nascimento::text) then
    return json_build_object('ok', false, 'erro', 'A data de nascimento não confere com o cadastro.');
  end if;
  return desistir_interno(p_coroinha_id, p_inscricao_id, p_espera_id);
end $$;

-- Logado na conta: não precisa da data
create or replace function public.desistir_logado(p_inscricao_id uuid default null, p_espera_id uuid default null) returns json
language plpgsql security definer set search_path = public as $$
declare v_eu uuid := meu_coroinha_id();
begin
  if v_eu is null then return json_build_object('ok', false, 'erro', 'Entre na sua conta de novo.'); end if;
  return desistir_interno(v_eu, p_inscricao_id, p_espera_id);
end $$;
revoke execute on function public.desistir_logado(uuid, uuid) from public, anon;
grant execute on function public.desistir_logado(uuid, uuid) to authenticated;

-- 4) Preferências: missas preferidas e mais dois tipos de aviso ----------
alter table public.coroinha_prefs add column if not exists horarios     text[] not null default '{}';
alter table public.coroinha_prefs add column if not exists aviso_vagas  boolean not null default true;
alter table public.coroinha_prefs add column if not exists aviso_trocas boolean not null default true;

-- a equipe vê as preferências (para saber quem chamar)
drop policy if exists "prefs: equipe vê" on public.coroinha_prefs;
create policy "prefs: equipe vê" on public.coroinha_prefs for select to authenticated
  using (public.eh_equipe_ativa());

create or replace function public.minhas_preferencias() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object(
    'aviso_abertas', coalesce(p.aviso_abertas, true),
    'aviso_vespera', coalesce(p.aviso_vespera, true),
    'aviso_espera',  coalesce(p.aviso_espera, true),
    'aviso_vagas',   coalesce(p.aviso_vagas, true),
    'aviso_trocas',  coalesce(p.aviso_trocas, true),
    'horarios',      coalesce(p.horarios, '{}'))
  from (select public.meu_coroinha_id() as id) eu
  left join coroinha_prefs p on p.coroinha_id = eu.id
  where eu.id is not null;
$$;

-- liga/desliga um tipo de aviso
create or replace function public.salvar_minha_preferencia(p_chave text, p_valor boolean) returns void
language plpgsql security definer set search_path = public as $$
declare v_eu uuid := meu_coroinha_id();
begin
  if v_eu is null or p_chave not in ('aviso_abertas', 'aviso_vespera', 'aviso_espera', 'aviso_vagas', 'aviso_trocas') then return; end if;
  insert into coroinha_prefs (coroinha_id) values (v_eu) on conflict do nothing;
  execute format('update coroinha_prefs set %I = $1 where coroinha_id = $2', p_chave) using coalesce(p_valor, true), v_eu;
end $$;

-- missas que o coroinha costuma poder
create or replace function public.salvar_meus_horarios(p_horarios text[]) returns void
language sql security definer set search_path = public as $$
  insert into coroinha_prefs (coroinha_id, horarios)
  select public.meu_coroinha_id(),
         array(select distinct h from unnest(coalesce(p_horarios, '{}')) h
                where h in ('Sábado 17h', 'Domingo 7h', 'Domingo 9h', 'Domingo 17h'))
   where public.meu_coroinha_id() is not null
  on conflict (coroinha_id) do update set horarios = excluded.horarios;
$$;

revoke execute on function public.salvar_minha_preferencia(text, boolean) from public, anon;
revoke execute on function public.salvar_meus_horarios(text[]) from public, anon;
grant execute on function public.salvar_minha_preferencia(text, boolean) to authenticated;
grant execute on function public.salvar_meus_horarios(text[]) to authenticated;

-- 5) Trocas ---------------------------------------------------------------
-- Hora de começo de uma missa da semana (horário de Brasília)
create or replace function public.inicio_missa_semanal(p_semana text, p_horario text) returns timestamp
language sql stable as $$
  select p_semana::date + case when p_horario like 'Sábado%' then 1 else 2 end
         + make_time(case p_horario when 'Domingo 7h' then 7 when 'Domingo 9h' then 9 else 17 end, 0, 0);
$$;

create table if not exists public.trocas (
  id            uuid primary key default gen_random_uuid(),
  inscricao_id  uuid not null references public.escala_inscricoes(id) on delete cascade,
  semana_key    text not null,
  horario       text not null,
  de_coroinha   uuid not null references public.coroinhas(id) on delete cascade,
  para_coroinha uuid references public.coroinhas(id) on delete set null,
  status        text not null default 'aberta' check (status in ('aberta', 'aceita', 'cancelada')),
  avisado       boolean not null default false,
  criado_em     timestamptz not null default now(),
  resolvido_em  timestamptz
);
create unique index if not exists trocas_uma_aberta_uk on public.trocas (inscricao_id) where status = 'aberta';
alter table public.trocas enable row level security;
drop policy if exists "trocas: equipe vê" on public.trocas;
create policy "trocas: equipe vê" on public.trocas for select to authenticated using (public.eh_equipe_ativa());

create or replace function public.pedir_troca(p_inscricao_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_eu uuid := meu_coroinha_id();
  v_i  public.escala_inscricoes;
begin
  if v_eu is null then return json_build_object('ok', false, 'erro', 'Entre na sua conta de novo.'); end if;
  select * into v_i from escala_inscricoes where id = p_inscricao_id and coroinha_id = v_eu;
  if not found then return json_build_object('ok', false, 'erro', 'Inscrição não encontrada.'); end if;
  if v_i.is_equipe then return json_build_object('ok', false, 'erro', 'Quem foi colocado pela equipe precisa falar com a equipe.'); end if;
  if semana_aberta_agora() is not distinct from v_i.semana_key::text then
    return json_build_object('ok', false, 'erro', 'As inscrições ainda estão abertas: você pode desistir direto.');
  end if;
  if now() at time zone 'America/Sao_Paulo' >= inicio_missa_semanal(v_i.semana_key::text, v_i.horario) - interval '1 hour' then
    return json_build_object('ok', false, 'erro', 'Está muito perto da missa. Fale com a equipe.');
  end if;
  if exists (select 1 from trocas where inscricao_id = p_inscricao_id and status = 'aberta') then
    return json_build_object('ok', false, 'erro', 'Você já pediu troca desta missa.');
  end if;
  insert into trocas (inscricao_id, semana_key, horario, de_coroinha)
  values (p_inscricao_id, v_i.semana_key::text, v_i.horario, v_eu);
  return json_build_object('ok', true);
end $$;

create or replace function public.cancelar_troca(p_troca_id uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  update trocas set status = 'cancelada', resolvido_em = now()
   where id = p_troca_id and de_coroinha = meu_coroinha_id() and status = 'aberta';
  if not found then return json_build_object('ok', false, 'erro', 'Esse pedido não está mais aberto.'); end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.aceitar_troca(p_troca_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_eu   uuid := meu_coroinha_id();
  v_t    public.trocas;
  v_dia  date;
  v_de   text;
  v_para text;
begin
  if v_eu is null then return json_build_object('ok', false, 'erro', 'Entre na sua conta de novo.'); end if;
  select * into v_t from trocas where id = p_troca_id for update;
  if not found or v_t.status <> 'aberta' then
    return json_build_object('ok', false, 'erro', 'Alguém já aceitou ou o pedido foi cancelado.');
  end if;
  if v_t.de_coroinha = v_eu then return json_build_object('ok', false, 'erro', 'Esse pedido é seu.'); end if;
  if now() at time zone 'America/Sao_Paulo' >= inicio_missa_semanal(v_t.semana_key, v_t.horario) then
    return json_build_object('ok', false, 'erro', 'Essa missa já começou.');
  end if;
  if exists (select 1 from escala_inscricoes where semana_key::text = v_t.semana_key and horario = v_t.horario and coroinha_id = v_eu) then
    return json_build_object('ok', false, 'erro', 'Você já está nessa missa.');
  end if;

  update escala_inscricoes set coroinha_id = v_eu where id = v_t.inscricao_id and coroinha_id = v_t.de_coroinha;
  if not found then
    update trocas set status = 'cancelada', resolvido_em = now() where id = p_troca_id;
    return json_build_object('ok', false, 'erro', 'Essa inscrição não existe mais.');
  end if;
  -- quem aceitou fica com a função (se a equipe já definiu) e sai da lista de espera dessa missa
  v_dia := v_t.semana_key::date + case when v_t.horario like 'Sábado%' then 1 else 2 end;
  update historico_funcoes set coroinha_id = v_eu
   where coroinha_id = v_t.de_coroinha and data_missa::text = to_char(v_dia, 'YYYY-MM-DD') and horario = v_t.horario;
  delete from lista_espera where semana_key = v_t.semana_key and horario = v_t.horario and coroinha_id = v_eu;
  update trocas set status = 'aceita', para_coroinha = v_eu, resolvido_em = now() where id = p_troca_id;

  select nome into v_de from coroinhas where id = v_t.de_coroinha;
  select nome into v_para from coroinhas where id = v_eu;
  insert into push_avisos_fila (coroinha_ids, titulo, corpo, url) values
    (array[v_t.de_coroinha], '✅ Troca feita: ' || v_t.horario,
     coalesce(v_para, 'Alguém') || ' vai no seu lugar. Você não está mais nessa missa.', './?abrir=eu');
  insert into push_avisos_fila (user_ids, titulo, corpo, url) values
    (contas_equipe_da_missa(v_t.semana_key::date, v_t.horario), '🔁 Troca na missa ' || v_t.horario,
     coalesce(v_para, '?') || ' entrou no lugar de ' || coalesce(v_de, '?') || '.', './?abrir=escala-admin');
  return json_build_object('ok', true);
end $$;

-- Pedidos de troca abertos das próximas missas (o site mostra na aba Eu)
create or replace function public.trocas_abertas() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object(
           'id', t.id, 'semana_key', t.semana_key, 'horario', t.horario, 'inscricao_id', t.inscricao_id,
           'de_coroinha', t.de_coroinha, 'nome', c.nome,
           'minha', t.de_coroinha = public.meu_coroinha_id(),
           'ja_estou', exists (select 1 from escala_inscricoes i where i.semana_key::text = t.semana_key
                                 and i.horario = t.horario and i.coroinha_id = public.meu_coroinha_id()))
         order by public.inicio_missa_semanal(t.semana_key, t.horario)), '[]')
    from trocas t join coroinhas c on c.id = t.de_coroinha
   where t.status = 'aberta' and public.meu_coroinha_id() is not null
     and public.inicio_missa_semanal(t.semana_key, t.horario) > now() at time zone 'America/Sao_Paulo';
$$;

revoke execute on function public.pedir_troca(uuid) from public, anon;
revoke execute on function public.cancelar_troca(uuid) from public, anon;
revoke execute on function public.aceitar_troca(uuid) from public, anon;
revoke execute on function public.trocas_abertas() from public, anon;
grant execute on function public.pedir_troca(uuid) to authenticated;
grant execute on function public.cancelar_troca(uuid) to authenticated;
grant execute on function public.aceitar_troca(uuid) to authenticated;
grant execute on function public.trocas_abertas() to authenticated;

-- 6) Avisos destas novidades (a Edge Function "avisos-push" chama junto com avisos_pendentes)
create or replace function public.avisos_contas()
returns table (chave text, titulo text, corpo text, url text, tag text,
               user_ids uuid[], coroinha_ids uuid[], todos_coroinhas boolean)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  t      timestamp := now() at time zone 'America/Sao_Paulo';
  sexta  date := (now() at time zone 'America/Sao_Paulo')::date
                 - ((extract(dow from now() at time zone 'America/Sao_Paulo')::int - 5 + 7) % 7);
  sk     text;
  f      record;
  m      record;
  v_n    int;
  v_chave text;
  v_ids  uuid[];
begin
  sk := to_char(sexta, 'YYYY-MM-DD');

  -- a) avisos avulsos (conta nova, troca feita); os de mais de 1 dia são descartados
  for f in delete from push_avisos_fila returning * loop
    continue when f.criado_em < now() - interval '1 day';
    chave := 'avulso|' || f.id; titulo := f.titulo; corpo := f.corpo; url := f.url; tag := chave;
    user_ids := f.user_ids; coroinha_ids := f.coroinha_ids; todos_coroinhas := f.todos;
    return next;
  end loop;

  -- b) pedidos de troca novos: avisa os coroinhas que não estão nessa missa
  for f in update trocas tr set avisado = true
            where tr.status = 'aberta' and not tr.avisado
        returning tr.id, tr.semana_key, tr.horario, tr.de_coroinha loop
    select array_agg(distinct pc.coroinha_id) into v_ids from push_coroinhas pc
     where pc.coroinha_id is not null and pc.coroinha_id <> f.de_coroinha
       and not exists (select 1 from escala_inscricoes i where i.semana_key::text = f.semana_key
                         and i.horario = f.horario and i.coroinha_id = pc.coroinha_id);
    continue when v_ids is null;
    chave := 'troca|' || f.id;
    titulo := '🔁 Precisa-se de coroinha: ' || f.horario;
    corpo := coalesce((select nome from coroinhas where id = f.de_coroinha), 'Um coroinha')
             || ' não pode ir e pediu troca. Toque para ficar no lugar.';
    url := './?abrir=eu'; tag := chave;
    user_ids := '{}'; coroinha_ids := v_ids; todos_coroinhas := false;
    return next;
  end loop;

  -- c) sábado 10h: missa com vaga sobrando → quem prefere esse horário e ainda não se inscreveu
  if t >= (sexta + 1) + time '10:00' and t < (sexta + 1) + time '15:00' then
    for m in select unnest(array['Sábado 17h', 'Domingo 7h', 'Domingo 9h', 'Domingo 17h']) as hor loop
      select count(*) into v_n from escala_inscricoes i
       where i.semana_key::text = sk and i.horario = m.hor and i.is_equipe is not true;
      continue when v_n >= 7;
      v_chave := sk || '|' || m.hor || '|vagas-cor';
      continue when exists (select 1 from push_enviados e where e.chave = v_chave);
      insert into push_enviados (chave) values (v_chave);
      select array_agg(p.coroinha_id) into v_ids from coroinha_prefs p
       where m.hor = any(p.horarios)
         and not exists (select 1 from escala_inscricoes i where i.semana_key::text = sk and i.horario = m.hor and i.coroinha_id = p.coroinha_id)
         and not exists (select 1 from lista_espera l where l.semana_key = sk and l.horario = m.hor and l.coroinha_id = p.coroinha_id);
      continue when v_ids is null;
      chave := v_chave; titulo := '🙋 Sobrou vaga: ' || m.hor;
      corpo := 'A missa que você costuma servir tem ' || (7 - v_n) || ' vaga' || case when 7 - v_n = 1 then '' else 's' end
               || '. As inscrições fecham hoje às 15h.';
      url := './?abrir=escala'; tag := v_chave;
      user_ids := '{}'; coroinha_ids := v_ids; todos_coroinhas := false;
      return next;
    end loop;
  end if;

  -- d) feliz aniversário (8h)
  if t::time >= time '08:00' then
    for f in select c.id, c.nome from coroinhas c
              where c.data_nascimento is not null
                and to_char(c.data_nascimento, 'MM-DD') = to_char(t, 'MM-DD')
                and exists (select 1 from push_coroinhas pc where pc.coroinha_id = c.id) loop
      v_chave := 'aniv|' || to_char(t, 'YYYY') || '|' || f.id;
      continue when exists (select 1 from push_enviados e where e.chave = v_chave);
      insert into push_enviados (chave) values (v_chave);
      chave := v_chave; titulo := '🎂 Feliz aniversário, ' || split_part(f.nome, ' ', 1) || '!';
      corpo := 'Toda a equipe dos coroinhas da Santa Edwiges deseja um dia abençoado. Parabéns!';
      url := './?abrir=eu'; tag := v_chave;
      user_ids := '{}'; coroinha_ids := array[f.id]; todos_coroinhas := false;
      return next;
    end loop;
  end if;
end $$;
revoke execute on function public.avisos_contas() from public, anon, authenticated;

commit;

-- Para conferir:
--   select * from public.trocas order by criado_em desc;
--   select * from public.coroinha_prefs;
