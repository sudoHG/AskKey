// Run with: node --test site-src/worker.test.mjs
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { afterEach, test } from 'node:test';

const site = new URL('../site/', import.meta.url);
const source = await readFile(new URL('_worker.js', site), 'utf8');
const { default: worker, assetURL } = await import(`data:text/javascript,${encodeURIComponent(source)}`);

const RELEASES = 'https://github.com/sudoHG/AskKey/releases';
const env = { ASSETS: { fetch: async () => new Response('static', { status: 404 }) } };
const realFetch = globalThis.fetch;
afterEach(() => { globalThis.fetch = realFetch; });

function stubGitHub(respond) {
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    return respond();
  };
  return calls;
}

const get = (path, init) => worker.fetch(new Request(`https://askkey.sudohg.com${path}`, init), env);

test('maps only the feed and the release downloads', () => {
  assert.equal(assetURL('/appcast.xml'), `${RELEASES}/latest/download/appcast.xml`);
  assert.equal(assetURL('/download/AskKey.dmg'), `${RELEASES}/latest/download/AskKey.dmg`);
  assert.equal(assetURL('/download/AskKey.dmg.sha256'), `${RELEASES}/latest/download/AskKey.dmg.sha256`);
  assert.equal(assetURL('/download/AskKey-0.9.0.dmg'), `${RELEASES}/download/v0.9.0/AskKey-0.9.0.dmg`);
  assert.equal(assetURL('/download/AskKey-1.10.2.dmg.sha256'), `${RELEASES}/download/v1.10.2/AskKey-1.10.2.dmg.sha256`);
  for (const path of ['/', '/download/', '/download/appcast.xml', '/download/AskKey.zip',
    '/download/AskKey-0.9.dmg', '/download/AskKey-0.9.0.dmg/x', '/download/..%2FAskKey.dmg',
    '/download/AskKey-0.9.0.dmg.sha256.txt', '/x/download/AskKey.dmg']) {
    assert.equal(assetURL(path), null, path);
  }
});

test('streams the asset without passing on the visitor\'s headers', async () => {
  const calls = stubGitHub(() => new Response('dmg', { headers: { 'Content-Length': '3', 'Set-Cookie': 'a=b' } }));
  const response = await get('/download/AskKey.dmg?utm=x', { headers: { Cookie: 'c=d', 'User-Agent': 'Ask Key/0.9.0' } });
  assert.equal(response.status, 200);
  assert.equal(await response.text(), 'dmg');
  assert.equal(response.headers.get('Content-Length'), '3');
  assert.equal(response.headers.get('Content-Disposition'), 'attachment; filename="AskKey.dmg"');
  assert.equal(response.headers.get('Set-Cookie'), null);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, `${RELEASES}/latest/download/AskKey.dmg`);
  assert.deepEqual(Object.keys(calls[0].init).sort(), ['method', 'signal']);
});

test('serves the feed as XML that caches must check again', async () => {
  stubGitHub(() => new Response('<rss/>'));
  const response = await get('/appcast.xml');
  assert.equal(response.headers.get('Content-Type'), 'application/xml; charset=utf-8');
  assert.equal(response.headers.get('Cache-Control'), 'no-cache');
  assert.equal(response.headers.get('Content-Disposition'), null);
});

test('sends the visitor to GitHub when GitHub does not answer the worker', async () => {
  for (const respond of [() => new Response('no', { status: 503 }), () => { throw new TypeError('network'); }]) {
    stubGitHub(respond);
    const response = await get('/download/AskKey-0.9.0.dmg');
    assert.equal(response.status, 302);
    assert.equal(response.headers.get('Location'), `${RELEASES}/download/v0.9.0/AskKey-0.9.0.dmg`);
  }
});

test('stops waiting for GitHub after ten seconds, but not once it answers', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  globalThis.fetch = (url, { signal }) => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(signal.reason));
  });
  const stalled = get('/appcast.xml');
  t.mock.timers.tick(10_000);
  assert.equal((await stalled).status, 302);

  let answered;
  globalThis.fetch = async (url, { signal }) => { answered = signal; return new Response('dmg'); };
  assert.equal((await get('/download/AskKey.dmg')).status, 200);
  t.mock.timers.tick(60_000);
  assert.equal(answered.aborted, false);
});

test('refuses other methods and leaves other paths to the static site', async () => {
  const calls = stubGitHub(() => new Response('unused'));
  assert.equal((await get('/appcast.xml', { method: 'POST' })).status, 405);
  assert.equal((await get('/download/other')).status, 404);
  assert.equal(calls.length, 0);
});

test('the pages link to paths the worker answers', async () => {
  const routes = JSON.parse(await readFile(new URL('_routes.json', site), 'utf8'));
  assert.deepEqual(routes, { version: 1, include: ['/appcast.xml', '/download/*'], exclude: [] });
  for (const page of ['index.html', 'zh/index.html']) {
    const html = await readFile(new URL(page, site), 'utf8');
    const links = [...html.matchAll(/(?:href|downloadUrl)"?[=:] ?"(?:https:\/\/askkey\.sudohg\.com)?(\/download\/[^"]*)"/g)];
    assert.equal(links.length, 4, page);
    for (const [, path] of links) assert.ok(assetURL(path), path);
    assert.ok(!html.includes('/releases/latest/download/'), page);
  }
});
