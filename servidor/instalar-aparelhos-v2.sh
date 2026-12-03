#!/bin/bash
# Aparelhos VoIP v2: um numero por aparelho (criar automatico, QR, remover)
set -e
APP=/var/www/brazuka-play/meu-player-tv2027-cloudflare-main
SRV=$APP/server/vps-server.js
PAG=$APP/public/voip_aparelhos.html
SVC=/opt/voip-cadastro/servico.py
DATA=$(date +%Y%m%d-%H%M%S)
T=$(mktemp -d)
grep -q BZ_VOIP_CADASTRO_V1 "$SRV" || { echo "ERRO: rota VoIP v1 nao encontrada no painel"; exit 1; }
cp "$SRV" "$SRV.bak-voip2-$DATA"; cp "$PAG" "$PAG.bak-voip2-$DATA" 2>/dev/null || true
cp "$SVC" "$SVC.bak-$DATA"; cp /etc/asterisk/pjsip.conf /etc/asterisk/pjsip.conf.bak-voip2-$DATA
cat > $T/aparelhos_ext.py <<'BZEOF_aparelhos_ext.py'
# ---- BZ_APARELHOS_V2: um ramal por aparelho (criar / listar / remover) ----
import subprocess
PJSIP = '/etc/asterisk/pjsip.conf'
RAMAIS = '/root/ramais.txt'
NOMES = '/var/lib/voip-cadastro/aparelhos.json'
TRAVA_RAMAIS = '/var/lib/voip-cadastro/ramais.lock'

def _ler_ramais():
    out = []
    try:
        for linha in open(RAMAIS):
            m = re.match(r'\s*Ramal\s+(\S+)\s+senha\s+(\S+)', linha)
            if m: out.append((m[1], m[2]))
    except FileNotFoundError: pass
    return out

def _nomes():
    try: return json.load(open(NOMES))
    except Exception: return {}

def _salvar_nomes(d):
    tmp = NOMES + '.tmp'
    with open(tmp, 'w') as f: json.dump(d, f)
    os.chmod(tmp, 0o600); os.replace(tmp, NOMES)

def _online():
    try:
        s = subprocess.run(['asterisk', '-rx', 'pjsip show contacts'], capture_output=True, text=True, timeout=5).stdout
        return set(re.findall(r'Contact:\s+(\d+)/', s))
    except Exception: return set()

def _recarregar():
    subprocess.run(['asterisk', '-rx', 'module reload res_pjsip.so'], capture_output=True, timeout=15)

def _criar_codigo(ramal, senha, nome):
    fh, dados = abrir()
    agora = time.time()
    dados = {k: v for k, v in dados.items() if v['expira'] > agora}
    codigo = f'{secrets.randbelow(10**6):06d}'
    while codigo in dados: codigo = f'{secrets.randbelow(10**6):06d}'
    dados[codigo] = {'ramal': ramal, 'senha': senha, 'nome': nome, 'expira': agora + 900}
    salvar(fh, dados)
    return {'ramal': ramal, 'nome': nome, 'codigo': codigo, 'link': f'https://{DOMINIO}/p/{codigo}', 'expira_em_segundos': 900}

def _local(h):
    return not h.headers.get('X-Real-IP') and h.client_address[0] == '127.0.0.1'

def _corpo(h):
    try:
        n = min(int(h.headers.get('Content-Length', 0)), 1000)
        return json.loads(h.rfile.read(n) or b'{}')
    except Exception: return {}

def listar_aparelhos(h):
    nomes, on = _nomes(), _online()
    lista = [{'ramal': r, 'nome': nomes.get(r, {}).get('nome', ''), 'online': r in on} for r, _ in _ler_ramais()]
    lista.sort(key=lambda x: int(x['ramal']) if x['ramal'].isdigit() else 0)
    h.responder(200, json.dumps({'aparelhos': lista}))

