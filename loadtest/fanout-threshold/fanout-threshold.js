import crypto from 'k6/crypto';
import encoding from 'k6/encoding';
import exec from 'k6/execution';
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';

const baseUrl = __ENV.BASE_URL || 'http://localhost:18080';
const friendCount = Number(__ENV.FRIEND_COUNT || 1000);
const publishRate = Number(__ENV.PUBLISH_RPS || 0.2);
const readRatio = Number(__ENV.READ_RATIO || 20);
const duration = __ENV.DURATION || '5m';
const secret = __ENV.JWT_SECRET || 'fanout-loadtest-secret-at-least-32-bytes';
const issuer = __ENV.JWT_ISSUER || 'https://fanout-loadtest.local';

const errors = new Rate('fanout_errors');
const publishDuration = new Trend('fanout_publish_duration_ms', true);
const feedDuration = new Trend('fanout_feed_duration_ms', true);
const visibilityDuration = new Trend('fanout_visibility_ms', true);
const publishes = new Counter('fanout_publishes');
const feedReads = new Counter('fanout_feed_reads');

export const options = {
  discardResponseBodies: false,
  scenarios: {
    publish: {
      executor: 'constant-arrival-rate',
      rate: Math.max(1, Math.round(publishRate * 10)),
      timeUnit: '10s',
      duration,
      preAllocatedVUs: 4,
      maxVUs: 20,
      exec: 'publish',
    },
    read: {
      executor: 'constant-arrival-rate',
      rate: Math.max(1, Math.round(publishRate * readRatio * 10)),
      timeUnit: '10s',
      duration,
      preAllocatedVUs: 20,
      maxVUs: 200,
      exec: 'readFeed',
    },
  },
  thresholds: {
    fanout_errors: ['rate<0.01'],
    fanout_publish_duration_ms: ['p(95)<300'],
    fanout_feed_duration_ms: ['p(95)<500'],
    fanout_visibility_ms: ['p(95)<2000', 'p(99)<5000'],
  },
};

function base64Url(value) {
  return encoding.b64encode(value, 'rawurl');
}

function sessionId(userId) {
  return `00000000-0000-0000-0000-${String(userId).padStart(12, '0')}`;
}

function token(userId) {
  const now = Math.floor(Date.now() / 1000);
  const header = base64Url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const payload = base64Url(JSON.stringify({
    iss: issuer,
    sub: String(userId),
    sid: sessionId(userId),
    roles: ['USER'],
    iat: now - 30,
    exp: now + 3600,
  }));
  const content = `${header}.${payload}`;
  return `${content}.${crypto.hmac('sha256', secret, content, 'base64rawurl')}`;
}

function headers(userId, extra = {}) {
  return { headers: { Authorization: `Bearer ${token(userId)}`, ...extra } };
}

function readerId() {
  return 2 + ((exec.vu.idInTest - 1) % friendCount);
}

export function publish() {
  const idempotencyKey = crypto.randomBytes(16);
  const key = [...new Uint8Array(idempotencyKey)]
    .map((value) => value.toString(16).padStart(2, '0')).join('');
  const uuid = `${key.slice(0, 8)}-${key.slice(8, 12)}-${key.slice(12, 16)}-${key.slice(16, 20)}-${key.slice(20)}`;
  const response = http.post(`${baseUrl}/api/posts`, JSON.stringify({
    content: `fanout-threshold-${Date.now()}-${exec.vu.idInTest}`,
    visibility: 'ALL_FRIENDS',
    targetUserIds: [],
    mediaIds: [],
  }), headers(1, { 'Content-Type': 'application/json', 'Idempotency-Key': uuid }));
  publishDuration.add(response.timings.duration);
  const ok = check(response, { 'publish accepted': (r) => r.status === 201 });
  errors.add(!ok);
  if (!ok) return;
  publishes.add(1);

  const postId = response.json('id');
  const started = Date.now();
  const follower = 2 + Math.floor(Math.random() * friendCount);
  while (Date.now() - started < 5000) {
    const feed = http.get(`${baseUrl}/api/feed?size=100`, headers(follower));
    if (feed.status === 200 && (feed.json('items') || []).some((item) => item.id === postId)) {
      visibilityDuration.add(Date.now() - started);
      return;
    }
    sleep(0.05);
  }
  visibilityDuration.add(5000);
  errors.add(true);
}

export function readFeed() {
  const userId = readerId();
  const first = http.get(`${baseUrl}/api/feed?size=20`, headers(userId));
  feedDuration.add(first.timings.duration);
  feedReads.add(1);
  let ok = check(first, { 'feed returned': (r) => r.status === 200 });
  if (ok && Math.random() < 0.2) {
    const cursor = first.json('nextCursor');
    if (cursor) {
      const next = http.get(`${baseUrl}/api/feed?size=20&cursor=${encodeURIComponent(cursor)}`, headers(userId));
      feedDuration.add(next.timings.duration);
      feedReads.add(1);
      ok = check(next, { 'cursor feed returned': (r) => r.status === 200 });
    }
  }
  errors.add(!ok);
}
