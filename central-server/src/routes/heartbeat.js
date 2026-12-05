const express = require('express');
const { pool } = require('../db/pool');
const { machineAuth } = require('../auth/machineAuth');

const router = express.Router();

router.post('/', machineAuth, async (req, res, next) => {
  const { events = [] } = req.body;
  const machineId = req.machineId;

  const client = await pool.connect();
  try {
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
    await client.query('ROLLBACK');
    next(err);
  } finally {
    client.release();
  }
});

module.exports = router;
