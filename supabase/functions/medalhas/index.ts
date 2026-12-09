// Edge Function "medalhas": calcula as medalhas de todos os coroinhas, guarda o
// nível de cada uma (tabela medalhas_niveis) e avisa no celular quem subiu.
// Precisa do supabase/medalhas.sql rodado antes.
//
// Ações (corpo JSON { acao }):
//   diario → chamada pelo relógio do banco todo dia às 22h (com o segredo da tabela push_config)
//   agora  → o dev pode chamar para testar (logado na aba Equipe)
// Na primeira vez só guarda os níveis, sem avisar ninguém.
//
// IMPORTANTE: as regras abaixo são as mesmas de calcularMedalhas() no index.html.
// Mudou lá (níveis, medalhas, funções), mude aqui também.
//
// Como publicar: Supabase → Edge Functions → Deploy a new function → Via Editor →
// nome "medalhas" → colar este arquivo inteiro → Deploy.

import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-segredo',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
function resposta(status: number, corpo: unknown) {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}
const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});

// ---- mesmas regras do site ----
const MISSAS = ['Sábado 17h', 'Domingo 7h', 'Domingo 9h', 'Domingo 17h'];
const EQ_FUNCOES = ['Cruz', 'Ambão', 'Vela', 'Carrilhão', 'Pasta', 'Sino de trás', 'Purificação', 'Cofres', 'Patena', 'Ofertório', 'Cerimonário', 'Turíbulo', 'Naveta'];
const CARGOS_EQUIPE = ['equipe', 'coordenador', 'vice-coordenador', 'vice coordenador', 'cerimonário', 'cerimonario'];
type Pessoa = { sexo: string | null; equipe: boolean; idade: number | null };
const REGRAS: Record<string, (p: Pessoa) => boolean> = {
  'Cerimonário': (p) => p.sexo === 'M' && p.equipe,
  'Turíbulo': (p) => p.sexo === 'M' && p.equipe,
  'Cruz': (p) => p.sexo === 'M',
  'Naveta': (p) => p.sexo === 'M',
  'Vela': (p) => p.sexo === 'F',
  'Patena': (p) => p.idade == null || p.idade >= 10,
};

type Coroinha = { id: string; nome: string; sexo: string | null; cargo: string | null; data_nascimento: string | null };
type Hist = { coroinha_id: string; funcao: string | null; horario: string; data_missa: string };

function hojeBR() { return new Date(Date.now() - 3 * 3600_000).toISOString().slice(0, 10); }
// Temporada = ano litúrgico: começa no sábado (missa da vigília) antes do 1º domingo do Advento
function temporadaAtual(hoje: string) {
  const y = +hoje.slice(0, 4);
  const inicio = (a: number) => { const d3 = new Date(Date.UTC(a, 11, 3)); return new Date(d3.getTime() - (d3.getUTCDay() + 1) * 864e5).toISOString().slice(0, 10); };
  return hoje >= inicio(y) ? { ano: y + 1, desde: inicio(y) } : { ano: y, desde: inicio(y - 1) };
}
function idade(nasc: string | null) {
  if (!nasc) return null;
  const [y, m, d] = nasc.slice(0, 10).split('-').map(Number);
  const [hy, hm, hd] = hojeBR().split('-').map(Number);
  return hy - y - (hm < m || (hm === m && hd < d) ? 1 : 0);
}
// sexta-feira da semana da missa (como getSemanaKey do site, ao meio-dia)
function semanaDe(data: string) {
  const d = new Date(data + 'T12:00:00Z');
  const dow = d.getUTCDay();
  const diff = dow === 5 ? 7 : (dow - 5 + 7) % 7;
  return new Date(d.getTime() - diff * 864e5).toISOString().slice(0, 10);
}

