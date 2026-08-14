import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";
import { brokerUrl, deploymentFromEnv, loadCompany, loadDeployment, normalizePhoto, parseArgs, root, sha256File, writeText } from "./lib.mjs";
import { inspectBrokerFolder } from "./inspect-broker-folder.mjs";
import { analyzePhotoCrop } from "./photo-crop.mjs";
import { validateBroker } from "./validate-data.mjs";

const args = parseArgs(process.argv.slice(2));
const command = args._ || process.argv[2];
const isMain = process.argv[1] ? import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href : false;

if (isMain) {
  try {
    if (command === "scan") {
      const folder = args.folder || process.argv[3];
      if (!folder) throw new Error("Použitie: node scripts/batch-brokers.mjs scan --folder <Makléri>");
      console.log(JSON.stringify(await scanBatch(folder), null, 2));
    } else if (command === "import") {
      const folder = args.folder || process.argv[3];
      const slugs = String(args.slugs || "").split(",").map((value) => value.trim()).filter(Boolean);
      if (!folder || slugs.length === 0) throw new Error("Použitie: node scripts/batch-brokers.mjs import --folder <Makléri> --slugs slug-a,slug-b");
      console.log(JSON.stringify(await importBatch(folder, slugs), null, 2));
    } else {
      throw new Error("Použite príkaz scan alebo import.");
    }
  } catch (error) {
    console.error(`FAIL ${error.message}`);
    process.exit(1);
  }
}

export async function scanBatch(parentFolder) {
  await fetchOriginMain();
  const baseSha = currentOriginMainSha();
  const parent = path.resolve(parentFolder);
  const stat = await fs.stat(parent).catch(() => null);
  if (!stat?.isDirectory()) throw new Error(`Nadradený priečinok neexistuje: ${parent}`);

  const entries = (await fs.readdir(parent, { withFileTypes: true }))
    .filter((entry) => entry.isDirectory())
    .sort((a, b) => a.name.localeCompare(b.name, "sk"));
  const brokers = [];
  const slugMap = new Map();
  const emailMap = new Map();
  const phoneMap = new Map();

  for (const entry of entries) {
    const folder = path.join(parent, entry.name);
    try {
      const prepared = await preparedBroker(folder);
      const brokerErrors = [];
      validateBroker({ ...prepared.broker, sourceFile: folder }, brokerErrors);
      if (brokerErrors.length) throw new Error(brokerErrors.join("; "));
      const origin = await originFingerprint(prepared.broker.slug);
      const publicState = await publicAssetState(prepared.broker.slug);
      let classification = "NOT_PUBLISHED";
      let action = "PUBLISH";
      let detail = "READY - nový maklér";
      if (origin.exists) {
        if (!publicState.ok) {
          classification = "PUBLISHED_BROKEN";
          action = "DIAGNOSE";
          detail = `Publikovaný v Gite, ale verejné súbory nie sú dostupné: ${publicState.detail}`;
      } else if (fingerprintsMatch(prepared, origin)) {
          classification = "PUBLISHED_UP_TO_DATE";
          action = "SKIP";
          detail = "SKIP - už publikovaný a aktuálny";
        } else {
          classification = "PUBLISHED_OUTDATED";
          action = "UPDATE";
          detail = "READY - existujúci maklér má zmeny";
        }
      }
      const item = {
        folder,
        displayName: prepared.broker.displayName,
        slug: prepared.broker.slug,
        email: prepared.broker.email,
        phoneE164: prepared.broker.phoneE164,
        classification,
        action,
        detail,
        fingerprint: prepared.fingerprint,
        photoCrop: await cropSummary(prepared),
        publicUrl: publicUrl(prepared.broker.slug)
      };
      brokers.push(item);
      addSeen(slugMap, item.slug, item);
      addSeen(emailMap, item.email, item);
      addSeen(phoneMap, item.phoneE164, item);
    } catch (error) {
      brokers.push({
        folder,
        displayName: entry.name,
        slug: "",
        classification: "INVALID",
        action: "ERROR",
        detail: error.message,
        publicUrl: ""
      });
    }
  }

  markDuplicates(brokers, slugMap, "slug");
  markDuplicates(brokers, emailMap, "e-mail");
  markDuplicates(brokers, phoneMap, "telefón");
  return summarize(parent, brokers, baseSha);
}

