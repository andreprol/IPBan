const express = require('express');
const { pool } = require('../db/pool');
const { machineAuth } = require('../auth/machineAuth');

const router = express.Router();

router.post('/', machineAuth, async (req, res, next) => {
  const machineId = req.machineId;

  let client;
  try {
    const { events = [], blocklist_version: reportedVersion } = req.body || {};
    // Companion antigo nao manda o campo (undefined): nao mexe na coluna.
    // Novo manda string (versao aplicada) ou null (nunca aplicou nada).
    const reported = typeof reportedVersion === 'string' ? reportedVersion : null;
    const reportsVersion = reportedVersion !== undefined;
    client = await pool.connect();
    await client.query('BEGIN');

    for (const event of events) {
      await client.query(
        `INSERT INTO ban_event (machine_id, ip_address, reason, banned_at)
         VALUES ($1, $2, $3, $4)`,
        [machineId, event.ip_address, event.reason || 'auto', event.banned_at]
      );
    }

    await client.query(
      `UPDATE machine SET last_heartbeat_at = now() WHERE id = $1`,
      [machineId]
    );

    if (reportsVersion) {
      await client.query(
        `UPDATE machine
           SET blocklist_applied_at = CASE WHEN blocklist_version IS DISTINCT FROM $2::text
                                           THEN now() ELSE blocklist_applied_at END,
               blocklist_version = $2::text
         WHERE id = $1`,
        [machineId, reported]
      );
    }

    // Lista negra da loja: so vai na resposta quando a versao da loja difere da
    // que o Companion diz ter aplicado. Loja sem lista cadastrada = campo ausente
    // (Companion nao mexe na Blacklist). Companion antigo nunca recebe o campo.
    let blocklist;
    if (reportsVersion) {
      const bl = await client.query(
        `SELECT b.version, b.ips FROM site_blocklist b
           JOIN machine m ON m.site_id = b.site_id
         WHERE m.id = $1`,
        [machineId]
      );
      if (bl.rows.length > 0 && bl.rows[0].version !== reported) {
        blocklist = { version: bl.rows[0].version, ips: bl.rows[0].ips };
      }
    }

    const pending = await client.query(
      `SELECT id, type, ip_address FROM command
       WHERE machine_id = $1 AND status = 'pending'`,
      [machineId]
    );

    if (pending.rows.length > 0) {
      // Tradeoff aceito pra Fase 1: marcamos 'applied' já ao devolver no heartbeat,
      // sem esperar ack do agent. Se o agent não conseguir aplicar de fato, isso
      // aparece como divergência (novo ban/estado) no próximo heartbeat, não como
      // erro imediato. Revisitar se causar confusão no uso real (ver plano Task 2).
      await client.query(
        `UPDATE command SET status = 'applied', applied_at = now()
         WHERE id = ANY($1::int[])`,
        [pending.rows.map((r) => r.id)]
      );
    }

    await client.query('COMMIT');

    const body = {
      commands: pending.rows.map((r) => ({ type: r.type, ip_address: r.ip_address })),
    };
    if (blocklist) {
      body.blocklist = blocklist;
    }
    res.json(body);
  } catch (err) {
    if (client) {
      await client.query('ROLLBACK');
    }
    next(err);
  } finally {
    if (client) {
      client.release();
    }
  }
});

module.exports = router;
