# RUNBOOK -- rollout do IPBan + CompanionAgent na frota Delirio

Ordem obrigatoria. Nao pular etapa: cada uma e o portao da seguinte.
Comandos `.\dispatch-install-services.ps1` rodam no terminal do Andre (PowerShell, PC do
Andre, pasta `F:\RichClub\ipban-saas\deploy`), nunca pelo Claude Code (hook bloqueia o
segredo de admin). Comandos marcados "VM central" rodam no shell da VM do central
(`ipban.softwareinovations.com.br`). A chave do tenant nunca e impressa: so em variavel.

## A. Deploy do central (VM central)

1. Backup do banco antes de tudo:
   `sudo -u postgres pg_dump -Fc ipban_saas | sudo tee /root/ipban_saas-$(date +%Y%m%d-%H%M).pgc >/dev/null`
   (o `tee` com sudo grava em `/root` mesmo sem ser root; um `>` direto falharia).
   Conferir que o arquivo existe e nao esta vazio (`sudo ls -l /root/ipban_saas-*.pgc`).
2. Atualizar o codigo:
   `cd /opt/ipban-saas && sudo git -c safe.directory=/opt/ipban-saas pull --ff-only origin master`
   `cd central-server && sudo npm ci --omit=dev --no-audit --no-fund && sudo chown -R ipban:ipban /opt/ipban-saas`
3. Migrate e restart EM SEGUIDA, na mesma linha (sem pausa entre os dois):
   `sudo -u ipban bash -c "set -a; . /etc/ipban-central/env; set +a; cd /opt/ipban-saas/central-server && npm run migrate" && sudo systemctl restart ipban-central`
   Por que as duas ordens quebram se separadas:
   - restart antes do migrate: o codigo novo le colunas que ainda nao existem
     (`external_id`, `api_token_hash`, `tenant_id`) -> heartbeat e cadastro dao 500.
   - migrate sem restart logo depois: a migration 004 zera `api_token` (fica so o hash) e o
     codigo ANTIGO ainda autentica pelo `api_token` -> toda maquina (Bruno) leva 401 ate o
     restart.
   Alternativa equivalente: `sudo bash /opt/ipban-saas/deploy/vm/provision-central.sh ipban.softwareinovations.com.br`
   (faz pull + migrate + restart em seguida; idempotente).
4. Ligar o Bruno ao id dele no Delirio (uma vez; o WHERE nao repete efeito):
   `sudo -u postgres psql -d ipban_saas -c "UPDATE machine SET external_id='3e24ef14-1b14-4be3-b876-8b794be6a3c3' WHERE hostname='Bruno' AND external_id IS NULL;"`
   Esperado: `UPDATE 1` (ou `UPDATE 0` se ja foi feito antes).
5. Heartbeat do Bruno voltando com 200:
   `sudo -u postgres psql -d ipban_saas -c "SELECT hostname, external_id, last_heartbeat_at FROM machine WHERE hostname='Bruno';"`
   Rodar 2x com ~1 min de intervalo: `last_heartbeat_at` tem que avancar.
   Sem avanco: `sudo journalctl -u ipban-central -n 50 --no-pager` (nunca `-f` em sessao remota).
   Falhou de vez: parar aqui e restaurar o backup, nesta ordem:
   `sudo systemctl stop ipban-central`
   `sudo -u postgres pg_restore --clean -d ipban_saas /root/<arquivo>.pgc`
   voltar o codigo pro commit anterior (`cd /opt/ipban-saas && sudo git -c safe.directory=/opt/ipban-saas reset --hard <commit-anterior>`; reinstalar deps com `npm ci` se o lock mudou)
   `sudo systemctl start ipban-central`
6. GET das 10 lojas (PC do Andre, PowerShell):
   ```
   $k = az keyvault secret show --vault-name kv-dt-manager --name IPBAN-SAAS-API-KEY --query value -o tsv
   foreach ($s in "assembleia","citta","barra_shopping","metropolitano","gavea","ipanema","rio_sul","tijuca","escritorio_central","niteroi_plaza") {
     $b = Invoke-RestMethod "https://ipban.softwareinovations.com.br/api/sites/$s/blocklist" -Headers @{ Authorization = "Bearer $k" }
     "{0}: versao={1} ips={2} maquinas={3}" -f $s, $b.version, $b.count, @($b.machines).Count
   }
   $k = $null
   ```
   Esperado: 10 linhas, nenhum 404/401; cada maquina vem com `externalId`.
