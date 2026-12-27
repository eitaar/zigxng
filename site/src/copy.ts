import facts from './data/facts.json';

export type Lang = 'ja' | 'en';

const n = facts.zigxng.engines;

/** <wbr> は改行してよい所。数字と単位は &nbsp; で離さない。 */
export const copy = {
  ja: {
    title: 'ZigXNG: 手元で動くメタ検索',
    description: `${n} の検索先から合うものを選んで同時に聞き、結果を 1 つの順位にまとめる Linux 用のコマンド。API キーも登録もいりません。`,
    skip: '本文へ移動',
    nav: { label: 'メイン', ask: '聞く相手', rank: '順位', fail: '失敗', use: '使い方', other: 'English' },
    start: '使い始める',
    github: 'GitHub で見る',
    copyButton: 'コピー',
    copied: 'コピーしました',
    copyFailed: '選んでコピーしてください',
    engines: { doc_catalog: '公式文書のカタログ', egov_laws: 'e-Gov 法令検索' } as Record<string, string>,
    roles: { web: 'Web 全般', news: 'ニュース', tech: '技術', paper: '論文', ref: '百科・法令', manual: '指定したときだけ' } as Record<string, string>,

    h1: '検索先ごとに<wbr>違う順位を<wbr>1つにまとめる',
    lead: 'ZigXNG は、手元の PC で動くメタ検索です。クエリに合う検索先へ同時に聞き、結果を 1&nbsp;つの順位で返します。',
    pick: 'クエリを選ぶと、聞く相手が変わります',
    ranOn: '<time datetime="2026-12-27">2026-12-27</time> に実行した結果',
    merge: '順位をまとめる',
    split: '元に戻す',
    results: (q: string) => `「${q}」の検索結果`,
    empty: '該当なし',

    film: { label: '紹介の動画', watch: '動画を見る', stop: '止める', play: '動かす' },

    ask: {
      h: '聞く相手は<wbr>クエリを見て<wbr>決める',
      p: `検索先は ${n}&nbsp;個あります。毎回全部には聞きません。日本語か英語か、技術の話か、論文を探しているか、サイトの指定があるかを見て、合うところにだけ同時に聞きます。結果が足りなければ、Startpage などの予備にも聞きます。`,
      legend: 'クエリを選ぶ',
      kinds: { ja: '日本語', en: '英語', tech: '技術', paper: '論文', site: 'サイトの指定' } as Record<string, string>,
      count: (k: number) => `最初に聞くのは <b>${k}</b>&nbsp;個`,
    },
    rank: {
      h: '順位に<wbr>重みを付けて<wbr>足し合わせる',
      p: '検索先ごとの順位を、重みつきの RRF という計算で 1&nbsp;つの一覧にします。同じページは 1&nbsp;件にまとめ、同じサイトばかりが続かないようにします。',
      at: (name: string, p: number) => `<b>${name}</b><span>で <em>${p}</em>&nbsp;位</span>`,
      merged: (p: number) => `まとめると <em>${p}</em>&nbsp;位`,
    },
    fail: {
      h: '答えなかった検索先も<wbr>結果に書く',
      p: '検索先に断られたのに「0&nbsp;件でした」と返すと、本当に何もないのか分かりません。ZigXNG は、どの検索先がなぜ答えなかったかを、結果と一緒に返します。',
      kinds: [
        ['blocked', '確認画面などで断られた'],
        ['rate_limited', '回数の制限に当たった'],
        ['timeout', '時間内に返事がなかった'],
      ],
    },
    pace: {
      h: '断られたら<wbr>少し休む',
      p: '検索先ごとに間隔を空けて聞き、断られた検索先はしばらく休ませます。その記録は手元の SQLite にあり、同時に動いている別のプロセスとも共有されます。',
      lanes: ['プロセス 1', 'プロセス 2'],
      ask: '聞く',
      rest: '休む',
      time: '時間',
      alt: '2 つのプロセスが、同じ検索先に交互に間隔を空けて聞く。プロセス 1 が blocked になると、両方が休み、その後でまた聞き始める。',
    },
    use: {
      h: '端末からも、<wbr>サーバーとしても、<wbr>エージェントからも<wbr>使える',
      rows: [
        ['サイトを絞って探す', 'zigxng search "tokio runtime" --include-domains tokio.rs,docs.rs'],
        ['新しいページだけを探す', 'zigxng search "日銀 政策金利" --freshness day'],
        ['RustXNG や SearXNG と同じ形の JSON を返す HTTP サーバーになる', 'zigxng serve --bind 127.0.0.1 --port 29484'],
        ['AI エージェントから MCP で呼ぶ', 'zigxng mcp'],
      ],
      note: '出力は JSON、JSONL、URL だけ、読みやすいテキストから選べます。',
    },
    facts: {
      h: '自分の PC で<wbr>測った結果',
      hit5: (q: number) => `${q}&nbsp;問のうち、正解のページが上位 5&nbsp;件に入った割合`,
      median: '応答の時間の中央値（ミリ秒）',
      peak: 'メモリの最大値（MiB）',
      binary: '実行ファイルの大きさ（MiB）',
      note: (link: string) => `正解の割合は、順位の調整に使っていない質問を 2026-12-27 に 1&nbsp;回だけ出した結果です。測り方と、ほかの道具に負けた項目は<a class="link" href="${link}">測定の文書</a>にあります。`,
    },
    pair: {
      h: '見つけたページを<wbr>Zrawl&nbsp;で読む',
      p: '<code>--urls-only</code> を付けると URL だけを出します。それを Zrawl に渡せば、上位のページの本文がそのまま手に入ります。',
      button: 'Zrawl を見る',
      credit: '本文の例は SQLite の公式文書（パブリックドメイン）から、途中を省いて引用',
    },
    build: {
      h: '実行ファイル 1&nbsp;つで動く',
      p: 'Zig 0.17.1 で書いた、Linux x86_64 用の実行ファイル 1&nbsp;つです。常駐サービスも、登録も、API キーもいりません。配布用の実行ファイルはまだないので、手元でビルドしてください。',
      needs: '必要なもの: Zig 0.17.1、git、curl、openssl、unzip、cmake、ninja、make、perl、patch、bzip2、C コンパイラ',
      steps: ['ソースを取る', 'C のライブラリを用意する', 'ビルドする', '探す'],
      docs: 'くわしい文書',
      links: { readme: 'README', bench: '測った結果と測り方', arch: '設計の説明', principles: '設計の原則', zrawl: 'Zrawl とのつなぎ方' },
    },
    footer: { license: 'ライセンス: BSD-3-Clause', fonts: '書体: Archivo、Murecho、Martian Mono（OFL-1.1）', nav: 'フッター' },
  },

  en: {
    title: 'ZigXNG: metasearch on your own machine',
    description: `A Linux command that picks from ${n} search engines, asks them at once and merges the results into one ranking. No API key, no sign-up.`,
    skip: 'Skip to content',
    nav: { label: 'Main', ask: 'Engines', rank: 'Ranking', fail: 'Failures', use: 'Usage', other: '日本語' },
    start: 'Set it up',
    github: 'View on GitHub',
    copyButton: 'Copy',
    copied: 'Copied',
    copyFailed: 'Select and copy',
    engines: { doc_catalog: 'Official docs catalog', egov_laws: 'e-Gov Law Search' } as Record<string, string>,
    roles: { web: 'Whole web', news: 'News', tech: 'Technical', paper: 'Papers', ref: 'Reference, law', manual: 'Only when named' } as Record<string, string>,

    h1: 'One ranking from <wbr>many search engines',
    lead: 'ZigXNG is a metasearch engine that runs on your own PC. It asks the engines that fit your query, all at once, and returns one ranked list.',
    pick: 'Pick a query and see which engines it goes to',
    ranOn: 'Results from <time datetime="2026-12-27">2026-12-27</time>',
    merge: 'Merge the rankings',
    split: 'Separate them again',
    results: (q: string) => `Results for “${q}”`,
    empty: 'no match',

    film: { label: 'Product film', watch: 'Watch the film', stop: 'Pause', play: 'Play' },

    ask: {
      h: 'Your query decides who gets asked',
      p: `ZigXNG knows ${n} search engines and never asks them all at once. It checks whether the query is Japanese or English, technical, about papers, or limited to a site, and asks the ones that fit. If too few results come back, it turns to backups such as Startpage.`,
      legend: 'Pick a query',
      kinds: { ja: 'Japanese', en: 'English', tech: 'Technical', paper: 'Papers', site: 'One site' } as Record<string, string>,
      count: (k: number) => `<b>${k}</b> engines asked first`,
    },
    rank: {
      h: 'Many rankings become one list',
      p: 'Each engine’s ranking gets a weight, and the weighted ranks are added up into one list (weighted RRF). The same page appears once, and no single site takes over the results.',
      at: (name: string, p: number) => `<b>${name}</b><span>ranked it <em>${p}</em>${['th', 'st', 'nd', 'rd'][p] ?? 'th'}</span>`,
      merged: (p: number) => `Merged rank <em>${p}</em>`,
    },
    fail: {
      h: 'You can see which engines did not answer',
      p: 'If an engine blocks the request and the tool says “0 results”, you cannot tell whether anything exists. ZigXNG returns the engines that did not answer, and why, next to the results.',
      kinds: [
        ['blocked', 'Refused, for example by a challenge page'],
        ['rate_limited', 'Hit a request limit'],
        ['timeout', 'No answer in time'],
      ],
    },
    pace: {
      h: 'It backs off when an engine says no',
      p: 'ZigXNG spaces out its requests to each engine and rests the ones that refuse. The record lives in a local SQLite file, and other ZigXNG processes running at the same time share it.',
      lanes: ['Process 1', 'Process 2'],
      ask: 'ask',
      rest: 'rest',
      time: 'time',
      alt: 'Two processes take turns asking the same engine, with a gap between requests. When process 1 is blocked, both rest, then start asking again.',
    },
    use: {
      h: 'Use it from a terminal, as a server or from an agent',
      rows: [
        ['Search within chosen sites', 'zigxng search "tokio runtime" --include-domains tokio.rs,docs.rs'],
        ['Search recent pages only', 'zigxng search "interest rate decision" --freshness day'],
        ['Run an HTTP server that returns the same JSON shape as RustXNG and SearXNG', 'zigxng serve --bind 127.0.0.1 --port 29484'],
        ['Let an AI agent call it over MCP', 'zigxng mcp'],
      ],
      note: 'Output comes as JSON, JSONL, plain URLs or readable text.',
    },
    facts: {
      h: 'Measured on one PC',
      hit5: (q: number) => `of ${q} questions had the right page in the top 5`,
      median: 'ms, median response time',
      peak: 'MiB, peak memory',
      binary: 'MiB, size of the binary',
      note: (link: string) => `The questions played no part in tuning and were asked once, on 2026-12-27. The method, and where another tool did better, is in the <a class="link" href="${link}">benchmark notes</a> (Japanese).`,
    },
    pair: {
      h: 'Read what you found with Zrawl',
      p: '<code>--urls-only</code> prints nothing but URLs. Pipe them into Zrawl and you get the text of the top pages.',
      button: 'See Zrawl',
      credit: 'Sample text quoted, with cuts, from the SQLite documentation (public domain)',
    },
    build: {
      h: 'One binary, nothing else to run',
      p: 'ZigXNG is a single Linux x86_64 binary written in Zig 0.17.1. There is no service to keep running, no account and no API key. There is no prebuilt binary yet, so build it from source.',
      needs: 'You need: Zig 0.17.1, git, curl, openssl, unzip, cmake, ninja, make, perl, patch, bzip2 and a C compiler',
      steps: ['Get the source', 'Prepare the C libraries', 'Build', 'Search'],
      docs: 'Documentation',
      links: { readme: 'README', bench: 'Benchmark (Japanese)', arch: 'Architecture (Japanese)', principles: 'Design principles (Japanese)', zrawl: 'Working with Zrawl (Japanese)' },
    },
    footer: { license: 'License: BSD-3-Clause', fonts: 'Typefaces: Archivo, Murecho, Martian Mono (OFL-1.1)', nav: 'Footer' },
  },
} as const;

const engineNames: Record<string, string> = {
  yahoo_jp: 'Yahoo! JAPAN', startpage: 'Startpage', brave: 'Brave', ddg: 'DuckDuckGo', mwmbl: 'Mwmbl',
  google_news: 'Google News', mdn: 'MDN', zenn: 'Zenn', qiita: 'Qiita', stackexchange: 'Stack Exchange', github: 'GitHub',
  arxiv: 'arXiv', openalex: 'OpenAlex', europepmc: 'Europe PMC', dblp: 'DBLP', wikipedia: 'Wikipedia',
  google: 'Google', bing: 'Bing', mojeek: 'Mojeek', marginalia: 'Marginalia', hackernews: 'Hacker News',
};

export const engineName = (id: string, lang: Lang) => copy[lang].engines[id] ?? engineNames[id] ?? id;
