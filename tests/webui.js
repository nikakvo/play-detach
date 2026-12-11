// Test of WebUI logic in module/webroot/app.js, called by tests/run.sh:
//   node tests/webui.js <repo root> <scratch folder>
// The functions are taken by name from the real app.js (never a copy) and run
// with a fake root bridge: exec() runs the command with sh, and STORAGE (internal
// storage as root sees it) is a folder in the scratch folder.
// Prints "ok <name>" / "FAIL <name>"; exits 1 when a check failed.
"use strict";
const fs = require("fs");
const path = require("path");
const cp = require("child_process");

const [root, work] = process.argv.slice(2);
const src = fs.readFileSync(path.join(root, "module/webroot/app.js"), "utf8");

// "const <name> = ...;" on one line
function constLine(name) {
  const m = src.match(new RegExp(`^const ${name} = .*;$`, "m"));
  if (!m) throw new Error(`app.js: const ${name} not found`);
  return m[0];
}
// "[async ]function <name>(...) {" up to the first "}" at the start of a line
function fn(name) {
  const start = src.search(new RegExp(`^(async )?function ${name}\\(`, "m"));
  if (start < 0) throw new Error(`app.js: function ${name} not found`);
  const end = src.indexOf("\n}\n", start);
  if (end < 0) throw new Error(`app.js: end of function ${name} not found`);
  return src.slice(start, end + 2);
}

function load(storage, exec) {
  const body = [constLine("sq"), constLine("BACKUP_DIR"), fn("startDir"), "return { sq, startDir, BACKUP_DIR };"].join("\n");
  return new Function("STORAGE", "exec", body)(storage, exec);
}

const shExec = (cmd) => {
  const r = cp.spawnSync("sh", ["-c", cmd], { cwd: work, encoding: "utf8" });
  return Promise.resolve({ errno: r.status, stdout: r.stdout || "", stderr: r.stderr || "" });
};

let fails = 0;
function check(name, good) {
  console.log(`${good ? "ok" : "FAIL"} ${name}`);
  if (!good) fails++;
}