function calcular(c: Coroinha, hist: Hist[], reunioes: number, ultimaFalta: string | null, inicioFaltas: string) {
  const missas = new Map<string, { data: string; horario: string }>();
  hist.forEach((h) => { if (h.data_missa) missas.set(h.data_missa + '|' + h.horario, { data: h.data_missa, horario: h.horario }); });
  const lista = [...missas.values()];
  const total = lista.length;

  const semanas = [...new Set(lista.map((m) => semanaDe(m.data)))].sort();
  let seq = 0, atual = 0, ant: string | null = null;
  for (const s of semanas) {
    atual = ant && Math.round((Date.parse(s) - Date.parse(ant)) / 864e5) === 7 ? atual + 1 : 1;
    seq = Math.max(seq, atual); ant = s;
  }

  const porMes: Record<string, Set<string>> = {};
  lista.forEach((m) => { if (MISSAS.includes(m.horario)) (porMes[m.data.slice(0, 7)] ??= new Set()).add(m.horario); });
  const rodizio = Object.values(porMes).filter((s) => s.size === MISSAS.length).length;

  const contaFuncao: Record<string, number> = {};
  hist.forEach((h) => (h.funcao || '').split(',').map((f) => f.trim()).filter((f) => f && f !== 'Sem-função')
    .forEach((f) => { contaFuncao[f] = (contaFuncao[f] || 0) + 1; }));
  const pessoa: Pessoa = {
    sexo: c.sexo || null, idade: idade(c.data_nascimento),
    equipe: !!(c.cargo && CARGOS_EQUIPE.some((k) => c.cargo!.toLowerCase().includes(k))),
  };
  const possiveis = EQ_FUNCOES.filter((f) => (REGRAS[f] ? REGRAS[f](pessoa) : true) || contaFuncao[f]);
  const feitas = possiveis.filter((f) => contaFuncao[f]).length;
  const P = Math.max(possiveis.length, 1);
  const nivVersatil = [0.2, 0.4, 0.6, 0.8, 1].map((x) => Math.ceil(P * x));
  for (let i = 1; i < 5; i++) if (nivVersatil[i] <= nivVersatil[i - 1]) nivVersatil[i] = nivVersatil[i - 1] + 1;
  const vezesFav = Math.max(0, ...Object.values(contaFuncao));

  const especiais = lista.filter((m) => !MISSAS.includes(m.horario)).length;
  const temporada = temporadaAtual(hojeBR());
  const noAno = lista.filter((m) => m.data >= temporada.desde).length;
  const primeira = lista.map((m) => m.data).sort()[0];
  const meses = primeira ? Math.max(0, Math.floor((Date.now() - Date.parse(primeira + 'T12:00:00Z')) / (30.44 * 864e5))) : 0;
  const semFaltas = lista.filter((m) => m.data >= inicioFaltas && (!ultimaFalta || m.data > ultimaFalta)).length;

  const m = (medalha: string, nome: string, valor: number, niveis: number[]) =>
    ({ medalha, nome, nivel: niveis.filter((n) => valor >= n).length });
  return [
    m('igreja', 'Fiel', total, [5, 15, 30, 60, 100]),
    m('rodizio', 'Rodízio', rodizio, [1, 2, 4, 6, 10]),
    m('chama', 'Em chamas', seq, [2, 4, 8, 12, 20]),
    m('versatil', 'Versátil', feitas, nivVersatil),
    m('alvo', 'Especialista', vezesFav, [5, 10, 20, 35, 50]),
    m('calice', 'Celebrações', especiais, [1, 5, 15, 30, 50]),
    m('calendario', 'Temporada ' + temporada.ano, noAno, [5, 12, 24, 36, 48]),
    m('pessoas', 'Sempre presente', reunioes, [1, 3, 5, 8, 12]),
    m('escudo', 'Compromisso', semFaltas, [5, 10, 20, 35, 50]),
    m('veterano', 'Veterano', meses, [3, 6, 12, 24, 36]),
  ];
}

// Lê a tabela inteira, de 1000 em 1000 linhas
async function tudo<T>(tabela: string, colunas: string): Promise<T[]> {
  const out: T[] = [];
  for (let de = 0; ; de += 1000) {
    const { data, error } = await admin.from(tabela).select(colunas).range(de, de + 999);
    if (error) { if (/does not exist|schema cache/i.test(error.message)) return out; throw new Error(tabela + ': ' + error.message); }
    out.push(...((data ?? []) as T[]));
    if (!data || data.length < 1000) return out;
  }
}

// Missas da escala sem função registrada e sem falta (função missas_inscritas do banco)
async function inscritas(): Promise<Hist[]> {
  const out: Hist[] = [];
  for (let de = 0; ; de += 1000) {
    const { data, error } = await admin.rpc('missas_inscritas', {}).range(de, de + 999);
    if (error) { console.error('missas_inscritas', error.message); return out; } // SQL ainda não rodado
    out.push(...((data ?? []) as { coroinha_id: string; data_missa: string; horario: string }[]).map((m) => ({ ...m, funcao: null })));
    if (!data || data.length < 1000) return out;
  }
}