export async function importBatch(parentFolder, slugs) {
  const scan = await scanBatch(parentFolder);
  const wanted = new Set(slugs);
  const selected = scan.brokers.filter((item) => wanted.has(item.slug));
  if (selected.length !== slugs.length) throw new Error("Niektorý požadovaný slug sa v batch scan nenašiel.");
  for (const item of selected) {
    if (!["NOT_PUBLISHED", "PUBLISHED_OUTDATED", "PUBLISHED_BROKEN"].includes(item.classification)) {
      throw new Error(`Slug nie je pripravený na publikovanie: ${item.slug} (${item.classification})`);
    }
    const prepared = await preparedBroker(item.folder);
    await writeCanonicalBroker(prepared.broker, item.folder);
  }
  return { status: "PASS", imported: selected.map((item) => ({ slug: item.slug, displayName: item.displayName, classification: item.classification })) };
}

async function preparedBroker(folder) {
  const info = await inspectBrokerFolder(folder);
  const fingerprint = await createBrokerFingerprint(info.broker, { file: info.photo });
  const broker = await canonicalBroker(info.broker);
  return { folder: info.folder, sourcePhoto: info.photo, broker, brokerHash: fingerprint.brokerHash, photoHash: fingerprint.photoHash, fingerprint: fingerprint.fingerprint };
}

async function canonicalBroker(input, options = {}) {
  const company = await loadCompanySafe();
  const phoneE164 = trim(input.phoneE164 || "");
  const social = input.social || {};
  const forFingerprint = options.forFingerprint === true;
  return {
    active: input.active ?? true,
    slug: trim(input.slug),
    firstName: trim(input.firstName),
    lastName: trim(input.lastName),
    displayName: trim(input.displayName),
    title: trim(input.title || "Realitný maklér"),
    company: trim(input.company || company.name),
    phoneDisplay: forFingerprint ? phoneE164 : trim(input.phoneDisplay || phoneE164),
    phoneE164,
    email: trim(input.email),
    website: normalizeUrl(input.website || company.website),
    whatsapp: normalizeUrl(phoneE164 ? `https://wa.me/${phoneE164.replace("+", "")}` : input.whatsapp),
    photo: `assets/brokers/${trim(input.slug)}/photo.jpg`,
    photoPosition: trim(input.photoPosition || "50% 50%"),
    photoPositionMode: normalizePhotoPositionMode(input.photoPositionMode, input.photoPosition),
    social: {
      facebook: normalizeUrl(social.facebook || company.facebook || null),
      instagram: normalizeUrl(social.instagram || company.instagram || null)
    }
  };
}

async function cropSummary(prepared) {
  const current = prepared.broker.photoPosition || "50% 50%";
  const mode = normalizePhotoPositionMode(prepared.broker.photoPositionMode, prepared.broker.photoPosition);
  if (mode === "manual") {
    return { status: "MANUAL", currentPosition: current, suggestedPosition: current, confidence: null, recommendation: "MANUAL_KEEP" };
  }
  const analysis = await analyzePhotoCrop(prepared.sourcePhoto, { fallback: current });
  return {
    status: analysis.status,
    currentPosition: current,
    suggestedPosition: analysis.photoPosition,
    confidence: analysis.confidence,
    recommendation: analysis.status === "AUTO" && analysis.photoPosition !== current ? "AUTO_CHANGE" : analysis.status === "AUTO" ? "KEEP" : "NEEDS_REVIEW"
  };
}

async function originFingerprint(slug) {
  const brokerRaw = gitShow(`origin/main:data/brokers/${slug}.json`);
  const photoRaw = gitShowBuffer(`origin/main:assets/brokers/${slug}/photo.jpg`);
  if (!brokerRaw || !photoRaw) return { exists: false, fingerprint: "" };
  const fingerprint = await createBrokerFingerprint(JSON.parse(brokerRaw), { buffer: photoRaw, slug });
  const rawPhotoHash = sha256(photoRaw);
  const photoHashCandidates = Array.from(new Set([rawPhotoHash, fingerprint.photoHash]));
  const fingerprintCandidates = photoHashCandidates.map((photoHash) => sha256(`${fingerprint.brokerHash}:${photoHash}`));
  return {
    exists: true,
    fingerprint: fingerprint.fingerprint,
    brokerHash: fingerprint.brokerHash,
    photoHash: fingerprint.photoHash,
    photoHashCandidates,
    fingerprintCandidates,
    broker: fingerprint.broker
  };
}

