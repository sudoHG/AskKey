// Serves Ask Key's downloads and update feed from this domain (ADR 0011).
// GitHub Releases stays the only place the files are published: each request
// streams the release asset, so publishing a release needs no website deploy.
// _routes.json sends only the paths below here. The feed and the archives are
// signed, so nothing on this path is trusted for integrity.

const RELEASES = 'https://github.com/sudoHG/AskKey/releases';
const HEADERS_TIMEOUT = 10_000; // Milliseconds until GitHub starts to answer.
const LATEST = new Set(['AskKey.dmg', 'AskKey.dmg.sha256']);
const VERSIONED = /^AskKey-(\d+\.\d+\.\d+)\.dmg(?:\.sha256)?$/;

export function assetURL(pathname) {
  if (pathname === '/appcast.xml') return `${RELEASES}/latest/download/appcast.xml`;
  const name = pathname.startsWith('/download/') ? pathname.slice('/download/'.length) : '';
  if (LATEST.has(name)) return `${RELEASES}/latest/download/${name}`;
  const version = VERSIONED.exec(name)?.[1];
  return version ? `${RELEASES}/download/v${version}/${name}` : null;
}

function contentType(name) {
  if (name.endsWith('.xml')) return 'application/xml; charset=utf-8';
  return name.endsWith('.sha256') ? 'text/plain; charset=utf-8' : 'application/x-apple-diskimage';
}

export default {
  async fetch(request, env) {
    const source = assetURL(new URL(request.url).pathname);
    if (!source) return env.ASSETS.fetch(request);
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response(null, { status: 405, headers: { Allow: 'GET, HEAD' } });
    }

    // Pass on none of the visitor's headers. Cloudflare itself adds their IP
    // address to requests that leave its network.
    const deadline = new AbortController();
    const timer = setTimeout(() => deadline.abort(), HEADERS_TIMEOUT);
    const asset = await fetch(source, { method: request.method, signal: deadline.signal }).catch(() => null);
    clearTimeout(timer);
    // GitHub may still answer the visitor directly when it does not answer here.
    if (asset?.status !== 200) return Response.redirect(source, 302);

    const name = source.slice(source.lastIndexOf('/') + 1);
    const headers = new Headers({
      'Content-Type': contentType(name),
      'Cache-Control': 'no-cache',
      'X-Content-Type-Options': 'nosniff',
      'X-Robots-Tag': 'noindex',
    });
    const length = asset.headers.get('Content-Length');
    if (length) headers.set('Content-Length', length);
    if (name !== 'appcast.xml') {
      headers.set('Content-Disposition', `attachment; filename="${name}"`);
    }
    return new Response(asset.body, { headers });
  },
};
