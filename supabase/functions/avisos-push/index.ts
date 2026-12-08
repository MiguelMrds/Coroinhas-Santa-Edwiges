// Edge Function "avisos-push": avisos no celular para a equipe e para os coroinhas.
// Precisa do supabase/avisos-push.sql rodado antes (e do contas-coroinhas.sql e contas-extras.sql,
// para as preferências, trocas e aniversários).
//
// Ações (corpo JSON { acao }):
//   chave     → devolve a chave pública que o site usa para ativar os avisos
//   teste          → aviso de teste para os celulares de quem está logado (equipe)
//   teste_coroinha → aviso de teste para um celular de coroinha ({ endpoint })
//   verificar      → chamada pelo relógio do banco a cada 5 min (com o segredo da
//                    tabela push_config): manda os avisos pendentes (ver avisos-push.sql)
//
// As chaves dos avisos (VAPID) são criadas sozinhas na primeira vez e ficam na
// tabela push_config, que só esta função consegue ler.
//
// Como publicar: Supabase → Edge Functions → Deploy a new function → Via Editor →
// nome "avisos-push" → colar este arquivo inteiro → Deploy.

import webpush from 'npm:web-push@3.6.7';
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-segredo',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const SITE = 'https://coroinhas-santa-edwiges.netlify.app/';

function resposta(status: number, corpo: unknown) {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
});

type Config = { vapid_publico: string; vapid_privado: string; segredo: string };

async function config(): Promise<Config> {
  const ler = async () => {
    const { data, error } = await admin.from('push_config').select('*').eq('id', 1).single();
    if (error || !data) throw new Error('Rode o supabase/avisos-push.sql no Supabase.');
    return data as Config;
  };
  let c = await ler();
  if (!c.vapid_publico || !c.vapid_privado) {
    const k = webpush.generateVAPIDKeys();
    // "is null": se duas chamadas criarem ao mesmo tempo, fica só a primeira
    await admin.from('push_config').update({ vapid_publico: k.publicKey, vapid_privado: k.privateKey })
      .eq('id', 1).is('vapid_publico', null);
    c = await ler();
  }
  webpush.setVapidDetails(SITE, c.vapid_publico, c.vapid_privado);
  return c;
}

type Sub = { endpoint: string; p256dh: string; auth: string; coroinha_id?: string | null };

// Tipo do aviso, para respeitar o que cada coroinha escolheu receber (tabela coroinha_prefs)
function prefDoAviso(chave: string): string | null {
  if (chave.startsWith('fila|')) return 'aviso_espera';
  if (chave.endsWith('|abertas')) return 'aviso_abertas';
  if (chave.includes('|vespera')) return 'aviso_vespera';
  if (chave.endsWith('|vagas-cor')) return 'aviso_vagas';
  if (chave.startsWith('troca|')) return 'aviso_trocas';
  return null;
}

// Celulares a avisar: contas da equipe, coroinhas escolhidos ou todos os coroinhas.
// O mesmo celular pode estar nas duas listas: recebe uma vez só.
async function celulares(userIds: string[], coroinhaIds: string[], todos: boolean, pref: string | null = null): Promise<Sub[]> {
  const lista: Sub[] = [];
  if (userIds.length) lista.push(...((await admin.from('push_inscricoes').select('*').in('user_id', userIds)).data ?? []));
  let deCoroinhas: Sub[] = [];
  if (todos) deCoroinhas = (await admin.from('push_coroinhas').select('*')).data ?? [];
  else if (coroinhaIds.length) deCoroinhas = (await admin.from('push_coroinhas').select('*').in('coroinha_id', coroinhaIds)).data ?? [];
  if (pref && deCoroinhas.length) {
    // quem desligou esse tipo de aviso na conta não recebe
    const ids = [...new Set(deCoroinhas.map((s) => s.coroinha_id).filter(Boolean))] as string[];
    const { data: desligados } = ids.length
      ? await admin.from('coroinha_prefs').select('coroinha_id').in('coroinha_id', ids).eq(pref, false)
      : { data: [] };
    const fora = new Set((desligados ?? []).map((p) => p.coroinha_id));
    deCoroinhas = deCoroinhas.filter((s) => !s.coroinha_id || !fora.has(s.coroinha_id));
  }
  lista.push(...deCoroinhas);
  return [...new Map(lista.map((s) => [s.endpoint, s])).values()];
}

// Manda para esses celulares; apaga os que não existem mais.
async function enviar(subs: Sub[], aviso: Record<string, string>) {
  let ok = 0;
  await Promise.all(subs.map(async (s) => {
    try {
      await webpush.sendNotification(
        { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
        JSON.stringify(aviso),
        { TTL: 6 * 3600, urgency: 'high' },
      );
      ok++;
    } catch (e) {
      const status = (e as { statusCode?: number }).statusCode;
      if (status === 404 || status === 410) {
        await admin.from('push_inscricoes').delete().eq('endpoint', s.endpoint);
        await admin.from('push_coroinhas').delete().eq('endpoint', s.endpoint);
      }
      else console.error('push falhou', status, e);
    }
  }));
  return ok;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta(405, { erro: 'Use POST.' });

  try {
    const b = await req.json().catch(() => ({}));
    const c = await config();

    switch (b.acao) {
      case 'chave':
        return resposta(200, { ok: true, chave: c.vapid_publico });

      case 'teste': {
        const token = (req.headers.get('Authorization') ?? '').replace('Bearer ', '');
        const { data: { user } } = await admin.auth.getUser(token);
        if (!user) return resposta(401, { erro: 'Entre de novo na aba Equipe.' });
        const n = await enviar(await celulares([user.id], [], false), {
          titulo: '🔔 Avisos ligados', corpo: 'Você vai receber aqui a hora de definir as funções das suas missas.',
          url: './', tag: 'teste',
        });
        return resposta(200, { ok: true, enviados: n });
      }

      case 'teste_coroinha': {
        const { data: subs } = await admin.from('push_coroinhas').select('*').eq('endpoint', String(b.endpoint ?? ''));
        const n = await enviar(subs ?? [], {
          titulo: '🔔 Avisos ligados', corpo: 'Você vai receber aqui quando abrirem as inscrições e na véspera da sua missa.',
          url: './', tag: 'teste',
        });
        return resposta(200, { ok: true, enviados: n });
      }

      case 'verificar': {
        if (req.headers.get('x-segredo') !== c.segredo) return resposta(403, { erro: 'Sem permissão.' });
        const { data: avisos, error } = await admin.rpc('avisos_pendentes');
        if (error) return resposta(400, { erro: error.message });
        // avisos das contas dos coroinhas (contas-extras.sql); sem esse SQL rodado, segue sem eles
        const extras = await admin.rpc('avisos_contas');
        if (extras.error) console.error('avisos_contas', extras.error.message);
        const lista = [...(avisos ?? []), ...(extras.error ? [] : (extras.data ?? []))];
        let n = 0;
        for (const a of lista) {
          const subs = await celulares(a.user_ids ?? [], a.coroinha_ids ?? [], !!a.todos_coroinhas, prefDoAviso(a.chave));
          n += await enviar(subs, { titulo: a.titulo, corpo: a.corpo, url: a.url ?? './', tag: a.tag ?? a.chave });
        }
        return resposta(200, { ok: true, avisos: lista.length, enviados: n });
      }

      default:
        return resposta(400, { erro: 'Ação desconhecida.' });
    }
  } catch (e) {
    return resposta(500, { erro: 'Erro no servidor: ' + (e instanceof Error ? e.message : String(e)) });
  }
});
