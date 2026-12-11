// MemoTap Live Activity relay (AWS Lambda, Node.js 22, no dependencies).
//
// ActivityKit ends a Live Activity 8 hours after it starts. To keep the Lock
// Screen card up all day, this function sends an ActivityKit "start" push about
// every 7.5 hours (and just after local midnight in timetable mode). The system
// starts a fresh card and wakes the app, which fills in the real memos and ends
// the old card. No memo content is ever sent here.
//
// Two entry points:
//   1. Lambda Function URL (POST from the app) — register / update / stop an install.
//   2. EventBridge Scheduler (one-time schedule per install) — send the push and
//      schedule the next one.
//
// Secrets live only in Lambda environment variables — never commit them:
//   APNS_KEY_ID, APNS_TEAM_ID, APNS_PRIVATE_KEY_BASE64 (base64 of the .p8 file),
//   SCHEDULER_ROLE_ARN, BUNDLE_ID (default com.carryHoon.Tapst),
//   RELAY_INTERVAL_MINUTES (default 450 = 7.5h; lower it only for testing),
//   RELAY_ALERT ("on" default | "off" — send the start push without an alert,
//   so the hand-off can't drop down as a banner; see sendStartPush).

import http2 from 'node:http2';
import crypto from 'node:crypto';
import {
  SchedulerClient,
  CreateScheduleCommand,
  UpdateScheduleCommand,
  DeleteScheduleCommand,
} from '@aws-sdk/client-scheduler';

const {
  APNS_KEY_ID,
  APNS_TEAM_ID,
  APNS_PRIVATE_KEY_BASE64,
  SCHEDULER_ROLE_ARN,
  BUNDLE_ID = 'com.carryHoon.Tapst',
  RELAY_INTERVAL_MINUTES = '450',
  RELAY_ALERT = 'on',
} = process.env;

const RELAY_INTERVAL_MS = Number(RELAY_INTERVAL_MINUTES) * 60_000;
const RETRY_MS = 15 * 60_000;          // transient APNs failure → try again soon
const MIN_LEAD_MS = 60_000;            // never schedule in the past
const MIDNIGHT_GRACE_MS = 30_000;      // fire just after midnight so the date has flipped
const SOURCE = 'tapst.relay';

const ID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TOKEN_RE = /^[0-9a-f]{64,400}$/;

// Apple requires an alert for push starts, but the hand-off should feel like the
// card simply never went away — so it plays a bundled 0.5 s silent sound
// (Tapst/relay_silence.caf) instead of the default chime.
const SILENT_SOUND = 'relay_silence.caf';
const ALERTS = {
  ko: { title: '메모탭', body: '잠금화면 카드를 이어서 보여드려요.', sound: SILENT_SOUND },
  en: { title: 'MemoTap', body: 'Keeping your Lock Screen card up.', sound: SILENT_SOUND },
};

const scheduler = new SchedulerClient({});

export const handler = async (event, context) => {
  if (event?.source === SOURCE) return fire(event, context);
  return register(event, context);
};

// MARK: - App → server

async function register(event, context) {
  if (event?.requestContext?.http?.method !== 'POST') return reply(405);

  let body;
  try {
    const raw = event.isBase64Encoded
      ? Buffer.from(event.body ?? '', 'base64').toString('utf8')
      : event.body ?? '';
    if (raw.length > 2048) return reply(413);
    body = JSON.parse(raw);
  } catch {
    return reply(400);
  }

  if (typeof body?.id !== 'string' || !ID_RE.test(body.id)) return reply(400);
  const name = scheduleName(body.id);

  if (body.delete === true) {
    await deleteSchedule(name);
    return reply(204);
  }

  const sub = parseSubscription(body);
  const startedAt = Number(body.startedAt) * 1000;
  if (!sub || !Number.isFinite(startedAt)) return reply(400);

  await upsertSchedule(name, nextFireTime(startedAt, sub), body.id, sub, context);
  return reply(204);
}

// MARK: - Scheduler → push

async function fire(event, context) {
  const sub = parseSubscription(event);
  if (typeof event.id !== 'string' || !ID_RE.test(event.id) || !sub) return;
  const name = scheduleName(event.id);
  const now = Date.now();

  const result = await sendStartPush(sub, now);
  if (result.ok) {
    await upsertSchedule(name, nextFireTime(now, sub), event.id, sub, context);
  } else if (result.status === 410 ||
             (result.status === 400 && ['BadDeviceToken', 'DeviceTokenNotForTopic'].includes(result.reason))) {
    // App deleted or token no longer valid — stop relaying for this install.
    console.log(`stop ${event.id.slice(0, 8)}: ${result.status} ${result.reason}`);
    await deleteSchedule(name);
  } else {
    console.log(`retry ${event.id.slice(0, 8)}: ${result.status} ${result.reason}`);
    await upsertSchedule(name, now + RETRY_MS, event.id, sub, context);
  }
}

// MARK: - Validation & timing

function parseSubscription(src) {
  const { token, tz, mode, lang = 'en', env = 'production' } = src ?? {};
  if (typeof token !== 'string' || !TOKEN_RE.test(token)) return null;
  if (!['tasks', 'schedule'].includes(mode)) return null;
  if (!['ko', 'en'].includes(lang)) return null;
  if (!['sandbox', 'production'].includes(env)) return null;
  if (typeof tz !== 'string' || tz.length > 64) return null;
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: tz });
  } catch {
    return null;
  }
  return { token, tz, mode, lang, env };
}

/** Next hand-off: 7.5h after the current card started, or just after local
 *  midnight in timetable mode, whichever comes first (never in the past). */
