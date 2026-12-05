# IPBan SaaS — Fase 1: Frota Interna (Delirio Manager)

**Data**: 2026-12-05
**Status**: Aprovado (design) — próximo passo é o plano de implementação

## Contexto

Decisão tomada em 04/12/2026 durante o fix do módulo Bloqueio de IPs (pfSense) do Delirio
Manager: regra de bloqueio no pfSense NUNCA vence uma regra NAT de port-forward (ex: RDP
exposto), porque o pfSense gera as regras `pass` associadas ao NAT numa função separada
(`filter_nat_rules_generate()`), sempre antes de processar as regras de usuário. Ou seja, um IP
malicioso continua conseguindo tentar RDP na máquina do Bruno (EC), mesmo bloqueado no pfSense da
loja. André já conhece o RDPGuard (pago, instalado em 192.168.17.252) que resolve isso bloqueando
no HOST — decidiu construir equivalente open-source próprio, e transformá-lo em produto.

Fork feito em 05/12/2026: [andreprol/IPBan](https://github.com/andreprol/IPBan), a partir de
[jjxtra/IPBan](https://github.com/jjxtra/IPBan) (C#, .NET, MIT — permite uso comercial), clonado
em `F:\RichClub\ipban-saas`, remote `upstream` apontando pro original pra puxar updates de
segurança depois.

**Projeto separado do Delirio Manager** — repositório próprio, escopo próprio, versionamento
próprio. Delirio Manager não muda nesta fase; o módulo Bloqueio de IPs (pfSense) já tem o fix de
ordem (floating+quick) aplicado nas 10 lojas desde 04/12/2026 e cobre qualquer tráfego sem NAT
port-forward. RDP especificamente continua sem bloqueio efetivo via pfSense — é exatamente o que
este projeto resolve, rodando no host.

## Decisões de escopo (Fase 1)

- **Cliente**: só a frota interna do Delirio Manager (~130 máquinas, 10 lojas). Sem venda
  externa nesta fase.
- **Billing**: fora de escopo agora. Vem depois, só se/quando abrir pra clientes externos.
  O schema do banco já nasce com `tenant_id` em toda tabela relevante, pra não precisar
  retrabalho de migração quando (se) billing for implementado — mas nenhum código de cobrança é
  escrito nesta fase.
- **Multi-tenant**: arquitetura pronta (tenant_id desde o início), mas só 1 tenant real existe
  hoje (André / Delirio Manager). Sem UI de onboarding de outros tenants.

## Arquitetura

```
Máquina da loja (ex: PC do Bruno, EC)
┌─────────────────────────────────────────────────────┐
│  IPBan (fork, sem mudança de core)                   │
│  - Lê Event Log (RDP/SSH falho)                      │
│  - Bane IP no Windows Firewall LOCAL                 │
│  - Dispara webhook recipe nativo em ban/unban        │
│                                                       │
│  Companion Agent (novo, C#)                          │
│  - Recebe webhook do IPBan                           │
│  - Heartbeat periódico pro servidor central          │
│  - Aplica comandos recebidos (ban manual / unban      │
│    via unban.txt, igual mecanismo nativo do IPBan)   │
└─────────────────────────────────────────────────────┘
                    ⇕ HTTPS
┌─────────────────────────────────────────────────────┐
│  Servidor Central (Node.js + Postgres)               │
│  VM Azure NOVA, separada do par HA do Delirio Manager│
│  - Recebe eventos de ban/unban de todas as máquinas  │
│  - Dashboard web: quem foi banido, onde, quando      │
│  - Tabelas com tenant_id desde o início              │
│  - Envia comandos pros agents (pull-based, no        │
│    heartbeat — mesmo padrão do agent Go do Delirio   │
│    Manager, já validado em 130 máquinas)             │
└─────────────────────────────────────────────────────┘
```

### Por que essa arquitetura

- IPBan continua fazendo exatamente o que já faz bem (bloqueio local, testado desde 2012) — zero
  risco de regressão no bloqueio em si.
- Companion Agent é a única peça nova por máquina — pequena, focada, testável isolada.
- Protocolo pull-based (heartbeat) reaproveita padrão já operando em produção (Delirio Manager,
  130 máquinas), em vez de reinventar comunicação em tempo real.
- VM Azure separada evita qualquer risco cruzado com a infra do Delirio Manager (HA existente).

### Trade-offs aceitos

- Mais uma peça rodando por máquina (IPBan + Companion Agent), não só IPBan sozinho.
- Custo de VM Azure novo desde já, mesmo com só 1 tenant real.
- Companion Agent em C# é código novo a manter — não é apenas configuração do IPBan.

## Modelo de dados (servidor central, Postgres)

- **`tenant`** — id, nome, plano. Hoje: 1 registro ("Delírio/André").
- **`site`** — id, tenant_id, nome. Espelha as 10 lojas do Delirio Manager.
- **`machine`** — id, site_id, hostname, status (online/offline), versão do Companion Agent.
- **`ban_event`** — id, machine_id, ip, motivo (RDP/SSH/etc), timestamp, origem (auto IPBan /
  manual via dashboard).
- **`command`** — id, machine_id, tipo (ban/unban/config), status (pendente/aplicado), criado_em.

## Protocolo de comunicação

Pull-based, igual ao agent Go do Delirio Manager:
1. Companion Agent manda heartbeat periódico (HTTPS) pro servidor central, incluindo eventos de
   ban/unban capturados desde o último heartbeat.
2. Servidor central responde o heartbeat com comandos pendentes pra aquela máquina (se houver).
3. Companion Agent aplica o comando localmente (escreve `unban.txt`/`ban.txt`, que o IPBan já
   observa nativamente) e reporta sucesso/falha no próximo heartbeat.

## Deploy / infraestrutura

- Servidor central: VM Azure nova (Linux), Node.js + PM2 + Postgres — mesmo padrão operacional
  já documentado pro Delirio Manager (safe-restart, decision.log), mas infraestrutura
  **separada** do par HA existente.
- Companion Agent: distribuído junto com o build do fork do IPBan. Update das máquinas segue o
  mesmo mecanismo pull-based já validado (agent compara a própria versão contra a do servidor a
  cada heartbeat, baixa sozinho quando desatualizado).

## Tratamento de falhas

- **Sem rede no Companion Agent**: IPBan continua bloqueando local — a proteção nunca depende do
  servidor central estar no ar.
- **Central fora do ar**: eventos ficam na fila local do Companion Agent, sincronizam quando o
  central voltar.
- **Comando pendente não aplicado**: fica visível no dashboard como "pendente" — sem timeout
  silencioso que escondesse a falha.

## Fora de escopo (Fase 1)

- Billing e qualquer cobrança.
- UI de onboarding multi-tenant / cliente externo.
- Venda ou suporte a clientes fora da frota Delirio Manager.

## Plano de validação

Rollout BOH-first (mesmo padrão já usado no Delirio Manager): validar em 1 máquina antes de
estender pras 10 lojas.
1. Companion Agent reporta um ban real (gerado pelo IPBan) pro dashboard central.
2. Comando de unban manual disparado pelo dashboard chega na máquina e é aplicado pelo IPBan.
3. Só depois disso, considerar rollout pra mais máquinas.
