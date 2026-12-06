-- =====================================================================
-- Melhorias do site dos coroinhas (dezembro/2026)
-- Rodar UMA vez no Supabase: SQL Editor → colar tudo → Run.
-- Pode rodar de novo sem estragar nada (tudo é "se não existir" / "substituir").
--
-- O que faz:
--   1. Tabelas novas: avisos (mural), faltas (presença), lista_espera.
--   2. Funções que o site chama para inscrever e desistir (conferem prazo,
--      limite de vagas e data de nascimento direto no banco).
--   3. Quando alguém sai de uma missa cheia, o primeiro da lista de espera
--      entra sozinho.
--   4. Permissões: visitante só lê e se inscreve/desiste pelas funções acima;
--      todo o resto (cadastrar, apagar, funções, escalas) só com login da equipe.
-- =====================================================================

begin;

-- 0) Confere se os ids são uuid (o resto do arquivo depende disso)
do $$
begin
  if (select data_type from information_schema.columns
       where table_schema = 'public' and table_name = 'coroinhas' and column_name = 'id') <> 'uuid'
  or (select data_type from information_schema.columns
       where table_schema = 'public' and table_name = 'escala_especial' and column_name = 'id') <> 'uuid' then
    raise exception 'Os ids não são do tipo uuid. Nada foi alterado.';
  end if;
end $$;

-- 1) Tabelas novas ------------------------------------------------------

create table if not exists public.avisos (
  id         uuid primary key default gen_random_uuid(),
  texto      text not null,
  criado_em  timestamptz not null default now(),
  expira_em  timestamptz
);

create table if not exists public.faltas (
  id          uuid primary key default gen_random_uuid(),
  coroinha_id uuid not null references public.coroinhas(id) on delete cascade,
  data_missa  date not null,
  horario     text not null,
  criado_em   timestamptz not null default now(),
  unique (coroinha_id, data_missa, horario)
);

create table if not exists public.lista_espera (
  id                 uuid primary key default gen_random_uuid(),
  coroinha_id        uuid not null references public.coroinhas(id) on delete cascade,
  semana_key         text,          -- missas da semana
  horario            text,
  escala_especial_id uuid references public.escala_especial(id) on delete cascade, -- outras missas
  created_at         timestamptz not null default now(),
  check ((semana_key is null) <> (escala_especial_id is null))
);
create unique index if not exists lista_espera_semanal_uk
  on public.lista_espera (semana_key, horario, coroinha_id) where escala_especial_id is null;
create unique index if not exists lista_espera_especial_uk
  on public.lista_espera (escala_especial_id, coroinha_id) where escala_especial_id is not null;

-- 2) Funções ------------------------------------------------------------

-- Semana com inscrições abertas agora (sexta 15h → sábado 15h, Brasília).
-- Devolve a sexta da semana ('AAAA-MM-DD') ou null se estiver fechado.
create or replace function public.semana_aberta_agora() returns text
language sql stable as $$
  select case
    when extract(dow from t) = 5 and t::time >= '15:00' then to_char(t::date, 'YYYY-MM-DD')
    when extract(dow from t) = 6 and t::time <  '15:00' then to_char(t::date - 1, 'YYYY-MM-DD')
  end
  from (select now() at time zone 'America/Sao_Paulo' as t) s;
$$;

-- Mesma regra do site para Outras Missas: aberta dentro da janela abre_em → fecha_em
create or replace function public.especial_aberta(e public.escala_especial) returns boolean
language sql stable as $$
  select case
    when e.abre_em is not null and e.fecha_em is not null then now() >= e.abre_em and now() < e.fecha_em
    else coalesce(e.aberta, false)
  end;
$$;

-- Inscreve na missa. Se estiver cheia, coloca na lista de espera.
-- Semanal: passe p_semana_key e p_horario. Outra missa: passe p_escala_especial_id.
create or replace function public.inscrever(
  p_coroinha_id uuid,
  p_semana_key text default null,
  p_horario text default null,
  p_escala_especial_id uuid default null
) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_esc  public.escala_especial;
  v_qtd  int;
  v_pos  int;
