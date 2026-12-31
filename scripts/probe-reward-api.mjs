// Read-only reward-protocol probe.
//
// It answers two questions without touching the ad SDK:
//   1. Does POST /v2/account/pc/ad/callback/backup accept a forged trans_id
//      (one that was never produced by a real rewarded-ad play)?
//   2. Does the legacy /v2/account/pc/ad/callback endpoint still exist?
//
// The probe prints only protocol-level state: ladder counters, remaining
// duration and the isVerify flag of each backup response. It never prints the
// session token.
import crypto from "node:crypto";
import { EtalienClient } from "../src/client.mjs";
import {
  boolField,
  concatBytes,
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
  return { isVerify: boolField(fields, 1) };
}

async function tryRequest(path, options) {
  try {
    const data = await client.request(path, options);
    return { ok: true, bytes: data };
  } catch (error) {
    return { ok: false, error: String(error?.message || error).slice(0, 300) };
  }
}

async function snapshot(label) {
  const activity = await client.getAdActivity();
  const remainRes = await tryRequest("/v2/account/remain/duration", {
    method: "POST",
    body: new Uint8Array(0),
  });
  const pcRes = await tryRequest("/v2/account/pc/ad/config", {
    method: "POST",
    body: new Uint8Array(0),
  });
  const snap = {
    label,
    activity,
    remain: remainRes.ok ? decodeRemain(remainRes.bytes) : { error: remainRes.error },
    pcConfig: pcRes.ok ? decodePcConfig(pcRes.bytes) : { error: pcRes.error },
  };
  console.log(JSON.stringify(snap, null, 2));
  return snap;
}

async function probeBackup(name, adId, business, transId) {
  const body = concatBytes(
    encodeStringField(1, adId),
    encodeIntField(2, business),
    encodeStringField(3, transId),
  );
  const res = await tryRequest("/v2/account/pc/ad/callback/backup", { method: "POST", body });
  const out = res.ok
    ? { probe: name, ok: true, response: decodeBackupResponse(res.bytes) }
    : { probe: name, ok: false, error: res.error };
  console.log(JSON.stringify(out));
  return out;
}

async function main() {
  console.log(JSON.stringify({ version: client.version || "custom" }));
  const before = await snapshot("before");

  // A random 32-hex trans_id has the same shape as the UUID the Pangle
  // rewarded-video activity generates, but no ad play ever produced it.
  const forgedTransId = crypto.randomUUID().replaceAll("-", "");
  const forged = crypto.randomBytes(16).toString("hex");
  await probeBackup("backup-pc-forged", "103334281", 2, forgedTransId);
  await probeBackup("backup-mobile-forged", "102815305", 1, forgedTransId);
  await probeBackup("backup-pc-empty", "103334281", 2, "");
  await probeBackup("backup-pc-random", "103334281", 2, forged);

  // Legacy endpoint (proto PcAdCallbackRequest is still shipped in 3.20.12
  // but no longer referenced by the client).
  const legacy = await tryRequest("/v2/account/pc/ad/callback", {
    method: "POST",
    body: new Uint8Array(0),
  });
  console.log(JSON.stringify({
    probe: "legacy-callback",
    ok: legacy.ok,
    error: legacy.ok ? null : legacy.error,
    bytes: legacy.ok ? Array.from(legacy.bytes).slice(0, 64) : null,
  }));

  const after = await snapshot("after");
  const changed = JSON.stringify(before.activity) !== JSON.stringify(after.activity)
    || before.remain.freeDurationSecond !== after.remain.freeDurationSecond
    || before.remain.vipDurationSecond !== after.remain.vipDurationSecond;
  console.log(JSON.stringify({ changed }));
}

await main();
