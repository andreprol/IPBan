const crypto = require('crypto');
const express = require('express');
const { pool } = require('../db/pool');
const { tenantAuth, hashApiKey } = require('../auth/tenantAuth');

const router = express.Router();

// 1000 itens de roster passam de 100KB (padrao); limite proprio, so apos a chave validada.
const parseJson = express.json({ limit: '256kb' });

const EXTERNAL_ID_RE = /^[A-Za-z0-9-]{1,64}$/;
const HOSTNAME_RE = /^[A-Za-z0-9._-]{1,63}$/;
const MAX_ROSTER = 1000;

function validMachine(m) {
  return (
    m !== null &&
    typeof m === 'object' &&
    typeof m.externalId === 'string' && EXTERNAL_ID_RE.test(m.externalId) &&
    typeof m.hostname === 'string' && HOSTNAME_RE.test(m.hostname)
  );
}

function newMachineToken() {
  return `ipbm_${crypto.randomBytes(32).toString('base64url')}`;
}

async function findSite(tenantId, siteKey) {
  const { rows } = await pool.query(
    `SELECT id FROM site WHERE tenant_id = $1 AND site_key = $2`,
    [tenantId, siteKey]
  );
  return rows[0] || null;
}

// POST /api/sites/:key/machines  { externalId, hostname }
// Cadastra (ou recadastra) a maquina na loja e devolve o token UMA vez.
// Recadastro (reinstalacao) gera token novo: o antigo deixa de valer, e a
// maquina reaplica a lista da loja (versao zerada).
router.post('/:key/machines', tenantAuth, parseJson, async (req, res, next) => {
  try {
    const body = req.body || {};
    if (!validMachine(body)) {
      return res.status(400).json({ error: 'externalId (A-Za-z0-9-, ate 64) e hostname (A-Za-z0-9._-, ate 63) obrigatorios' });
    }
    const site = await findSite(req.tenantId, req.params.key);
    if (!site) {
      return res.status(404).json({ error: 'loja nao encontrada' });
    }

    const token = newMachineToken();
    const { rows } = await pool.query(
      `INSERT INTO machine (tenant_id, site_id, external_id, hostname, api_token_hash)
       VALUES ($1, $2, $3, $4, $5)
       ON CONFLICT (tenant_id, external_id) WHERE external_id IS NOT NULL DO UPDATE
         SET site_id = EXCLUDED.site_id,
             hostname = EXCLUDED.hostname,
             api_token_hash = EXCLUDED.api_token_hash,
             api_token = NULL,
             blocklist_version = NULL,
             blocklist_applied_at = NULL
       RETURNING id`,
      [req.tenantId, site.id, body.externalId, body.hostname, hashApiKey(token)]
    );

    res.status(201).json({
      machineId: rows[0].id,
      externalId: body.externalId,
      site: req.params.key,
      token,
    });
  } catch (err) {
    next(err);
  }
});

// PUT /api/sites/:key/machines  { machines: [{ externalId, hostname }] }
// Roster: poe na loja as maquinas JA cadastradas. Nao cria (sem token nao serve)
// e nao remove quem nao veio na lista (pode estar em "Manutencao").
router.put('/:key/machines', tenantAuth, parseJson, async (req, res, next) => {
  try {
    const list = (req.body || {}).machines;
    if (!Array.isArray(list) || list.length > MAX_ROSTER) {
      return res.status(400).json({ error: `machines deve ser lista de ate ${MAX_ROSTER} itens` });
    }
    const site = await findSite(req.tenantId, req.params.key);
    if (!site) {
      return res.status(404).json({ error: 'loja nao encontrada' });
    }

    const valid = new Map();
    for (const m of list) {
      if (validMachine(m)) valid.set(m.externalId, m.hostname);
    }
    const rejected = list.length - valid.size;
    const ids = [...valid.keys()];
    const hostnames = ids.map((id) => valid.get(id));

    const { rows } = await pool.query(
      `WITH incoming AS (
         SELECT * FROM unnest($3::text[], $4::text[]) AS t(external_id, hostname)
       ), prev AS (
         SELECT m.id, m.site_id AS old_site, i.hostname
         FROM machine m JOIN incoming i ON i.external_id = m.external_id
         WHERE m.tenant_id = $1
       ), upd AS (
         UPDATE machine m
            SET site_id = $2,
                hostname = p.hostname,
                blocklist_version = CASE WHEN p.old_site <> $2 THEN NULL ELSE m.blocklist_version END,
                blocklist_applied_at = CASE WHEN p.old_site <> $2 THEN NULL ELSE m.blocklist_applied_at END
           FROM prev p WHERE m.id = p.id
         RETURNING p.old_site
       )
       SELECT count(*)::int AS matched,
              count(*) FILTER (WHERE old_site <> $2)::int AS moved
       FROM upd`,
      [req.tenantId, site.id, ids, hostnames]
    );

    const matched = rows[0].matched;
    res.json({
      site: req.params.key,
      matched,
      moved: rows[0].moved,
      unknown: ids.length - matched,
      rejected,
    });
  } catch (err) {
    next(err);
  }
});

module.exports = router;
