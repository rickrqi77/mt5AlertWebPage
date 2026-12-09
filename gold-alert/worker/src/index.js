/**
 * Gold Price Alert System - Cloudflare Worker API
 *
 * Secrets (wrangler secret put):
 *   API_TOKEN           - shared token for web + EA
 *   TELEGRAM_BOT_TOKEN  - Telegram Bot API token
 *   TELEGRAM_CHAT_ID    - Telegram chat/user id
 */

const EA_OFFLINE_SECONDS = 45;
const MAX_ALERTS = 15;
const AUTO_GRID_SIDE = 7;
const SWISSQUOTE_XAU_URL =
  "https://forex-data-feed.swissquote.com/public-quotes/bboquotes/instrument/XAU/USD";

let usageColumnsReady = false;
let notifySplitReady = false;
let basePriceReady = false;
let alertsNotifyReady = false;
let syncSecondsReady = false;
let commandsTableReady = false;
let positionsColumnReady = false;

const COMMAND_TTL_SECONDS = 30;

async function ensureCommandsTable(env) {
  if (commandsTableReady) return;
  await env.DB.prepare(
    `CREATE TABLE IF NOT EXISTS commands (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      type TEXT NOT NULL,
      state TEXT NOT NULL DEFAULT 'pending',
      created_at TEXT NOT NULL,
      expires_at TEXT NOT NULL,
      executed_at TEXT,
      result TEXT
    )`
  ).run();
  commandsTableReady = true;
}

