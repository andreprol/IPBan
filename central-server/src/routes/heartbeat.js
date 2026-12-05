const express = require('express');
const { pool } = require('../db/pool');
const { machineAuth } = require('../auth/machineAuth');

const router = express.Router();

router.post('/', machineAuth, async (req, res) => {
  const { events = [] } = req.body;
  const machineId = req.machineId;

  for (const event of events) {
    await pool.query(
      `INSERT INTO ban_event (machine_id, ip_address, reason, banned_at)
       VALUES ($1, $2, $3, $4)`,
      [machineId, event.ip_address, event.reason || 'auto', event.banned_at]
    );
  }

  await pool.query(
    `UPDATE machine SET last_heartbeat_at = now() WHERE id = $1`,
    [machineId]
  );

  const pending = await pool.query(
    `SELECT id, type, ip_address FROM command
     WHERE machine_id = $1 AND status = 'pending'`,
    [machineId]
  );

  if (pending.rows.length > 0) {
    await pool.query(
      `UPDATE command SET status = 'applied', applied_at = now()
       WHERE id = ANY($1::int[])`,
      [pending.rows.map((r) => r.id)]
    );
  }

  res.json({
    commands: pending.rows.map((r) => ({ type: r.type, ip_address: r.ip_address })),
  });
});

module.exports = router;
