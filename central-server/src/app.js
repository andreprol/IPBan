const express = require('express');
const heartbeatRouter = require('./routes/heartbeat');

const app = express();
app.use(express.json());
app.use('/api/heartbeat', heartbeatRouter);

if (require.main === module) {
  const port = process.env.PORT || 3000;
  app.listen(port, () => console.log(`central-server ouvindo na porta ${port}`));
}

module.exports = app;
