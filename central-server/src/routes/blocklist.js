const express = require('express');
const { pool } = require('../db/pool');
const { tenantAuth } = require('../auth/tenantAuth');
const { validateBlocklist, blocklistVersion } = require('../blocklist/ipValidation');

const router = express.Router();

// Lista de ~2.500 IPs da ~45KB de JSON; o padrao do express.json (100KB) nao
// cabe 10.000 IPs. Limite so nesta rota, e so DEPOIS da chave validada:
// anonimo nao faz o servidor ler 1MB.
const parseLargeJson = express.json({ limit: '1mb' });

async function findSite(tenantId, siteKey) {
  const { rows } = await pool.query(
    `SELECT id FROM site WHERE tenant_id = $1 AND site_key = $2`,
    [tenantId, siteKey]
  );
  return rows[0] || null;
}

// PUT /api/sites/:key/blocklist  { ips: ["1.2.3.4", ...] }
// Substitui a lista negra inteira da loja. Mesma lista de novo = nada muda.
// Itens que nao sao IP publico unico (rede interna, CIDR, reservado) sao
// DESCARTADOS e devolvidos em `rejected`: um item ruim vindo do pfSense nao
// pode travar a loja inteira (nem os desbloqueios chegariam as maquinas).
router.put('/:key/blocklist', tenantAuth, parseLargeJson, async (req, res, next) => {
  try {
    const result = validateBlocklist((req.body || {}).ips);
    if (result.error) {
      return res.status(400).json({ error: result.error });
    }

    const site = await findSite(req.tenantId, req.params.key);
    if (!site) {
      return res.status(404).json({ error: 'loja nao encontrada' });
    }

    const version = blocklistVersion(result.ips);
    const { rows } = await pool.query(
      `INSERT INTO site_blocklist (site_id, version, ips, updated_at)
       VALUES ($1, $2, $3, now())
       ON CONFLICT (site_id) DO UPDATE
         SET version = EXCLUDED.version, ips = EXCLUDED.ips, updated_at = now()
         WHERE site_blocklist.version IS DISTINCT FROM EXCLUDED.version
       RETURNING version`,
      [site.id, version, result.ips]
    );

    res.json({
      site: req.params.key,
      version,
      count: result.ips.length,
      changed: rows.length > 0,
      rejectedCount: result.invalidCount,
      rejected: result.invalid,
    });
  } catch (err) {
    next(err);
  }
});

// GET /api/sites/:key/blocklist — estado da loja: versao atual e quais
// maquinas ja aplicaram (sem devolver a lista de IPs). Cada maquina leva o
// externalId (null se cadastrada a mao) pro cliente casar com o proprio id.
router.get('/:key/blocklist', tenantAuth, async (req, res, next) => {
  try {
    const site = await findSite(req.tenantId, req.params.key);
    if (!site) {
      return res.status(404).json({ error: 'loja nao encontrada' });
    }
    const list = await pool.query(
      `SELECT version, cardinality(ips) AS count, updated_at FROM site_blocklist WHERE site_id = $1`,
      [site.id]
    );
    const machines = await pool.query(
      `SELECT hostname, external_id, blocklist_version, blocklist_applied_at, last_heartbeat_at
       FROM machine WHERE site_id = $1 ORDER BY hostname`,
      [site.id]
    );
    const current = list.rows[0] || null;
    res.json({
      site: req.params.key,
      version: current ? current.version : null,
      count: current ? current.count : 0,
      updatedAt: current ? current.updated_at : null,
      machines: machines.rows.map((m) => ({
        hostname: m.hostname,
        // id da maquina no sistema do cliente (Delirio): o hostname nao e unico
        externalId: m.external_id,
        applied: current !== null && m.blocklist_version === current.version,
        appliedAt: m.blocklist_applied_at,
        lastHeartbeatAt: m.last_heartbeat_at,
      })),
    });
  } catch (err) {
    next(err);
  }
});

module.exports = router;
