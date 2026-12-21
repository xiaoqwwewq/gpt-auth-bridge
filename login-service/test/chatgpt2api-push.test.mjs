import assert from 'node:assert/strict';
import test from 'node:test';
import { once } from 'node:events';
import { createApp } from '../src/app/create-app.js';
import { registerRemotePushRoutes, toChatGPT2ApiImportLine } from '../lib/remote-push.js';

const b64 = value => Buffer.from(JSON.stringify(value)).toString('base64url');
const sessionToken = (overrides = {}) => [
  b64({ alg: 'RS256', typ: 'JWT' }),
  b64({
    iat: 1700000000,
    exp: 4102444800,
    'https://api.openai.com/auth': {
      chatgpt_user_id: 'user-fixture',
      chatgpt_account_id: 'account-fixture',
      chatgpt_plan_type: 'free',
    },
    ...overrides,
  }),
  'fixture-signature',
].join('.');

function pushAccount(overrides = {}) {
  return {
    name: 'bridge@example.com',
    email: 'bridge@example.com',
    openai_password: 'fixture-password',
    two_factor_secret: 'JBSWY3DPEHPK3PXP',
    session_access_token: sessionToken(),
    ...overrides,
  };
}

async function fixture(t, fetchImpl) {
  const app = createApp();
  registerRemotePushRoutes(app, { fetchImpl });
  const server = app.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }));
  return async (path, body) => {
    const response = await fetch(`http://127.0.0.1:${server.address().port}/api/push/${path}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    });
    return { status: response.status, body: await response.json() };
  };
}

test('ChatGPT2API import line uses only the Web Session token and maps credentials', () => {
  const account = pushAccount();
  const mapped = toChatGPT2ApiImportLine(account);
  const line = JSON.parse(mapped.line);
  assert.equal(line.email, 'bridge@example.com');
  assert.equal(line.password, 'fixture-password');
  assert.equal(line.twofa, 'JBSWY3DPEHPK3PXP');
  assert.equal(line.account.access_token, account.session_access_token);
  assert.equal(line.account.source_type, 'web');
  assert.equal(line.account.user_id, 'user-fixture');
  assert.equal(line.account.account_id, 'account-fixture');
  assert.equal(line.account.type, 'free');
  assert.equal(Object.hasOwn(line.account, 'refresh_token'), false);
  assert.throws(() => toChatGPT2ApiImportLine({ ...account, session_access_token: '' }), /Web Session/);
});

test('ChatGPT2API check uses the admin endpoint without exposing the key in the response', async t => {
  const calls = [];
  const push = await fixture(t, async (url, options) => {
    calls.push({ url, method: options.method, authorization: options.headers.Authorization });
    return Response.json({ settings: {}, bridge: {}, scheduler: {} });
  });
  const result = await push('chatgpt2api/check', {
    settings: { baseUrl: 'https://chatgpt2api.test', adminKey: 'fixture-admin-key' },
  });
  assert.equal(result.status, 200);
  assert.equal(result.body.ok, true);
  assert.deepEqual(calls, [{
    url: 'https://chatgpt2api.test/api/credentials/refresh-settings',
    method: 'GET',
    authorization: 'Bearer fixture-admin-key',
  }]);
  assert.doesNotMatch(JSON.stringify(result.body), /fixture-admin-key/);
});

test('ChatGPT2API push imports one Web Session account through the credentials import endpoint', async t => {
  const calls = [];
  const push = await fixture(t, async (url, options) => {
    calls.push({ url, options });
    return Response.json({
      credentials: { added: 1, updated: 0, skipped: 0, invalid: 0, parsed: 1 },
      accounts: { added: 1, updated: 0, skipped: 0, failed: 0, not_provided: 0 },
      errors: [],
      warnings: [],
    });
  });
  const result = await push('chatgpt2api', {
    settings: { baseUrl: 'https://chatgpt2api.test', adminKey: 'fixture-admin-key' },
    accounts: [pushAccount()],
    itemIds: ['account-1'],
  });
  assert.equal(result.status, 200);
  assert.equal(result.body.ok, true);
  assert.equal(result.body.imported, 1);
  assert.equal(result.body.results[0].status, 'success');
  assert.equal(result.body.results[0].itemId, 'account-1');
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, 'https://chatgpt2api.test/api/credentials/import');
  assert.equal(calls[0].options.method, 'POST');
  assert.equal(calls[0].options.headers.Authorization, 'Bearer fixture-admin-key');
  const body = JSON.parse(calls[0].options.body);
  assert.equal(body.duplicate_action, 'update');
  assert.equal(body.account_action, 'update');
  const line = JSON.parse(body.content.trim());
  assert.equal(line.email, 'bridge@example.com');
  assert.equal(line.account.source_type, 'web');
  assert.equal(line.account.access_token, pushAccount().session_access_token);
  assert.doesNotMatch(JSON.stringify(result.body), /fixture-admin-key|fixture-password|JBSWY3DPEHPK3PXP|fixture-signature/);
});

test('ChatGPT2API push rejects codex-only accounts and duplicate emails before any remote request', async t => {
  let called = false;
  const push = await fixture(t, async () => { called = true; return Response.json({}); });
  const settings = { baseUrl: 'https://chatgpt2api.test', adminKey: 'fixture-admin-key' };
  const codexOnly = await push('chatgpt2api', {
    settings,
    accounts: [{ ...pushAccount(), session_access_token: '' }],
  });
  assert.equal(codexOnly.status, 400);
  assert.equal(codexOnly.body.code, 'INVALID_PUSH_PAYLOAD');
  const duplicate = await push('chatgpt2api', {
    settings,
    accounts: [pushAccount(), pushAccount({ name: 'second' })],
  });
  assert.equal(duplicate.status, 400);
  assert.equal(duplicate.body.code, 'INVALID_PUSH_PAYLOAD');
  assert.equal(called, false);
});

test('ChatGPT2API syncVerify polls the account operation after import', async t => {
  const urls = [];
  const push = await fixture(t, async (url, options) => {
    urls.push(`${options.method} ${url}`);
    if (url.endsWith('/api/credentials/import')) {
      return Response.json({
        credentials: { added: 1, updated: 0, invalid: 0 },
        accounts: { added: 0, updated: 1, failed: 0 },
        errors: [], warnings: [],
      });
    }
    if (url.endsWith('/api/accounts/sync')) {
      assert.deepEqual(JSON.parse(options.body), { access_tokens: [pushAccount().session_access_token] });
      return Response.json({ progress_id: 'progress-1', target_ids: ['acct_fixture'], errors: [] });
    }
    if (url.endsWith('/api/accounts/operations/progress-1')) {
      return Response.json({ done: true, result: { synced: 1, errors: [] } });
    }
    throw new Error(`unexpected ${options.method} ${url}`);
  });
  const result = await push('chatgpt2api', {
    settings: { baseUrl: 'https://chatgpt2api.test', adminKey: 'fixture-admin-key', syncVerify: true },
    accounts: [pushAccount()],
  });
  assert.equal(result.status, 200);
  assert.equal(result.body.imported, 1);
  assert.deepEqual(urls, [
    'POST https://chatgpt2api.test/api/credentials/import',
    'POST https://chatgpt2api.test/api/accounts/sync',
    'GET https://chatgpt2api.test/api/accounts/operations/progress-1',
  ]);
});

test('ChatGPT2API syncVerify failure is reported as a retryable failed push item', async t => {
  const push = await fixture(t, async (url) => {
    if (url.endsWith('/api/credentials/import')) {
      return Response.json({
        credentials: { added: 1, updated: 0, invalid: 0 },
        accounts: { added: 1, updated: 0, failed: 0 },
        errors: [], warnings: [],
      });
    }
    if (url.endsWith('/api/accounts/sync')) {
      return Response.json({ progress_id: 'progress-2', target_ids: ['acct_fixture'], errors: [] });
    }
    if (url.endsWith('/api/accounts/operations/progress-2')) {
      return Response.json({ done: true, result: { synced: 0, errors: [{ id: 'acct_fixture', message: 'token invalidated' }] } });
    }
    throw new Error('unexpected request');
  });
  const result = await push('chatgpt2api', {
    settings: { baseUrl: 'https://chatgpt2api.test', adminKey: 'fixture-admin-key', syncVerify: true },
    accounts: [pushAccount()],
  });
  assert.equal(result.status, 200);
  assert.equal(result.body.imported, 0);
  assert.equal(result.body.results[0].status, 'failed');
  assert.equal(result.body.results[0].retryable, true);
  assert.match(result.body.results[0].error, /token invalidated/);
});
