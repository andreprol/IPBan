const { pool } = require('../db/pool');
const { hashApiKey } = require('./tenantAuth');

async function machineAuth(req, res, next) {
  const header = req.headers.authorization || '';
  const token = header.startsWith('Bearer ') ? header.slice(7) : null;
  if (!token) {
    return res.status(401).json({ error: 'missing token' });
  }

  try {
    const { rows } = await pool.query(
      'SELECT id FROM machine WHERE api_token_hash = $1',
      [hashApiKey(token)]
    );
    if (rows.length === 0) {
      return res.status(401).json({ error: 'invalid token' });
    }

    req.machineId = rows[0].id;
    next();
  } catch (err) {
    next(err);
  }
}

module.exports = { machineAuth };