def novo_aparelho(h):
    nome = re.sub(r'[\r\n"<>]', '', str(_corpo(h).get('nome', ''))).strip()[:40]
    if not nome: return h.responder(400, json.dumps({'erro': 'Dê um nome ao aparelho.'}))
    with open(TRAVA_RAMAIS, 'w') as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        usados = [int(r) for r, _ in _ler_ramais() if r.isdigit()]
        numero = max([n for n in usados if 1000 <= n <= 1999] + [1000]) + 1
        if numero > 1999: return h.responder(409, json.dumps({'erro': 'Acabaram os números (1001 a 1999).'}))
        ramal, senha = str(numero), secrets.token_hex(12)
        with open(PJSIP, 'a') as f:
            f.write(f'\n[{ramal}](webrtc)\nauth={ramal}\naors={ramal}\ncallerid="{nome}" <{ramal}>\n'
                    f'\n[{ramal}](auth)\nusername={ramal}\npassword={senha}\n\n[{ramal}](aor)\n')
        with open(RAMAIS, 'a') as f: f.write(f'Ramal {ramal}  senha {senha}\n')
        n = _nomes(); n[ramal] = {'nome': nome, 'criado': int(time.time())}; _salvar_nomes(n)
    _recarregar()
    h.responder(200, json.dumps(_criar_codigo(ramal, senha, nome)))

def remover_aparelho(h):
    ramal = re.sub(r'\D', '', str(_corpo(h).get('ramal', '')))[:4]
    with open(TRAVA_RAMAIS, 'w') as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        if ramal not in [r for r, _ in _ler_ramais()]:
            return h.responder(404, json.dumps({'erro': f'Ramal {ramal} não existe.'}))
        import shutil; shutil.copy(PJSIP, PJSIP + '.antes-remover')
        secoes, atual = [], []
        for linha in open(PJSIP).read().split('\n'):
            if linha.startswith('['): secoes.append(atual); atual = []
            atual.append(linha)
        secoes.append(atual)
        manter = [s for s in secoes if not (s and s[0].startswith(f'[{ramal}]('))]
        open(PJSIP, 'w').write('\n'.join(l for s in manter for l in s))
        linhas = [l for l in open(RAMAIS) if not re.match(rf'\s*Ramal\s+{ramal}\s', l)]
        open(RAMAIS, 'w').writelines(linhas)
        n = _nomes(); n.pop(ramal, None); _salvar_nomes(n)
        fh, dados = abrir(); dados = {k: v for k, v in dados.items() if v.get('ramal') != ramal}; salvar(fh, dados)
    _recarregar()
    h.responder(200, json.dumps({'removido': ramal}))
# ---- fim BZ_APARELHOS_V2 ----
BZEOF_aparelhos_ext.py
cat > $T/patch_servico.py <<'BZEOF_patch_servico.py'
import sys
p = sys.argv[1]; ext = open(sys.argv[2]).read()
t = open(p).read()
if 'BZ_APARELHOS_V2' in t: print('servico ja atualizado'); sys.exit(0)
t = t.replace('class H(BaseHTTPRequestHandler):', ext + '\nclass H(BaseHTTPRequestHandler):', 1)
g = "    def do_GET(self):\n"
assert g in t
t = t.replace(g, g + "        if self.path == '/aparelhos':\n            return listar_aparelhos(self) if _local(self) else self.responder(403, '{\"erro\":\"proibido\"}')\n", 1)
q = "    def do_POST(self):\n"
assert q in t
t = t.replace(q, q + "        if self.path in ('/novo', '/remover'):\n            if not _local(self): return self.responder(403, '{\"erro\":\"proibido\"}')\n            return novo_aparelho(self) if self.path == '/novo' else remover_aparelho(self)\n", 1)
open(p, 'w').write(t); print('servico atualizado')
BZEOF_patch_servico.py
cat > $T/bloco_node.js <<'BZEOF_bloco_node.js'
    // BZ_VOIP_APARELHOS_V2: lista, cria (proximo numero livre) e remove aparelhos VoIP.
    if (rota === 'voip-aparelhos' || rota === 'voip-novo' || rota === 'voip-remover') {
      if (req.headers['sec-fetch-site'] === 'cross-site' || req.headers['x-bz-voip'] !== '1') {
        jsonOut(403, { ok: false, error: 'FORBIDDEN' }); return;
      }
      const q = new URL(req.url, 'http://local').searchParams;
      let caminho = '/aparelhos', corpo = null;
      if (rota !== 'voip-aparelhos') {
        if (metodo !== 'POST') { jsonOut(405, { ok: false, error: 'METHOD_NOT_ALLOWED' }); return; }
        caminho = rota === 'voip-novo' ? '/novo' : '/remover';
        corpo = rota === 'voip-novo'
          ? { nome: String(q.get('nome') || '').slice(0, 40) }
          : { ramal: String(q.get('ramal') || '').replace(/\D/g, '').slice(0, 4) };
      }
      try {
        const r = await fetch('http://127.0.0.1:8095' + caminho, corpo
          ? { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(corpo) }
          : { method: 'GET' });
        const d = await r.json().catch(() => ({}));
        if (r.ok) jsonOut(200, { ok: true, ...d });
        else jsonOut(r.status, { ok: false, error: d.erro || ('HTTP_' + r.status) });
      } catch (e) {
        jsonOut(502, { ok: false, error: 'Servico de cadastro VoIP fora do ar (systemctl status voip-cadastro)' });
      }
      return;
    }
