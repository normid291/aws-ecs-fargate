const express = require('express');

// The commit is baked in at image build time, so anything answering the ALB
// can be traced back to the run that produced it.
const COMMIT = process.env.COMMIT_SHA || 'dev';
const REGION = process.env.AWS_REGION || 'unknown';

function createApp() {
  const app = express();
  app.disable('x-powered-by');

  app.get('/health', (req, res) => {
    res.json({ status: 'healthy', service: 'backend' });
  });

  // Kept under /api as well because the load balancer sends /api/* here.
  app.get('/api/health', (req, res) => {
    res.json({ status: 'healthy', service: 'backend' });
  });

  app.get('/api/data', (req, res) => {
    res.json({
      timestamp: new Date().toISOString(),
      service: 'backend',
      commit: COMMIT,
      region: REGION,
      // ECS injects the task metadata endpoint. The path carries the task id
      // plus a suffix, so take the 32 hex characters and nothing else; that is
      // the id list-tasks shows, which makes it comparable.
      taskId: ((process.env.ECS_CONTAINER_METADATA_URI_V4 || '').match(/([0-9a-f]{32})/) || [])[0] || null,
      requestId: req.headers['x-request-id'] || null,
    });
  });

  app.get('/version', (req, res) => {
    res.json({ commit: COMMIT, service: 'backend' });
  });

  // The load balancer only forwards /api/* to this service, so the version is
  // also served under that prefix. /version stays for direct container checks.
  app.get('/api/version', (req, res) => {
    res.json({ commit: COMMIT, service: 'backend' });
  });

  return app;
}

module.exports = { createApp };

if (require.main === module) {
  const port = Number(process.env.PORT || 3000);
  const server = createApp().listen(port, () => {
    console.log(`backend listening on ${port}, commit ${COMMIT}`);
  });

  // ECS sends SIGTERM and gives the task a short window before SIGKILL.
  // Draining here is what turns a rolling deploy into no dropped requests.
  const shutdown = (signal) => {
    console.log(`${signal} received, draining`);
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(1), 8000).unref();
  };
  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));
}
