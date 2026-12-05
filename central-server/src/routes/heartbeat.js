const express = require('express');
const { pool } = require('../db/pool');
const { machineAuth } = require('../auth/machineAuth');

const router = express.Router();

router.post('/', machineAuth, async (req, res, next) => {
  const machineId = req.machineId;

  let client;
  try {
    const { events = [] } = req.body || {};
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

    res.json({
      commands: pending.rows.map((r) => ({ type: r.type, ip_address: r.ip_address })),
    });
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
