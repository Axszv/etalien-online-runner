// Frida observation script for the ETAlien rewarded-ad reward path.
//
// It is read-only: every hook forwards the original arguments/return value.
// It prints:
//   - the Pangle mediation reward-verification report JSON
//     (trans_id, duration, video_duration, play_start_ts, play_end_ts, ...)
//   - the app-side onRewardArrived callback (isRewardValid, transId)
//   - third-party reward callbacks (Kuaishou / GDT / Sigmob) as their
//     classes load
//
// Usage (inside Redroid):
//   frida -U -f com.etalien.booster -l scripts/frida-observe-reward.js
Java.perform(function () {
  function log(msg) { console.log("[frida-observe] " + msg); }

  function safeHook(className, methodName, argTypes, describe) {
    try {
      var cls = Java.use(className);
      var method = argTypes ? cls[methodName].overload.apply(cls[methodName], argTypes) : cls[methodName];
      method.implementation = function () {
        var args = Array.prototype.slice.call(arguments);
        try { log(describe(args, this)); } catch (e) { log("describe error: " + e); }
        return method.apply(this, arguments);
      };
      log("hooked " + className + "." + methodName);
    } catch (e) {
      log("hook failed " + className + "." + methodName + ": " + e);
    }
  }

  // 1. Pangle mediation reward verification report.
  safeHook("com.byazt.say.u", "b", ["org.json.JSONObject", "com.byazt.say.b$h"], function (args) {
    return "reward-verify-report " + (args[0] ? args[0].toString() : "null");
  });

  // 2. App-side callback.
  safeHook(
    "com.etalien.booster.tools.RewardVideoHelper$loadRewardVideoAd$2$onRewardVideoCached$1",
    "onRewardArrived",
    ["boolean", "int", "android.os.Bundle"],
    function (args) {
      var bundle = args[2];
      var transId = "";
      try { if (bundle) transId = String(bundle.getString("transId")); } catch (e) {}
      return "onRewardArrived valid=" + args[0] + " rewardType=" + args[1] + " transId=" + transId;
    }
  );

  // 3. Third-party reward callbacks on classes that load later.
  var seen = {};
  function hookRewardClass(name) {
    try {
      var cls = Java.use(name);
      ["onRewardVerify", "onRewardArrived"].forEach(function (m) {
        if (!cls[m]) return;
        cls[m].overloads.forEach(function (overload) {
          overload.implementation = function () {
            var args = Array.prototype.slice.call(arguments);
            log(name + "." + m + "(" + args.map(function (a) { return String(a); }).join(", ") + ")");
            return overload.apply(this, arguments);
          };
        });
        log("hooked " + name + "." + m);
      });
    } catch (e) {}
  }
  function scan() {
    Java.enumerateLoadedClasses({
      onMatch: function (name) {
        if (seen[name]) return;
        if (name.indexOf("kwad") < 0 && name.indexOf("kwai") < 0 && name.indexOf("gdt") < 0 && name.indexOf("sigmob") < 0) return;
        seen[name] = true;
        if (name.indexOf("Reward") >= 0) hookRewardClass(name);
      },
      onComplete: function () {}
    });
  }
  scan();
  setInterval(scan, 2000);
  log("observer ready");
});