async function rodar() {
  const [cors, hist, pres, faltas, salvos, daEscala] = await Promise.all([
    tudo<Coroinha>('coroinhas', 'id,nome,sexo,cargo,data_nascimento'),
    tudo<Hist>('historico_funcoes', 'coroinha_id,funcao,horario,data_missa'),
    tudo<{ coroinha_id: string }>('evento_presencas', 'coroinha_id'),
    tudo<{ coroinha_id: string; data_missa: string }>('faltas', 'coroinha_id,data_missa'),
    tudo<{ coroinha_id: string; medalha: string; nivel: number }>('medalhas_niveis', 'coroinha_id,medalha,nivel'),
    inscritas(),
  ]);
  const histPor: Record<string, Hist[]> = {};
  hist.forEach((h) => (histPor[h.coroinha_id] ??= []).push(h));
  daEscala.forEach((h) => (histPor[h.coroinha_id] ??= []).push(h));
  const reunioes: Record<string, number> = {};
  pres.forEach((p) => { reunioes[p.coroinha_id] = (reunioes[p.coroinha_id] || 0) + 1; });
  const ultFalta: Record<string, string> = {};
  faltas.forEach((f) => { const d = String(f.data_missa).slice(0, 10); if (!ultFalta[f.coroinha_id] || d > ultFalta[f.coroinha_id]) ultFalta[f.coroinha_id] = d; });
  // Compromisso só conta a partir do dia em que a equipe começou a marcar faltas
  const inicioFaltas = faltas.map((f) => String(f.data_missa).slice(0, 10)).sort()[0] || hojeBR();
  const antes: Record<string, Record<string, number>> = {};
  salvos.forEach((s) => { (antes[s.coroinha_id] ??= {})[s.medalha] = s.nivel; });
  const primeiraVez = salvos.length === 0;

  const agora = new Date().toISOString();
  const linhas: Record<string, unknown>[] = [];
  const avisos: { coroinha_ids: string[]; todos?: boolean; titulo: string; corpo: string; url: string }[] = [];
  for (const c of cors) {
    const meus = antes[c.id] || {};
    const subiram: string[] = [];
    for (const md of calcular(c, histPor[c.id] || [], reunioes[c.id] || 0, ultFalta[c.id] || null, inicioFaltas)) {
      const velho = meus[md.medalha];
      if (velho === md.nivel) continue;
      const subiu = velho !== undefined && md.nivel > velho;
      if (subiu) subiram.push(md.nome);
      linhas.push({ coroinha_id: c.id, medalha: md.medalha, nome: md.nome, nivel: md.nivel, atualizado_em: agora,
        ...(subiu ? { subiu_em: agora } : {}) });
    }
    if (subiram.length && !primeiraVez) {
      const primeiro = c.nome.split(' ')[0];
      avisos.push({
        coroinha_ids: [c.id], todos: false,
        titulo: '🏅 ' + primeiro + ', medalha nova!',
        corpo: (subiram.length === 1 ? 'A sua medalha ' + subiram[0] + ' subiu' : 'As suas medalhas ' + subiram.slice(0, -1).join(', ') + ' e ' + subiram.at(-1) + ' subiram')
          + ' de nível. Toque para ver!',
        url: './?ficha=' + c.id,
      });
    }
  }
  // grava separado quem subiu (com subiu_em) e quem só mudou, para não apagar o subiu_em antigo
  for (let i = 0; i < linhas.length; i += 500) {
    const parte = linhas.slice(i, i + 500);
    for (const grupo of [parte.filter((l) => 'subiu_em' in l), parte.filter((l) => !('subiu_em' in l))]) {
      if (!grupo.length) continue;
      const { error } = await admin.from('medalhas_niveis').upsert(grupo, { onConflict: 'coroinha_id,medalha' });
      if (error) throw new Error('medalhas_niveis: ' + error.message);
    }
  }
  // começo da Temporada (sábado do Advento): avisa que a retrospectiva da anterior está pronta
  const temp = temporadaAtual(hojeBR());
  if (hojeBR() === temp.desde && !primeiraVez) {
    avisos.push({ coroinha_ids: [], todos: true, titulo: '✨ Retrospectiva da Temporada ' + (temp.ano - 1),
      corpo: 'Começou o Advento! Veja quantas missas você serviu no último ano e compartilhe. Obrigado por servir!',
      url: './?abrir=eu' } as typeof avisos[number]);
  }
  // a função "avisos-push" manda estes avisos em até 5 minutos (fila do contas-extras.sql)
  if (avisos.length) {
    const { error } = await admin.from('push_avisos_fila').insert(avisos);
    if (error) console.error('push_avisos_fila', error.message);
  }
  return { coroinhas: cors.length, mudancas: linhas.length, avisos: avisos.length, primeira_vez: primeiraVez };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta(405, { erro: 'Use POST.' });
  try {
    const b = await req.json().catch(() => ({}));
    if (b.acao === 'diario') {
      const { data: cfg } = await admin.from('push_config').select('segredo').eq('id', 1).single();
      if (!cfg || req.headers.get('x-segredo') !== cfg.segredo) return resposta(403, { erro: 'Sem permissão.' });
    } else if (b.acao === 'agora') {
      const token = (req.headers.get('Authorization') ?? '').replace('Bearer ', '');
      const { data: { user } } = await admin.auth.getUser(token);
      if (!user) return resposta(401, { erro: 'Sua sessão expirou. Entre de novo.' });
      const { data: eu } = await admin.from('perfis').select('papel, ativo').eq('user_id', user.id).single();
      if (!eu || eu.papel !== 'dev' || !eu.ativo) return resposta(403, { erro: 'Só o dev pode fazer isso.' });
    } else {
      return resposta(400, { erro: 'Ação desconhecida.' });
    }
    return resposta(200, { ok: true, ...(await rodar()) });
  } catch (e) {
    return resposta(500, { erro: 'Erro no servidor: ' + (e instanceof Error ? e.message : String(e)) });
  }
});
