// Edge Function "contas" — criar conta, novo código de acesso, ativar/desativar e mudar papel.
// Só funciona para quem está logado com papel "dev" (tabela perfis).
//
// Contas novas e "novo código" recebem um código de 6 números como senha
// provisória; no primeiro acesso o site obriga a pessoa a criar a senha dela
// (coluna perfis.trocar_senha, ver supabase/primeiro-acesso.sql).
//
// Por que existe: criar conta e trocar a senha de outra pessoa exigem a chave
// secreta (service_role) do Supabase, que nunca pode ficar no site. Ela só
// existe aqui dentro, no servidor do Supabase.
//
// Como publicar: Supabase → Edge Functions → contas → Code → colar este
// arquivo inteiro no lugar do antigo → Deploy.

import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const DOMINIO = '@coroinhas.app';
const BANIDO = '876000h'; // ~100 anos = conta desativada

function resposta(status: number, corpo: unknown) {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

// Código de primeiro acesso: 6 números aleatórios
function gerarCodigo() {
  const n = new Uint32Array(1);
  crypto.getRandomValues(n);
  return String(n[0] % 1000000).padStart(6, '0');
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return resposta(405, { erro: 'Use POST.' });

  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const authHeader = req.headers.get('Authorization') ?? '';
    // admin: chave secreta, para mexer nas contas.
    const admin = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
    // comoDev: age como o dev logado, para o histórico registrar quem fez.
    const comoDev = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
      auth: { persistSession: false }, global: { headers: { Authorization: authHeader } },
    });

    // Quem está pedindo? Precisa ser dev e estar ativo.
    const { data: { user } } = await admin.auth.getUser(authHeader.replace('Bearer ', ''));
    if (!user) return resposta(401, { erro: 'Sua sessão expirou. Entre de novo.' });
    const { data: eu } = await admin.from('perfis').select('papel, ativo').eq('user_id', user.id).single();
    if (!eu || eu.papel !== 'dev' || !eu.ativo) return resposta(403, { erro: 'Só o dev pode fazer isso.' });

    const b = await req.json();
    const naoEuMesmo = () => b.user_id && b.user_id !== user.id;

    switch (b.acao) {
      case 'criar': {
        const usuario = String(b.usuario ?? '').trim().toLowerCase();
        if (!/^[a-z0-9._-]{3,30}$/.test(usuario)) {
          return resposta(400, { erro: 'Usuário: 3 a 30 letras minúsculas, números, ponto, traço ou _ (sem espaço e sem acento).' });
        }
        const codigo = gerarCodigo();
        const { data, error } = await admin.auth.admin.createUser({
          email: usuario + DOMINIO, password: codigo, email_confirm: true, user_metadata: { usuario },
        });
        if (error) {
          const jaExiste = /already|registered|exists/i.test(error.message);
          return resposta(400, { erro: jaExiste ? 'Já existe uma conta com esse usuário.' : error.message });
        }
        // o perfil é criado pelo gatilho do banco; aqui marca "criar senha" e o papel
        const r = await comoDev.from('perfis')
          .update({ trocar_senha: true, papel: b.papel === 'dev' ? 'dev' : 'equipe' })
          .eq('user_id', data.user.id);
        if (r.error) return resposta(400, { erro: 'Conta criada, mas: ' + r.error.message });
        return resposta(200, { ok: true, codigo });
      }

      case 'senha': {
        // novo código de primeiro acesso (para quem esqueceu a senha)
        if (!b.user_id) return resposta(400, { erro: 'Conta não informada.' });
        const codigo = gerarCodigo();
        const { error } = await admin.auth.admin.updateUserById(b.user_id, { password: codigo });
        if (error) return resposta(400, { erro: error.message });
        const r = await comoDev.from('perfis').update({ trocar_senha: true }).eq('user_id', b.user_id);
        if (r.error) return resposta(400, { erro: r.error.message });
        return resposta(200, { ok: true, codigo });
      }

      case 'ativo': {
        if (!naoEuMesmo()) return resposta(400, { erro: 'Você não pode desativar a sua própria conta.' });
        const ativo = !!b.ativo;
        const { error } = await admin.auth.admin.updateUserById(b.user_id, { ban_duration: ativo ? 'none' : BANIDO });
        if (error) return resposta(400, { erro: error.message });
        const r = await comoDev.from('perfis').update({ ativo }).eq('user_id', b.user_id);
        if (r.error) return resposta(400, { erro: r.error.message });
        return resposta(200, { ok: true });
      }

      case 'papel': {
        if (!naoEuMesmo()) return resposta(400, { erro: 'Você não pode mudar o seu próprio papel.' });
        if (b.papel !== 'dev' && b.papel !== 'equipe') return resposta(400, { erro: 'Papel inválido.' });
        const r = await comoDev.from('perfis').update({ papel: b.papel }).eq('user_id', b.user_id);
        if (r.error) return resposta(400, { erro: r.error.message });
        return resposta(200, { ok: true });
      }

      default:
        return resposta(400, { erro: 'Ação desconhecida.' });
    }
  } catch (e) {
    return resposta(500, { erro: 'Erro no servidor: ' + (e instanceof Error ? e.message : String(e)) });
  }
});
