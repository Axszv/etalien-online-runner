// Prints the PC reward ladder progress from the protocol instead of the UI.
//
// POST /v2/account/pc/ad/config returns one PcAdConfigLevelItem per stage
// (阶段一 / 阶段二 / 加油包); each carries a list of PcAdConfigItem entries
// whose is_watch flag says whether that slot has been claimed. This gives the
// runner a fast, dump-free way to see the moment a rewarded ad is credited.
import fs from "node:fs";
import { EtalienClient } from "../src/client.mjs";
import { boolField, intField, messageFields, parseFields } from "../src/protobuf.mjs";

let localSession = {};
try {
  localSession = JSON.parse(fs.readFileSync(new URL("../.session.json", import.meta.url), "utf8"));
} catch {
  // optional local session file
}

const client = new EtalienClient({
  token: process.env.ETALIEN_TOKEN || localSession.authorization,
  dvc: process.env.ETALIEN_DVC || localSession.dvc,
  channel: process.env.ETALIEN_CHANNEL || localSession.channel || "official",
  maxAttempts: 2,
  timeoutMs: 15000,
});

const data = await client.request("/v2/account/pc/ad/config", {
  method: "POST",
  body: new Uint8Array(0),
});
const fields = parseFields(data);
const levels = messageFields(fields, 1).map((level) => {
  const items = messageFields(level, 2);
  return {
    level: intField(level, 1),
    watchCnt: intField(level, 3),
    total: items.length,
    watched: items.filter((item) => boolField(item, 4)).length,
    awards: [...new Set(items.map((item) => intField(item, 2)))],
  };
});
const total = levels.reduce((sum, level) => sum + level.total, 0);
const watched = levels.reduce((sum, level) => sum + level.watched, 0);
console.log(JSON.stringify({
  total,
  watched,
  complete: total > 0 && watched >= total,
  levels,
}));
