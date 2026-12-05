const { pool } = require('../db/pool');

async function machineAuth(req, res, next) {
  const header = req.headers.authorization || '';
  const token = header.startsWith('Bearer ') ? header.slice(7) : null;
  if (!token) {
    return res.status(401).json({ error: 'missing token' });
  }

  const { rows } = await pool.query(
    'SELECT id FROM machine WHERE api_token = $1',
    [token]
  );
  if (rows.length === 0) {
    return res.status(401).json({ error: 'invalid token' });
  }

  req.machineId = rows[0].id;
  next();
}

module.exports = { machineAuth };