begin
  if not exists (select 1 from coroinhas where id = p_coroinha_id) then
    return json_build_object('ok', false, 'erro', 'Coroinha não encontrado.');
  end if;

  if p_escala_especial_id is null then
    -- ---------- missa da semana ----------
    if p_horario is null or p_horario not in ('Sábado 17h', 'Domingo 7h', 'Domingo 9h', 'Domingo 17h') then
      return json_build_object('ok', false, 'erro', 'Missa inválida.');
    end if;
    if semana_aberta_agora() is distinct from p_semana_key then
      return json_build_object('ok', false, 'erro', 'Inscrições encerradas.');
    end if;
    -- uma inscrição por vez nesta missa (evita passar do limite)
    perform pg_advisory_xact_lock(hashtext('semanal|' || p_semana_key || '|' || p_horario));

    if exists (select 1 from escala_inscricoes
               where semana_key::text = p_semana_key and horario = p_horario and coroinha_id = p_coroinha_id) then
      return json_build_object('ok', false, 'erro', 'Você já está inscrito(a) nesta missa.');
    end if;
    if exists (select 1 from lista_espera
               where semana_key = p_semana_key and horario = p_horario and coroinha_id = p_coroinha_id) then
      return json_build_object('ok', false, 'erro', 'Você já está na lista de espera desta missa.');
    end if;

    select count(*) into v_qtd from escala_inscricoes
     where semana_key::text = p_semana_key and horario = p_horario and is_equipe is not true;
    if v_qtd < 7 then
      insert into escala_inscricoes (semana_key, horario, coroinha_id, is_equipe)
      values (p_semana_key::date, p_horario, p_coroinha_id, false);
      return json_build_object('ok', true, 'status', 'inscrito');
    end if;

    insert into lista_espera (semana_key, horario, coroinha_id) values (p_semana_key, p_horario, p_coroinha_id);
    select count(*) into v_pos from lista_espera where semana_key = p_semana_key and horario = p_horario;
    return json_build_object('ok', true, 'status', 'espera', 'posicao', v_pos);
  end if;

  -- ---------- outra missa ----------
  select * into v_esc from escala_especial where id = p_escala_especial_id;
  if not found then
    return json_build_object('ok', false, 'erro', 'Missa não encontrada.');
  end if;
  if not especial_aberta(v_esc) then
    return json_build_object('ok', false, 'erro', 'Inscrições encerradas.');
  end if;
  perform pg_advisory_xact_lock(hashtext('especial|' || p_escala_especial_id::text));

  if exists (select 1 from escala_especial_inscricoes
             where escala_especial_id = p_escala_especial_id and coroinha_id = p_coroinha_id) then
    return json_build_object('ok', false, 'erro', 'Você já está inscrito(a) nesta missa.');
  end if;
  if exists (select 1 from lista_espera
             where escala_especial_id = p_escala_especial_id and coroinha_id = p_coroinha_id) then
    return json_build_object('ok', false, 'erro', 'Você já está na lista de espera desta missa.');
  end if;

  select count(*) into v_qtd from escala_especial_inscricoes
   where escala_especial_id = p_escala_especial_id and is_equipe is not true;
  if v_qtd < coalesce(v_esc.limite, 7) then
    insert into escala_especial_inscricoes (escala_especial_id, coroinha_id, is_equipe)
    values (p_escala_especial_id, p_coroinha_id, false);
    return json_build_object('ok', true, 'status', 'inscrito');
  end if;

  insert into lista_espera (escala_especial_id, coroinha_id) values (p_escala_especial_id, p_coroinha_id);
  select count(*) into v_pos from lista_espera where escala_especial_id = p_escala_especial_id;
  return json_build_object('ok', true, 'status', 'espera', 'posicao', v_pos);
end $$;

-- Desiste de uma inscrição (até as inscrições fecharem) ou sai da lista de espera.
-- Confirma a pessoa pela data de nascimento cadastrada.
create or replace function public.desistir(
  p_coroinha_id uuid,
  p_nascimento date,
  p_inscricao_id uuid default null,
  p_espera_id uuid default null
) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_semana text;
  v_esc    public.escala_especial;
  v_eq     boolean;
begin
  if not exists (select 1 from coroinhas
                 where id = p_coroinha_id and data_nascimento is not null
                   and data_nascimento::text = p_nascimento::text) then
    return json_build_object('ok', false, 'erro', 'A data de nascimento não confere com o cadastro.');
  end if;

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
      return json_build_object('ok', false, 'erro', 'O prazo para desistir acabou. Fale com a equipe.');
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

-- Quando uma inscrição é apagada (desistência ou equipe removeu), o primeiro
-- da lista de espera daquela missa entra no lugar.
create or replace function public.promover_lista_espera() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_prox   public.lista_espera;
  v_qtd    int;
  v_limite int;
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
    end if;
  else
    perform pg_advisory_xact_lock(hashtext('especial|' || old.escala_especial_id::text));
    select coalesce(limite, 7) into v_limite from escala_especial where id = old.escala_especial_id;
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
    end if;
  end if;
  return null;
end $$;

drop trigger if exists promover_lista_espera on public.escala_inscricoes;
create trigger promover_lista_espera after delete on public.escala_inscricoes
  for each row execute function public.promover_lista_espera();

drop trigger if exists promover_lista_espera on public.escala_especial_inscricoes;
create trigger promover_lista_espera after delete on public.escala_especial_inscricoes
  for each row execute function public.promover_lista_espera();

grant execute on function public.inscrever(uuid, text, text, uuid) to anon, authenticated;
grant execute on function public.desistir(uuid, date, uuid, uuid) to anon, authenticated;

-- 3) Permissões ---------------------------------------------------------
-- Apaga as regras antigas destas tabelas e cria as novas:
--   * todos podem LER (o site público mostra listas e escalas);
--     faltas e o backup de funções só a equipe lê;
--   * só quem está logado na Equipe pode GRAVAR/APAGAR.
-- Visitantes se inscrevem e desistem só pelas funções inscrever/desistir acima.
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
      execute format('create policy "equipe le" on public.%I for select to authenticated using (true)', t);
    else
      execute format('create policy "todos leem" on public.%I for select using (true)', t);
    end if;
    execute format('create policy "equipe grava" on public.%I for all to authenticated using (true) with check (true)', t);
  end loop;
end $$;

commit;

-- Para conferir depois:
--   select tablename, policyname, cmd, roles from pg_policies where schemaname = 'public' order by 1, 2;
