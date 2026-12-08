// Edge Function "contas-coroinha": o coroinha cria a própria conta; o dev apaga.
// Precisa do supabase/contas-coroinhas.sql rodado antes.
//
// Ações (corpo JSON { acao }):
//   criar  { coroinha_id, senha }
//          → cria a conta ligada ao cadastro que já existe (um cadastro = uma conta).
//            Limite: 40 contas novas por hora no site todo.
//   codigo { user_id }  (só o dev) → esqueceu a senha: gera um código de 6 números
//            que vira a senha provisória; ao entrar com ele, o site pede uma senha nova.
//   apagar { user_id }  (só o dev) → apaga a conta de um coroinha (ex.: esqueceu a
//            senha; ele cria de novo). O cadastro e o histórico não mudam.
//
// O login do coroinha é "c-<id do cadastro>@coroinhas.app" (o site monta sozinho:
// a pessoa só escolhe o nome e digita a senha).
//
// Como publicar: Supabase → Edge Functions → Deploy a new function → Via Editor →
// nome "contas-coroinha" → colar este arquivo inteiro → Deploy.

import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

function resposta(status: number, corpo: unknown) {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

function gerarCodigo() {
  const n = new Uint32Array(1);
  crypto.getRandomValues(n);
  return String(n[0] % 1000000).padStart(6, '0');
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta(405, { erro: 'Use POST.' });

  try {
    const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
      auth: { persistSession: false },
    });
    const b = await req.json().catch(() => ({}));

    switch (b.acao) {
      case 'criar': {
        const id = String(b.coroinha_id ?? '');
        const senha = String(b.senha ?? '');
        if (!UUID.test(id)) return resposta(400, { erro: 'Escolha o seu nome.' });
        if (senha.length < 6) return resposta(400, { erro: 'A senha precisa ter pelo menos 6 caracteres.' });

        const umaHora = new Date(Date.now() - 3600_000).toISOString();
        const { count } = await admin.from('conta_tentativas').select('id', { count: 'exact', head: true })
          .gte('quando', umaHora);
        if ((count ?? 0) >= 40) return resposta(429, { erro: 'Muitas contas criadas agora. Tente de novo daqui a 1 hora.' });

        const { data: c } = await admin.from('coroinhas').select('id, nome').eq('id', id).maybeSingle();
        if (!c) return resposta(400, { erro: 'Cadastro não encontrado.' });

        const jaTem = 'Você já tem uma conta. Entre com a sua senha. Esqueceu? Peça para a equipe apagar a conta e crie de novo.';
        const { data: existe } = await admin.from('perfis').select('user_id').eq('coroinha_id', id).eq('papel', 'coroinha').maybeSingle();
        if (existe) return resposta(400, { erro: jaTem });
        await admin.from('conta_tentativas').insert({ coroinha_id: id });

        const { data, error } = await admin.auth.admin.createUser({
          email: 'c-' + id + '@coroinhas.app', password: senha, email_confirm: true,
          user_metadata: { coroinha_id: id },
        });
        if (error) return resposta(400, { erro: /already|registered|exists/i.test(error.message) ? jaTem : error.message });

        // o gatilho do banco já criou o perfil como "coroinha"; aqui liga ao cadastro
        const r = await admin.from('perfis')
          .update({ papel: 'coroinha', coroinha_id: id, nome: c.nome, trocar_senha: false })
          .eq('user_id', data.user.id);
        if (r.error) {
          await admin.auth.admin.deleteUser(data.user.id);
          return resposta(400, { erro: 'Não foi possível criar a conta: ' + r.error.message });
        }
        return resposta(200, { ok: true });
      }

      case 'apagar':
      case 'codigo': {
        const token = (req.headers.get('Authorization') ?? '').replace('Bearer ', '');
        const { data: { user } } = await admin.auth.getUser(token);
        if (!user) return resposta(401, { erro: 'Sua sessão expirou. Entre de novo.' });
        const { data: eu } = await admin.from('perfis').select('papel, ativo').eq('user_id', user.id).single();
        if (!eu || eu.papel !== 'dev' || !eu.ativo) return resposta(403, { erro: 'Só o dev pode fazer isso.' });
        const { data: alvo } = await admin.from('perfis').select('papel').eq('user_id', String(b.user_id ?? '')).maybeSingle();
        if (!alvo || alvo.papel !== 'coroinha') return resposta(400, { erro: 'Essa não é uma conta de coroinha.' });

        if (b.acao === 'codigo') {
          const codigo = gerarCodigo();
          const { error } = await admin.auth.admin.updateUserById(String(b.user_id), { password: codigo });
          if (error) return resposta(400, { erro: error.message });
          await admin.from('perfis').update({ trocar_senha: true }).eq('user_id', String(b.user_id));
          return resposta(200, { ok: true, codigo });
        }
        const { error } = await admin.auth.admin.deleteUser(String(b.user_id));
        if (error) return resposta(400, { erro: error.message });
        return resposta(200, { ok: true });
      }

      default:
        return resposta(400, { erro: 'Ação desconhecida.' });
    }
  } catch (e) {
    return resposta(500, { erro: 'Erro no servidor: ' + (e instanceof Error ? e.message : String(e)) });
  }
});