BZEOF_bloco_node.js
cat > $T/patch_node.py <<'BZEOF_patch_node.py'
import sys
p = sys.argv[1]
linhas = open(p, encoding='utf-8').read().split('\n')
if any('BZ_VOIP_APARELHOS_V2' in l for l in linhas): print('rota ja existe'); sys.exit(0)
i = next(i for i, l in enumerate(linhas) if 'BZ_VOIP_CADASTRO_V1' in l)
linhas.insert(i, open(sys.argv[2], encoding='utf-8').read().rstrip('\n'))
open(p, 'w', encoding='utf-8').write('\n'.join(linhas)); print('rota inserida')
BZEOF_patch_node.py
cat > $T/pagina.html <<'BZEOF_pagina.html'
<!DOCTYPE html>
<html lang="pt-br"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Aparelhos VoIP - Painel</title>
<link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/font-awesome/6.5.1/css/all.min.css">
<script src="https://cdnjs.cloudflare.com/ajax/libs/qrcodejs/1.0.0/qrcode.min.js"></script>
<style>
*{box-sizing:border-box}body{margin:0;min-height:100vh;background:#0b0f0d;color:#e8f0ec;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif}
.wrap{max-width:620px;margin:0 auto;padding:28px 18px}
.top{display:flex;align-items:center;gap:12px;margin-bottom:22px}
.voltar{background:#16201b;color:#cfe;border:1px solid #23332b;border-radius:10px;padding:8px 12px;cursor:pointer;font-size:14px}
h1{font-size:22px;margin:0}h1 i{color:#10b981;margin-right:6px}
h2{font-size:15px;margin:0 0 14px;color:#cfe}
.card{background:#111814;border:1px solid #1e2b24;border-radius:16px;padding:20px;margin-bottom:16px}
label{display:block;font-size:13px;color:#9bb0a5;margin:0 0 6px}
input{width:100%;background:#0b110e;color:#fff;border:1px solid #26362d;border-radius:10px;padding:12px;font-size:15px;margin-bottom:14px}
.prim{width:100%;background:#10b981;color:#04130c;border:0;border-radius:12px;padding:14px;font-size:16px;font-weight:700;cursor:pointer}
.prim:disabled{opacity:.6;cursor:wait}
.res{display:none;text-align:center}
.codigo{font-family:ui-monospace,Consolas,monospace;font-size:46px;letter-spacing:10px;color:#10b981;margin:6px 0 4px}
#qr{display:inline-block;background:#fff;padding:12px;border-radius:12px;margin:14px 0}
.tempo{color:#9bb0a5;font-size:14px}.tempo b{color:#fff}
.num{font-size:18px;color:#fff;font-weight:700}
.erro{display:none;background:#2a1212;border:1px solid #5b2020;color:#ffb4b4;border-radius:10px;padding:12px;margin-bottom:14px;font-size:14px}
.ajuda{color:#9bb0a5;font-size:13px;line-height:1.6}
.expirado .codigo{color:#666;text-decoration:line-through}
.item{display:flex;align-items:center;gap:12px;padding:12px 0;border-top:1px solid #1e2b24}
.item:first-child{border-top:0}
.ponto{width:10px;height:10px;border-radius:50%;background:#3b4a42;flex:none}.ponto.on{background:#10b981;box-shadow:0 0 8px #10b98188}
.info{flex:1;min-width:0}.info b{display:block;font-size:15px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.info span{font-size:12px;color:#9bb0a5}
.mini{background:#16201b;color:#cfe;border:1px solid #23332b;border-radius:9px;padding:8px 10px;cursor:pointer;font-size:13px;white-space:nowrap}
.mini.del{color:#ff9b9b;border-color:#3d2323}
.vazio{color:#7d9087;font-size:14px;text-align:center;padding:10px 0}
</style></head><body><div class="wrap">
<div class="top"><button class="voltar" onclick="location.href='/painel_admin_v3.html'"><i class="fas fa-arrow-left"></i> Painel</button>
<h1><i class="fas fa-phone"></i>Aparelhos VoIP</h1></div>
<div class="erro" id="erro"></div>
<div class="card">
  <h2><i class="fas fa-plus"></i> Novo aparelho</h2>
  <label for="nome">Nome do aparelho</label>
  <input id="nome" maxlength="40" placeholder="Ex.: Tablet da loja">
  <button class="prim" id="btn" onclick="novo()"><i class="fas fa-qrcode"></i> Criar número e gerar código</button>
</div>
<div class="card res" id="res">
  <div class="tempo" id="rotulo"></div>
  <div class="num" id="numero"></div>
  <div class="codigo" id="codigo"></div>
  <div id="qr"></div>
  <div class="tempo" id="tempo"></div>
</div>
<div class="card">
  <h2><i class="fas fa-list"></i> Aparelhos cadastrados</h2>
  <div id="lista"><div class="vazio">Carregando…</div></div>
</div>
<div class="card ajuda">
  <b>Como usar:</b> cada aparelho ganha um número só dele. No aparelho, abra o VoIP Dialer → Configurações → <i>Configurar com código</i> e digite os 6 números ou escaneie o QR.
  O código vale 15 minutos e só funciona uma vez. Use <i>Novo código</i> pra cadastrar de novo o mesmo aparelho (ex.: depois de formatar). A senha nunca aparece aqui.
</div>
</div>
<script>
var API='__API_PREFIX__/ativacao/';var timer=null;
function api(r,q,m){return fetch(API+r+(q?'?'+new URLSearchParams(q):''),{method:m||'GET',credentials:'same-origin',headers:{'X-BZ-Voip':'1'}})
 .then(function(x){return x.json().catch(function(){return{}}).then(function(d){
   if(x.status===401)throw new Error('Sessão expirada. Entre no painel de novo e volte aqui.');
   if(!x.ok||d.ok===false)throw new Error(d.error||('Erro '+x.status));return d;});});}
function erro(m){var e=document.getElementById('erro');e.textContent=m||'';e.style.display=m?'block':'none';}
function esc(s){return String(s).replace(/[&<>"']/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c];});}
var aparelhos=[];
function carregar(){api('voip-aparelhos').then(function(d){aparelhos=d.aparelhos||[];var el=document.getElementById('lista');
 if(!aparelhos.length){el.innerHTML='<div class="vazio">Nenhum aparelho ainda.</div>';return;}
 el.innerHTML=aparelhos.map(function(a){var nome=a.nome||('Ramal '+a.ramal);
  return '<div class="item"><div class="ponto'+(a.online?' on':'')+'" title="'+(a.online?'Conectado':'Desconectado')+'"></div>'+
   '<div class="info"><b>'+esc(nome)+'</b><span>Número '+a.ramal+' · '+(a.online?'conectado':'desconectado')+'</span></div>'+
   '<button class="mini" onclick="codigo(\''+a.ramal+'\')"><i class="fas fa-qrcode"></i> Novo código</button>'+
   '<button class="mini del" onclick="remover(\''+a.ramal+'\')"><i class="fas fa-trash"></i></button></div>';}).join('');
}).catch(function(e){erro(e.message);});}
function mostrar(d){var res=document.getElementById('res');res.classList.remove('expirado');res.style.display='block';
 document.getElementById('rotulo').textContent=d.nome||'';
 document.getElementById('numero').textContent='Número '+d.ramal;
 document.getElementById('codigo').textContent=d.codigo.slice(0,3)+' '+d.codigo.slice(3);
 var q=document.getElementById('qr');q.innerHTML='';new QRCode(q,{text:d.link,width:200,height:200,correctLevel:QRCode.CorrectLevel.M});
 var fim=Date.now()+(d.expira_em_segundos||900)*1000;clearInterval(timer);
 function tick(){var s=Math.max(0,Math.round((fim-Date.now())/1000));
  if(!s){clearInterval(timer);res.classList.add('expirado');document.getElementById('tempo').textContent='Código expirado. Use "Novo código" na lista.';return;}
  document.getElementById('tempo').innerHTML='Expira em <b>'+Math.floor(s/60)+':'+String(s%60).padStart(2,'0')+'</b>';}
 tick();timer=setInterval(tick,1000);res.scrollIntoView({behavior:'smooth',block:'center'});}
function novo(){erro('');var nome=document.getElementById('nome').value.trim();if(!nome){erro('Dê um nome ao aparelho.');return;}
 var b=document.getElementById('btn');b.disabled=true;
 api('voip-novo',{nome:nome},'POST').then(function(d){document.getElementById('nome').value='';mostrar(d);carregar();})
 .catch(function(e){erro(e.message);}).finally(function(){b.disabled=false;});}
function codigo(r){erro('');var a=aparelhos.find(function(x){return x.ramal===r;})||{};
 api('voip-codigo',{ramal:r,nome:a.nome||''}).then(function(d){d.nome=a.nome||('Ramal '+r);mostrar(d);}).catch(function(e){erro(e.message);});}
function remover(r){var a=aparelhos.find(function(x){return x.ramal===r;})||{};
 if(!confirm('Remover "'+(a.nome||('Ramal '+r))+'" (número '+r+')? O aparelho para de funcionar na hora.'))return;
 api('voip-remover',{ramal:r},'POST').then(function(){carregar();}).catch(function(e){erro(e.message);});}
carregar();setInterval(carregar,15000);
</script></body></html>
BZEOF_pagina.html
# 1) servico de cadastro
python3 $T/patch_servico.py "$SVC" $T/aparelhos_ext.py
python3 -m py_compile "$SVC" || { echo "ERRO no servico, restaurando"; cp "$SVC.bak-$DATA" "$SVC"; exit 1; }
systemctl restart voip-cadastro
# 2) um aparelho por numero (o novo cadastro substitui o antigo no mesmo numero)
python3 - <<'PY'
p='/etc/asterisk/pjsip.conf'; t=open(p).read()
i=t.find('[aor](!)'); j=t.find('\n[',i+1); j=len(t) if j<0 else j
open(p,'w').write(t[:i]+t[i:j].replace('max_contacts=5','max_contacts=1')+t[j:])
PY
asterisk -rx "module reload res_pjsip.so" >/dev/null
# 3) rota no painel
python3 $T/patch_node.py "$SRV" $T/bloco_node.js
node --check "$SRV" || { echo "ERRO no servidor, restaurando"; cp "$SRV.bak-voip2-$DATA" "$SRV"; exit 1; }
# 4) pagina
PREFIX=$(grep -oE "API_PREFIX *= *['\"][^'\"]+" "$SRV" | head -1 | sed -E "s/.*['\"]//"); [ -z "$PREFIX" ] && PREFIX=/api
sed "s#__API_PREFIX__#$PREFIX#" $T/pagina.html > "$PAG"
pm2 restart brazuka-play-vps >/dev/null
sleep 3
echo; echo "Aparelhos (teste local):"; curl -s http://127.0.0.1:8095/aparelhos; echo
echo "Painel sem login (deve dar SESSAO_INVALIDA):"; curl -s "http://127.0.0.1:3000$PREFIX/ativacao/voip-aparelhos" -H 'X-BZ-Voip: 1'; echo
echo; echo "PRONTO. Abra o painel > Aparelhos VoIP."