7. Conferir que o Delirio fala com o MESMO central que o dispatcher: `IPBAN_SAAS_URL` fica no bloco
   `env` de `server/ecosystem.config.js` (nao no `.env`). Conferir no repo com
   `grep -n IPBAN_SAAS_URL server/ecosystem.config.js` e, nas 2 VMs do HA, em
   `/opt/dt-manager/ecosystem.config.js` (ler so essa linha, nunca a da chave). Tem que ser
   exatamente `https://ipban.softwareinovations.com.br` (= `-CentralBaseUrl` padrao do
   dispatcher). Diferente: corrigir antes de seguir (senao o roster vai pra um central e as
   maquinas pra outro).

## B. Teste local do instalador (PC do Andre, PowerShell ELEVADO)

8. `.\test-install-services-local.ps1` -- todos os cenarios tem que passar. Falhou: parar.

## C. Pacotes

9. `.\build-packages.ps1` -- tem que terminar em `allowlist OK` para os 2 zips e `OK`.
   Anotar os sha256 impressos (o dispatcher recalcula na hora do disparo).

## D. Inventario da frota (PORTAO)

10. `.\dispatch-install-services.ps1 -All -Action Inventory`
    Gera `deploy\inventory-<data>.csv`. NAO instalar em maquina:
    - com firewall desligado em qualquer perfil (a lista negra nao teria efeito);
    - com disco C: < 1 GB;
    - com RDPGuard (conflito de regra/banimento: avaliar caso a caso antes).
    Essas ficam fora dos lotes (usar `-Hostname` so nas aptas, ou corrigir antes).
    Resultado 15/12/2026 (`inventory-20261215-095314.csv`): 31/112 aptas; 81 com firewall
    desligado (8 de 9 BOH, 32 de 36 TERM, 39 de 65 demais); 8 offline; 7 HTTP 500.

## D2. Ligar o firewall nas nao-BOH/TERM (FORA do horario de loja)

BOH e TERM (Aloha) ficam de fora ate decidir se o Aloha precisa do firewall desligado.
`FirewallOn` so liga perfis desligados, cria antes a regra `IPBanSaaS-RedeInterna-Entrada`
(entrada Allow de 10/8, 172.16/12, 192.168/16, 169.254/16, fc00::/7, fe80::/10, so nesses
perfis), aborta sem mexer se houver saida Block / firewall de terceiro, e desfaz sozinho se a
maquina perder saida TCP para o servidor do Delirio:443. Estado original em
`C:\ProgramData\IPBanSaaS\firewall-before.json`.

10a. Confirmar com o Andre que nenhuma VPN entre lojas usa faixa fora das acima (ex.: 100.64/10).
     FEITO 15/12/2026 (lido no pfSense do Escritorio Central, route17, so leitura): IPsec
     VPN_METRO (hub Metropolitano 201.76.172.74) com 10 Phase 2, todas 192.168.x/24 (0, 10, 12,
     13, 14, 15, 16, 18, 20, 22 <-> 17); OpenVPN Remote Access tunel 10.0.8.0/24; sem OpenVPN
     client, sem WireGuard. Tudo dentro de RFC1918 -> a regra IPBanSaaS-RedeInterna-Entrada cobre.
     pfSense do Metropolitano (route14, hub) tambem conferido 15/12: IPsec so com redes
     192.168.x/24 das lojas <-> 14 (Metro) e 17 (EC), mais 10.0.0.0/24 <-> 14 via 4.203.82.226
     (Azure); sem OpenVPN server/client, sem WireGuard. Tudo RFC1918. Lojas nao falam direto
     entre si: so com Metro (14) e EC (17).
10b. Piloto: `.\dispatch-install-services.ps1 -Hostname "^DP-ESC$" -Action FirewallOn`
     Esperado `Result OK`, `Depois Dom=on Pri=on Pub=on`. Conferir na maquina: compartilhamento,
     impressora, sistemas usados.
10c. Resto: `.\dispatch-install-services.ps1 -All -Action FirewallOn -ExcludeHostname 'BOH|^TERM|^WIN-RS6C9BGDIJ5$' -Max 80`
     (WIN-RS6C9BGDIJ5 fora: servidor com RDPGuard, papel desconhecido).
10d. Problema numa maquina: `.\dispatch-install-services.ps1 -Hostname "^<HOST>$" -Action FirewallRollback`
10e. Inventory de novo (passo 10) para a lista nova de aptas.

## D3. Alvo real: maquinas com RDP publicado na internet (15/12/2026)

