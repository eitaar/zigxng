import { site } from '../../site.config.mjs';

const home = { ja: site.origin + site.base, en: `${site.origin}${site.base}en/` };
const alternates = [...Object.entries(home), ['x-default', home.en]]
  .map(([lang, href]) => `<xhtml:link rel="alternate" hreflang="${lang}" href="${href}"/>`).join('');

export const GET = () => new Response(
  `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
${Object.values(home).map((loc) => `<url><loc>${loc}</loc>${alternates}</url>`).join('\n')}
</urlset>
`, { headers: { 'Content-Type': 'application/xml' } });
