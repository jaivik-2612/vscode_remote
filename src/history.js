/**
 * Price-history providers that a browser can actually reach.
 *
 * The constraint that shapes this file is CORS. Most finance endpoints serve
 * a server happily and refuse a browser: Yahoo's chart API and Nasdaq's
 * historical API both return clean JSON to `curl` and send no
 * `access-control-allow-origin` header at all, so a page cannot read either
 * one. Their terms forbid automated access regardless, and Google Play's
 * Device and Network Abuse policy makes a third-party terms breach a Play
 * violation in its own right, so they are not options here even via a native
 * HTTP shim that would sidestep CORS.
 *
 * Two sources are left that a page may legitimately read:
 *
 *   TMX (app-money.tmx.com/graphql) sends `access-control-allow-origin: *`,
 *   needs no key, and publishes a robots.txt with no Disallow. It covers TSX
 *   and TSX Venture, so Canadian listings need no setup from the user at all.
 *
 *   Alpha Vantage sends `access-control-allow-origin: *` and is a licensed
 *   API with a free tier, but it requires a key. A key baked into a static
 *   page would be public and its 25-requests-per-day quota shared by every
 *   user, so the key belongs to the user: they paste their own once and it
 *   stays on their device.
 *
 * Everything here takes `fetchImpl` so the whole module is testable without a
 * network, and throws {@link HistoryError} with a `kind` the UI can act on
 * rather than a bare string.
 */

/** How many trailing closes the models want. */
export const LOOKBACK_CLOSES = 500;

/** Calendar days that reliably contain LOOKBACK_CLOSES trading days. */
export const LOOKBACK_DAYS = 730;

/**
 * A failure the UI can respond to specifically.
 *
 * kind is one of:
 *   'needs-key'      no Alpha Vantage key stored, and this listing needs one
 *   'rate-limited'   the key's daily quota is spent
 *   'unknown-symbol' the provider has no such listing
 *   'no-data'        a response arrived but held no usable closes
 *   'network'        the request itself failed
 */
export class HistoryError extends Error {
  constructor(kind, message) {
    super(message);
    this.name = 'HistoryError';
    this.kind = kind;
  }
}

/** ISO date `days` before today, in UTC. */
export function isoDaysAgo(days, now = new Date()) {
  const d = new Date(now.getTime() - days * 86400000);
  return d.toISOString().slice(0, 10);
}

/* ------------------------------------------------------------------ TMX */

const TMX_ENDPOINT = 'https://app-money.tmx.com/graphql';

const TMX_QUERY =
  'query getTimeSeriesData($symbol: String!, $freq: String, $interval: Int, ' +
  '$start: String, $end: String) { getTimeSeriesData(symbol: $symbol, freq: $freq, ' +
  'interval: $interval, start: $start, end: $end) { dateTime open high low close volume } }';

/**
 * Build the TMX request as a URL.
 *
 * This is sent as a GET with no headers of our own, and that is load-bearing
 * rather than stylistic. The obvious form — POST, `Content-Type:
 * application/json`, a `Locale` header — is not a CORS "simple request", so a
 * browser sends a preflight OPTIONS first. TMX answers that preflight with
 * 204 and no `Access-Control-Allow-Origin` at all, under every combination of
 * origin and requested headers, so the browser rejects it and the real
 * request is never sent. The endpoint's own POST response does carry
 * `Access-Control-Allow-Origin: *`, which makes the failure easy to miss: the
 * header is there, on a response the browser never reaches.
 *
 * A GET carrying the query in the URL has no non-safelisted headers and a
 * method on the simple list, so no preflight happens, and the `*` on the
 * response is the only thing the browser needs.
 */
export function tmxRequestUrl(symbol, now = new Date()) {
  const url = new URL(TMX_ENDPOINT);
  url.searchParams.set('operationName', 'getTimeSeriesData');
  url.searchParams.set('query', TMX_QUERY);
  url.searchParams.set('variables', JSON.stringify({
    symbol,
    freq: 'day',
    interval: 1,
    start: isoDaysAgo(LOOKBACK_DAYS, now),
    end: isoDaysAgo(0, now),
  }));
  return url.toString();
}

