import test from 'node:test';
import assert from 'node:assert/strict';

import {
  HistoryError, isoDaysAgo, needsApiKey, fetchTmx, fetchAlphaVantageDaily,
  resolveAlphaVantageSymbol, fetchHistory, trimToLookback, tmxRequestUrl,
  LOOKBACK_CLOSES, LOOKBACK_DAYS,
} from '../src/history.js';
import { parseMarketData } from '../src/market.js';

/* ------------------------------------------------------------- helpers */

/** A fetch stand-in that records calls and replays canned responses. */
function stubFetch(responses) {
  const calls = [];
  const queue = Array.isArray(responses) ? [...responses] : [responses];
  const impl = async (url, options) => {
    calls.push({ url: String(url), options });
    const next = queue.length > 1 ? queue.shift() : queue[0];
    if (typeof next === 'function') return next(String(url), options);
    return {
      ok: next.ok ?? true,
      status: next.status ?? 200,
      text: async () => (typeof next.body === 'string' ? next.body : JSON.stringify(next.body)),
    };
  };
  impl.calls = calls;
  return impl;
}

const CA_ENTRY = { symbol: 'RY', exchange: 'T', country: 'CA', currency: 'CAD' };
const US_ENTRY = { symbol: 'AAPL', exchange: 'Q', country: 'US', currency: 'USD' };
const UK_ENTRY = { symbol: 'SHEL', exchange: 'LN', country: 'GB', currency: 'GBX' };

function tmxBody(n = 3) {
  const rows = Array.from({ length: n }, (_, i) => ({
    dateTime: `2026-01-${String(i + 1).padStart(2, '0')}`,
    open: 100 + i, high: 101 + i, low: 99 + i, close: 100 + i, volume: 1000,
  }));
  return JSON.stringify({ data: { getTimeSeriesData: rows } });
}

function avDailyBody(closes) {
  const series = {};
  closes.forEach((c, i) => {
    const day = String(i + 1).padStart(2, '0');
    series[`2026-01-${day}`] = {
      '1. open': String(c), '2. high': String(c), '3. low': String(c),
      '4. close': String(c), '5. volume': '1000',
    };
  });
  return JSON.stringify({ 'Meta Data': { '2. Symbol': 'TEST' }, 'Time Series (Daily)': series });
}

/* --------------------------------------------------------------- dates */

test('isoDaysAgo counts back in whole days', () => {
  const now = new Date('2026-12-16T12:00:00Z');
  assert.equal(isoDaysAgo(0, now), '2026-12-16');
  assert.equal(isoDaysAgo(1, now), '2026-12-15');
  // 2024-12-16 to 2026-12-16 is exactly 730 days: neither 2025 nor 2026 is a leap year.
  assert.equal(isoDaysAgo(730, now), '2024-12-16');
});

test('the lookback window is wide enough to hold the closes asked for', () => {
  // ~252 trading days a year, so 730 calendar days clears 500 comfortably.
  assert.ok(LOOKBACK_DAYS / 365 * 252 > LOOKBACK_CLOSES);
});

/* ------------------------------------------------------------- routing */

test('only Canadian listings avoid needing a key', () => {
  assert.equal(needsApiKey(CA_ENTRY), false);
  assert.equal(needsApiKey(US_ENTRY), true);
  assert.equal(needsApiKey(UK_ENTRY), true);
});

test('a Canadian listing routes to TMX and never asks for a key', async () => {
  const impl = stubFetch({ body: tmxBody() });
  const out = await fetchHistory(CA_ENTRY, { fetchImpl: impl, apiKey: null });
  assert.equal(out.provider, 'TMX');
  assert.equal(impl.calls.length, 1);
  assert.match(impl.calls[0].url, /app-money\.tmx\.com/);
});

test('a non-Canadian listing with no key fails as needs-key, without a request', async () => {
  const impl = stubFetch({ body: '{}' });
  await assert.rejects(
    () => fetchHistory(US_ENTRY, { fetchImpl: impl, apiKey: null }),
    (e) => e instanceof HistoryError && e.kind === 'needs-key');
  assert.equal(impl.calls.length, 0, 'should not spend a request without a key');
});

/* ----------------------------------------------------------------- TMX */

test('TMX output parses straight through parseMarketData', async () => {
  const { body } = await fetchTmx('RY', { fetchImpl: stubFetch({ body: tmxBody(5) }) });
  const parsed = parseMarketData(body);
  assert.equal(parsed.prices.length, 5);
  assert.deepEqual(parsed.prices, [100, 101, 102, 103, 104]);
});

/**
 * The CORS rules this depends on, as a test rather than a comment.
 *
 * TMX answers a preflight OPTIONS with 204 and no Access-Control-Allow-Origin
 * — verified against the live endpoint for every combination of origin and
 * requested headers — so any request that triggers a preflight is dead in a
 * browser, however good the response to the real call would have been. A
 * request avoids the preflight only by staying within the "simple request"
 * rules: GET, and no headers beyond the safelist.
 */