async function writeCanonicalBroker(broker, sourceFolder) {
  const info = await inspectBrokerFolder(sourceFolder);
  const canonical = await canonicalBroker(broker);
  const brokerFile = path.join(root, "data", "brokers", `${canonical.slug}.json`);
  const photoFile = path.join(root, "assets", "brokers", canonical.slug, "photo.jpg");
  const statusFile = path.join(root, "data", "status", `${canonical.slug}.json`);
  await normalizePhoto(info.photo, photoFile);
  await writeText(brokerFile, `${JSON.stringify(canonical, null, 2)}\n`);
  const deployment = deploymentFromEnv("github-pages", await loadDeployment("github-pages"));
  const status = {
    slug: canonical.slug,
    displayName: canonical.displayName,
    sourceFolder: path.basename(sourceFolder),
    sourcePhotoHash: await sha256File(info.photo),
    generatedPhotoHash: await sha256File(photoFile),
    publicUrl: brokerUrl(deployment, canonical),
    status: "PASS",
    version: 1,
    lastGeneratedAt: new Date().toISOString(),
    lastCommit: currentCommit()
  };
  await writeText(statusFile, `${JSON.stringify(status, null, 2)}\n`);
}

export async function createBrokerFingerprint(inputBroker, photoInput) {
  const broker = await canonicalBroker(inputBroker, { forFingerprint: true });
  const photoHash = await normalizedPhotoHash(photoInput, broker.slug);
  const brokerHash = sha256(stableJson(broker));
  return {
    broker,
    brokerHash,
    photoHash,
    fingerprint: sha256(`${brokerHash}:${photoHash}`)
  };
}

function fingerprintsMatch(prepared, origin) {
  if (!origin.exists || prepared.brokerHash !== origin.brokerHash) return false;
  if (origin.photoHashCandidates?.includes(prepared.photoHash)) return true;
  return origin.fingerprintCandidates?.includes(prepared.fingerprint) || origin.fingerprint === prepared.fingerprint;
}

async function normalizedPhotoHash(photoInput, slug = "broker") {
  const tempDir = path.join(root, "work", "batch-fingerprints");
  await fs.mkdir(tempDir, { recursive: true });
  const safeSlug = String(slug || "broker").replace(/[^a-zA-Z0-9-]/g, "-") || "broker";
  const sourceFile = path.join(tempDir, `${safeSlug}-${process.pid}-${Date.now()}-source.jpg`);
  const normalizedFile = path.join(tempDir, `${safeSlug}-${process.pid}-${Date.now()}-normalized.jpg`);
  try {
    if (photoInput?.buffer) {
      await fs.writeFile(sourceFile, photoInput.buffer);
      await normalizePhoto(sourceFile, normalizedFile);
    } else if (photoInput?.file) {
      await normalizePhoto(photoInput.file, normalizedFile);
    } else {
      throw new Error("Fingerprint fotografie nemá vstupný súbor ani buffer.");
    }
    return await sha256File(normalizedFile);
  } finally {
    await fs.rm(sourceFile, { force: true }).catch(() => {});
    await fs.rm(normalizedFile, { force: true }).catch(() => {});
  }
}

async function publicAssetState(slug) {
  if (process.env.WFM_BATCH_SKIP_HTTP === "1") return { ok: true, detail: "HTTP kontrola preskočená testom" };
  const urls = [publicUrl(slug), `${publicUrl(slug)}photo.jpg`, `${publicUrl(slug)}${slug}.vcf`, `${publicUrl(slug)}qr.png`];
  try {
    for (const url of urls) {
      const response = await fetch(url, { method: "HEAD", signal: AbortSignal.timeout(8000) });
      if (!response.ok) return { ok: false, detail: `${url} HTTP ${response.status}` };
    }
    return { ok: true, detail: "HTTP 200" };
  } catch (error) {
    return { ok: false, detail: error.message };
  }
}