O IPBan nao bane IP interno (ProcessInternalIPAddresses=false): so ajuda onde a internet
alcanca a maquina. Cruzamento do NAT dos 10 pfSense com `inventory-20261215-122533.csv`
(IPv4 + porta RDP real), so regras ativas e porta que a maquina escuta de fato:

- EC aptas (firewall ligado, sem terceiro) -- instalar primeiro: DP2-ESC, MARIANA-ESC,
  Olivia-Esc, SERGIO (`-Hostname "^S.RGIO$"`). `-Hostname` aceita 1 maquina por vez.
- EC com Kaspersky Small Office Security: DANIELA-ESC (firewall ligado, como o Bruno), DP-ESC e
  SECRETARIA-ESC (firewall desligado) -- decidir.
- EC com RDPGuard ja protegendo: KIONE-ESC, PAM-ESC, WIN-RS6C9BGDIJ5 -- nao instalar por cima.
- Gavea: TERMGAVEA2, TERMGAVEA4 (TERM/Aloha, firewall desligado) -- espera a decisao do Aloha.
- Bruno: ja instalado.
- Citta e Barra Shopping: NAT ainda nao lido (aviso de certificado no Chrome).
- NAT apontando pra porta que ninguem escuta (limpar no pfSense): TERMGAVEA1/5/6, GERENTE-GAV,
  VTT-RSUL; Ipanema 59655 -> 192.168.18.202 (sem maquina no inventario).
- Publicados sem agent do Delirio (fora do alcance do dispatcher): EC .197 .198 .199 .202 .207
  .212 .236-.239 .244 (CONSOLIDADO, 3389) .245 .249 .254; Gavea .232 .254.

## D4. Caminho atual: um comando por lote (`-Action Rollout`, 15/12/2026)

Substitui na pratica as secoes D2, E, F e G para as maquinas fora de TERM/BOH. O Rollout chama
este mesmo script por etapa, com a mesma selecao (`-All`/`-Location`/`-Hostname`;
`-ExcludeHostname` vale para todas as etapas):

1. Inventory (so leitura) -> `deploy\inventory-rollout-<data>-<pid>.csv`.
2. KasperskyWscClean onde ha FirewallProduct orfao do Kaspersky na Central de Seguranca
   (so o registro de firewall cujo exe sumiu; AntiVirusProduct fica).
3a. FirewallOn so nas maquinas do EC com RDP publicado (`ec.delirio.com.br:<porta>`): testa a porta
    deste PC antes (3 tentativas) e depois; se parar, FirewallRollback na hora e reteste.
    Fica FORA do firewall (resumo "RDP nao verificavel"): sem resposta antes, porta invalida,
    3389, porta repetida na loja, estado do RDP desconhecido, ou este PC na LAN da loja.
3b. FirewallOn nas demais com perfil desligado.
4. Install `-SkipInstalled` (pula quem ja tem token + servicos rodando + mesmo central). Fora:
   RDPGuard e disco C: < 1 GB. Sem limite de lote (Andre autorizou instalacao em 2o plano).

Comando (PowerShell comum, PC do Andre, pasta `F:\RichClub\ipban-saas\deploy`):
`.\dispatch-install-services.ps1 -All -Action Rollout -ExcludeHostname 'BOH|^TERM'`
Uma loja so: trocar `-All` por `-Location <loja>`. `-DryRun` mostra o plano sem mexer.
Conferir depois (~5 min), gravando a saida:
`Start-Transcript F:\Temp\status-frota.txt -Force` ;
`.\dispatch-install-services.ps1 -All -Action Status -ExcludeHostname 'BOH|^TERM'` ; `Stop-Transcript`

Resultado 15/12/2026:
- Gavea 17:08 (piloto): 5 maquinas OK.
- `-All` 17:13: 63/67 responderam, Kaspersky orfao limpo na GERENTERSUL, FirewallOn em 33, IPBan
  disparado/conferido em 60. Status ~17:45: **59 OK** (servicos Running/Automatic, override
  false/false, GlobalBlacklist ativa -- lojas 24 IPs, EC 2565 --, heartbeat e lista aplicada).
- Pendentes: SERGIO (apta, instalacao nao disparou -- `-Hostname '^S.RGIO$' -Action Install`),
  PNANDO-ESC dispensada (ambiente domestico, decisao do Andre 15/12: fica sem firewall, nao
  tratar), offline Cozinha-ASS/RH-ESC/SECRETARIA-ESC/NUTRIGAV
  (rodar o Rollout de novo), RDPGuard KIONE-ESC/PAM-ESC/WIN-RS6C9BGDIJ5 (troca a desenhar),
  TERM/BOH (decisao do Aloha).