async function main() {
  // startDir: the Play-Detach folder, Download when Play-Detach is missing or
  // a link, internal storage when neither can be used
  const s1 = path.join(work, "s1");
  fs.mkdirSync(path.join(s1, "Play-Detach"), { recursive: true });
  fs.mkdirSync(path.join(s1, "Download"));
  check("startDir: the Play-Detach folder", (await load(s1, shExec).startDir()) === `${s1}/Play-Detach`);

  const s2 = path.join(work, "s2");
  fs.mkdirSync(path.join(s2, "Download"), { recursive: true });
  fs.mkdirSync(path.join(work, "elsewhere"));
  fs.symlinkSync(path.join(work, "elsewhere"), path.join(s2, "Play-Detach"));
  check("startDir: Play-Detach as a link is not used, Download is", (await load(s2, shExec).startDir()) === `${s2}/Download`);

  const s3 = path.join(work, "s3");
  fs.mkdirSync(s3);
  fs.symlinkSync(path.join(work, "elsewhere"), path.join(s3, "Download"));
  check("startDir: no usable folder, internal storage", (await load(s3, shExec).startDir()) === s3);

  const outside = async () => ({ errno: 0, stdout: "/etc\n", stderr: "" });
  check("startDir: an answer outside internal storage is not used", (await load(s1, outside).startDir()) === s1);

  // sq: any text reaches the shell as one argument, never as shell code
  const { sq } = load(s1, shExec);
  const texts = [
    ["a quote", "it's"],
    ["a command substitution", "$(touch pwned)"],
    ["backquotes", "`touch pwned`"],
    ["quotes and a backslash", "a'b'\\'c"],
    ["a newline", "line\nline"],
    ["an empty text", ""],
  ];
  for (const [label, text] of texts) {
    const r = cp.spawnSync("sh", ["-c", `printf %s ${sq(text)}`], { cwd: work, encoding: "utf8" });
    check(`sq: ${label} passed as text`, r.status === 0 && r.stdout === text);
  }
  check("sq: nothing ran from a quoted text", !fs.existsSync(path.join(work, "pwned")));

  // syncLangFromFile: the language file and the module description are
  // written only when they differ from the language on the page
  const lw = path.join(work, "lang");
  fs.mkdirSync(lw);
  const langFile = path.join(lw, "lang");
  const prop = path.join(lw, "module.prop");
  const sync = (saved, pageLang) => {
    const calls = { save: [], set: [] };
    const I18N = {
      lang: pageLang,
      hasSaved: () => saved,
      isLang: (l) => ["en", "ru", "zh"].includes(l),
      description: (l) => `Desc ${l} - text`,
      set(l) {
        calls.set.push(l);
        this.lang = l;
      },
    };
    const body = [fn("syncLangFromFile"), "return syncLangFromFile;"].join("\n");
    const f = new Function("exec", "LANG_FILE", "MODDIR", "I18N", "relabel", "saveLang", body)(
      shExec,
      langFile,
      lw,
      I18N,
      () => {},
      (l) => calls.save.push(l)
    );
    return f().then(() => calls);
  };
  const setFiles = (lang, desc) => {
    if (lang === null) fs.rmSync(langFile, { force: true });
    else fs.writeFileSync(langFile, lang);
    fs.writeFileSync(prop, `id=play-detach\ndescription=${desc}\nversion=x\n`);
  };
  setFiles("en\n", "Desc en - text");
  let c = await sync(true, "en");
  check("syncLang: file and description match, nothing written", c.save.length === 0);
  setFiles(null, "Desc en - text");
  c = await sync(true, "en");
  check("syncLang: no language file, it is written", c.save.join() === "en");
  setFiles("en\n", "Old text");
  c = await sync(true, "en");
  check("syncLang: other description, it is written", c.save.join() === "en");
  setFiles("ru\n", "Desc ru - text");
  c = await sync(false, "en");
  check("syncLang: no saved choice, the file language is used", c.set.join() === "ru" && c.save.length === 0);

  // readState: the status line decision (state and phase) from the output of
  // `play-detach status`, the number of detached apps and, only while the
  // self-check has no answer, the last module log line
  const stateBody = [constLine("FAIL_STEPS"), constLine("lines"), 'let logCache = { loaded: -1, line: "" };', "let lastStatus = null;",
    fn("readState"), "return readState;"].join("\n");
  const state = async (status, detached, logLine) => {
    const calls = [];
    const fake = async (cmd) => {
      calls.push(cmd);
      if (cmd === "CLI status") return { errno: 0, stdout: status, stderr: "" };
      if (cmd.startsWith("logcat")) {
        // the last n lines when the command ends with "| tail -n <n>"
        const tl = cmd.match(/\| tail -n (\d+)$/);
        const all = (logLine || "").split("\n");
        return { errno: 0, stdout: tl ? all.slice(-Number(tl[1])).join("\n") : logLine || "", stderr: "" };
      }
      return { errno: 1, stdout: "", stderr: "" };
    };
    const s = await new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => detached)();
    return { s, logRead: calls.some((c) => c.startsWith("logcat")) };
  };
  const now = Math.floor(Date.now() / 1000);
  const st = (kv) => Object.entries({ loaded: now - 100, list_changed: now - 200, store_changed: 0, hook: "ok", not_loaded: 0, ...kv })
    .map(([k, v]) => `${k}=${v}`).join("\n") + "\nzygisk=Zygisk Next 1.0\nActive: the Play Store uses the current list.\n";
  const is = (r, stateName, phase) => r.s.state === stateName && r.s.phase === phase;
  let r = await state(st({}), 0);
  check("readState: no detached app = idle", is(r, "idle", "none"));
  r = await state(st({}), 2);
  check("readState: hook ok, list loaded = ok", is(r, "ok", "ok") && !r.logRead && r.s.zygisk === "Zygisk Next 1.0");
  for (const step of ["field", "binder", "plt", "api", "list", "reverted"]) {
    r = await state(st({ hook: step }), 2);
    check(`readState: hook ${step} = error`, is(r, "error", "fail"));
  }
  r = await state(st({ not_loaded: 1 }), 2);
  check("readState: not loaded by Zygisk = error", is(r, "error", "notloaded"));
  r = await state(st({ store_changed: now - 50 }), 2);
  check("readState: Play Store updated after the last start = warn", is(r, "warn", "store"));
  r = await state(st({ list_changed: now - 10 }), 2);
  check("readState: list changed after the last start = pending", is(r, "warn", "pending"));
  r = await state(st({ hook: "unknown" }), 2, `${now}.1 1 1 E PlayDetach: libbinder.so is not mapped`);
  check("readState: no self-check, error in the log = error with its text", is(r, "error", "log") && r.logRead && r.s.logError === "libbinder.so is not mapped");
  r = await state(st({ hook: "unknown", loaded: 0 }), 2, `${now}.1 1 1 I PlayDetach: active in Play Store, 2 package(s) detached, API 36`);
  check("readState: never loaded, active in the log = ok", is(r, "ok", "ok"));
  // Any app can log with the PlayDetach tag: only lines of root or of the
  // Play Store's uid (store_uid) count ("<date> <time> <uid> <pid> <tid> <level> ...")
  const ul = (uid, rest) => `12-08 10:00:00.000 ${uid} 1234 1234 ${rest}`;
  r = await state(st({ hook: "unknown", loaded: 0, store_uid: 10123 }), 2,
    [ul(" root", "I PlayDetach: active in Play Store, 2 package(s) detached, API 36"), ul("10999", "E PlayDetach: PLT hook failed")].join("\n"));
  check("readState: a later error line of another app makes no false error", is(r, "ok", "ok") && r.s.logError === "");
  r = await state(st({ hook: "unknown", store_uid: 10123 }), 2,
    [ul(" root", "E PlayDetach: libbinder.so is not mapped"), ul("10999", "I PlayDetach: active in Play Store, 2 package(s) detached, API 36")].join("\n"));
  check("readState: a later active line of another app hides no error", is(r, "error", "log") && r.s.logError === "libbinder.so is not mapped");
  // play-detach status fails: an error, never a green status from an old
  // log line, and the counters of the last read stay (no reload, no lost marks)
  {
    let res = { errno: 0, stdout: st({ apps_changed: 111, history_changed: 222, autodetach: "on", detached: 2 }), stderr: "" };
    const calls = [];
    const active = `${now}.1 1 1 I PlayDetach: active in Play Store, 2 package(s) detached, API 36`;
    const fake = async (cmd) => {
      calls.push(cmd);
      if (cmd === "CLI status") return res;
      if (cmd.startsWith("logcat")) return { errno: 0, stdout: active, stderr: "" };
      return { errno: 1, stdout: "", stderr: "" };
    };
    const read = new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => 2);
    let s = await read();
    check("readState: status read = ok", s.state === "ok" && s.ok);
    res = { errno: 1, stdout: "", stderr: "Error: cannot read the status" };
    calls.length = 0;
    s = await read();
    check("readState: status fails after a good read = error with its text",
      s.state === "error" && s.phase === "log" && s.logError === "Error: cannot read the status");
    check("readState: status fails, the counters of the last read stay",
      s.appsChanged === 111 && s.historyChanged === 222 && s.autodetach === true && s.detached === -1 && s.hook === "unknown");
    check("readState: status fails, the log is not read", !calls.some((c) => c.startsWith("logcat")));
    const first = new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => 2);
    res = { errno: 127, stdout: "", stderr: "" };
    s = await first();
    check("readState: first status read fails, an old active log line = error, not ok",
      s.state === "error" && s.phase === "log" && s.logError === "play-detach status gave no result");
    s = await (new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => 0))();
    // (the WebUI opened with a broken command line: no app marked detached)
    check("readState: status fails, no detached app known = error, not idle",
      s.state === "error" && s.phase === "log" && s.logError === "play-detach status gave no result");
  }

  // Texts: Russian and Chinese have every English key, and every key the
  // pages use by name exists
  const i18nSrc = fs.readFileSync(path.join(root, "module/webroot/i18n.js"), "utf8");
  const marker = "const STR = { en, ru, zh };";
  check("i18n: string tables found", i18nSrc.includes(marker));
  const win = {};
  new Function("window", "localStorage", "navigator", "document", i18nSrc.replace(marker, `${marker} window.__STR = STR;`))(
    win, { getItem: () => null, setItem() {} }, { language: "en" }, {});
  const STR = win.__STR || { en: {}, ru: {}, zh: {} };
  const enKeys = Object.keys(STR.en);
  for (const l of ["ru", "zh"]) {
    const missing = enKeys.filter((k) => !(k in STR[l]));
    check(`i18n: ${l} has every English key${missing.length ? ` (missing ${missing.join(" ")})` : ""}`, enKeys.length > 0 && missing.length === 0);
  }
  const used = new Set();
  for (const f of ["app.js", "help.js"]) {
    for (const m of fs.readFileSync(path.join(root, "module/webroot", f), "utf8").matchAll(/\bt\(\s*"([a-z0-9_]+)"\s*[,)]/g)) used.add(m[1]);
  }
  for (const f of ["index.html", "help.html"]) {
    for (const m of fs.readFileSync(path.join(root, "module/webroot", f), "utf8").matchAll(/data-i18n(?:-ph|-aria|-html)?="([a-z0-9_]+)"/g)) used.add(m[1]);
  }
  const unknown = [...used].filter((k) => !(k in STR.en));
  check(`i18n: every key used by name exists${unknown.length ? ` (unknown ${unknown.join(" ")})` : ""}`, used.size > 0 && unknown.length === 0);

  // The installers the WebUI lists as never auto-detached are the ones the
  // command line skips (RESTORERS in module/play-detach)
  const cli = fs.readFileSync(path.join(root, "module/play-detach"), "utf8");
  const rm = cli.match(/^RESTORERS="([^"]*)"$/m);
  const builtin = new Function(`${constLine("BUILTIN_SKIP")} return BUILTIN_SKIP;`)();
  const restorers = rm ? rm[1].trim().split(/\s+/) : [];
  check("BUILTIN_SKIP matches RESTORERS of the command line",
    restorers.length > 0 && restorers.length === builtin.size && restorers.every((x) => builtin.has(x)));

  // App menu: the installed version, from the root manager's package info
  // (read with the labels when the list loads, and for apps pm finds later),
  // shown for installed apps only
  const elems = {};
  const el$ = (id) => (elems[id] = elems[id] || { id, hidden: true, textContent: "", replaceChildren() {} });
  const infos = {
    "com.example.a": { packageName: "com.example.a", appLabel: "App A", versionName: "4.2.1", isSystem: false },
    "com.example.b": { packageName: "com.example.b", appLabel: "App B", versionName: "", isSystem: false },
    "com.example.n": { packageName: "com.example.n", appLabel: "App N", versionName: "7.0", isSystem: false },
  };
  const appsMap = new Map();
  const menuBody = [
    constLine("PKG_RE"),
    fn("addApp"),
    fn("loadPackages"),
    fn("loadInstallers"),
    "let sheetApp = null;",
    fn("openAppSheet"),
    "return { loadPackages, loadInstallers, openAppSheet };",
  ].join("\n");
  const menu = new Function(
    "apps", "hasPkgApi", "listPackages", "getPackagesInfo", "nextFrame", "exec", "lines", "selected",
    "$", "t", "installerName", "lastChange", "when", "srcText", "makeIcon", menuBody
  )(
    appsMap, true,
    (type) => (type === "user" ? ["com.example.a", "com.example.b"] : []),
    (pkgs) => pkgs.map((p) => infos[p]).filter(Boolean),
    async () => {}, async () => ({ errno: 1, stdout: "", stderr: "" }),
    (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), new Set(),
    el$, (k, ...a) => `${k}:${a.join(",")}`, (i) => i, () => null, (x) => x, (x) => x, () => ({})
  );
  await menu.loadPackages();
  await menu.loadInstallers(Promise.resolve({
    errno: 0, stderr: "",
    stdout: "package:com.example.a  installer=com.android.vending\npackage:com.example.b  installer=null\npackage:com.example.n  installer=null\n",
  }));
  appsMap.set("com.example.gone", { pkg: "com.example.gone", label: "com.example.gone", system: false, installed: false, detached: true, version: "1.0" });
  const shown = (pkg) => {
    menu.openAppSheet(appsMap.get(pkg));
    return el$("app-ver").hidden ? null : el$("app-ver").textContent;
  };
  check("app menu: the installed version is shown", shown("com.example.a") === "app_version:4.2.1");
  check("app menu: an app installed after the list loaded shows its version", shown("com.example.n") === "app_version:7.0");
  check("app menu: no version known, no version line", shown("com.example.b") === null);
  check("app menu: an app that is not installed shows no version", shown("com.example.gone") === null);
  infos["com.example.a"] = { ...infos["com.example.a"], versionName: "4.3.0" };
  check("app menu: an app updated after the list loaded shows its new version", shown("com.example.a") === "app_version:4.3.0");
  delete infos["com.example.a"];
  check("app menu: no package info now, the known version stays", shown("com.example.a") === "app_version:4.3.0");

  // reloadList: the detached marks change only when the list could be read
  const listApps = new Map();
  let listRes = { errno: 0, stdout: "com.example.a\ncom.example.gone\n", stderr: "" };
  const reload = new Function(
    "apps", "exec", "CLI", "lines", "render", "loadAutoLog", "showAutoNote",
    [constLine("PKG_RE"), fn("loadDetached"), fn("reloadList"), "return reloadList;"].join("\n")
  )(
    listApps, async () => listRes, "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean),
    () => {}, async () => {}, () => {}
  );
  listApps.set("com.example.a", { pkg: "com.example.a", installed: true, detached: false });
  listApps.set("com.example.b", { pkg: "com.example.b", installed: true, detached: true });
  await reload();
  check("reloadList: the list read marks the detached apps",
    listApps.get("com.example.a").detached && !listApps.get("com.example.b").detached && listApps.get("com.example.gone").detached);
  listRes = { errno: 1, stdout: "", stderr: "Error: cannot read the list" };
  await reload();
  check("reloadList: the list cannot be read, the shown marks stay",
    listApps.get("com.example.a").detached && listApps.has("com.example.gone"));

  // restore: "Restored N" only when the restored list could be read
  const toasts = [];
  const restoreFn = new Function(
    "$", "change", "exec", "CLI", "sq", "toast", "STORAGE", "t", "apps", "lines", "render", "refreshStatus", "updateCounts",
    [constLine("PKG_RE"), fn("loadDetached"), fn("restore"), "return restore;"].join("\n")
  )(
    el$, async () => ({ errno: 0, stdout: "", stderr: "" }), async () => listRes, "CLI", (x) => `'${x}'`,
    (msg, bad) => toasts.push(`${bad ? "error" : "info"}:${msg}`), "/sdcard", (k, ...a) => `${k}:${a.join(",")}`,
    listApps, (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), () => {}, () => {}, () => 0
  );
  listRes = { errno: 0, stdout: "com.example.a\n", stderr: "" };
  await restoreFn("/sdcard/Play-Detach/b.txt");
  check("restore: the list read, Restored is shown", toasts.pop() === "info:t_restored:0");
  listRes = { errno: 1, stdout: "", stderr: "Error: cannot read the list" };
  toasts.length = 0;
  await restoreFn("/sdcard/Play-Detach/b.txt");
  check("restore: the list cannot be read, only the error is shown",
    toasts.length === 1 && toasts[0] === "error:Error: cannot read the list");

  // loadHistory: a failed read keeps the shown history
  let histRes = { errno: 0, stdout: "1700000000 detach user com.example.a\n", stderr: "" };
  const hist = new Function(
    "exec", "CLI", "lines",
    [constLine("PKG_RE"), "let changes = [];", fn("loadHistory"), "return { loadHistory, get: () => changes };"].join("\n")
  )(async () => histRes, "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean));
  await hist.loadHistory();
  check("loadHistory: the history is read", hist.get().length === 1 && hist.get()[0].pkg === "com.example.a");
  histRes = { errno: 1, stdout: "", stderr: "Error: cannot read the history" };
  await hist.loadHistory();
  check("loadHistory: the history cannot be read, the shown history stays", hist.get().length === 1);

  // renderSettings: the lines of the self-check in Status and settings
  const sheetLines = (stv) => {
    const doc = { createElement: () => ({ append() {} }) };
    new Function(
      "st", "$", "t", "when", "document", "renderSkip", "renderHistory", "autoApps", "autoLog", "labelOf",
      [constLine("FAIL_STEPS"), fn("renderSettings"), "renderSettings();"].join("\n")
    )(stv, el$, (k, ...a) => `${k}:${a.join(",")}`, (x) => x, doc, () => {}, () => {}, () => [], [], (x) => x);
    return el$("check-lines").items.map((li) => li.textContent);
  };
  el$("check-lines").replaceChildren = function (...items) { this.items = items; };
  el$("recent-list").replaceChildren = () => {};
  el$("check").dataset = {};
  const base = { state: "error", phase: "log", loaded: 0, hook: "unknown", storeChanged: 0, storeVersion: "", zygisk: "", autodetach: false };
  let lns = sheetLines({ ...base, ok: true, logError: "libbinder.so is not mapped" });
  check("settings: status read, never started = the never-started line", lns.includes("chk_never:"));
  lns = sheetLines({ ...base, ok: false, logError: "Error: root is required" });
  check("settings: status not read = no never-started line, the error is shown",
    !lns.includes("chk_never:") && lns.includes("Error: root is required"));
}

main().then(
  () => process.exit(fails ? 1 : 0),
  (e) => {
    console.log(`FAIL webui test: ${e.message}`);
    process.exit(1);
  }
);
