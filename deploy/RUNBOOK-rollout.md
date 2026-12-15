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

## E. Bruno primeiro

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

13. Escolher 1 BOH apta no inventario: `.\dispatch-install-services.ps1 -Hostname "^<HOST-BOH>$" -Action Install`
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