/**
 * Two years of daily bars for a Canadian listing. Returns the raw response
 * text, which parseMarketData() already knows how to read.
 */
export async function fetchTmx(symbol, { fetchImpl = fetch, now = new Date() } = {}) {
  let response;
  try {
    // No second argument on purpose: adding headers, or a method other than
    // GET, would make this a preflighted request that TMX refuses. See
    // tmxRequestUrl() above.
    response = await fetchImpl(tmxRequestUrl(symbol, now));
  } catch (error) {
    throw new HistoryError('network', `TMX unreachable: ${error.message}`);
  }
  if (!response.ok) throw new HistoryError('network', `TMX returned HTTP ${response.status}`);

  const body = await response.text();
  let rows;
  try {
    rows = JSON.parse(body)?.data?.getTimeSeriesData;
  } catch {
    throw new HistoryError('no-data', 'TMX sent a response that was not JSON');
  }
  if (!Array.isArray(rows) || rows.length === 0) {
    throw new HistoryError('unknown-symbol', `TMX has no daily history for ${symbol}`);
  }
  return { provider: 'TMX', body };
}

/* --------------------------------------------------------- Alpha Vantage */

const AV_ENDPOINT = 'https://www.alphavantage.co/query';

/**
 * Alpha Vantage answers an exhausted quota, an unknown symbol and a demo key
 * all with HTTP 200 and a one-key object, so the body has to be inspected.
 * The key names have changed over time ('Note' became 'Information'), hence
 * checking several.
 */
function alphaVantageComplaint(json) {
  if (json === null || typeof json !== 'object') return null;
  for (const key of ['Error Message', 'Information', 'Note']) {
    const text = json[key];
    if (typeof text === 'string' && text.trim() !== '') return { key, text: text.trim() };
  }
  return null;
}

function classifyComplaint({ key, text }) {
  if (key === 'Error Message') {
    return new HistoryError('unknown-symbol', 'Alpha Vantage does not recognise that symbol');
  }
  // "rate limit", "25 requests per day", "higher API call volume" all mean the
  // same thing to a user: come back tomorrow or bring a better key.
  if (/rate limit|per day|call frequency|higher api call/i.test(text)) {
    return new HistoryError('rate-limited', text);
  }
  if (/demo/i.test(text)) {
    return new HistoryError('needs-key', 'That looks like the demo key, which only serves IBM');
  }
  return new HistoryError('no-data', text);
}

async function alphaVantageRequest(params, apiKey, fetchImpl) {
  if (typeof apiKey !== 'string' || apiKey.trim() === '') {
    throw new HistoryError('needs-key', 'No Alpha Vantage key stored');
  }
  const url = new URL(AV_ENDPOINT);
  for (const [k, v] of Object.entries(params)) url.searchParams.set(k, v);
  url.searchParams.set('apikey', apiKey.trim());

  let response;
  try {
    response = await fetchImpl(url.toString());
  } catch (error) {
    throw new HistoryError('network', `Alpha Vantage unreachable: ${error.message}`);
  }
  if (!response.ok) {
    throw new HistoryError('network', `Alpha Vantage returned HTTP ${response.status}`);
  }
  const body = await response.text();
  let json;
  try {
    json = JSON.parse(body);
  } catch {
    throw new HistoryError('no-data', 'Alpha Vantage sent a response that was not JSON');
  }
  const complaint = alphaVantageComplaint(json);
  if (complaint) throw classifyComplaint(complaint);
  return { body, json };
}

/**
 * Ask Alpha Vantage what it calls this listing.
 *
 * Hardcoding a suffix per exchange would guess, and guess silently: a wrong
 * suffix is indistinguishable from a delisted ticker. SYMBOL_SEARCH returns
 * Alpha Vantage's own identifiers with a region and currency per match, so
 * the right symbol is asked for rather than assumed. Callers are expected to
 * cache the answer — it costs a request from a 25-per-day quota.
 *
 * @returns {Promise<string>} the symbol to pass to TIME_SERIES_DAILY
 */