function nextFireTime(startedAt, { tz, mode }) {
  const now = Date.now();
  let next = startedAt + RELAY_INTERVAL_MS;
  if (mode === 'schedule') {
    next = Math.min(next, nextLocalMidnight(Math.max(now, startedAt), tz) + MIDNIGHT_GRACE_MS);
  }
  return Math.max(next, now + MIN_LEAD_MS);
}

function nextLocalMidnight(from, tz) {
  const parts = Object.fromEntries(
    new Intl.DateTimeFormat('en-US', {
      timeZone: tz, hourCycle: 'h23', hour: 'numeric', minute: 'numeric', second: 'numeric',
    }).formatToParts(new Date(from)).map((p) => [p.type, p.value]),
  );
  const sinceMidnight = (Number(parts.hour) * 3600 + Number(parts.minute) * 60 + Number(parts.second)) * 1000;
  return from - (from % 1000) - sinceMidnight + 86_400_000;
}

// MARK: - EventBridge Scheduler

const scheduleName = (id) => `tapst-${id}`;

async function upsertSchedule(name, at, id, sub, context) {
  const params = {
    Name: name,
    ScheduleExpression: `at(${new Date(at).toISOString().slice(0, 19)})`,
    ScheduleExpressionTimezone: 'UTC',
    FlexibleTimeWindow: { Mode: 'OFF' },
    ActionAfterCompletion: 'NONE', // one reusable schedule per install
    Target: {
      Arn: context.invokedFunctionArn,
      RoleArn: SCHEDULER_ROLE_ARN,
      Input: JSON.stringify({ source: SOURCE, id, ...sub }),
      RetryPolicy: { MaximumRetryAttempts: 2, MaximumEventAgeInSeconds: 3600 },
    },
  };
  try {
    await scheduler.send(new UpdateScheduleCommand(params));
  } catch (err) {
    if (err.name !== 'ResourceNotFoundException') throw err;
    try {
      await scheduler.send(new CreateScheduleCommand(params));
    } catch (createErr) {
      // Another request created it first — update that one instead.
      if (createErr.name !== 'ConflictException') throw createErr;
      await scheduler.send(new UpdateScheduleCommand(params));
    }
  }
}

async function deleteSchedule(name) {
  try {
    await scheduler.send(new DeleteScheduleCommand({ Name: name }));
  } catch (err) {
    if (err.name !== 'ResourceNotFoundException') throw err;
  }
}

// MARK: - APNs

let cachedJwt = null;

/** Provider token (ES256 JWT). Apple accepts it for up to an hour and rejects
 *  refreshing it more than once every 20 minutes, so reuse it for 50 minutes. */
function providerToken() {
  const now = Math.floor(Date.now() / 1000);
  if (cachedJwt && now - cachedJwt.iat < 50 * 60) return cachedJwt.token;
  const header = base64url(JSON.stringify({ alg: 'ES256', kid: APNS_KEY_ID }));
  const claims = base64url(JSON.stringify({ iss: APNS_TEAM_ID, iat: now }));
  const key = Buffer.from(APNS_PRIVATE_KEY_BASE64 ?? '', 'base64').toString('utf8');
  const signature = crypto.sign('sha256', Buffer.from(`${header}.${claims}`), {
    key,
    dsaEncoding: 'ieee-p1363',
  });
  cachedJwt = { iat: now, token: `${header}.${claims}.${base64url(signature)}` };
  return cachedJwt.token;
}

const base64url = (input) => Buffer.from(input).toString('base64url');

function sendStartPush({ token, mode, lang, env }, now) {
  const host = env === 'sandbox' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com';
  const nowSec = Math.floor(now / 1000);
  const aps = {
    timestamp: nowSec,
    event: 'start',
    // Minimal state — the woken app replaces it with the real card content.
    'content-state': { tasks: [], mode, relayStartedAt: nowSec },
    'attributes-type': 'TapstActivityAttributes',
    attributes: {},
  };
  // Apple documents the alert as required for push starts, yet it is what makes
  // the hand-off show as a banner. RELAY_ALERT=off tries starting without it.
  if (RELAY_ALERT !== 'off') aps.alert = ALERTS[lang] ?? ALERTS.en;
  const payload = JSON.stringify({ aps });

  return new Promise((resolve) => {
    let settled = false;
    const done = (result) => {
      if (settled) return;
      settled = true;
      client.close();
      resolve(result);
    };

    const client = http2.connect(host);
    client.on('error', (err) => done({ ok: false, status: 0, reason: err.code }));

    const req = client.request({
      ':method': 'POST',
      ':path': `/3/device/${token}`,
      authorization: `bearer ${providerToken()}`,
      'apns-push-type': 'liveactivity',
      'apns-topic': `${BUNDLE_ID}.push-type.liveactivity`,
      'apns-priority': '10',
      'apns-expiration': String(nowSec + 30 * 60),
      'content-type': 'application/json',
    });

    let status = 0;
    let data = '';
    req.setEncoding('utf8');
    req.on('response', (headers) => { status = headers[':status']; });
    req.on('data', (chunk) => { data += chunk; });
    req.on('end', () => {
      let reason;
      try { reason = JSON.parse(data).reason; } catch { /* empty body on success */ }
      done({ ok: status === 200, status, reason });
    });
    req.on('error', (err) => done({ ok: false, status: 0, reason: err.code }));
    req.setTimeout(10_000, () => {
      req.close();
      done({ ok: false, status: 0, reason: 'Timeout' });
    });
    req.end(payload);
  });
}

const reply = (statusCode) => ({ statusCode });
