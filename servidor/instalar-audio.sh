#!/bin/bash
# Voz mais fluida nas chamadas pela operadora (v1.0.33). Rode uma vez na VPS:
#   sudo bash instalar-audio.sh
# Nao mexe na operadora, nos ramais nem nos administradores. Pode rodar de novo
# sem problema.
#  1) Jitter buffer do Asterisk mais folgado: JITTERBUFFER(adaptive)=300,500,60
#     (ate 300 ms, ressincroniza rapido quando a origem do audio muda e deixa
#     60 ms extras de folga do inicio ao fim da chamada)
#  2) PLC (genericplc): quando um pacote se perde, o Asterisk "remenda" o
#     buraco com um som parecido em vez de deixar um corte seco
#  3) Opus com FEC e sem DTX no lado do Asterisk (se o codec_opus existir)
set -e
JB='300,500,60'
AST=/etc/asterisk
[ -d "$AST" ] || { echo "ERRO: $AST nao existe (Asterisk instalado?)"; exit 1; }

echo "== 1) Jitter buffer =="
for f in "$AST"/extensions_tronco.conf "$AST"/extensions_correio.conf "$AST"/extensions.conf \
         /opt/voip-cadastro/tronco.py /usr/local/bin/atualizar-correio; do
  [ -f "$f" ] || continue
  if grep -q 'JITTERBUFFER(adaptive)=' "$f"; then
    cp -n "$f" "$f.antes-v1033" 2>/dev/null || true
    sed -i -E "s/JITTERBUFFER\(adaptive\)=[^)]*/JITTERBUFFER(adaptive)=$JB/g" "$f"
    echo "  [ok] $f"
  fi
done

echo "== 2) PLC e 3) Opus FEC em codecs.conf =="
touch "$AST/codecs.conf"
cp -n "$AST/codecs.conf" "$AST/codecs.conf.antes-v1033" 2>/dev/null || true
python3 - "$AST/codecs.conf" <<'PYEOF'
import re, sys
arq = sys.argv[1]
linhas = open(arq).read().splitlines()
quer = {
  'plc': {'genericplc': 'true', 'genericplc_on_equal_codecs': 'true'},
  'opus': {'fec': 'true', 'packet_loss': '10', 'dtx': 'false'},
}
secoes = {}
atual = None
for i, l in enumerate(linhas):
  m = re.match(r'\s*\[([^\]]+)\]', l)
  if m: atual = m[1].strip(); secoes.setdefault(atual, i)
for sec, opcoes in quer.items():
  if sec not in secoes:
    linhas += ['', f'[{sec}]'] + [f'{k}={v}' for k, v in opcoes.items()]
    continue
  # acha o fim da secao
  ini = secoes[sec]; fim = len(linhas)
  for j in range(ini + 1, len(linhas)):
    if re.match(r'\s*\[', linhas[j]): fim = j; break
  for k, v in opcoes.items():
    achou = False
    for j in range(ini + 1, fim):
      if re.match(rf'\s*;?\s*{k}\s*=', linhas[j]):
        linhas[j] = f'{k}={v}'; achou = True; break
    if not achou:
      linhas.insert(fim, f'{k}={v}'); fim += 1
open(arq, 'w').write('\n'.join(linhas) + '\n')
PYEOF
echo "  [ok] $AST/codecs.conf ([plc] e [opus])"

if systemctl is-active --quiet voip-tronco 2>/dev/null; then systemctl restart voip-tronco; fi
asterisk -rx 'dialplan reload' >/dev/null
echo
echo "Conferindo:"
asterisk -rx 'dialplan show voip-jb' 2>/dev/null | grep -i jitter || echo "  (contexto voip-jb nao encontrado: salve a operadora no app uma vez)"
asterisk -rx 'module show like opus' 2>/dev/null | grep -i opus || echo "  codec_opus nao carregado: o FEC do lado do Asterisk fica para quando ele existir (o resto funciona)"
echo
# O PLC so e lido quando o Asterisk inicia: reinicia sozinho assim que nao
# houver nenhuma chamada em andamento (nao derruba ninguem)
asterisk -rx 'core restart when convenient' >/dev/null
echo "PRONTO. O Asterisk vai reiniciar sozinho quando nao houver chamada em andamento (alguns segundos)."
echo "Copias de seguranca: *.antes-v1033"