function summarize(parent, brokers, baseSha = "") {
  const total = brokers.length;
  const skipped = brokers.filter((item) => item.classification === "PUBLISHED_UP_TO_DATE").length;
  const nextNew = brokers.filter((item) => item.classification === "NOT_PUBLISHED").length;
  const updated = brokers.filter((item) => item.classification === "PUBLISHED_OUTDATED").length;
  const broken = brokers.filter((item) => item.classification === "PUBLISHED_BROKEN").length;
  const invalid = brokers.filter((item) => item.classification === "INVALID").length;
  const publishableItems = brokers.filter((item) => ["NOT_PUBLISHED", "PUBLISHED_OUTDATED", "PUBLISHED_BROKEN"].includes(item.classification));
  return {
    status: "PASS",
    folder: parent,
    baseSha,
    total,
    upToDate: skipped,
    new: nextNew,
    updated,
    broken,
    invalid,
    publishable: nextNew + updated + broken,
    publishableSlugs: publishableItems.map((item) => item.slug).sort((a, b) => a.localeCompare(b)),
    planHash: createBatchPlanHash(publishableItems),
    brokers
  };
}

export function createBatchPlanHash(items) {
  const plan = Array.from(items || [])
    .map((item) => ({
      slug: String(item.slug || ""),
      classification: String(item.classification || ""),
      action: String(item.action || ""),
      fingerprint: String(item.fingerprint || "")
    }))
    .sort((a, b) => a.slug.localeCompare(b.slug));
  return sha256(stableJson(plan));
}

function addSeen(map, key, item) {
  if (!key) return;
  if (!map.has(key)) map.set(key, []);
  map.get(key).push(item);
}

function markDuplicates(brokers, map, label) {
  for (const [key, items] of map.entries()) {
    if (items.length < 2) continue;
    for (const item of items) {
      item.classification = "INVALID";
      item.action = "ERROR";
      item.detail = `Duplicitný ${label}: ${key}`;
    }
  }
}

function gitShow(spec) {
  try {
    return execFileSync("git", ["show", spec], { cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
  } catch {
    return "";
  }
}

function fetchOriginMain() {
  try {
    execFileSync("git", ["fetch", "origin", "main"], { cwd: root, stdio: ["ignore", "pipe", "pipe"] });
  } catch (error) {
    const detail = error.stderr ? String(error.stderr).trim() : error.message;
    throw new Error(`Nepodarilo sa aktualizovať origin/main.${detail ? ` ${detail}` : ""}`);
  }
}

function currentOriginMainSha() {
  try {
    return execFileSync("git", ["rev-parse", "origin/main"], { cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
  } catch (error) {
    const detail = error.stderr ? String(error.stderr).trim() : error.message;
    throw new Error(`Nepodarilo sa zistiť origin/main SHA.${detail ? ` ${detail}` : ""}`);
  }
}

function gitShowBuffer(spec) {
  try {
    return execFileSync("git", ["show", spec], { cwd: root, encoding: "buffer", stdio: ["ignore", "pipe", "ignore"] });
  } catch {
    return null;
  }
}

function currentCommit() {
  try {
    return execFileSync("git", ["rev-parse", "--short", "HEAD"], { cwd: root, encoding: "utf8" }).trim();
  } catch {
    return "";
  }
}

function normalizePhotoPositionMode(value, photoPosition) {
  const mode = String(value || "").trim().toLowerCase();
  if (["manual", "auto", "needs_review"].includes(mode)) return mode;
  return photoPosition ? "manual" : "auto";
}

function publicUrl(slug) {
  return `https://kvraniak29-blip.github.io/wfm-digital-cards/${slug}/`;
}

function stableJson(value) {
  return JSON.stringify(sortObject(value));
}

function sortObject(value) {
  if (Array.isArray(value)) return value.map(sortObject);
  if (!value || typeof value !== "object") return value;
  return Object.fromEntries(Object.keys(value).sort().map((key) => [key, sortObject(value[key])]));
}

function sha256(value) {
  return crypto.createHash("sha256").update(value).digest("hex");
}

async function loadCompanySafe() {
  return await loadCompany();
}

function trim(value) {
  return value === null || value === undefined ? "" : String(value).trim();
}

function normalizeUrl(value) {
  const text = trim(value);
  if (!text) return null;
  try {
    const url = new URL(text);
    url.protocol = url.protocol.toLowerCase();
    url.hostname = url.hostname.toLowerCase();
    if (url.pathname === "" && !url.search && !url.hash) url.pathname = "/";
    return url.toString();
  } catch {
    return text;
  }
}