- pfSense: ruleset das 10 lojas voltou a carregar 15/12 (Delirio 78ec8481 + correcao manual);
  NAT de RDP apagado nas lojas e das maquinas extintas do EC. So o EC publica RDP agora.

## D5. Antes de trocar o RDPGuard (condicoes do Andre, 17/12/2026)

Nenhum RDPGuard sai (KIONE-ESC, PAM-ESC, WIN-RS6C9BGDIJ5) antes destes 3 itens. Tudo em segundo
plano (`run_powershell`), sem assumir a tela de ninguem.

1. **Provar que o IPBan bane sozinho quem erra a senha no RDP** (Bruno, `ec.delirio.com.br:45625`).
   O teste de 06/12 so provou ban/unban manual (1.2.3.4 via comando do central).
   ```
   $meuIp = (Invoke-RestMethod https://api.ipify.org)
   .\dispatch-install-services.ps1 -Hostname "^Bruno$" -Action Bans -Ip $meuIp     # antes: "nao", auditoria Logon com Falha
   ```
   - No PC do Andre: `mstsc /v:ec.delirio.com.br:45625`, usuario inexistente (ex. `teste-ipban`),
     senha errada 5 vezes. NAO usar senha certa: logon com sucesso derruba a sessao do Bruno.
   - `-Action Bans -Ip $meuIp` de novo: esperado IP em `IPBan_Block_0`, linha "Banning" no log,
     4625/140 do IP contados.
   - `Test-NetConnection ec.delirio.com.br -Port 45625` -> esperado `TcpTestSucceeded: False`.
   - `.\dispatch-install-services.ps1 -Hostname "^Bruno$" -Action Unban -Ip $meuIp` -> OK, e o
     `Test-NetConnection` volta a `True`.
   - Se o IP nao for banido: ler no Bans se ha 4625 do IP (sem 4625 = auditoria/NLA), se ha 4625
     SEM IP na ultima hora (NLA nao registra a origem) e se o log mostra o IP como interno (pfSense
     trocando a origem; `ProcessInternalIPAddresses=false` ignora).
2. **Migrar os bans do RDPGuard**: `-Hostname "^<HOST>$" -Action RdpGuardProbe` nas 3 maquinas
   mostra onde o RDPGuard guarda bans/whitelist (arquivos com contagem de IPv4, regras de firewall).
   A exportacao para a lista da loja (Bloqueio de IPs do Delirio) vem depois, conforme o formato achado.
3. **SERGIO x pasta na WIN-RS6C9BGDIJ5**:
   `-Hostname "^WIN-RS6C9BGDIJ5$" -Action RdpGuardProbe -Ip <IP do SERGIO>` (192.168.17.205 pelo
   alias do pfSense; conferir no inventario) -> linhas do RDPGuard com o IP e falhas 4625 de 30 dias
   agrupadas por conta/motivo (ex.: 0xC000006A = senha errada, credencial salva velha no SERGIO).
   O IPBan nao baniria o SERGIO (`ProcessInternalIPAddresses=false`), mas a causa tem que ser achada.

## E. Bruno primeiro

FEITO 15/12/2026 10:46: token mantido, override false/false imposto (antes estava ausente =
handler true, mandava IP banido + usuario tentado pro api.ipban.com), 2560 IPs em 3 regras,
heartbeat 3s, lista aplicada=sim. Repetir so se o Status voltar a mostrar ATENCAO.

11. `.\dispatch-install-services.ps1 -Hostname "^Bruno$" -Action Install` (SEM `-Reenroll`).
    Esperado: sondagem `token=True -> mantem token` (sem cadastro, sem Key Vault), disparo
    `OK tarefa`. Se o Bruno sair em "Excluidas", a localidade dele no Delirio nao e loja:
    corrigir no Delirio primeiro.
12. Em ~2 min: `.\dispatch-install-services.ps1 -Hostname "^Bruno$" -Action Status`
    Esperado: `RESULT: OK`, IPBan e IPBanCompanion Running/Automatic, override
    `UseDefaultBannedIPAddressHandler=false | ProcessInternalIPAddresses=false` (sem ATENCAO),
    regras GlobalBlacklist com o numero de IPs da lista da loja, central `heartbeat ha <5 min`
    e `lista aplicada=sim`.

## F. Uma BOH do zero + observar 24-48h

