// Read-only reward-protocol probe.
//
// It answers two questions without touching the ad SDK:
//   1. How does POST /v2/account/pc/ad/callback/backup respond to trans_id
//      values that were never produced by a real rewarded-ad play?
//   2. Does the legacy /v2/account/pc/ad/callback endpoint still exist?
//
// The probe prints only protocol-level state: ladder counters, remaining
// duration, HTTP status and decoded response bytes. It never prints the
// session token.
import crypto from "node:crypto";
import { EtalienClient } from "../src/client.mjs";
import {
  boolField,
  concatBytes,
  decodeVarint,
  encodeIntField,
  encodeStringField,
  intField,
  messageFields,
  parseFields,
  stringField,
} from "../src/protobuf.mjs";

const token = process.env.ETALIEN_TOKEN || "";
const dvc = process.env.ETALIEN_DVC || "";
const channel = process.env.ETALIEN_CHANNEL || "official";
if (!token || !dvc) {
  throw new Error("ETALIEN_TOKEN and ETALIEN_DVC are required");
}

const client = new EtalienClient({
  token,
  dvc,
  channel,
  maxAttempts: 1,
  timeoutMs: 20000,
  version: process.env.ETALIEN_VERSION || "3.20.12",
});

function hexPreview(bytes, limit = 120) {
  return Array.from(bytes).slice(0, limit).map((b) => b.toString(16).padStart(2, "0")).join("");
}

function printablePreview(bytes, limit = 300) {
  const text = new TextDecoder().decode(bytes);
  return text.replace(/[^\x20-\x7e]/g, ".").slice(0, limit);
}

function tryDecodeError(bytes) {
  try {
    const fields = parseFields(bytes);
    const code = intField(fields, 1);
    const message = stringField(fields, 2);
    const detail = stringField(fields, 3);
    if (code || message || detail) return { code, message, detail };
  } catch {
    // not an Error protobuf
  }
  return null;
}

function decodeRemain(buffer) {
  const fields = parseFields(buffer);
  return {
    vipDurationSecond: intField(fields, 1),
    freeDurationSecond: intField(fields, 2),
    timestamp: intField(fields, 3),
    pauseState: intField(fields, 4),
    isFirstAward: boolField(fields, 5),
    pcVipState: intField(fields, 7),
  };
}

function decodePcConfig(buffer) {
  const fields = parseFields(buffer);
  return messageFields(fields, 1).map((level) => ({
    level: intField(level, 1),
    watchCnt: intField(level, 3),
    text: stringField(level, 4),
    tag: stringField(level, 5),
    title: stringField(level, 6),
    items: messageFields(level, 2).map((item) => ({
      id: intField(item, 1),
      awardUnix: intField(item, 2),
      level: intField(item, 3),
      isWatch: boolField(item, 4),
      title: stringField(item, 5),
    })),
  }));
}

function decodeBackupResponse(buffer) {
  const fields = parseFields(buffer);
  return { isVerify: boolField(fields, 1), fields: fields.length };
}

async function rawRequest(label, path, options) {
  try {
    const result = await client.requestRawOnce(path, options);
    const out = {
      label,
      status: result.status,
      bytes: result.data.length,
      hex: hexPreview(result.data),
      text: printablePreview(result.data),
    };
    if (result.status >= 400) {
      out.error = tryDecodeError(result.data);
    }
    return { ...out, raw: result };
  } catch (error) {
    return { label, status: 0, error: String(error?.message || error).slice(0, 300) };
  }
}

async function snapshot(label) {
  const activity = await client.getAdActivity();
  const remainRes = await client.requestRawOnce("/v2/account/remain/duration", {
    method: "POST",
    body: new Uint8Array(0),
  });
  const pcRes = await client.requestRawOnce("/v2/account/pc/ad/config", {
    method: "POST",
    body: new Uint8Array(0),
  });
  const snap = {
    label,
    activity,
    remain: remainRes.ok ? decodeRemain(remainRes.data) : { status: remainRes.status, error: tryDecodeError(remainRes.data) },
    pcConfig: pcRes.ok
      ? decodePcConfig(pcRes.data).map((level) => ({
        level: level.level,
        watchCnt: level.watchCnt,
        text: level.text,
        tag: level.tag,
        title: level.title,
        itemCount: level.items.length,
        awards: [...new Set(level.items.map((item) => item.awardUnix))],
        watched: level.items.filter((item) => item.isWatch).length,
      }))
      : { status: pcRes.status, error: tryDecodeError(pcRes.data) },
  };
  console.log(JSON.stringify(snap));
  return snap;
}

function buildBackupBody(adId, business, transId) {
  return concatBytes(
    encodeStringField(1, adId),
    encodeIntField(2, business),
    encodeStringField(3, transId),
  );
}

async function main() {
  console.log(JSON.stringify({ version: client.version }));
  const before = await snapshot("before");

  const forged32 = crypto.randomUUID().replaceAll("-", "");
  const probes = [
    { name: "backup-pc-uuid32", adId: "103334281", business: 2, transId: forged32 },
    { name: "backup-pc-uuid-dashed", adId: "103334281", business: 2, transId: crypto.randomUUID() },
    { name: "backup-pc-short", adId: "103334281", business: 2, transId: "1" },
    { name: "backup-pc-empty", adId: "103334281", business: 2, transId: "" },
    { name: "backup-mobile-uuid32", adId: "102815305", business: 1, transId: forged32 },
    { name: "backup-pc-bad-adid", adId: "000000000", business: 2, transId: forged32 },
    { name: "backup-pc-no-adid", adId: "", business: 2, transId: forged32 },
    { name: "backup-pc-business0", adId: "103334281", business: 0, transId: forged32 },
  ];
  for (const probe of probes) {
    const res = await rawRequest(probe.name, "/v2/account/pc/ad/callback/backup", {
      method: "POST",
      body: buildBackupBody(probe.adId, probe.business, probe.transId),
    });
    const decoded = res.raw && res.raw.ok ? decodeBackupResponse(res.raw.data) : null;
    console.log(JSON.stringify({
      probe: probe.name,
      status: res.status,
      bytes: res.bytes,
      hex: res.hex,
      text: res.text,
      error: res.error || null,
      decoded,
    }));
  }

  // Legacy endpoint (proto PcAdCallbackRequest is still shipped in 3.20.12
  // but no longer referenced by the client).
  const legacy = await rawRequest("legacy-callback", "/v2/account/pc/ad/callback", {
    method: "POST",
    body: new Uint8Array(0),
  });
  console.log(JSON.stringify({ probe: "legacy-callback", status: legacy.status, bytes: legacy.bytes, text: legacy.text, error: legacy.error || null }));

  const after = await snapshot("after");
  const changed = JSON.stringify(before.activity) !== JSON.stringify(after.activity)
    || before.remain.freeDurationSecond !== after.remain.freeDurationSecond
    || before.remain.vipDurationSecond !== after.remain.vipDurationSecond;
  console.log(JSON.stringify({ changed }));
}

await main();
