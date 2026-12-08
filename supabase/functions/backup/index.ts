// Edge Function "backup": copia as tabelas do site para um arquivo JSON no
// armazenamento "backups" (privado: só o dev baixa, na aba Dev).
// Precisa do supabase/reunioes-backup.sql rodado antes.
//
// Ações (corpo JSON { acao }):
//   semanal → chamada pelo relógio do banco toda segunda às 3h (com o segredo
//             da tabela push_config)
//   agora   → "Fazer backup agora" na aba Dev (só o dev)
// Guarda os 12 backups mais novos e apaga os mais antigos.
//
// Como publicar: Supabase → Edge Functions → Deploy a new function → Via Editor →
// nome "backup" → colar este arquivo inteiro → Deploy.

import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-segredo',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const TABELAS = [
  'coroinhas', 'historico_funcoes', 'escala_inscricoes', 'escala_especial', 'escala_especial_inscricoes',
  'lista_espera', 'faltas', 'avisos', 'eventos', 'evento_presencas', 'trocas', 'coroinha_prefs',
  'perfis', 'historico_alteracoes',
];
const GUARDAR = 12;

function resposta(status: number, corpo: unknown) {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});

// Lê a tabela inteira, de 1000 em 1000 linhas
async function lerTabela(nome: string): Promise<unknown[] | null> {
  const linhas: unknown[] = [];
  for (let de = 0; ; de += 1000) {
    const { data, error } = await admin.from(nome).select('*').range(de, de + 999);
    if (error) return null; // tabela que ainda não existe: fica de fora
    linhas.push(...(data ?? []));
    if (!data || data.length < 1000) return linhas;
  }
}

async function fazerBackup() {
  const tabelas: Record<string, unknown[]> = {};
  const contagem: Record<string, number> = {};
  for (const t of TABELAS) {
    const linhas = await lerTabela(t);
    if (linhas) { tabelas[t] = linhas; contagem[t] = linhas.length; }
  }
  const agora = new Date();
  const br = new Date(agora.getTime() - 3 * 3600_000).toISOString(); // horário de Brasília
  const nome = 'backup-' + br.slice(0, 10) + '_' + br.slice(11, 16).replace(':', 'h') + '.json';
  const corpo = JSON.stringify({ criado_em: agora.toISOString(), contagem, tabelas });
  const { error } = await admin.storage.from('backups')
    .upload(nome, new Blob([corpo], { type: 'application/json' }), { upsert: true, contentType: 'application/json' });
  if (error) throw new Error('Não consegui salvar o backup: ' + error.message);

  // apaga os mais antigos
  const { data: lista } = await admin.storage.from('backups').list('', { limit: 1000, sortBy: { column: 'name', order: 'desc' } });
  const velhos = (lista ?? []).filter((f) => f.name.startsWith('backup-')).slice(GUARDAR).map((f) => f.name);
  if (velhos.length) await admin.storage.from('backups').remove(velhos);
  return { nome, contagem, tamanho: corpo.length };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta(405, { erro: 'Use POST.' });

  try {
    const b = await req.json().catch(() => ({}));
    if (b.acao === 'semanal') {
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
    return resposta(200, { ok: true, ...(await fazerBackup()) });
  } catch (e) {
    return resposta(500, { erro: 'Erro no servidor: ' + (e instanceof Error ? e.message : String(e)) });
  }
});