test('the TMX request stays a CORS simple request, so no preflight is sent', async () => {
  const impl = stubFetch({ body: tmxBody() });
  await fetchTmx('RY', { fetchImpl: impl });
  const [call] = impl.calls;
  assert.equal(call.options, undefined,
    'passing any init at all risks adding a header or method that forces a preflight');
  assert.match(call.url, /^https:\/\/app-money\.tmx\.com\/graphql\?/);
});

test('the TMX request carries its whole query in the URL', () => {
  const url = new URL(tmxRequestUrl('RY', new Date('2026-12-17T00:00:00Z')));
  assert.equal(url.searchParams.get('operationName'), 'getTimeSeriesData');
  assert.match(url.searchParams.get('query'), /getTimeSeriesData/);
  const vars = JSON.parse(url.searchParams.get('variables'));
  assert.equal(vars.symbol, 'RY');
  assert.equal(vars.freq, 'day');
  assert.equal(vars.start, '2024-12-17');
  assert.equal(vars.end, '2026-12-17');
});

test('TMX rows arrive newest first and come back chronological', async () => {
  // The live endpoint really does return descending dateTime: a 2-year
  // request for RY answers with 2026-12-16 first and 2024-12-16 last. If that
  // order survived into the series, applyMarketData would read the OLDEST
  // close as the spot price and every model would be anchored two years back.
  const rows = [
    { dateTime: '2026-12-16T16:00:00-05:00', close: 257.11 },
    { dateTime: '2026-12-15T16:00:00-05:00', close: 255.40 },
    { dateTime: '2024-12-16T16:00:00-05:00', close: 177.39 },
  ];
  const impl = stubFetch({ body: JSON.stringify({ data: { getTimeSeriesData: rows } }) });
  const { body } = await fetchTmx('RY', { fetchImpl: impl });
  const parsed = parseMarketData(body);
  assert.deepEqual(parsed.dates, ['2024-12-16', '2026-12-15', '2026-12-16']);
  assert.equal(parsed.prices[0], 177.39, 'oldest close leads the series');
  assert.equal(parsed.prices[parsed.prices.length - 1], 257.11, 'latest close is the spot');
});

test('TMX with no rows reads as an unknown symbol, not a network fault', async () => {
  const impl = stubFetch({ body: JSON.stringify({ data: { getTimeSeriesData: [] } }) });
  await assert.rejects(() => fetchTmx('NOPE', { fetchImpl: impl }),
    (e) => e.kind === 'unknown-symbol');
});

test('TMX HTTP failure reads as a network fault', async () => {
  const impl = stubFetch({ ok: false, status: 503, body: '' });
  await assert.rejects(() => fetchTmx('RY', { fetchImpl: impl }), (e) => e.kind === 'network');
});

test('a thrown fetch becomes a network HistoryError rather than escaping raw', async () => {
  const impl = async () => { throw new Error('offline'); };
  await assert.rejects(() => fetchTmx('RY', { fetchImpl: impl }),
    (e) => e instanceof HistoryError && e.kind === 'network' && /offline/.test(e.message));
});

/* ------------------------------------------------- Alpha Vantage errors */

test('a spent quota is reported as rate-limited, not as missing data', async () => {
  const impl = stubFetch({ body: JSON.stringify({
    Information: 'Thank you for using Alpha Vantage! Our standard API rate limit is 25 requests per day.',
  }) });
  await assert.rejects(() => fetchAlphaVantageDaily('IBM', 'k', { fetchImpl: impl }),
    (e) => e.kind === 'rate-limited');
});

test('an unknown symbol is reported as such', async () => {
  const impl = stubFetch({ body: JSON.stringify({ 'Error Message': 'Invalid API call.' }) });
  await assert.rejects(() => fetchAlphaVantageDaily('ZZZZ', 'k', { fetchImpl: impl }),
    (e) => e.kind === 'unknown-symbol');
});

test('the demo key is called out specifically', async () => {
  const impl = stubFetch({ body: JSON.stringify({
    Information: 'The **demo** API key is for demo purposes only.',
  }) });
  await assert.rejects(() => fetchAlphaVantageDaily('AAPL', 'demo', { fetchImpl: impl }),
    (e) => e.kind === 'needs-key');
});

test('Alpha Vantage daily output parses and keeps chronological order', async () => {
  const impl = stubFetch({ body: avDailyBody([10, 11, 12, 13]) });
  const { body, provider } = await fetchAlphaVantageDaily('TEST', 'k', { fetchImpl: impl });
  assert.equal(provider, 'Alpha Vantage');
  const parsed = parseMarketData(body);
  assert.deepEqual(parsed.prices, [10, 11, 12, 13]);
  assert.equal(parsed.source, 'Alpha Vantage');
  assert.equal(parsed.dates[0], '2026-01-01');
});