async function ensurePositionsColumn(env) {
  if (positionsColumnReady) return;
  try {
    await env.DB.prepare("SELECT positions_count FROM system_status WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE system_status ADD COLUMN positions_count INTEGER"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  positionsColumnReady = true;
}

/// The newest close_all command still waiting for the EA, or null.
/// An expired pending command is marked expired on sight so it can
/// never be picked up and executed late.
async function pendingCloseAll(env) {
  await ensureCommandsTable(env);
  const row = await env.DB.prepare(
    "SELECT id, expires_at FROM commands WHERE type = 'close_all' AND state = 'pending' ORDER BY id DESC LIMIT 1"
  ).first();
  if (!row) return null;
  if (Date.parse(row.expires_at) <= Date.now()) {
    await env.DB.prepare("UPDATE commands SET state = 'expired' WHERE id = ?")
      .bind(row.id)
      .run();
    return null;
  }
  return row;
}

async function recordCommandResult(env, result) {
  await ensureCommandsTable(env);
  const id = Number(result.id);
  const row = await env.DB.prepare("SELECT state FROM commands WHERE id = ?")
    .bind(id)
    .first();
  if (!row || row.state !== "pending") return;
  const payload = {
    closed: Number.isFinite(Number(result.closed)) ? Number(result.closed) : 0,
    failed: Number.isFinite(Number(result.failed)) ? Number(result.failed) : 0,
    profit: Number.isFinite(Number(result.profit)) ? Number(result.profit) : 0,
    error: String(result.error || "").slice(0, 200),
  };
  await env.DB.prepare(
    "UPDATE commands SET state = 'done', executed_at = ?, result = ? WHERE id = ?"
  )
    .bind(new Date().toISOString(), JSON.stringify(payload), id)
    .run();
}

async function ensureSyncSecondsColumn(env) {
  if (syncSecondsReady) return;
  try {
    await env.DB.prepare("SELECT sync_seconds FROM system_status WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE system_status ADD COLUMN sync_seconds INTEGER NOT NULL DEFAULT 3"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  syncSecondsReady = true;
}

let throttleNoticeReady = false;

// throttle_notice_at (epoch seconds, REAL): set by the Mac
// night-throttle watcher when it switches the EA interval to
// 3600 after 30 quiet minutes (ren 2026-12-08). The iOS app
// reads it from /api/status and shows a one-time notice.
// MUST stay a JSON number or null -- the app decodes it as
// Double? (see the last_command lesson, 2026-12-07).
async function ensureThrottleNoticeColumn(env) {
  if (throttleNoticeReady) return;
  try {
    await env.DB.prepare("SELECT throttle_notice_at FROM system_status WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE system_status ADD COLUMN throttle_notice_at REAL"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  throttleNoticeReady = true;
}

async function setThrottleNotice(request, env) {
  await ensureThrottleNoticeColumn(env);
  await ensureRestoreNoticeColumn(env);
  await ensureDesiredSyncColumns(env);
  const body = await request.json().catch(() => ({}));
  const at = body.at == null ? null : Number(body.at);
  if (at != null && (!Number.isFinite(at) || at < 0)) {
    return json({ error: "Invalid at" }, 400);
  }
  await env.DB.prepare(
    "UPDATE system_status SET throttle_notice_at = ? WHERE id = 1"
  )
    .bind(at)
    .run();
  return json({ ok: true, throttle_notice_at: at });
}

let restoreNoticeReady = false;

// restore_notice_at (epoch seconds, REAL): set when the EA
// interval comes back from 3600 to 3 -- by the Mac watcher
// (config changed while throttled), by the 07:50 weekday
// start, or by the watcher applying an app-requested 3.
// The iOS app shows a one-time "restored" notice and lets it
// supersede a pending throttle notice. Number or null only
// (the app decodes Double?).
async function ensureRestoreNoticeColumn(env) {
  if (restoreNoticeReady) return;
  try {
    await env.DB.prepare("SELECT restore_notice_at FROM system_status WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE system_status ADD COLUMN restore_notice_at REAL"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  restoreNoticeReady = true;
}

async function setRestoreNotice(request, env) {
  await ensureRestoreNoticeColumn(env);
  const body = await request.json().catch(() => ({}));
  const at = body.at == null ? null : Number(body.at);
  if (at != null && (!Number.isFinite(at) || at < 0)) {
    return json({ error: "Invalid at" }, 400);
  }
  await env.DB.prepare(
    "UPDATE system_status SET restore_notice_at = ? WHERE id = 1"
  )
    .bind(at)
    .run();
  return json({ ok: true, restore_notice_at: at });
}

let desiredSyncReady = false;

// desired_sync_seconds / desired_sync_at (settings): the
// interval the user last asked for in the phone app
// (POST /api/sync-interval). The Mac watcher applies it to
// the EA interval file within one 15-minute pass; EA v1.24+
// also adopts it straight from the sync response and writes
// the file itself. desired_sync_at (epoch seconds) is the
// dedup key: consumers act only on values newer than the
// last one they applied.
async function ensureDesiredSyncColumns(env) {
  if (desiredSyncReady) return;
  try {
    await env.DB.prepare("SELECT desired_sync_seconds FROM settings WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE settings ADD COLUMN desired_sync_seconds INTEGER"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  try {
    await env.DB.prepare("SELECT desired_sync_at FROM settings WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE settings ADD COLUMN desired_sync_at REAL"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  desiredSyncReady = true;
}

async function setSyncInterval(request, env) {
  await ensureDesiredSyncColumns(env);
  const body = await request.json().catch(() => ({}));
  const seconds = Number(body.seconds);
  if (!Number.isInteger(seconds) || seconds < 3 || seconds > 3600) {
    return json({ error: "Invalid seconds" }, 400);
  }
  const at = Date.now() / 1000;
  await env.DB.prepare(
    "UPDATE settings SET desired_sync_seconds = ?, desired_sync_at = ? WHERE id = 1"
  )
    .bind(seconds, at)
    .run();
  return json({ ok: true, desired_sync_seconds: seconds, desired_sync_at: at });
}

async function ensureNotifySplitColumn(env) {
  if (notifySplitReady) return;
  try {
    await env.DB.prepare("SELECT notify_split FROM settings WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE settings ADD COLUMN notify_split INTEGER NOT NULL DEFAULT 1"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  notifySplitReady = true;
}

let useBarkReady = false;

async function ensureUseBarkColumn(env) {
  if (useBarkReady) return;
  try {
    await env.DB.prepare("SELECT use_bark FROM settings WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE settings ADD COLUMN use_bark INTEGER NOT NULL DEFAULT 0"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  useBarkReady = true;
}

async function ensureBasePriceColumn(env) {
  if (basePriceReady) return;
  try {
    await env.DB.prepare("SELECT base_price FROM settings WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE settings ADD COLUMN base_price REAL NOT NULL DEFAULT 0"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  basePriceReady = true;
}

async function ensureAlertsNotifyColumn(env) {
  if (alertsNotifyReady) return;
  try {
    await env.DB.prepare("SELECT notify_main FROM alerts LIMIT 1").first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE alerts ADD COLUMN notify_main INTEGER NOT NULL DEFAULT 1"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  alertsNotifyReady = true;
}

async function ensureUsageColumns(env) {
  if (usageColumnsReady) return;
  try {
    await env.DB.prepare(
      "SELECT usage_request, usage_reported FROM system_status WHERE id = 1"
    ).first();
  } catch {
    try {
      await env.DB.prepare(
        "ALTER TABLE system_status ADD COLUMN usage_request INTEGER NOT NULL DEFAULT 0"
      ).run();
    } catch {
      /* column already exists */
    }
    try {
      await env.DB.prepare(
        "ALTER TABLE system_status ADD COLUMN usage_reported INTEGER NOT NULL DEFAULT 0"
      ).run();
    } catch {
      /* column already exists */
    }
  }
  usageColumnsReady = true;
}

export default {
  async fetch(request, env, ctx) {
    try {
      const url = new URL(request.url);

      if (url.pathname.startsWith("/api/")) {
        return await handleApi(request, env, url, ctx);
      }

      // Static web assets
      if (env.ASSETS) {
        return env.ASSETS.fetch(request);
      }

      return json({ error: "Not found" }, 404);
    } catch (err) {
      console.error("Unhandled error:", err);
      return json({ error: "Internal server error", detail: String(err.message || err) }, 500);
    }
  },
};

// ---------------------------------------------------------------------------
// API router
// ---------------------------------------------------------------------------

async function handleApi(request, env, url, ctx) {
  const path = url.pathname;
  const method = request.method.toUpperCase();

  // CORS preflight
  if (method === "OPTIONS") {
    return new Response(null, { status: 204, headers: corsHeaders() });
  }

  // Auth for all API routes
  const auth = await checkAuth(request, env);
  if (!auth.ok) {
    return json({ error: auth.error }, 401);
  }

  if (method === "GET" && path === "/api/status") {
    return await getStatus(env);
  }
  if (method === "GET" && path === "/api/spot") {
    return await getSpot(env);
  }
  if (method === "POST" && path === "/api/app/price") {
    return await uploadAppPrice(request, env);
  }
  if (method === "POST" && path === "/api/ea/usage") {
    return await reportAlertUsage(request, env);
  }
  if (method === "GET" && path === "/api/alerts") {
    return await getAlerts(env);
  }
  if (method === "POST" && path === "/api/alerts") {
    return await saveAlerts(request, env);
  }
  if (method === "DELETE" && path.startsWith("/api/alerts/")) {
    const id = path.slice("/api/alerts/".length);
    return await deleteAlert(id, env);
  }
  if (method === "POST" && path === "/api/alerts/auto") {
    return await autoGenerateAlerts(request, env);
  }
  if (method === "POST" && path === "/api/ea/heartbeat") {
    return await eaHeartbeat(request, env);
  }
  if (method === "POST" && path === "/api/ea/sync") {
    return await eaSync(request, env);
  }
  if (method === "GET" && path === "/api/config") {
    return await getConfig(env);
  }
  if (method === "POST" && path === "/api/alert-trigger") {
    return await alertTrigger(request, env, ctx);
  }
  if (method === "GET" && path === "/api/settings") {
    return await getSettings(env);
  }
  if (method === "POST" && path === "/api/settings") {
    return await saveSettings(request, env);
  }
  if (method === "POST" && path === "/api/pause") {
    return await setPause(request, env);
  }
  if (method === "POST" && path === "/api/throttle-notice") {
    return await setThrottleNotice(request, env);
  }
  if (method === "POST" && path === "/api/restore-notice") {
    return await setRestoreNotice(request, env);
  }
  if (method === "POST" && path === "/api/sync-interval") {
    return await setSyncInterval(request, env);
  }
  if (method === "POST" && path === "/api/command") {
    return await createCommand(request, env);
  }

  return json({ error: "Not found" }, 404);
}

// ---------------------------------------------------------------------------
// Auth
// ---------------------------------------------------------------------------

let apiTokenColumnReady = false;

async function ensureApiTokenColumn(env) {
  if (apiTokenColumnReady) return;
  try {
    await env.DB.prepare("SELECT api_token FROM settings WHERE id = 1").first();
  } catch {
    try {
      await env.DB.prepare("ALTER TABLE settings ADD COLUMN api_token TEXT").run();
    } catch {
      /* column already exists */
    }
  }
  apiTokenColumnReady = true;
}

function extractRequestToken(request) {
  const authHeader = request.headers.get("Authorization") || "";
  if (authHeader.toLowerCase().startsWith("bearer ")) {
    return authHeader.slice(7).trim();
  }
  const headerToken = request.headers.get("X-Api-Token") || "";
  if (headerToken) return headerToken.trim();
  try {
    return new URL(request.url).searchParams.get("token") || "";
  } catch (_) {
    return "";
  }
}

async function resolveExpectedToken(env) {
  const fromSecret = (env.API_TOKEN || "").trim();
  if (fromSecret) return fromSecret;

  await ensureApiTokenColumn(env);
  const row = await env.DB.prepare("SELECT api_token FROM settings WHERE id = 1").first();
  return String((row && row.api_token) || "").trim();
}

async function bootstrapTokenIfNeeded(env, token) {
  if (!token) return false;
  await ensureApiTokenColumn(env);
  const row = await env.DB.prepare("SELECT api_token FROM settings WHERE id = 1").first();
  if (row && row.api_token) return false;
  await env.DB.prepare(
    "UPDATE settings SET api_token = ?, updated_at = datetime('now') WHERE id = 1"
  )
    .bind(token)
    .run();
  return true;
}

async function checkAuth(request, env) {
  const token = extractRequestToken(request);
  if (!token) {
    return { ok: false, error: "Unauthorized" };
  }

  let expected = await resolveExpectedToken(env);
  if (!expected) {
    // Worker secrets were lost (e.g. script recreated). First valid client
    // token becomes the D1-backed token so existing phones / EA keep working.
    await bootstrapTokenIfNeeded(env, token);
    expected = token;
  }

  if (token !== expected) {
    return { ok: false, error: "Unauthorized" };
  }
  return { ok: true };
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

async function getStatus(env) {
  await ensureNotifySplitColumn(env);
  await ensureBasePriceColumn(env);
  await ensureAlertsNotifyColumn(env);
  await ensureSyncSecondsColumn(env);
  await ensureThrottleNoticeColumn(env);
  await ensureRestoreNoticeColumn(env);
  await ensureDesiredSyncColumns(env);
  await ensurePositionsColumn(env);
  await ensureCommandsTable(env);
  await ensureUseBarkColumn(env);
  const status = await env.DB.prepare("SELECT * FROM system_status WHERE id = 1").first();
  const lastCmd = await env.DB.prepare(
    "SELECT id, type, state, created_at, expires_at, executed_at, result FROM commands ORDER BY id DESC LIMIT 1"
  ).first();
  const settings = await env.DB.prepare(
    "SELECT step, telegram_enabled, alerts_enabled, notify_split, use_bark, base_price, desired_sync_seconds, desired_sync_at FROM settings WHERE id = 1"
  ).first();
  const countRow = await env.DB.prepare("SELECT COUNT(*) AS c FROM alerts").first();
  const { results } = await env.DB.prepare(
    "SELECT id, price, enabled, triggered, notify_main, last_trigger_direction, last_trigger_time, created_at, updated_at FROM alerts ORDER BY price ASC"
  ).all();

  const lastSeen = status?.last_seen || null;
  const eaOnline = isEaOnline(lastSeen);

  return json({
    symbol: status?.symbol || "XAUUSD",
    price: status?.price ?? null,
    bid: status?.bid ?? null,
    ask: status?.ask ?? null,
    ea_online: eaOnline,
    last_seen: lastSeen,
    alerts_count: countRow?.c ?? 0,
    alerts: results || [],
    step: settings?.step ?? 5,
    telegram_enabled: !!(settings?.telegram_enabled),
    alerts_enabled: settings?.alerts_enabled === 0 ? false : true,
    paused: settings?.alerts_enabled === 0,
    notify_split: settings?.notify_split === 0 ? false : true,
    use_bark: settings?.use_bark === 1,
    base_price: settings?.base_price ?? 0,
    config_version: status?.config_version ?? 1,
    throttle_notice_at: status?.throttle_notice_at ?? null,
    restore_notice_at: status?.restore_notice_at ?? null,
    desired_sync_seconds: settings?.desired_sync_seconds ?? null,
    desired_sync_at: settings?.desired_sync_at ?? null,
    sync_seconds: status?.sync_seconds || 3,
    positions_count: status?.positions_count ?? null,
    last_command: lastCmd
      ? {
          id: lastCmd.id,
          type: lastCmd.type,
          state: lastCmd.state,
          // Epoch seconds, NOT the raw ISO text: the iOS app's
          // LastCommand model decodes these fields as Double,
          // and one string field fails the WHOLE /api/status
          // decode (eaOnline/price never update, red dot + "--"
          // forever -- hit 2026-12-07, poisoned by the
          // first-ever close_all command row).
          created_at: lastCmd.created_at ? Date.parse(lastCmd.created_at) / 1000 : null,
          expires_at: lastCmd.expires_at ? Date.parse(lastCmd.expires_at) / 1000 : null,
          executed_at: lastCmd.executed_at ? Date.parse(lastCmd.executed_at) / 1000 : null,
          result: lastCmd.result ? JSON.parse(lastCmd.result) : null,
        }
      : null,
  });
}

function pickSwissquoteQuote(payload) {
  const rows = Array.isArray(payload) ? payload : [];
  let fallback = null;
  for (const row of rows) {
    const profiles = Array.isArray(row.spreadProfilePrices) ? row.spreadProfilePrices : [];
    for (const profile of profiles) {
      const bid = Number(profile.bid);
      const ask = Number(profile.ask);
      if (!Number.isFinite(bid) || !Number.isFinite(ask) || bid <= 0 || ask <= 0 || ask < bid) continue;
      const quote = {
        bid: roundPrice(bid),
        ask: roundPrice(ask),
        price: roundPrice((bid + ask) / 2),
      };
      if (!fallback) fallback = quote;
      if (profile.spreadProfile === "prime") return quote;
    }
  }
  return fallback;
}

async function getSpot(env) {
  let payload;
  try {
    const res = await fetch(SWISSQUOTE_XAU_URL, {
      headers: { Accept: "application/json" },
    });
    if (!res.ok) {
      return json({ error: "现货价格暂时取不到" }, 502);
    }
    payload = await res.json();
  } catch {
    return json({ error: "现货价格暂时取不到" }, 502);
  }

  const quote = pickSwissquoteQuote(payload);
  if (!quote) {
    return json({ error: "现货价格暂时取不到" }, 502);
  }

  const usageRequest = await requestUsageReport(env);
  return json({
    symbol: "XAUUSD",
    price: quote.price,
    bid: quote.bid,
    ask: quote.ask,
    source: "swissquote",
    usage_request: usageRequest,
  });
}

async function requestUsageReport(env) {
  await ensureUsageColumns(env);
  await env.DB.prepare(
    "UPDATE system_status SET usage_request = usage_request + 1 WHERE id = 1"
  ).run();
  const row = await env.DB.prepare(
    "SELECT usage_request FROM system_status WHERE id = 1"
  ).first();
  return row?.usage_request || 0;
}

async function reportAlertUsage(request, env) {
  await ensureUsageColumns(env);
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const requestId = Number(body.request_id);
  const alerts = Array.isArray(body.alerts) ? body.alerts : null;
  if (!Number.isInteger(requestId) || requestId <= 0 || !alerts) {
    return json({ error: "request_id and alerts required" }, 400);
  }

  const status = await env.DB.prepare(
    "SELECT usage_request, usage_reported FROM system_status WHERE id = 1"
  ).first();
  if (!status || requestId !== status.usage_request || requestId === status.usage_reported) {
    return json({ ok: true, ignored: true });
  }

  const statements = [];
  for (const item of alerts) {
    const id = Number(item.id);
    if (!Number.isInteger(id) || id <= 0) continue;
    const enabled = item.enabled === true || item.enabled === 1;
    const existing = await env.DB.prepare(
      "SELECT enabled, triggered FROM alerts WHERE id = ?"
    ).bind(id).first();
    if (!existing) continue;
    const wasEnabled = existing.enabled === 1 || existing.enabled === true;
    const triggered = !enabled && wasEnabled ? 1 : enabled ? 0 : existing.triggered ? 1 : 0;
    statements.push(
      env.DB.prepare(
        "UPDATE alerts SET enabled = ?, triggered = ?, updated_at = datetime('now') WHERE id = ?"
      ).bind(enabled ? 1 : 0, triggered, id)
    );
  }
  statements.push(
    env.DB.prepare(
      "UPDATE system_status SET usage_reported = ? WHERE id = 1"
    ).bind(requestId)
  );
  if (statements.length > 0) await env.DB.batch(statements);

  return json({ ok: true, usage_reported: requestId });
}

async function getAlerts(env) {
  await ensureUsageColumns(env);
  await ensureAlertsNotifyColumn(env);
  const { results } = await env.DB.prepare(
    "SELECT id, price, enabled, triggered, notify_main, last_trigger_direction, last_trigger_time, created_at, updated_at FROM alerts ORDER BY price ASC"
  ).all();
  const status = await env.DB.prepare(
    "SELECT usage_request, usage_reported FROM system_status WHERE id = 1"
  ).first();

  return json({
    alerts: results || [],
    max: MAX_ALERTS,
    usage_request: status?.usage_request || 0,
    usage_reported: status?.usage_reported || 0,
  });
}

async function saveAlerts(request, env) {
  await ensureBasePriceColumn(env);
  await ensureAlertsNotifyColumn(env);
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const alerts = Array.isArray(body.alerts) ? body.alerts : null;
  if (!alerts) {
    return json({ error: "alerts array required" }, 400);
  }
  if (alerts.length > MAX_ALERTS) {
    return json({ error: `Maximum ${MAX_ALERTS} alerts allowed` }, 400);
  }

  // Validate prices
  const prices = [];
  for (const a of alerts) {
    const p = Number(a.price);
    if (!Number.isFinite(p) || p <= 0) {
      return json({ error: `Invalid price: ${a.price}` }, 400);
    }
    const enabled = a.enabled === false || a.enabled === 0 ? 0 : 1;
    prices.push({
      price: roundPrice(p),
      enabled,
      // Re-arm only when the user explicitly turns 触发 on.
      triggered: enabled ? 0 : (a.triggered ? 1 : 0),
      // 主/副通知标记（app 设定时按现价+方向分好类）；没传的
      // 客户端（网页版等）默认主通知，不漏响。
      notify_main: a.notify_main === false || a.notify_main === 0 ? 0 : 1,
    });
  }

  // Check uniqueness
  const unique = new Set(prices.map((p) => p.price));
  if (unique.size !== prices.length) {
    return json({ error: "Duplicate alert prices are not allowed" }, 400);
  }

  // Optional step update
  if (body.step != null) {
    const step = Number(body.step);
    if (!Number.isFinite(step) || step <= 0) {
      return json({ error: "Invalid step" }, 400);
    }
    await env.DB.prepare(
      "UPDATE settings SET step = ?, updated_at = datetime('now') WHERE id = 1"
    )
      .bind(step)
      .run();
  }

  // 设定价（ren 2026-12-02 定分流新规）：app 保存提醒时把当时的
  // 当前价一并传来，存为 base_price 随配置下发 EA。分流判定时
  // EA 比较「提醒价 vs 设定价」：sell 时提醒价更高 = 价格走坏 =
  // 主通知（有声），buy 时反之。没传就不动（保持上次的设定价）。
  if (body.base_price != null) {
    const basePrice = Number(body.base_price);
    if (Number.isFinite(basePrice) && basePrice > 0) {
      await env.DB.prepare(
        "UPDATE settings SET base_price = ?, updated_at = datetime('now') WHERE id = 1"
      )
        .bind(basePrice)
        .run();
    }
  }

  // Replace all alerts atomically
  await env.DB.batch([
    env.DB.prepare("DELETE FROM alerts"),
    ...prices.map((p) =>
      env.DB.prepare(
        "INSERT INTO alerts (price, enabled, triggered, notify_main, created_at, updated_at) VALUES (?, ?, ?, ?, datetime('now'), datetime('now'))"
      ).bind(p.price, p.enabled, p.triggered, p.notify_main)
    ),
    env.DB.prepare(
      "UPDATE system_status SET config_version = config_version + 1, updated_at = datetime('now') WHERE id = 1"
    ),
  ]);

  const { results } = await env.DB.prepare(
    "SELECT id, price, enabled, triggered, notify_main, created_at, updated_at FROM alerts ORDER BY price ASC"
  ).all();
  const status = await env.DB.prepare("SELECT config_version FROM system_status WHERE id = 1").first();

  return json({
    ok: true,
    message: "设置已保存",
    alerts: results || [],
    config_version: status?.config_version ?? 1,
  });
}

async function deleteAlert(idStr, env) {
  const id = Number(idStr);
  if (!Number.isInteger(id) || id <= 0) {
    return json({ error: "Invalid alert id" }, 400);
  }

  const existing = await env.DB.prepare("SELECT id FROM alerts WHERE id = ?").bind(id).first();
  if (!existing) {
    return json({ error: "Alert not found" }, 404);
  }

  await env.DB.batch([
    env.DB.prepare("DELETE FROM alerts WHERE id = ?").bind(id),
    env.DB.prepare(
      "UPDATE system_status SET config_version = config_version + 1, updated_at = datetime('now') WHERE id = 1"
    ),
  ]);

  return json({ ok: true, message: "已删除", id });
}

async function autoGenerateAlerts(request, env) {
  await ensureBasePriceColumn(env);
  await ensureAlertsNotifyColumn(env);
  let body = {};
  try {
    const text = await request.text();
    if (text) body = JSON.parse(text);
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const settings = await env.DB.prepare("SELECT step FROM settings WHERE id = 1").first();
  const currentPrice = Number(body.price);
  if (!Number.isFinite(currentPrice) || currentPrice <= 0) {
    return json({ error: "还没有价格（请先在 App 取 Swissquote 报价）" }, 400);
  }

  let step = body.step != null ? Number(body.step) : Number(settings?.step ?? 5);
  if (!Number.isFinite(step) || step <= 0) {
    return json({ error: "Invalid step" }, 400);
  }
  // Integer part is the center row, e.g. 4181.2 → 4181 (default off)
  const base = Math.trunc(currentPrice);
  const prices = [];

  for (let i = AUTO_GRID_SIDE; i >= 1; i--) {
    prices.push({ price: roundPrice(base - step * i), enabled: 1 });
  }
  prices.push({ price: roundPrice(base), enabled: 0 });
  for (let i = 1; i <= AUTO_GRID_SIDE; i++) {
    prices.push({ price: roundPrice(base + step * i), enabled: 1 });
  }

  // Update step + base price (the price this grid was generated at
  // is the 设定价 for the EA's main/quiet split) + replace alerts
  await env.DB.batch([
    env.DB.prepare(
      "UPDATE settings SET step = ?, base_price = ?, updated_at = datetime('now') WHERE id = 1"
    ).bind(step, currentPrice),
    env.DB.prepare("DELETE FROM alerts"),
    ...prices.map((p) =>
      env.DB.prepare(
        "INSERT INTO alerts (price, enabled, triggered, created_at, updated_at) VALUES (?, ?, 0, datetime('now'), datetime('now'))"
      ).bind(p.price, p.enabled)
    ),
    env.DB.prepare(
      "UPDATE system_status SET config_version = config_version + 1, updated_at = datetime('now') WHERE id = 1"
    ),
  ]);

  const { results } = await env.DB.prepare(
    "SELECT id, price, enabled, triggered, notify_main, created_at, updated_at FROM alerts ORDER BY price ASC"
  ).all();
  const ver = await env.DB.prepare("SELECT config_version FROM system_status WHERE id = 1").first();

  return json({
    ok: true,
    message: "已生成，默认全部触发",
    base_price: base,
    spot_price: currentPrice,
    step,
    alerts: results || [],
    config_version: ver?.config_version ?? 1,
  });
}

async function uploadAppPrice(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const symbol = String(body.symbol || "XAUUSD").slice(0, 32);
  const bid = Number(body.bid);
  const ask = Number(body.ask);
  const price = Number(body.price ?? ((bid + ask) / 2));
  const source = String(body.source || "swissquote").slice(0, 32);

  if (!Number.isFinite(bid) || !Number.isFinite(ask) || !Number.isFinite(price) || price <= 0) {
    return json({ error: "Invalid bid/ask/price" }, 400);
  }

  const now = new Date().toISOString();

  // App uploads Swissquote mid for settings/auto-generate.
  // Do not mark EA online — EA still reports itself via /api/ea/sync.
  await env.DB.prepare(
    `UPDATE system_status SET
      symbol = ?,
      price = ?,
      bid = ?,
      ask = ?,
      updated_at = ?
     WHERE id = 1`
  )
    .bind(symbol, roundPrice(price), roundPrice(bid), roundPrice(ask), now)
    .run();

  const status = await env.DB.prepare("SELECT config_version FROM system_status WHERE id = 1").first();

  return json({
    ok: true,
    symbol,
    price: roundPrice(price),
    bid: roundPrice(bid),
    ask: roundPrice(ask),
    source,
    config_version: status?.config_version ?? 1,
    server_time: now,
  });
}

async function eaHeartbeat(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const symbol = String(body.symbol || "XAUUSD").slice(0, 32);
  const bid = Number(body.bid);
  const ask = Number(body.ask);
  const price = Number(body.price ?? ((bid + ask) / 2));

  if (!Number.isFinite(bid) || !Number.isFinite(ask) || !Number.isFinite(price)) {
    return json({ error: "Invalid bid/ask/price" }, 400);
  }

  const now = new Date().toISOString();

  await env.DB.prepare(
    `UPDATE system_status SET
      symbol = ?,
      price = ?,
      bid = ?,
      ask = ?,
      ea_online = 1,
      last_seen = ?,
      updated_at = ?
     WHERE id = 1`
  )
    .bind(symbol, price, bid, ask, now, now)
    .run();

  const status = await env.DB.prepare("SELECT config_version FROM system_status WHERE id = 1").first();

  return json({
    ok: true,
    config_version: status?.config_version ?? 1,
    server_time: now,
  });
}

async function eaSync(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const bid = Number(body.bid);
  const ask = Number(body.ask);
  const price = Number(body.price);
  const version = Number(body.version);
  const symbol = String(body.symbol || "XAUUSD").slice(0, 32);
  const now = new Date().toISOString();
  const interval = Number(body.interval);
  const syncSeconds = Number.isInteger(interval) && interval >= 3 && interval <= 3600 ? interval : null;
  await ensureSyncSecondsColumn(env);
  await ensurePositionsColumn(env);

  // EA reports its open-position count with every sync (the watch app
  // shows it on the close-all confirmation screen).
  const positions = Number(body.positions);
  if (Number.isInteger(positions) && positions >= 0) {
    await env.DB.prepare("UPDATE system_status SET positions_count = ? WHERE id = 1")
      .bind(positions)
      .run();
  }

  // EA reports the outcome of a close_all command it executed. Handled
  // before anything else so the response below already reflects it.
  if (body.command_result && Number.isFinite(Number(body.command_result.id))) {
    await recordCommandResult(env, body.command_result);
  }

  if (Number.isFinite(price) && price > 0) {
    if (syncSeconds != null) {
      await env.DB.prepare(
        `UPDATE system_status SET
          symbol = ?,
          price = ?,
          bid = ?,
          ask = ?,
          ea_online = 1,
          last_seen = ?,
          updated_at = ?,
          sync_seconds = ?
         WHERE id = 1`
      )
        .bind(
          symbol,
          price,
          Number.isFinite(bid) ? bid : price,
          Number.isFinite(ask) ? ask : price,
          now,
          now,
          syncSeconds
        )
        .run();
    } else {
      await env.DB.prepare(
        `UPDATE system_status SET
          symbol = ?,
          price = ?,
          bid = ?,
          ask = ?,
          ea_online = 1,
          last_seen = ?,
          updated_at = ?
         WHERE id = 1`
      )
        .bind(
          symbol,
          price,
          Number.isFinite(bid) ? bid : price,
          Number.isFinite(ask) ? ask : price,
          now,
          now
        )
        .run();
    }
  }

  const status = await env.DB.prepare(
    "SELECT config_version FROM system_status WHERE id = 1"
  ).first();
  const currentVersion = status?.config_version ?? 1;
  if (Number.isInteger(version) && version === currentVersion && Array.isArray(body.alerts)) {
    const { results } = await env.DB.prepare(
      "SELECT id, enabled, triggered FROM alerts"
    ).all();
    const byId = new Map((results || []).map((row) => [row.id, row]));
    const statements = [];
    for (const item of body.alerts) {
      const id = Number(item.id);
      const existing = byId.get(id);
      if (!existing) continue;
      const enabled = item.enabled === true || item.enabled === 1;
      const wasEnabled = existing.enabled === 1 || existing.enabled === true;
      const triggered = !enabled && wasEnabled ? 1 : enabled ? 0 : existing.triggered ? 1 : 0;
      const nextEnabled = enabled ? 1 : 0;
      const prevEnabled = wasEnabled ? 1 : 0;
      const prevTriggered = existing.triggered ? 1 : 0;
      if (nextEnabled === prevEnabled && triggered === prevTriggered) continue;
      statements.push(
        env.DB.prepare(
          "UPDATE alerts SET enabled = ?, triggered = ?, updated_at = datetime('now') WHERE id = ?"
        ).bind(nextEnabled, triggered, id)
      );
    }
    if (statements.length > 0) await env.DB.batch(statements);
  }

  return await getConfig(env);
}

async function getConfig(env) {
  await ensureUsageColumns(env);
  await ensureNotifySplitColumn(env);
  await ensureUseBarkColumn(env);
  await ensureBasePriceColumn(env);
  await ensureAlertsNotifyColumn(env);
  await ensureDesiredSyncColumns(env);
  const status = await env.DB.prepare(
    "SELECT symbol, config_version, usage_request FROM system_status WHERE id = 1"
  ).first();
  const settings = await env.DB.prepare("SELECT alerts_enabled, notify_split, use_bark, base_price, desired_sync_seconds, desired_sync_at FROM settings WHERE id = 1").first();
  const alertsEnabled = settings?.alerts_enabled !== 0;

  let results = [];
  if (alertsEnabled) {
    const q = await env.DB.prepare(
      "SELECT id, price, enabled, notify_main FROM alerts WHERE enabled = 1 AND triggered = 0 ORDER BY price ASC"
    ).all();
    results = q.results || [];
  }

  const pending = await pendingCloseAll(env);

  return json({
    symbol: status?.symbol || "XAUUSD",
    alerts_enabled: alertsEnabled,
    notify_split: settings?.notify_split !== 0,
    use_bark: settings?.use_bark === 1,
    base_price: settings?.base_price ?? 0,
    alerts: results.map((a) => ({
      id: a.id,
      price: a.price,
      enabled: !!a.enabled,
      notify_main: a.notify_main !== 0,
    })),
    version: status?.config_version ?? 1,
    usage_request: status?.usage_request || 0,
    // Flat field on purpose: the EA's JSON reader scans top-level keys,
    // a nested object would collide with the alert rows' own "id"s.
    close_all_id: pending ? pending.id : 0,
    // Flat fields like close_all_id: the app-set sync interval
    // for EA v1.24+ to adopt (dedup by desired_sync_at).
    desired_sync_seconds: settings?.desired_sync_seconds ?? 0,
    desired_sync_at: settings?.desired_sync_at ?? 0,
  });
}

async function alertTrigger(request, env, ctx) {
  await ensureNotifySplitColumn(env);
  await ensureUseBarkColumn(env);
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const alertId = Number(body.alert_id);
  const currentPrice = Number(body.price);
  const triggerPrice = Number(body.trigger_price);
  const direction = String(body.direction || "").toUpperCase();

  if (!Number.isInteger(alertId) || alertId <= 0) {
    return json({ error: "Invalid alert_id" }, 400);
  }
  if (!Number.isFinite(currentPrice) || !Number.isFinite(triggerPrice)) {
    return json({ error: "Invalid price" }, 400);
  }
  if (direction !== "UP" && direction !== "DOWN") {
    return json({ error: "direction must be UP or DOWN" }, 400);
  }

  const pauseRow = await env.DB.prepare("SELECT alerts_enabled FROM settings WHERE id = 1").first();
  if (pauseRow && pauseRow.alerts_enabled === 0) {
    return json({ ok: false, skipped: true, reason: "Remote pause" });
  }

  const alert = await env.DB.prepare("SELECT * FROM alerts WHERE id = ?").bind(alertId).first();
  if (!alert) {
    return json({ error: "Alert not found" }, 404);
  }
  if (!alert.enabled || alert.triggered) {
    return json({ error: "Alert disabled or already triggered", skipped: true }, 200);
  }

  const settings = await env.DB.prepare("SELECT telegram_enabled, notify_split, use_bark FROM settings WHERE id = 1").first();
  const nowIso = new Date().toISOString();

  // Mark trigger state before sending Telegram
  await env.DB.batch([
    env.DB.prepare(
      `UPDATE alerts SET
        triggered = 1,
        enabled = 0,
        last_trigger_direction = ?,
        last_trigger_time = ?,
        updated_at = datetime('now')
       WHERE id = ?`
    ).bind(direction, nowIso, alertId),
    env.DB.prepare(
      "UPDATE system_status SET config_version = config_version + 1, updated_at = datetime('now') WHERE id = 1"
    ),
  ]);

  // Mirror the alert to Bark only when the app-selected notification
  // channel is Bark (use_bark); on the Telegram channel the EA's own
  // Telegram send is the only notification. Fire-and-forget via
  // waitUntil: a Bark failure must never affect the trigger response,
  // and the triggered=1 transition above guarantees this runs at most
  // once per alert.
  if (settings?.use_bark === 1) {
    const barkPromise = forwardBarkAlert(env, {
      notifyMain: alert.notify_main !== 0,
      splitEnabled: settings?.notify_split !== 0,
      triggerPrice: alert.price,
      currentPrice,
    }).catch((e) => console.error("Bark forward failed:", e));
    if (ctx && typeof ctx.waitUntil === "function") {
      ctx.waitUntil(barkPromise);
    }
  }

  let telegramSent = false;
  let telegramError = null;

  if (settings?.telegram_enabled) {
    try {
      const result = await sendTelegramAlert(env, {
        triggerPrice: alert.price,
        currentPrice,
      });
      telegramSent = result.ok;
      if (!result.ok) telegramError = result.error;
    } catch (e) {
      telegramError = String(e.message || e);
      console.error("Telegram send failed:", e);
    }
  }

  return json({
    ok: true,
    alert_id: alertId,
    direction,
    telegram_sent: telegramSent,
    telegram_error: telegramError,
    time: nowIso,
  });
}

async function getSettings(env) {
  await ensureNotifySplitColumn(env);
  await ensureUseBarkColumn(env);
  const settings = await env.DB.prepare(
    "SELECT step, telegram_enabled, alerts_enabled, notify_split, use_bark, updated_at FROM settings WHERE id = 1"
  ).first();
  return json({
    step: settings?.step ?? 5,
    telegram_enabled: !!(settings?.telegram_enabled),
    alerts_enabled: settings?.alerts_enabled === 0 ? false : true,
    paused: settings?.alerts_enabled === 0,
    notify_split: settings?.notify_split === 0 ? false : true,
    use_bark: settings?.use_bark === 1,
    updated_at: settings?.updated_at ?? null,
  });
}

async function saveSettings(request, env) {
  await ensureNotifySplitColumn(env);
  await ensureUseBarkColumn(env);
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const updates = [];
  const binds = [];

  if (body.step != null) {
    const step = Number(body.step);
    if (!Number.isFinite(step) || step <= 0) {
      return json({ error: "Invalid step" }, 400);
    }
    updates.push("step = ?");
    binds.push(step);
  }

  if (body.telegram_enabled != null) {
    updates.push("telegram_enabled = ?");
    binds.push(body.telegram_enabled ? 1 : 0);
  }

  if (body.alerts_enabled != null || body.paused != null) {
    const enabled = body.alerts_enabled != null ? !!body.alerts_enabled : !body.paused;
    updates.push("alerts_enabled = ?");
    binds.push(enabled ? 1 : 0);
  }

  if (body.notify_split != null) {
    updates.push("notify_split = ?");
    binds.push(body.notify_split ? 1 : 0);
  }

  if (body.use_bark != null) {
    updates.push("use_bark = ?");
    binds.push(body.use_bark ? 1 : 0);
  }

  if (updates.length === 0) {
    return json({ error: "No settings to update" }, 400);
  }

  updates.push("updated_at = datetime('now')");
  await env.DB.prepare(`UPDATE settings SET ${updates.join(", ")} WHERE id = 1`)
    .bind(...binds)
    .run();

  if (body.alerts_enabled != null || body.paused != null || body.notify_split != null || body.use_bark != null) {
    await env.DB.prepare(
      "UPDATE system_status SET config_version = config_version + 1, updated_at = datetime('now') WHERE id = 1"
    ).run();
  }

  return await getSettings(env);
}

async function setPause(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }
  const paused = body.paused === true || body.paused === 1 || body.alerts_enabled === false;
  await env.DB.batch([
    env.DB.prepare(
      "UPDATE settings SET alerts_enabled = ?, updated_at = datetime('now') WHERE id = 1"
    ).bind(paused ? 0 : 1),
    env.DB.prepare(
      "UPDATE system_status SET config_version = config_version + 1, updated_at = datetime('now') WHERE id = 1"
    ),
  ]);
  return json({
    ok: true,
    paused,
    alerts_enabled: !paused,
    message: paused ? "提醒已暂停" : "提醒已恢复",
  });
}

async function createCommand(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }
  if (String(body.type || "") !== "close_all") {
    return json({ error: "Unsupported command type" }, 400);
  }

  await ensureCommandsTable(env);
  const status = await env.DB.prepare(
    "SELECT last_seen FROM system_status WHERE id = 1"
  ).first();
  const eaOnline = isEaOnline(status?.last_seen);

  // One live command at a time: a repeat tap returns the same command
  // instead of stacking a second one.
  const existing = await pendingCloseAll(env);
  if (existing) {
    return json({
      ok: true,
      id: existing.id,
      expires_at: existing.expires_at ? Date.parse(existing.expires_at) / 1000 : null,
      ea_online: eaOnline,
      reused: true,
    });
  }

  const now = new Date();
  const expires = new Date(now.getTime() + COMMAND_TTL_SECONDS * 1000);
  const res = await env.DB.prepare(
    "INSERT INTO commands (type, state, created_at, expires_at) VALUES ('close_all', 'pending', ?, ?)"
  )
    .bind(now.toISOString(), expires.toISOString())
    .run();

  return json({
    ok: true,
    id: res.meta.last_row_id,
    expires_at: expires.getTime() / 1000,
    ea_online: eaOnline,
  });
}

// ---------------------------------------------------------------------------
// Telegram
// ---------------------------------------------------------------------------

async function sendTelegramAlert(env, { triggerPrice, currentPrice }) {
  const botToken = env.TELEGRAM_BOT_TOKEN;
  const chatId = env.TELEGRAM_CHAT_ID;

  if (!botToken || !chatId) {
    return { ok: false, error: "TELEGRAM_BOT_TOKEN or TELEGRAM_CHAT_ID not configured" };
  }

  const text = `${formatNum(triggerPrice)} _ ${formatNum(currentPrice)}`;

  const apiUrl = `https://api.telegram.org/bot${botToken}/sendMessage`;
  const resp = await fetch(apiUrl, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      chat_id: chatId,
      text,
      disable_web_page_preview: true,
    }),
  });

  const data = await resp.json().catch(() => ({}));
  if (!resp.ok || !data.ok) {
    return {
      ok: false,
      error: data.description || `Telegram HTTP ${resp.status}`,
    };
  }
  return { ok: true };
}

// ---------------------------------------------------------------------------
// Bark (China-reachable mirror of the Telegram alert)
// ---------------------------------------------------------------------------

async function forwardBarkAlert(env, { notifyMain, splitEnabled, triggerPrice, currentPrice }) {
  // The device key lives in the BARK_KEY Worker secret (set by ren via
  // `wrangler secret put BARK_KEY`). Until it exists, skip silently so
  // the existing Telegram path is completely unaffected.
  const key = env.BARK_KEY;
  if (!key) return;

  // Same split convention as Telegram: worsening side (notify_main)
  // rings loud; the favourable side stays silent when split is on;
  // with split off everything rings.
  const level = !splitEnabled || notifyMain ? "timeSensitive" : "passive";
  const text = `${formatNum(triggerPrice)} _ ${formatNum(currentPrice)}`;

  const resp = await fetch(`https://api.day.app/${key}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      title: "GoldAlert",
      body: text,
      level,
      group: "GoldAlert",
    }),
  });
  const data = await resp.json().catch(() => ({}));
  if (!resp.ok || data.code !== 200) {
    console.error("Bark forward rejected:", resp.status, JSON.stringify(data));
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function isEaOnline(lastSeen) {
  if (!lastSeen) return false;
  const ms = Date.parse(lastSeen);
  if (!Number.isFinite(ms)) return false;
  return Date.now() - ms <= EA_OFFLINE_SECONDS * 1000;
}

function roundPrice(p) {
  // Keep up to 5 decimal places (gold is typically 2–3)
  return Math.round(p * 100000) / 100000;
}

function formatNum(n) {
  if (!Number.isFinite(n)) return String(n);
  // Prefer readable gold prices (2–3 decimals), trim trailing zeros
  let s = n.toFixed(5);
  s = s.replace(/0+$/, "").replace(/\.$/, "");
  if (!s.includes(".")) s += ".00";
  else {
    const dec = s.split(".")[1] || "";
    if (dec.length === 1) s += "0";
  }
  return s;
}

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      ...corsHeaders(),
    },
  });
}

function corsHeaders() {
  return {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Api-Token",
  };
}
