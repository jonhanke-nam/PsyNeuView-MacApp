// PsyNeuView's own export helper, built from frontend/src/utils/exportFile.ts so the
// tests use the code the page ships (#135). After changing it there, in frontend/:
//   npx esbuild src/utils/exportFile.ts --bundle --format=iife --global-name=PnvExport --charset=utf8
"use strict";
var PnvExport = (() => {
  var __defProp = Object.defineProperty;
  var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
  var __getOwnPropNames = Object.getOwnPropertyNames;
  var __hasOwnProp = Object.prototype.hasOwnProperty;
  var __export = (target, all) => {
    for (var name in all)
      __defProp(target, name, { get: all[name], enumerable: true });
  };
  var __copyProps = (to, from, except, desc) => {
    if (from && typeof from === "object" || typeof from === "function") {
      for (let key of __getOwnPropNames(from))
        if (!__hasOwnProp.call(to, key) && key !== except)
          __defProp(to, key, { get: () => from[key], enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable });
    }
    return to;
  };
  var __toCommonJS = (mod) => __copyProps(__defProp({}, "__esModule", { value: true }), mod);

  // src/utils/exportFile.ts
  var exportFile_exports = {};
  __export(exportFile_exports, {
    ExportUnsupported: () => ExportUnsupported,
    cleanFileName: () => cleanFileName,
    exportFile: () => exportFile
  });
  var ExportUnsupported = class extends Error {
    constructor() {
      super("This version of the Mac app can't save exported files. Update the PsyNeuView app to export.");
      this.name = "ExportUnsupported";
    }
  };
  function cleanFileName(raw) {
    const name = (raw.split(/[\\/]/).filter(Boolean).pop() ?? "").replace(/[\p{C}\p{Zl}\p{Zp}]/gu, "").replace(/:/g, "-").replace(/^[.\s]+/, "").trim();
    return name || "export";
  }
  var bridge = () => window.webkit?.messageHandlers?.pnvFile;
  var exports = 0;
  var KEEP_MS = 6e4;
  function clickLink(file, name) {
    const url = URL.createObjectURL(file);
    const a = document.createElement("a");
    a.href = url;
    a.download = name;
    document.body.appendChild(a);
    a.click();
    a.remove();
    return () => URL.revokeObjectURL(url);
  }
  async function exportFile(name, contents, mime = "text/plain") {
    const file = typeof contents === "string" ? new Blob([contents], { type: mime }) : contents;
    const clean = cleanFileName(name);
    const app = bridge();
    if (!app) {
      const release2 = clickLink(file, clean);
      setTimeout(release2, KEEP_MS);
      return { status: "downloaded", name: clean };
    }
    const id = `${Date.now()}-${++exports}`;
    let ready;
    try {
      ready = await app.postMessage({ op: "export", id });
    } catch (e) {
      if (/unknown op/i.test(String(e?.message ?? e))) throw new ExportUnsupported();
      throw e;
    }
    if (ready?.busy === true) return { status: "canceled" };
    if (ready?.ready !== true) throw new ExportUnsupported();
    const release = clickLink(file, clean);
    try {
      const reply = await app.postMessage({ op: "exportResult", id });
      if (reply?.saved === true) {
        return { status: "saved", name: String(reply.name), folder: String(reply.folder), path: String(reply.path) };
      }
      return { status: "canceled" };
    } finally {
      release();
    }
  }
  return __toCommonJS(exportFile_exports);
})();