test('full history is requested, since compact would cap below the lookback', async () => {
  const impl = stubFetch({ body: avDailyBody([1, 2]) });
  await fetchAlphaVantageDaily('TEST', 'k', { fetchImpl: impl });
  assert.match(impl.calls[0].url, /outputsize=full/);
  assert.match(impl.calls[0].url, /apikey=k/);
});

/* --------------------------------------------------- symbol resolution */

test('symbol resolution prefers the match in the listing currency and region', async () => {
  const impl = stubFetch({ body: JSON.stringify({ bestMatches: [
    { '1. symbol': 'SHEL', '4. region': 'United States', '8. currency': 'USD', '9. matchScore': '1.0000' },
    { '1. symbol': 'SHEL.LON', '4. region': 'United Kingdom', '8. currency': 'GBP', '9. matchScore': '0.8000' },
  ] }) });
  const resolved = await resolveAlphaVantageSymbol(UK_ENTRY, 'k', { fetchImpl: impl });
  // Despite the weaker match score, the London line is the right listing:
  // GBX quotes map to Alpha Vantage's GBP, and the region agrees.
  assert.equal(resolved, 'SHEL.LON');
});

test('a US listing resolves to the bare symbol over a foreign cross-listing', async () => {
  const impl = stubFetch({ body: JSON.stringify({ bestMatches: [
    { '1. symbol': 'AAPL.DEX', '4. region': 'XETRA', '8. currency': 'EUR', '9. matchScore': '0.9000' },
    { '1. symbol': 'AAPL', '4. region': 'United States', '8. currency': 'USD', '9. matchScore': '0.8000' },
  ] }) });
  assert.equal(await resolveAlphaVantageSymbol(US_ENTRY, 'k', { fetchImpl: impl }), 'AAPL');
});

test('no matches reads as an unknown symbol', async () => {
  const impl = stubFetch({ body: JSON.stringify({ bestMatches: [] }) });
  await assert.rejects(() => resolveAlphaVantageSymbol(US_ENTRY, 'k', { fetchImpl: impl }),
    (e) => e.kind === 'unknown-symbol');
});

test('a cached symbol skips resolution, spending one request instead of two', async () => {
  const impl = stubFetch({ body: avDailyBody([5, 6]) });
  const out = await fetchHistory(US_ENTRY, { fetchImpl: impl, apiKey: 'k', cachedSymbol: 'AAPL' });
  assert.equal(impl.calls.length, 1);
  assert.match(impl.calls[0].url, /function=TIME_SERIES_DAILY/);
  assert.equal(out.avSymbol, 'AAPL');
});

test('without a cached symbol it resolves first, then fetches', async () => {
  const impl = stubFetch([
    { body: JSON.stringify({ bestMatches: [
      { '1. symbol': 'AAPL', '4. region': 'United States', '8. currency': 'USD', '9. matchScore': '1.0' },
    ] }) },
    { body: avDailyBody([7, 8]) },
  ]);
  const out = await fetchHistory(US_ENTRY, { fetchImpl: impl, apiKey: 'k' });
  assert.equal(impl.calls.length, 2);
  assert.match(impl.calls[0].url, /function=SYMBOL_SEARCH/);
  assert.match(impl.calls[1].url, /function=TIME_SERIES_DAILY/);
  assert.equal(out.avSymbol, 'AAPL');
});

/* ------------------------------------------------------------ trimming */

test('a long series is trimmed to the most recent closes, dates kept aligned', () => {
  const prices = Array.from({ length: 900 }, (_, i) => i + 1);
  const dates = prices.map((p) => `d${p}`);
  const out = trimToLookback({ prices, dates, source: 'x' }, 500);
  assert.equal(out.prices.length, 500);
  assert.equal(out.prices[0], 401);
  assert.equal(out.prices[499], 900);
  assert.equal(out.dates[0], 'd401');
  assert.equal(out.dates[499], 'd900');
});

test('a short series is returned untouched', () => {
  const parsed = { prices: [1, 2, 3], dates: ['a', 'b', 'c'] };
  assert.equal(trimToLookback(parsed, 500), parsed);
});

test('trimming survives a series with no dates', () => {
  const prices = Array.from({ length: 600 }, (_, i) => i);
  const out = trimToLookback({ prices, dates: null }, 500);
  assert.equal(out.prices.length, 500);
  assert.equal(out.dates, null);
});

/* --------------------------------------------- end-to-end through parse */

test('500 Alpha Vantage closes arrive as 500 usable prices', async () => {
  const closes = Array.from({ length: 700 }, (_, i) => 50 + Math.sin(i / 10) * 5);
  const impl = stubFetch({ body: avDailyBody(closes.map((c) => c.toFixed(4))) });
  const { body } = await fetchAlphaVantageDaily('TEST', 'k', { fetchImpl: impl });
  const trimmed = trimToLookback(parseMarketData(body));
  assert.equal(trimmed.prices.length, LOOKBACK_CLOSES);
  assert.ok(trimmed.prices.every((p) => Number.isFinite(p) && p > 0));
});