export async function resolveAlphaVantageSymbol(entry, apiKey, { fetchImpl = fetch } = {}) {
  const { json } = await alphaVantageRequest(
    { function: 'SYMBOL_SEARCH', keywords: entry.symbol }, apiKey, fetchImpl);

  const matches = Array.isArray(json.bestMatches) ? json.bestMatches : [];
  if (matches.length === 0) {
    throw new HistoryError('unknown-symbol', `Alpha Vantage lists nothing for ${entry.symbol}`);
  }

  const wantCurrency = (entry.currency ?? '').toUpperCase();
  // London quotes in pence; Alpha Vantage reports the listing currency as GBP.
  const currencyAliases = wantCurrency === 'GBX' ? ['GBX', 'GBP'] : [wantCurrency];

  const scored = matches.map((m) => {
    const symbol = m['1. symbol'] ?? '';
    const region = (m['4. region'] ?? '').toLowerCase();
    const currency = (m['8. currency'] ?? '').toUpperCase();
    const score = Number(m['9. matchScore'] ?? 0);
    let rank = 0;
    if (currencyAliases.includes(currency)) rank += 2;
    if (region.includes(regionHint(entry))) rank += 2;
    // An exact symbol match is the strongest signal for US listings, which
    // carry no suffix at all.
    if (symbol.toUpperCase() === entry.symbol.toUpperCase()) rank += 1;
    return { symbol, rank, score };
  });

  scored.sort((a, b) => (b.rank - a.rank) || (b.score - a.score));
  const best = scored[0];
  if (!best.symbol) {
    throw new HistoryError('unknown-symbol', `No usable Alpha Vantage symbol for ${entry.symbol}`);
  }
  return best.symbol;
}

/** A lowercase fragment of the region string Alpha Vantage reports. */
function regionHint(entry) {
  return {
    US: 'united states', CA: 'toronto', GB: 'united kingdom', FR: 'paris',
    NL: 'amsterdam', BE: 'brussels', PT: 'lisbon', IT: 'milan', IE: 'dublin',
    NO: 'oslo', DE: 'xetra', CH: 'swiss', JP: 'tokyo', CN: 'shanghai',
    IN: 'india',
  }[entry.country] ?? '';
}

/**
 * Daily closes for an Alpha Vantage symbol. `outputsize=full` is needed
 * because `compact` caps at 100 points and the models want 500.
 */
export async function fetchAlphaVantageDaily(avSymbol, apiKey, { fetchImpl = fetch } = {}) {
  const { body } = await alphaVantageRequest(
    { function: 'TIME_SERIES_DAILY', symbol: avSymbol, outputsize: 'full' },
    apiKey, fetchImpl);
  return { provider: 'Alpha Vantage', body };
}

/* --------------------------------------------------------------- routing */

/**
 * Whether a listing can be fetched without the user supplying a key. Only
 * Canadian listings can, via TMX.
 */
export function needsApiKey(entry) {
  return entry?.country !== 'CA';
}

/**
 * Fetch one listing's history from whichever provider can serve it.
 *
 * `resolveSymbol` lets the caller supply a cached Alpha Vantage symbol so a
 * repeat lookup spends one request instead of two; it is called only on a
 * cache miss.
 *
 * @returns {Promise<{provider: string, body: string, avSymbol?: string}>}
 */
export async function fetchHistory(entry, {
  apiKey = null,
  fetchImpl = fetch,
  cachedSymbol = null,
  now = new Date(),
} = {}) {
  if (!needsApiKey(entry)) {
    return fetchTmx(entry.symbol, { fetchImpl, now });
  }
  const avSymbol = cachedSymbol ??
    await resolveAlphaVantageSymbol(entry, apiKey, { fetchImpl });
  const result = await fetchAlphaVantageDaily(avSymbol, apiKey, { fetchImpl });
  return { ...result, avSymbol };
}

/** Keep only the most recent `limit` entries of a parsed series. */
export function trimToLookback(parsed, limit = LOOKBACK_CLOSES) {
  if (!parsed?.prices || parsed.prices.length <= limit) return parsed;
  const start = parsed.prices.length - limit;
  return {
    ...parsed,
    prices: parsed.prices.slice(start),
    dates: Array.isArray(parsed.dates) ? parsed.dates.slice(start) : parsed.dates,
  };
}