13. Escolher 1 BOH apta no inventario (15/12: so a BSHOPBOH; firewall ligado e RDP 3389 aberto): `.\dispatch-install-services.ps1 -Hostname "^<HOST-BOH>$" -Action Install`
14. Status logo depois e de novo em 24h e 48h (`-Hostname ... -Action Status`). Conferir:
    - regras GlobalBlacklist ativas, IPs = `count` da loja no passo 6;
    - central: heartbeat nunca ATRASADO, `lista aplicada=sim`;
    - nenhum IP interno banido (10.x, 172.16-31.x, 192.168.x) nas regras `IPBan_*` da maquina;
    - override sem ATENCAO;
    - loja: caixa/POS e Aloha funcionando normal (perguntar a loja), sem queixa de rede.
    Qualquer problema: rollback (secao H) e parar o rollout.

## G. Lotes por loja

15. Uma loja por vez, de preferencia fora do horario de atendimento:
    `.\dispatch-install-services.ps1 -Location <loja> -Action Install -BohFirst -Max 3`
    (3 e o padrao: cada maquina nova baixa ~76 MB de uma vez pelo link da loja, o mesmo do POS).
16. Depois de cada lote: `.\dispatch-install-services.ps1 -Location <loja> -Action Status`.
    Proximo lote so com o anterior todo OK.
17. Pendentes no fim de cada execucao: rodar de novo exatamente como o motivo diz. Em
    especial `token girado e nao entregue: rodar de novo com -Reenroll` -> repetir COM
    `-Reenroll` (sem ele a sondagem ve o token antigo, ja invalido no central, e nao entrega o
    novo). Disparo OK mas Status com central ATRASADO depois de uma reinstalacao com
    `-Reenroll`: o instalador pode ter falhado antes de gravar o token novo -> `-Reenroll` de novo.

## H. Rollback

- Desinstalar uma maquina (servicos e regras removidos; pastas ficam):
  `.\dispatch-install-services.ps1 -Hostname "^<HOST>$" -Action Uninstall`
- Desligar o envio do Delirio PRIMEIRO (antes de mexer na lista: com o sync ligado, uma lista
  esvaziada e sobrescrita pelo reenvio de 15 min). O valor e fixo no env do app PM2 em
  `server/ecosystem.config.js` (`FEATURE_IPBAN_SAAS_SYNC: 'true'`); `.env` nao tem efeito, pois o
  `safe-restart.sh` roda `pm2 start ecosystem.config.js`. Caminho suportado: trocar essa linha
  para `'false'` no repo, commit + push -> o CI faz deploy nas 2 VMs do HA (que roda o
  `safe-restart.sh`). Emergencia: editar `/opt/dt-manager/ecosystem.config.js` na mao nas DUAS
  VMs e rodar `bash /opt/dt-manager/infra/safe-restart.sh` (nunca `pm2 restart` direto); o
  proximo deploy do CI sobrescreve essa edicao, entao o repo tem que ser corrigido tambem.
- Esvaziar a lista de uma loja (as maquinas limpam a Blacklist no proximo heartbeat):
  ```
  $k = az keyvault secret show --vault-name kv-dt-manager --name IPBAN-SAAS-API-KEY --query value -o tsv
  Invoke-RestMethod -Method Put "https://ipban.softwareinovations.com.br/api/sites/<loja>/blocklist" -Headers @{ Authorization = "Bearer $k" } -ContentType "application/json" -Body '{"ips":[]}'
  $k = $null
  ```

## I. Limpeza de blobs

- Cada execucao de Install/Uninstall sobe pro `dtmanagerdr/deploy` o instalador e (Install) os
  2 zips (~76 MB por execucao); nada apaga sozinho. Apagar depois que o SAS do lote expirou
  (2h), conferindo antes com `--dryrun`:
  ```
  $ak = az storage account keys list --account-name dtmanagerdr --query "[0].value" -o tsv
  $cut = (Get-Date).ToUniversalTime().AddHours(-2).ToString("yyyy-MM-ddTHH:mmZ")
  az storage blob delete-batch --account-name dtmanagerdr --account-key $ak --source deploy --pattern "ipban-*svc-*.zip" --if-unmodified-since $cut --dryrun
  az storage blob delete-batch --account-name dtmanagerdr --account-key $ak --source deploy --pattern "ipban-install-services-*.ps1" --if-unmodified-since $cut --dryrun
  $ak = $null
  ```
  (tirar `--dryrun` para apagar). `ipban-enroll-*.json` contem token e o dispatcher ja apaga;
  se algum sobrar (aviso "ATENCAO: nao consegui apagar o blob"), apagar na hora.
