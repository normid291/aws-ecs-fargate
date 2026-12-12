const test = require('node:test');
const assert = require('node:assert');
const { createApp } = require('../server');

// Start on an ephemeral port rather than importing a listening server, so the
// test owns the lifecycle and nothing leaks between tests.
function start() {
  return new Promise((resolve) => {
    const server = createApp().listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      resolve({ server, base: `http://127.0.0.1:${port}` });
    });
  });
}

test('health reports healthy', async () => {
  const { server, base } = await start();
  try {
    const res = await fetch(`${base}/health`);
    assert.strictEqual(res.status, 200);
    const body = await res.json();
    assert.strictEqual(body.status, 'healthy');
    assert.strictEqual(body.service, 'backend');
  } finally {
    server.close();
  }
});

test('health is also available under /api, which is the path the ALB forwards', async () => {
  const { server, base } = await start();
  try {
    const res = await fetch(`${base}/api/health`);
    assert.strictEqual(res.status, 200);
    assert.strictEqual((await res.json()).status, 'healthy');
  } finally {
    server.close();
  }
});

test('data returns a timestamp, a commit and a region', async () => {
  const { server, base } = await start();
  try {
    const res = await fetch(`${base}/api/data`);
    assert.strictEqual(res.status, 200);
    const body = await res.json();
    assert.ok(!Number.isNaN(Date.parse(body.timestamp)), 'timestamp parses');
    assert.strictEqual(body.commit, process.env.COMMIT_SHA || 'dev');
    assert.strictEqual(body.region, process.env.AWS_REGION || 'unknown');
  } finally {
    server.close();
  }
});

test('data echoes a request id when one is supplied', async () => {
  const { server, base } = await start();
  try {
    const res = await fetch(`${base}/api/data`, { headers: { 'x-request-id': 'abc123' } });
    assert.strictEqual((await res.json()).requestId, 'abc123');
  } finally {
    server.close();
  }
});

test('an unknown path is a 404, not the index page', async () => {
  const { server, base } = await start();
  try {
    const res = await fetch(`${base}/nope`);
    assert.strictEqual(res.status, 404);
  } finally {
    server.close();
  }
});

test('the framework is not advertised', async () => {
  const { server, base } = await start();
  try {
    const res = await fetch(`${base}/health`);
    assert.strictEqual(res.headers.get('x-powered-by'), null);
  } finally {
    server.close();
  }
});
