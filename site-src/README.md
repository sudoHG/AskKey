# Website source and deployment

`site/` is the website at https://askkey.sudohg.com, served as is: static HTML, CSS, a small script and assets. The only bundled code is the "How it works" film; its source and build are in [`how/`](how/README.md).

## Deploying

The site is a Cloudflare Pages project named `askkey` (Direct Upload), with the custom domain `askkey.sudohg.com`. Nothing deploys automatically: after a change to `site/` is merged into `main`, the maintainer (or an agent with the maintainer's approval) deploys that commit from a clean checkout.

Deploy a prepared copy of `site/`, never `site/` itself. `scripts/prepare-site.sh` copies `site/` into a new or empty directory and writes the universal links association file, `.well-known/apple-app-site-association`, from [`apple-app-site-association.json`](apple-app-site-association.json) with the Apple Developer team ID ([ADR 0013](../docs/adr/0013-device-identity-and-pairing.md) → Build and release, [#304](https://github.com/sudoHG/AskKey/issues/304)). The team ID is the one `scripts/build-ios.sh export` and `upload` use; no committed file holds it. The script stops when `ASKKEY_APPLE_TEAM_ID` is missing or is not 10 uppercase letters or digits.

```sh
out="$(mktemp -d)/site"
ASKKEY_APPLE_TEAM_ID=<team ID> bash scripts/prepare-site.sh "$out"
npx wrangler pages deploy "$out" --project-name askkey --branch main \
  --commit-hash "$(git rev-parse HEAD)" --commit-message "$(git log -1 --format=%s)"
rm -rf "$(dirname "$out")"
```

Wrangler reads a Cloudflare API token with Pages write access from `CLOUDFLARE_API_TOKEN` and the account from `CLOUDFLARE_ACCOUNT_ID`. Never put the token in a file, an argument or a log.

Before deploying, run `npm run stamp` in `how/` if any CSS or JS changed, so pages never pair with a cached old file, and check both pages in a browser. After deploying, check that the association file and the pairing page are served as the iPhone app needs them:

```sh
curl -sI https://askkey.sudohg.com/.well-known/apple-app-site-association  # 200, content-type: application/json, no location
curl -s https://askkey.sudohg.com/.well-known/apple-app-site-association | python3 -m json.tool  # only <team ID>.com.sudohg.askkey.ios, only /pair
curl -sI https://askkey.sudohg.com/pair  # 200, no redirect; referrer-policy: no-referrer, x-robots-tag: noindex, cache-control: no-store
```

iPhones fetch the association file through Apple's content delivery network, `https://app-site-association.cdn-apple.com/a/v1/askkey.sudohg.com`, which can take a while to pick up a change. A deploy made from `site/` directly has no association file, so the iPhone Camera stops opening Ask Key for the pairing QR code.

`site/pair.html` is the page behind the pairing QR code's link, `https://askkey.sudohg.com/pair#…`, for an iPhone without Ask Key or a link opened in a browser. Its fragment carries the Mac's pairing payload: the page removes it from the address bar and the history entry before anything else and never sends it. Unlike the other pages it loads no third-party script, font or analytics, and it is not in the sitemap. Cloudflare Pages serves `pair.html` at `/pair` directly, so the link needs no redirect.

`site/_redirects` carries the update feed: `/appcast.xml` redirects with a temporary (302) redirect to the `appcast.xml` asset of the latest GitHub Release, which every installed copy of Ask Key requests ([ADR 0011](../docs/adr/0011-in-app-updates.md)). Deleting the file or changing its target breaks updates for every installed copy. Because each deploy replaces the whole site, a deploy from a checkout without it removes the redirect. It also carries `/iphone`, the fixed install link on the pairing page: until the public TestFlight link exists ([#320](https://github.com/sudoHG/AskKey/issues/320)) it points at the placeholder page `site/iphone-soon/`, then at that link, and later at the App Store.

## Search and sharing

`site/robots.txt` points crawlers to `site/sitemap.xml`; update its `lastmod` dates when the pages change. `site/_headers` sets Cloudflare Pages response headers: the `askkey.pages.dev` mirror is marked `noindex`, hashed stylesheets, scripts and fonts are cached for a year, and pictures for a week; `/pair` is served with `Referrer-Policy: no-referrer`, `X-Robots-Tag: noindex`, `Cache-Control: no-store` and a content security policy that lets it load nothing from elsewhere, and the association file as `application/json`. Each page except `/pair` carries its canonical URL, `hreflang` alternates, Open Graph and X card tags with its own share image (`site/assets/og-*.jpg`), and `SoftwareApplication` structured data.
