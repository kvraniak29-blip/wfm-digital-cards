import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs/promises";
import { connect, createServer } from "node:net";
import path from "node:path";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import sharp from "sharp";
import jsQR from "jsqr";
import { PNG } from "pngjs";
import { loadBrokers, loadCompany, readJson, root, slugify } from "../scripts/lib.mjs";
import { validateAll, validateBranding, validatePhotos } from "../scripts/validate-data.mjs";
import { parseVCard } from "../scripts/vcard-parser.mjs";
import { createBatchPlanHash, createBrokerFingerprint } from "../scripts/batch-brokers.mjs";
import { analyzePhotoCrop, calculateFaceObjectPosition, calibrateBrokerPhotos } from "../scripts/photo-crop.mjs";
import { approveBroker, assertFreshReview, canFinalizeReview, createApprovedCalibration, createInitialReviewState, loadReviewState, sanitizeReviewState, saveReviewState, setDecision, setManualPosition } from "../scripts/photo-review-server.mjs";

const results = [];
const realKristianSlug = "kristian-vraniak";
const testSlug = "wfm-test-broker";
const photoCropTestSlug = "wfm-test-photo-crop";
const testDisplayName = "WFM Test Broker";
const workRoot = path.join(root, "work", "tests");
const protectedBefore = await captureProtectedBrokerFiles();

await cleanupTestBroker(testSlug);
await cleanupTestBroker(photoCropTestSlug);

await test("validácia JSON, company.json a branding", async () => {
  const company = await loadCompany();
  const brokers = await loadBrokers();
  assert.equal(validateAll(company, brokers, { requirePhotos: false }).length, 0);
  assert.deepEqual(await validateBranding(company), []);
});

await test("Windows PowerShell generátor je uložený ako UTF-8 BOM", async () => {
  const ps1 = await fs.readFile(path.join(root, "tools", "WFM-Card-Generator.ps1"));
  assert.equal(ps1[0], 0xef);
  assert.equal(ps1[1], 0xbb);
  assert.equal(ps1[2], 0xbf);
  const text = ps1.toString("utf8");
  assert.ok(!text.includes("ArgumentList.Add"));
  assert.ok(!text.includes("Invoke-Expression"));
  assert.ok(!text.includes("BackgroundWorker"));
  assert.ok(!text.includes("add_DoWork"));
  assert.ok(!text.includes("add_RunWorkerCompleted"));
  assert.ok(!text.includes(".DoWork +="));
  assert.ok(!text.includes(".RunWorkerCompleted +="));
  assert.ok(text.includes("System.Diagnostics.Process"));
  assert.ok(text.includes("System.Windows.Forms.Timer"));
  assert.ok(text.includes("ResultFile"));
  assert.ok(text.includes("core.quotepath=false"));
  assert.ok(text.includes("GuiPhotoPositionSelfTest"));
  assert.ok(text.includes("Paint-CircularPhotoPreview"));
  assert.ok(text.includes("Invoke-IsolatedPublish"));
  assert.ok(text.includes("Invoke-IsolatedPublishCore"));
  assert.ok(text.includes("Invoke-IsolatedBatchPublish"));
  assert.ok(text.includes("PublishPlanSelfTest"));
  assert.ok(text.includes("PublishWorktreeIsolationSelfTest"));
  assert.ok(text.includes("BatchDiscoverySelfTest"));
  assert.ok(text.includes("BatchAllowlistSelfTest"));
  assert.ok(text.includes("BatchResultFileSelfTest"));
  assert.ok(text.includes("BatchEmptyCollectionSelfTest"));
  assert.ok(text.includes("PhotoCropSelfTest"));
  assert.ok(text.includes("GuiAutoFaceCropSelfTest"));
  assert.ok(text.includes("Automaticky vycentrovať tvár"));
  assert.ok(text.includes("Skontrolovať zarovnanie fotografií"));
  assert.ok(text.includes("Vybrať priečinok s maklérmi"));
  assert.ok(text.includes("Skontrolovať všetkých"));
  assert.ok(text.includes("Vygenerovať a publikovať všetkých pripravených"));
  assert.ok(text.includes("PUBLISHED_OUTDATED"));
  assert.ok(text.includes("NOT_PUBLISHED"));
  assert.ok(text.includes("PUBLISHED_BROKEN"));
  assert.ok(!text.includes("Publikovanie je povolené iba na vetve main"));
});

await test("Windows PowerShell validácia nevracia null pri nulovom počte chýb", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-ValidationSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell načítanie priečinka dokončí validáciu aj fotografiu", async () => {
  if (process.platform !== "win32") return;
  const folder = await makeFixtureFolder("Windows Load", "jpg", {
    firstName: "Kristián",
    lastName: "Vraniak",
    displayName: "Kristián Vraniak",
    phoneE164: "+421948104075",
    email: "kristian.vraniak@wfmreality.sk",
    whatsapp: "https://wa.me/421948104075",
    slug: "kristian-vraniak",
    photoPosition: "50% 42%",
    social: {
      facebook: "https://www.facebook.com/WFMReality/",
      instagram: "https://www.instagram.com/wfmreality.sk/"
    }
  });
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    folder,
    "-BrokerLoadSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell GUI self-test načíta fotografiu a aktivuje lokálne generovanie", async () => {
  if (process.platform !== "win32") return;
  const folder = await makeFixtureFolder("Windows GUI Load", "jpg", {
    firstName: "Kristián",
    lastName: "Vraniak",
    displayName: "Kristián Vraniak",
    phoneE164: "+421948104075",
    email: "kristian.vraniak@wfmreality.sk",
    whatsapp: "https://wa.me/421948104075",
    slug: realKristianSlug,
    photoPosition: "50% 42%",
    social: {
      facebook: "https://www.facebook.com/WFMReality/",
      instagram: "https://www.instagram.com/wfmreality.sk/"
    }
  });
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-STA",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    folder,
    "-GuiLoadSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell GUI self-test klikne lokálne generovanie a skončí PASS", async () => {
  if (process.platform !== "win32") return;
  await cleanupTestBroker(testSlug);
  const folder = await makeFixtureFolder("Windows GUI Generate", "jpg", testBrokerOverrides());
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-STA",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    folder,
    "-GuiGenerateSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell GUI self-test uloží photoPosition a reload ho zachová", async () => {
  if (process.platform !== "win32") return;
  await cleanupTestBroker(photoCropTestSlug);
  const folder = await makeFixtureFolder("Windows Photo Position", "jpg", {
    ...testBrokerOverrides({ slug: photoCropTestSlug, displayName: "WFM Test Photo Crop" }),
    photoPosition: "50% 50%"
  });
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-STA",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    folder,
    "-GuiPhotoPositionSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  const sourceBroker = JSON.parse(await fs.readFile(path.join(folder, "broker.json"), "utf8"));
  assert.equal(sourceBroker.photoPosition, "50% 38%");
  const broker = JSON.parse(await fs.readFile(path.join(root, "data", "brokers", `${photoCropTestSlug}.json`), "utf8"));
  assert.equal(broker.photoPosition, "50% 38%");
  const html = await fs.readFile(path.join(root, "dist", photoCropTestSlug, "index.html"), "utf8");
  assert.ok(html.includes("object-position: 50% 38%;"));
  assert.ok(html.includes("class=\"photo\""));
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell auto face crop self-test nastaví auto alebo review režim", async () => {
  if (process.platform !== "win32") return;
  const folder = await makeFixtureFolder("Windows Auto Face Crop", "jpg", {
    ...testBrokerOverrides({ slug: "wfm-test-auto-face", displayName: "WFM Test Auto Face" })
  });
  await fs.copyFile(await makeSyntheticFacePhoto("ps-gui-auto", { width: 420, height: 320, cx: 105, cy: 140 }), path.join(folder, "fotografia.jpg"));
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-STA",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    folder,
    "-GuiAutoFaceCropSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell child proces vytvorí ResultFile PASS a výstupy", async () => {
  if (process.platform !== "win32") return;
  await cleanupTestBroker(testSlug);
  const folder = await makeFixtureFolder("Windows Child Process", "jpg", testBrokerOverrides());
  const overrideFile = path.join(workRoot, `override-${Date.now()}.json`);
  const resultFile = path.join(workRoot, `result-pass-${Date.now()}.json`);
  await fs.writeFile(overrideFile, `${JSON.stringify(testBrokerOverrides(), null, 2)}\n`, "utf8");
  const child = spawnSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    folder,
    "-OverrideFile",
    overrideFile,
    "-ResultFile",
    resultFile,
    "-Generate",
    "-Silent",
    "-SkipImportTests"
  ], { cwd: root, encoding: "utf8" });
  assert.equal(child.status, 0, child.stderr || child.stdout);
  const result = JSON.parse(await fs.readFile(resultFile, "utf8"));
  assert.equal(result.status, "PASS");
  assert.equal(result.slug, testSlug);
  assert.equal(result.published, false);
  for (const key of ["detail", "phase", "publicUrl", "publishBranch", "prNumber", "prUrl", "headSha", "mergeSha", "workflowRunUrl", "logFile"]) {
    assert.ok(Object.hasOwn(result, key), `ResultFile PASS neobsahuje ${key}`);
  }
  for (const file of [
    `dist/${testSlug}/index.html`,
    `dist/${testSlug}/${testSlug}.vcf`,
    `dist/${testSlug}/photo.jpg`,
    `dist/${testSlug}/qr.png`
  ]) {
    await fs.access(path.join(root, file));
  }
  await assertLatestGeneratorLogClean();
});

await test("Windows PowerShell child proces vytvorí ResultFile FAIL pri neplatnom vstupe", async () => {
  if (process.platform !== "win32") return;
  const resultFile = path.join(workRoot, `result-fail-${Date.now()}.json`);
  const missingFolder = path.join(workRoot, `missing-${Date.now()}`);
  const child = spawnSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BrokerFolder",
    missingFolder,
    "-ResultFile",
    resultFile,
    "-Generate",
    "-Silent",
    "-SkipImportTests"
  ], { cwd: root, encoding: "utf8" });
  assert.equal(child.status, 1);
  const result = JSON.parse(await fs.readFile(resultFile, "utf8"));
  assert.equal(result.status, "FAIL");
  assert.match(result.message, /Priečinok makléra neexistuje/);
  assert.match(result.detail, /Priečinok makléra neexistuje/);
  assert.ok(result.logFile.endsWith(".log"));
  for (const key of ["phase", "publicUrl", "publishBranch", "prNumber", "prUrl", "headSha", "mergeSha", "workflowRunUrl"]) {
    assert.ok(Object.hasOwn(result, key), `ResultFile FAIL neobsahuje ${key}`);
  }
  assert.notEqual(result.message, "PASS");
  await assertLatestGeneratorLogClean();
});

await test("lokálny priečinok Makléri je ignorovaný Gitom", async () => {
  const folder = path.join(root, "Makléri", "WFM Test Broker");
  await fs.mkdir(folder, { recursive: true });
  const files = [
    path.join(folder, "kontakt.vcf"),
    path.join(folder, "fotografia.jpg"),
    path.join(folder, "broker.json")
  ];
  try {
    await fs.writeFile(files[0], sampleVcf(testBrokerOverrides()), "utf8");
    await sharp({ create: { width: 20, height: 20, channels: 3, background: "#ffffff" } }).jpeg().toFile(files[1]);
    await fs.writeFile(files[2], `${JSON.stringify(testBrokerOverrides(), null, 2)}\n`, "utf8");
    for (const file of files) {
      const ignored = execFileSync("git", ["check-ignore", "-v", file], { cwd: root, encoding: "utf8" });
      assert.match(ignored, /\/Makléri\//);
    }
    const status = gitStatus(["--untracked-files=all", "--", "Makléri"]);
    assert.ok(!status.includes("Makléri/"));
    assert.ok(!status.includes("Makl\\303\\251ri/"));
    assert.ok(!status.includes("kontakt.vcf"));
    assert.ok(!status.includes("fotografia.jpg"));
    assert.ok(!status.includes("broker.json"));
  } finally {
    await fs.rm(folder, { recursive: true, force: true });
  }
});

await test("Git status s diakritikou zostáva čitateľný", async () => {
  const file = path.join(root, `Žluťoučký-status-${Date.now()}.tmp`);
  try {
    await fs.writeFile(file, "unicode status\n", "utf8");
    const status = gitStatus(["--untracked-files=all", "--", file]);
    assert.ok(status.includes("Žluťoučký-status-"));
    assert.ok(!status.includes("\\303"));
  } finally {
    await fs.rm(file, { force: true });
  }
});

await test("publish plan self-test obsahuje iba tri povolené cesty", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-PublishPlanSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("worktree isolation self-test nechá pôvodný index nedotknutý", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-PublishWorktreeIsolationSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("publikovanie je pripraviteľné aj mimo main vetvy", async () => {
  if (process.platform !== "win32") return;
  const branch = currentGitBranch();
  if (branch === "main") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-PublishPlanSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("verejná URL 404 self-test neotvára prehliadač a zobrazí správu", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-PublicPreview404SelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("batch discovery self-test rozpozná validných a invalidných maklérov", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BatchDiscoverySelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("batch allowlist self-test povolí iba kanonické cesty ready slugov", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BatchAllowlistSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("batch ResultFile self-test obsahuje batch schému", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-BatchResultFileSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("batch helper neobsahuje reálny GitHub PR ani merge v scan/import ceste", async () => {
  const text = await fs.readFile(path.join(root, "scripts", "batch-brokers.mjs"), "utf8");
  assert.ok(text.includes("scanBatch"));
  assert.ok(text.includes("importBatch"));
  assert.ok(text.includes("PUBLISHED_UP_TO_DATE"));
  assert.ok(text.includes("PUBLISHED_OUTDATED"));
  assert.ok(text.includes("NOT_PUBLISHED"));
  assert.ok(text.includes("PUBLISHED_BROKEN"));
  assert.ok(!text.includes("gh pr create"));
  assert.ok(!text.includes("gh pr merge"));
});

await test("batch scan vracia baseSha, planHash a publishableSlugs", async () => {
  const base = path.join(workRoot, `batch-empty-scan-${Date.now()}`);
  await fs.mkdir(base, { recursive: true });
  const oldSkipHttp = process.env.WFM_BATCH_SKIP_HTTP;
  process.env.WFM_BATCH_SKIP_HTTP = "1";
  try {
    const output = execFileSync(process.execPath, ["scripts/batch-brokers.mjs", "scan", "--folder", base], { cwd: root, encoding: "utf8" });
    const scan = JSON.parse(output);
    assert.equal(scan.status, "PASS");
    assert.match(scan.baseSha, /^[0-9a-f]{40}$/);
    assert.match(scan.planHash, /^[0-9a-f]{64}$/);
    assert.deepEqual(scan.publishableSlugs, []);
    assert.equal(scan.publishable, 0);
  } finally {
    if (oldSkipHttp === undefined) delete process.env.WFM_BATCH_SKIP_HTTP;
    else process.env.WFM_BATCH_SKIP_HTTP = oldSkipHttp;
    await fs.rm(base, { recursive: true, force: true });
  }
});

await test("batch planHash zachytí rovnaký počet ale iný plán", async () => {
  const planA = createBatchPlanHash([
    { slug: "a", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-a" },
    { slug: "b", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-b" }
  ]);
  const planB = createBatchPlanHash([
    { slug: "a", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-a" },
    { slug: "c", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-c" }
  ]);
  assert.notEqual(planA, planB);
});

await test("batch planHash je deterministický a zahŕňa classification action fingerprint", async () => {
  const planA = createBatchPlanHash([
    { slug: "b", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-b" },
    { slug: "a", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-a" }
  ]);
  const planB = createBatchPlanHash([
    { slug: "a", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-a" },
    { slug: "b", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-b" }
  ]);
  const planChanged = createBatchPlanHash([
    { slug: "a", classification: "PUBLISHED_OUTDATED", action: "UPDATE", fingerprint: "fp-a" },
    { slug: "b", classification: "NOT_PUBLISHED", action: "PUBLISH", fingerprint: "fp-b" }
  ]);
  assert.equal(planA, planB);
  assert.notEqual(planA, planChanged);
});

await test("PowerShell batch preflight pokrýva stale SHA a zero publishable no-op", async () => {
  const text = await fs.readFile(path.join(root, "tools", "WFM-Card-Generator.ps1"), "utf8");
  assert.ok(text.includes("ExpectedBatchBaseSha"));
  assert.ok(text.includes("ExpectedBatchPlanHash"));
  assert.ok(text.includes("PREFLIGHT_REFRESH"));
  assert.ok(text.includes("RESCAN_REQUIRED"));
  assert.ok(text.includes("Všetci makléri sú už publikovaní a aktuálni."));
  assert.ok(text.includes("New-BatchNoOpResult"));
  assert.ok(text.includes("New-BatchRescanRequiredResult"));
  assert.ok(text.includes("BatchEmptyCollectionSelfTest"));
});

await test("PowerShell photo crop self-test používa lokálny Node helper", async () => {
  if (process.platform !== "win32") return;
  const output = execFileSync("powershell.exe", [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-File",
    "tools/WFM-Card-Generator.ps1",
    "-PhotoCropSelfTest",
    "-Silent"
  ], { cwd: root, encoding: "utf8" });
  assert.ok(output.includes("PASS") || output.length === 0);
  await assertLatestGeneratorLogClean();
});

await test("face crop geometria centruje tvár pri object-fit cover", async () => {
  const cases = [
    { name: "left", imageWidth: 1000, imageHeight: 700, faceX: 330, faceY: 180, faceWidth: 180, faceHeight: 230 },
    { name: "right", imageWidth: 1000, imageHeight: 700, faceX: 560, faceY: 180, faceWidth: 180, faceHeight: 230 },
    { name: "high", imageWidth: 800, imageHeight: 1200, faceX: 320, faceY: 240, faceWidth: 160, faceHeight: 210 },
    { name: "low", imageWidth: 800, imageHeight: 1200, faceX: 320, faceY: 600, faceWidth: 160, faceHeight: 210 },
    { name: "landscape", imageWidth: 1400, imageHeight: 800, faceX: 675, faceY: 230, faceWidth: 170, faceHeight: 220 },
    { name: "portrait", imageWidth: 800, imageHeight: 1400, faceX: 330, faceY: 780, faceWidth: 150, faceHeight: 200 }
  ];
  for (const item of cases) {
    const crop = calculateFaceObjectPosition({ ...item, containerAspectRatio: 1 });
    assertValidPhotoPosition(crop.photoPosition, item.name);
    const projected = projectFaceCenter(item, crop);
    assert.ok(Math.abs(projected.x - 0.5) <= 0.05, `${item.name}: X mimo tolerancie ${projected.x}`);
    assert.ok(Math.abs(projected.y - 0.45) <= 0.07, `${item.name}: Y mimo tolerancie ${projected.y}`);
  }
});

await test("face crop pre štvorcovú fotku používa prirodzený target 50% 45%", async () => {
  const crop = calculateFaceObjectPosition({ imageWidth: 1000, imageHeight: 1000, faceX: 410, faceY: 360, faceWidth: 180, faceHeight: 220, containerAspectRatio: 1 });
  assert.equal(crop.photoPosition, "50% 45%");
});

await test("lokálna face detekcia rozpozná syntetické pozície a EXIF orientáciu", async () => {
  const fixtures = [
    { name: "center", width: 320, height: 320, cx: 160, cy: 140, expected: "AUTO" },
    { name: "left", width: 420, height: 320, cx: 190, cy: 140, expected: "AUTO" },
    { name: "right", width: 420, height: 320, cx: 230, cy: 140, expected: "AUTO" },
    { name: "high", width: 320, height: 420, cx: 160, cy: 150, expected: "AUTO" },
    { name: "low", width: 320, height: 420, cx: 160, cy: 220, expected: "AUTO" },
    { name: "landscape", width: 520, height: 300, cx: 270, cy: 135, expected: "AUTO" },
    { name: "portrait", width: 300, height: 520, cx: 150, cy: 255, expected: "AUTO" }
  ];
  for (const item of fixtures) {
    const file = await makeSyntheticFacePhoto(item.name, item);
    const result = await analyzePhotoCrop(file);
    assert.equal(result.status, item.expected, item.name);
    assertValidPhotoPosition(result.photoPosition, item.name);
  }
  const exif = await makeSyntheticFacePhoto("exif", { width: 320, height: 320, cx: 160, cy: 140, orientation: 6 });
  const exifResult = await analyzePhotoCrop(exif);
  assert.equal(exifResult.status, "AUTO");
});

await test("face detekcia vracia NEEDS_REVIEW pri žiadnej alebo nejednoznačnej tvári", async () => {
  const noFace = path.join(workRoot, `face-none-${Date.now()}.jpg`);
  await sharp({ create: { width: 320, height: 320, channels: 3, background: "#0b253d" } }).jpeg().toFile(noFace);
  const noFaceResult = await analyzePhotoCrop(noFace);
  assert.equal(noFaceResult.status, "NEEDS_REVIEW");
  const multi = await makeSyntheticFacePhoto("multi", { width: 420, height: 260, faces: [{ cx: 130, cy: 120 }, { cx: 290, cy: 120 }] });
  const multiResult = await analyzePhotoCrop(multi);
  assert.equal(multiResult.status, "NEEDS_REVIEW");
});

await test("calibration scan je read-only a vytvorí current/suggested review", async () => {
  const folder = await makeFixtureFolder("Photo Calibration", "jpg", {
    ...testBrokerOverrides({ slug: "wfm-photo-calibration", displayName: "WFM Photo Calibration" })
  });
  const photo = path.join(folder, "fotografia.jpg");
  await fs.copyFile(await makeSyntheticFacePhoto("calibration", { width: 420, height: 320, cx: 100, cy: 140 }), photo);
  const brokerFile = path.join(folder, "broker.json");
  const before = await fs.readFile(brokerFile, "utf8");
  const reviewDir = path.join(workRoot, `photo-review-${Date.now()}`);
  const result = await calibrateBrokerPhotos(path.dirname(folder), { reviewDir });
  assert.equal(result.status, "PASS");
  assert.ok(result.brokers.some((broker) => broker.slug === "wfm-photo-calibration"));
  assert.equal(await fs.readFile(brokerFile, "utf8"), before);
  await fs.access(path.join(reviewDir, "index.html"));
});

await test("photo review state sa uloží, načíta a obnoví po reload-e", async () => {
  const report = makePhotoReviewTestReport(3);
  const stateFile = path.join(workRoot, `photo-review-state-${Date.now()}.json`);
  const state = createInitialReviewState(report);
  approveBroker(state, report.brokers[0].slug);
  await saveReviewState(stateFile, state);
  const reloaded = await loadReviewState(stateFile, report);
  assert.equal(reloaded.brokers[0].approved, true);
  assert.equal(reloaded.brokers.length, 3);
});

await test("photo review KEEP použije aktuálnu pozíciu", async () => {
  const report = makePhotoReviewTestReport(1);
  const state = createInitialReviewState(report);
  setDecision(state, report.brokers[0].slug, "KEEP");
  assert.equal(state.brokers[0].final, "50% 42%");
  assert.equal(state.brokers[0].decision, "KEEP");
  assert.equal(state.brokers[0].approved, false);
});

await test("photo review APPLY_SUGGESTED použije návrh", async () => {
  const report = makePhotoReviewTestReport(1);
  const state = createInitialReviewState(report);
  setDecision(state, report.brokers[0].slug, "APPLY_SUGGESTED");
  assert.equal(state.brokers[0].final, "50% 35%");
  assert.equal(state.brokers[0].decision, "APPLY_SUGGESTED");
});

await test("photo review MANUAL_ADJUST zo slidera zmení final a resetuje approval", async () => {
  const report = makePhotoReviewTestReport(1);
  const state = createInitialReviewState(report);
  approveBroker(state, report.brokers[0].slug);
  setManualPosition(state, report.brokers[0].slug, 47.5, 31);
  assert.equal(state.brokers[0].final, "47.5% 31%");
  assert.equal(state.brokers[0].decision, "MANUAL_ADJUST");
  assert.equal(state.brokers[0].approved, false);
});

await test("photo review completion povoľuje finalize až pri 12/12", async () => {
  const report = makePhotoReviewTestReport(12);
  const state = createInitialReviewState(report);
  for (const broker of report.brokers.slice(0, 11)) approveBroker(state, broker.slug);
  assert.equal(canFinalizeReview(state, report), false);
  approveBroker(state, report.brokers[11].slug);
  assert.equal(canFinalizeReview(state, report), true);
});

await test("photo review approved output obsahuje iba schválenú kalibráciu", async () => {
  const report = makePhotoReviewTestReport(2);
  const state = createInitialReviewState(report);
  setDecision(state, report.brokers[0].slug, "KEEP");
  setManualPosition(state, report.brokers[1].slug, 44.5, 33);
  for (const broker of report.brokers) approveBroker(state, broker.slug);
  const approved = createApprovedCalibration(state, report, "2026-08-14T00:00:00.000Z");
  assert.equal(approved.status, "APPROVED");
  assert.deepEqual(approved.brokers.map((item) => item.slug), ["photo-review-test-1", "photo-review-test-2"]);
  assert.equal(approved.brokers[1].photoPosition, "44.5% 33%");
  assert.ok(!JSON.stringify(approved).includes("data/brokers"));
});

await test("photo review nemení produkčné broker dáta", async () => {
  const before = await captureProtectedBrokerFiles();
  const report = makePhotoReviewTestReport(2);
  const stateFile = path.join(workRoot, `photo-review-no-production-${Date.now()}.json`);
  const state = createInitialReviewState(report);
  setManualPosition(state, report.brokers[0].slug, 46, 32);
  await saveReviewState(stateFile, state);
  await assertProtectedBrokerFilesUnchanged(before);
});

await test("photo review stale ochrana zachytí zmenenú fotografiu", async () => {
  const dir = path.join(workRoot, `photo-review-stale-${Date.now()}`);
  await fs.mkdir(dir, { recursive: true });
  const photoFile = path.join(dir, "photo.jpg");
  await fs.copyFile(await makeSyntheticFacePhoto("review-stale-a", { width: 220, height: 220, cx: 110, cy: 95 }), photoFile);
  const report = makePhotoReviewTestReport(1, { photoFile, photoHash: await sha256File(photoFile) });
  assert.equal((await assertFreshReview(report)).ok, true);
  await fs.copyFile(await makeSyntheticFacePhoto("review-stale-b", { width: 220, height: 220, cx: 150, cy: 95 }), photoFile);
  const stale = await assertFreshReview(report);
  assert.equal(stale.ok, false);
  assert.equal(stale.stale[0].code || stale.stale[0].field, "photoHash");
});

await test("photo review malformed state bezpečne spadne na initial state", async () => {
  const report = makePhotoReviewTestReport(2);
  const stateFile = path.join(workRoot, `photo-review-malformed-${Date.now()}.json`);
  await fs.writeFile(stateFile, "{ toto nie je json", "utf8");
  const state = await loadReviewState(stateFile, report);
  assert.equal(state.brokers.length, 2);
  assert.equal(state.brokers[0].approved, false);
  const sanitized = sanitizeReviewState({ brokers: [{ slug: report.brokers[0].slug, final: "999% bad", decision: "BAD", approved: true }] }, report);
  assert.equal(sanitized.brokers[0].final, "50% 50%");
  assert.equal(sanitized.brokers[0].approved, false);
});
await test("batch fingerprint ignoruje phoneDisplay formatting", async () => {
  const { photo } = await makeFingerprintPhotos("phone-display");
  const source = await fingerprintForBroker({ phoneDisplay: "+421904882685" }, photo);
  const origin = await fingerprintForBroker({ phoneDisplay: "+421 904 882 685" }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_UP_TO_DATE");
});

await test("batch fingerprint normalizuje website trailing slash", async () => {
  const { photo } = await makeFingerprintPhotos("website-slash");
  const source = await fingerprintForBroker({ website: "https://www.wfmreality.sk" }, photo);
  const origin = await fingerprintForBroker({ website: "https://www.wfmreality.sk/" }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_UP_TO_DATE");
});

await test("batch fingerprint aplikuje firemný social fallback", async () => {
  const { photo } = await makeFingerprintPhotos("social-fallback");
  const source = await fingerprintForBroker({ social: { facebook: "https://www.facebook.com/WFMReality/", instagram: "https://www.instagram.com/wfmreality.sk/" } }, photo);
  const origin = await fingerprintForBroker({ social: { facebook: null, instagram: null } }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_UP_TO_DATE");
});

await test("batch fingerprint normalizuje rozdielny JPEG encoding", async () => {
  const { photo, samePixelsDifferentEncoding } = await makeFingerprintPhotos("jpeg-encoding");
  const rawA = await fs.readFile(photo);
  const rawB = await fs.readFile(samePixelsDifferentEncoding);
  assert.notEqual(crypto.createHash("sha256").update(rawA).digest("hex"), crypto.createHash("sha256").update(rawB).digest("hex"));
  const source = await fingerprintForBroker({}, photo);
  const origin = await fingerprintForBroker({}, samePixelsDifferentEncoding);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_UP_TO_DATE");
});

await test("batch fingerprint reprodukuje Jakubovu combined regression ako SKIP", async () => {
  const { photo, samePixelsDifferentEncoding } = await makeFingerprintPhotos("jakub-combined");
  const source = await fingerprintForBroker({
    phoneDisplay: "+421904882685",
    website: "https://www.wfmreality.sk",
    social: {
      facebook: "https://www.facebook.com/WFMReality/",
      instagram: "https://www.instagram.com/wfmreality.sk/"
    }
  }, photo);
  const origin = await fingerprintForBroker({
    phoneDisplay: "+421 904 882 685",
    website: "https://www.wfmreality.sk/",
    social: { facebook: null, instagram: null }
  }, samePixelsDifferentEncoding);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_UP_TO_DATE");
});

await test("batch fingerprint zachytí skutočnú zmenu phoneE164", async () => {
  const { photo } = await makeFingerprintPhotos("real-phone");
  const source = await fingerprintForBroker({ phoneE164: "+421904882685" }, photo);
  const origin = await fingerprintForBroker({ phoneE164: "+421904882686" }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_OUTDATED");
});

await test("batch fingerprint zachytí skutočnú zmenu website", async () => {
  const { photo } = await makeFingerprintPhotos("real-website");
  const source = await fingerprintForBroker({ website: "https://www.wfmreality.sk/" }, photo);
  const origin = await fingerprintForBroker({ website: "https://example.com/" }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_OUTDATED");
});

await test("batch fingerprint zachytí skutočnú zmenu social URL", async () => {
  const { photo } = await makeFingerprintPhotos("real-social");
  const source = await fingerprintForBroker({ social: { facebook: "https://www.facebook.com/WFMReality/", instagram: "https://www.instagram.com/wfmreality.sk/" } }, photo);
  const origin = await fingerprintForBroker({ social: { facebook: "https://www.facebook.com/InaFirma/", instagram: "https://www.instagram.com/wfmreality.sk/" } }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_OUTDATED");
});

await test("batch fingerprint zachytí skutočne inú fotografiu", async () => {
  const { photo, differentPhoto } = await makeFingerprintPhotos("real-photo");
  const source = await fingerprintForBroker({}, photo);
  const origin = await fingerprintForBroker({}, differentPhoto);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_OUTDATED");
});

await test("batch fingerprint zachytí zmenu photoPosition", async () => {
  const { photo } = await makeFingerprintPhotos("photo-position");
  const source = await fingerprintForBroker({ photoPosition: "50% 0%" }, photo);
  const origin = await fingerprintForBroker({ photoPosition: "50% 50%" }, photo);
  assert.equal(classifyFingerprint(source, origin), "PUBLISHED_OUTDATED");
});

await test("cleanup testov odmieta reálne maklérske slugy", async () => {
  await assert.rejects(() => cleanupTestBroker(realKristianSlug), /Odmietnuté čistenie netestovacieho slugu/);
  await assert.rejects(() => cleanupTestBroker("jakub-svec"), /Odmietnuté čistenie netestovacieho slugu/);
  await assert.rejects(() => cleanupTestBroker("marek-vaclav"), /Odmietnuté čistenie netestovacieho slugu/);
  await cleanupTestBroker(testSlug);
  await cleanupTestBroker(photoCropTestSlug);
});

await test("validácia fotografií", async () => {
  const brokers = (await loadBrokers()).filter((broker) => broker.active);
  assert.deepEqual(await validatePhotos(brokers), []);
});

await test("slug s diakritikou", async () => {
  assert.equal(slugify("Kristián Vraniak"), realKristianSlug);
});

await test("VCF parser, zalomené riadky a Base64 fotografia", async () => {
  const parsed = parseVCard(sampleVcf({ folded: true, includePhoto: true }));
  assert.equal(parsed.displayName, "Kristián Vraniak");
  assert.equal(parsed.phoneE164, "+421900111222");
  assert.equal(parsed.facebook, "https://www.facebook.com/WFMReality/");
  assert.ok(parsed.photoBase64.length > 0);
});

await test("import jedného vybraného priečinka JPG", async () => {
  const folder = await makeFixtureFolder(testDisplayName, "jpg", testBrokerOverrides());
  await runImport(folder);
  const broker = JSON.parse(await fs.readFile(path.join(root, "data", "brokers", `${testSlug}.json`), "utf8"));
  assert.equal(broker.slug, testSlug);
  assert.equal(broker.displayName, testDisplayName);
  assert.ok((await fs.readFile(path.join(root, "assets", "brokers", testSlug, "photo.jpg")))[0] === 0xff);
});

await test("aktualizácia existujúceho makléra", async () => {
  const folder = await makeFixtureFolder(testDisplayName, "jpg", { ...testBrokerOverrides(), title: "Senior testovací maklér" });
  await runImport(folder);
  const broker = JSON.parse(await fs.readFile(path.join(root, "data", "brokers", `${testSlug}.json`), "utf8"));
  assert.equal(broker.title, "Senior testovací maklér");
  const status = JSON.parse(await fs.readFile(path.join(root, "data", "status", `${testSlug}.json`), "utf8"));
  assert.ok(status.version >= 2);
});

await test("import PNG a normalizácia na JPEG", async () => {
  await cleanupTestBroker(testSlug);
  const folder = await makeFixtureFolder(testDisplayName, "png", testBrokerOverrides());
  await runImport(folder);
  const photo = await fs.readFile(path.join(root, "assets", "brokers", testSlug, "photo.jpg"));
  assert.ok(photo[0] === 0xff && photo[1] === 0xd8);
});

await test("konflikt slugu bez potvrdenia aktualizácie", async () => {
  const folder = await makeFixtureFolder(testDisplayName, "jpg", testBrokerOverrides());
  assert.throws(() => execFileSync(process.execPath, ["scripts/import-broker.mjs", "--folder", folder, "--skip-tests"], { cwd: root, stdio: "pipe" }));
});

await test("viac VCF súborov skončí FAIL", async () => {
  const folder = await makeFixtureFolder("Viac VCF", "jpg");
  await fs.writeFile(path.join(folder, "extra.vcf"), sampleVcf(), "utf8");
  assert.throws(() => execFileSync(process.execPath, ["scripts/inspect-broker-folder.mjs", "--folder", folder], { cwd: root, stdio: "pipe" }));
});

await test("viac fotografií skončí FAIL", async () => {
  const folder = await makeFixtureFolder("Viac Foto", "jpg");
  await sharp({ create: { width: 20, height: 20, channels: 3, background: "#ffffff" } }).jpeg().toFile(path.join(folder, "extra.jpg"));
  assert.throws(() => execFileSync(process.execPath, ["scripts/inspect-broker-folder.mjs", "--folder", folder], { cwd: root, stdio: "pipe" }));
});

await test("chýbajúce povinné údaje skončia FAIL", async () => {
  const folder = await makeFixtureFolder("Bez Telefonu", "jpg", { phoneE164: "" });
  assert.throws(() => execFileSync(process.execPath, ["scripts/import-broker.mjs", "--folder", folder, "--yes-update", "--skip-tests"], { cwd: root, stdio: "pipe" }));
});

await test("ignorovanie ostatných koreňových priečinkov", async () => {
  assert.throws(() => execFileSync(process.execPath, ["scripts/inspect-broker-folder.mjs", "--folder", "assets"], { cwd: root, stdio: "pipe" }));
});

await test("build pre Netlify", async () => {
  execFileSync(process.execPath, ["scripts/build.mjs", "--target", "netlify"], { cwd: root, stdio: "pipe" });
  await verifyBuild("netlify", "https://wfm-digital-cards.netlify.app/jakub-svec/");
});

await test("build pre GitHub Pages a zachovanie Jakubovej URL", async () => {
  execFileSync(process.execPath, ["scripts/build.mjs", "--target", "github-pages"], { cwd: root, stdio: "pipe" });
  await verifyBuild("github-pages", "https://kvraniak29-blip.github.io/wfm-digital-cards/jakub-svec/");
  await assertActiveBrokerPhotoPositionsMatchHtml();
});

await test("lokálny HTTP server podporuje GitHub Pages basePath", async () => {
  execFileSync(process.execPath, ["scripts/build.mjs", "--target", "github-pages"], { cwd: root, stdio: "pipe" });
  const previewPort = await getFreePort();
  const previewRoot = `http://127.0.0.1:${previewPort}`;
  const child = spawn(process.execPath, ["scripts/serve.mjs"], { cwd: root, env: { ...process.env, PORT: String(previewPort) }, stdio: "pipe" });
  try {
    await waitForHttp(`${previewRoot}/wfm-digital-cards/`);
    for (const url of [
      `${previewRoot}/wfm-digital-cards/`,
      `${previewRoot}/wfm-digital-cards/assets/styles.css`,
      `${previewRoot}/wfm-digital-cards/assets/branding/logo.png`,
      `${previewRoot}/wfm-digital-cards/assets/branding/background.png`,
      `${previewRoot}/wfm-digital-cards/jakub-svec/`
    ]) {
      const response = await fetch(url);
      assert.equal(response.status, 200, url);
    }
    const missingStatus = await rawHttpStatus(previewPort, "/wfm-digital-cards/%2e%2e/package.json");
    assert.notEqual(missingStatus, 200);
  } finally {
    child.kill();
    await new Promise((resolve) => child.once("exit", resolve));
  }
});

await test("chránené dáta produkčných maklérov zostali nezmenené", async () => {
  await assertProtectedBrokerFilesUnchanged(protectedBefore);
});

await cleanupTestBroker(testSlug);
await cleanupTestBroker(photoCropTestSlug);

for (const item of results) console.log(`${item.ok ? "PASS" : "FAIL"} ${item.name}${item.note ? ` - ${item.note}` : ""}`);
if (results.some((item) => !item.ok)) process.exit(1);

async function test(name, fn) {
  try {
    await fn();
    results.push({ name, ok: true });
  } catch (error) {
    results.push({ name, ok: false, note: error.message });
  }
}

async function verifyBuild(target, expectedUrl) {
  const dist = path.join(root, "dist");
  const manifest = await readJson("dist/manifest.json");
  assert.equal(manifest.target, target);
  const html = await fs.readFile(path.join(dist, "jakub-svec", "index.html"), "utf8");
  const vcf = await fs.readFile(path.join(dist, "jakub-svec", "jakub-svec.vcf"), "utf8");
  const photo = await fs.readFile(path.join(dist, "jakub-svec", "photo.jpg"));
  const qr = await fs.readFile(path.join(dist, "jakub-svec", "qr.png"));
  assert.ok(html.includes(`<link rel="canonical" href="${expectedUrl}">`));
  assert.ok(html.includes(`assets/branding/logo.png`));
  assert.ok(html.includes(`href="./jakub-svec.vcf"`));
  assert.ok(html.includes(`href="tel:+421904882685"`));
  assert.ok(html.includes(`href="https://wa.me/421904882685"`));
  assert.ok(html.includes(`href="mailto:jakub.svec@wfmreality.sk"`));
  assert.ok(html.includes(`href="https://www.wfmreality.sk/"`));
  assert.ok(html.includes(`href="https://www.facebook.com/WFMReality/"`));
  assert.ok(html.includes(`href="https://www.instagram.com/wfmreality.sk/"`));
  assert.ok(photo[0] === 0xff && photo[1] === 0xd8);
  assert.ok(vcf.includes("BEGIN:VCARD"));
  assert.ok(vcf.includes("VERSION:3.0"));
  assert.ok(vcf.includes("END:VCARD"));
  assert.ok(vcf.includes("FN:Jakub Švec"));
  assert.ok(vcf.includes("TEL;TYPE=CELL,VOICE:+421904882685"));
  assert.ok(vcf.includes("URL;TYPE=WORK:https://www.wfmreality.sk/"));
  assert.ok(vcf.includes("URL;TYPE=WHATSAPP:https://wa.me/421904882685"));
  assert.ok(vcf.includes("URL;TYPE=FACEBOOK:https://www.facebook.com/WFMReality/"));
  assert.ok(vcf.includes("URL;TYPE=INSTAGRAM:https://www.instagram.com/wfmreality.sk/"));
  assert.ok(vcf.includes("X-SOCIALPROFILE;TYPE=facebook:https://www.facebook.com/WFMReality/"));
  assert.ok(vcf.includes("PHOTO;ENCODING=b;TYPE=JPEG:"));
  const photoBase64 = unfoldVcf(vcf).match(/PHOTO;ENCODING=b;TYPE=JPEG:([A-Za-z0-9+/=]+)/)?.[1];
  assert.ok(photoBase64, "VCF PHOTO chýba");
  const decoded = Buffer.from(photoBase64, "base64");
  assert.ok(decoded[0] === 0xff && decoded[1] === 0xd8, "VCF PHOTO nie je JPEG");
  assert.ok(qr[0] === 0x89 && qr[1] === 0x50, "QR nie je PNG");
  assert.equal(decodeQr(qr), expectedUrl);
  for (const file of ["index.html", "assets/styles.css", "assets/script.js", "assets/favicon.svg", "assets/branding/logo.png", "assets/branding/background.png", "jakub-svec/index.html", "jakub-svec/photo.jpg", "jakub-svec/jakub-svec.vcf", "jakub-svec/qr.png"]) {
    await fs.access(path.join(dist, file));
  }
}

async function makeFixtureFolder(name, imageType, overrides = {}) {
  const folder = path.join(workRoot, `${name}-${imageType}-${Date.now()}`);
  await fs.mkdir(folder, { recursive: true });
  await fs.writeFile(path.join(folder, "kontakt.vcf"), sampleVcf(overrides), "utf8");
  const image = sharp({ create: { width: 80, height: 80, channels: 3, background: "#0b4c55" } });
  if (imageType === "png") await image.png().toFile(path.join(folder, "fotografia.png"));
  else await image.jpeg().toFile(path.join(folder, "fotografia.jpg"));
  if (Object.keys(overrides).length) {
    await fs.writeFile(path.join(folder, "broker.json"), `${JSON.stringify(overrides, null, 2)}\n`, "utf8");
  }
  return folder;
}

async function makeSyntheticFacePhoto(name, options = {}) {
  const width = options.width || 320;
  const height = options.height || 320;
  const faces = options.faces || [{ cx: options.cx ?? width / 2, cy: options.cy ?? height * 0.42 }];
  const ellipses = faces.map((face) => {
    const rx = face.rx || 42;
    const ry = face.ry || 58;
    return `<ellipse cx="${face.cx}" cy="${face.cy}" rx="${rx}" ry="${ry}" fill="#d99a75"/>`;
  }).join("");
  const svg = Buffer.from(`<svg width="${width}" height="${height}" xmlns="http://www.w3.org/2000/svg"><rect width="100%" height="100%" fill="#0b253d"/>${ellipses}</svg>`);
  const file = path.join(workRoot, `synthetic-face-${name}-${Date.now()}-${Math.random().toString(16).slice(2)}.jpg`);
  let image = sharp(svg).jpeg({ quality: 92 });
  if (options.orientation) image = image.withMetadata({ orientation: options.orientation });
  await image.toFile(file);
  return file;
}

function projectFaceCenter(input, crop) {
  const aspect = input.containerAspectRatio || 1;
  const containerWidth = aspect >= 1 ? aspect : 1;
  const containerHeight = aspect >= 1 ? 1 : 1 / aspect;
  const scale = Math.max(containerWidth / input.imageWidth, containerHeight / input.imageHeight);
  const renderedWidth = input.imageWidth * scale;
  const renderedHeight = input.imageHeight * scale;
  const offsetX = (containerWidth - renderedWidth) * (crop.x / 100);
  const offsetY = (containerHeight - renderedHeight) * (crop.y / 100);
  return {
    x: ((input.faceX + input.faceWidth / 2) * scale + offsetX) / containerWidth,
    y: ((input.faceY + input.faceHeight / 2) * scale + offsetY) / containerHeight
  };
}

async function makeFingerprintPhotos(name) {
  const folder = path.join(workRoot, `fingerprint-${name}-${Date.now()}`);
  await fs.mkdir(folder, { recursive: true });
  const photo = path.join(folder, "photo-a.jpg");
  const samePixelsDifferentEncoding = path.join(folder, "photo-b.jpg");
  const differentPhoto = path.join(folder, "photo-c.jpg");
  const base = await sharp({ create: { width: 96, height: 96, channels: 3, background: "#0b4c55" } }).jpeg({ quality: 92 }).toBuffer();
  await fs.writeFile(photo, base);
  await sharp(base).withMetadata({ density: 144 }).jpeg({ quality: 92, mozjpeg: false }).toFile(samePixelsDifferentEncoding);
  await sharp({ create: { width: 96, height: 96, channels: 3, background: "#e8b63f" } }).jpeg({ quality: 92 }).toFile(differentPhoto);
  return { folder, photo, samePixelsDifferentEncoding, differentPhoto };
}

async function fingerprintForBroker(overrides, photoFile) {
  const broker = {
    active: true,
    slug: "jakub-svec",
    firstName: "Jakub",
    lastName: "Švec",
    displayName: "Jakub Švec",
    title: "Realitný maklér",
    company: "WFM Reality",
    phoneDisplay: "+421 904 882 685",
    phoneE164: "+421904882685",
    email: "jakub.svec@wfmreality.sk",
    website: "https://www.wfmreality.sk/",
    whatsapp: "https://wa.me/421904882685",
    photoPosition: "50% 50%",
    social: {
      facebook: "https://www.facebook.com/WFMReality/",
      instagram: "https://www.instagram.com/wfmreality.sk/"
    },
    ...overrides
  };
  if (overrides.social) broker.social = overrides.social;
  return await createBrokerFingerprint(broker, { file: photoFile });
}

function classifyFingerprint(source, origin) {
  return source.fingerprint === origin.fingerprint ? "PUBLISHED_UP_TO_DATE" : "PUBLISHED_OUTDATED";
}

function testBrokerOverrides(overrides = {}) {
  return {
    slug: testSlug,
    firstName: "WFM",
    lastName: "Test Broker",
    displayName: testDisplayName,
    title: "Testovací maklér",
    phoneDisplay: "+421 900 111 222",
    phoneE164: "+421900111222",
    email: "wfm.test.broker@example.com",
    whatsapp: "https://wa.me/421900111222",
    ...overrides
  };
}

function currentGitBranch() {
  try {
    return execFileSync("git", ["branch", "--show-current"], { cwd: root, encoding: "utf8" }).trim();
  } catch {
    return "";
  }
}

function gitStatus(extraArgs = []) {
  return execFileSync("git", ["-c", "core.quotepath=false", "status", "--porcelain", ...extraArgs], { cwd: root, encoding: "utf8" });
}

function sampleVcf(overrides = {}) {
  const firstName = overrides.firstName ?? "Kristián";
  const lastName = overrides.lastName ?? "Vraniak";
  const displayName = overrides.displayName ?? "Kristián Vraniak";
  const title = overrides.title ?? "Realitný maklér";
  const phone = overrides.phoneE164 ?? "+421900111222";
  const email = overrides.email ?? "kristian.vraniak@example.com";
  const photo = "R0lGODlhAQABAAAAACw=";
  const photoLine = overrides.folded
    ? `PHOTO;ENCODING=b;TYPE=JPEG:${photo.slice(0, 10)}\r\n ${photo.slice(10)}`
    : `PHOTO;ENCODING=b;TYPE=JPEG:${photo}`;
  return [
    "BEGIN:VCARD",
    "VERSION:3.0",
    `N:${lastName};${firstName};;;`,
    `FN:${displayName}`,
    "ORG:WFM Reality",
    `TITLE:${title}`,
    `TEL;TYPE=CELL,VOICE:${phone}`,
    `EMAIL;TYPE=INTERNET,WORK:${email}`,
    "URL;TYPE=WORK:https://www.wfmreality.sk/",
    "URL;TYPE=FACEBOOK:https://www.facebook.com/WFMReality/",
    "URL;TYPE=INSTAGRAM:https://www.instagram.com/wfmreality.sk/",
    "X-SOCIALPROFILE;TYPE=whatsapp:https://wa.me/421900111222",
    photoLine,
    "END:VCARD",
    ""
  ].join("\r\n");
}

async function runImport(folder) {
  execFileSync(process.execPath, ["scripts/import-broker.mjs", "--folder", folder, "--yes-update", "--skip-tests"], { cwd: root, stdio: "pipe" });
}

async function cleanupTestBroker(slug) {
  const protectedSlugs = new Set(["jakub-svec", realKristianSlug, "marek-vaclav", "stanislav-penxa"]);
  if (protectedSlugs.has(slug) || !slug.startsWith("wfm-test-")) {
    throw new Error(`Odmietnuté čistenie netestovacieho slugu: ${slug}`);
  }
  await fs.rm(path.join(root, "data", "brokers", `${slug}.json`), { force: true });
  await fs.rm(path.join(root, "data", "status", `${slug}.json`), { force: true });
  await fs.rm(path.join(root, "assets", "brokers", slug), { recursive: true, force: true });
}

async function captureProtectedBrokerFiles() {
  const files = [
    protectedFile("jakub-svec", "data/brokers/jakub-svec.json"),
    protectedFile("jakub-svec", "assets/brokers/jakub-svec/photo.jpg"),
    protectedFile(realKristianSlug, `data/brokers/${realKristianSlug}.json`),
    protectedFile(realKristianSlug, `assets/brokers/${realKristianSlug}/photo.jpg`),
    protectedFile("marek-vaclav", "data/brokers/marek-vaclav.json"),
    protectedFile("marek-vaclav", "assets/brokers/marek-vaclav/photo.jpg"),
    protectedFile("stanislav-penxa", "data/brokers/stanislav-penxa.json"),
    protectedFile("stanislav-penxa", "assets/brokers/stanislav-penxa/photo.jpg")
  ];
  const snapshot = [];
  for (const item of files) {
    const file = path.join(root, item.relativePath);
    const bytes = await fs.readFile(file).catch(() => null);
    snapshot.push({
      ...item,
      existed: Boolean(bytes),
      hash: bytes ? crypto.createHash("sha256").update(bytes).digest("hex") : null
    });
  }
  return snapshot;
}

function protectedFile(slug, relativePath) {
  return { slug, relativePath };
}

function makePhotoReviewTestReport(count, options = {}) {
  const brokers = Array.from({ length: count }, (_, index) => {
    const slug = `photo-review-test-${index + 1}`;
    return {
      displayName: `Photo Review Test ${index + 1}`,
      slug,
      photoFile: options.photoFile || "",
      currentPosition: "50% 42%",
      suggestedPosition: index === 0 ? "50% 35%" : "50% 45%",
      confidence: 0.91,
      mode: index === 0 ? "AUTO" : "MANUAL",
      recommendation: index === 0 ? "AUTO_CHANGE" : "MANUAL_KEEP",
      status: "AUTO",
      detail: "test",
      face: null,
      image: null,
      brokerFingerprint: `broker-fingerprint-${index + 1}`,
      photoHash: options.photoHash || `photo-hash-${index + 1}`
    };
  });
  return { version: 1, folder: "test", total: count, brokers };
}

async function sha256File(file) {
  return crypto.createHash("sha256").update(await fs.readFile(file)).digest("hex");
}
async function assertProtectedBrokerFilesUnchanged(snapshot) {
  for (const item of snapshot) {
    const file = path.join(root, item.relativePath);
    const bytes = await fs.readFile(file).catch(() => null);
    if (!item.existed) {
      assert.equal(bytes, null, `${item.relativePath} pred testom neexistoval a test ho nemal vytvoriť`);
      continue;
    }
    assert.ok(bytes, `${item.relativePath} pred testom existoval a po teste chýba`);
    const hash = crypto.createHash("sha256").update(bytes).digest("hex");
    assert.equal(hash, item.hash, `${item.relativePath} sa počas testu zmenil`);
  }
}

async function assertLatestGeneratorLogClean() {
  const logsDir = path.join(root, "logs");
  const files = (await fs.readdir(logsDir).catch(() => [])).filter((file) => /^WFM-Generator-.*\.log$/.test(file));
  assert.ok(files.length > 0, "Generátor nevytvoril log");
  const stats = await Promise.all(files.map(async (file) => ({ file, stat: await fs.stat(path.join(logsDir, file)) })));
  stats.sort((a, b) => b.stat.mtimeMs - a.stat.mtimeMs);
  const text = await fs.readFile(path.join(logsDir, stats[0].file), "utf8");
  assert.ok(!/There is no Runspace available|property 'DoWork' cannot be found|property 'Count' cannot be found|Exception setting "Text"/i.test(text));
}

function unfoldVcf(vcf) {
  return vcf.replace(/\r\n[ \t]/g, "");
}

function decodeQr(buffer) {
  const png = PNG.sync.read(buffer);
  const code = jsQR(Uint8ClampedArray.from(png.data), png.width, png.height);
  assert.ok(code, "QR sa nedá dekódovať");
  return code.data;
}

async function waitForHttp(url) {
  let lastError;
  for (let i = 0; i < 40; i += 1) {
    try {
      const response = await fetch(url);
      if (response.status === 200) return;
    } catch (error) {
      lastError = error;
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw lastError || new Error(`Server neodpovedá: ${url}`);
}

async function assertActiveBrokerPhotoPositionsMatchHtml() {
  const brokers = (await loadBrokers()).filter((broker) => broker.active !== false);
  for (const broker of brokers) {
    const position = broker.photoPosition || "50% 50%";
    assertValidPhotoPosition(position, broker.slug);
    const html = await fs.readFile(path.join(root, "dist", broker.slug, "index.html"), "utf8");
    assert.ok(
      html.includes(`object-position: ${position};`),
      `${broker.slug}: HTML nepoužíva photoPosition z broker JSON (${position})`
    );
  }
}

function assertValidPhotoPosition(position, slug) {
  const match = String(position).match(/^(\d{1,3}(?:\.\d)?)%\s+(\d{1,3}(?:\.\d)?)%$/);
  assert.ok(match, `${slug}: neplatný formát photoPosition: ${position}`);
  const x = Number(match[1]);
  const y = Number(match[2]);
  assert.ok(x >= 0 && x <= 100, `${slug}: photoPosition X mimo rozsah 0-100: ${x}`);
  assert.ok(y >= 0 && y <= 100, `${slug}: photoPosition Y mimo rozsah 0-100: ${y}`);
}

async function rawHttpStatus(port, target) {
  return await new Promise((resolve, reject) => {
    const socket = connect(port, "127.0.0.1");
    let data = "";
    socket.setTimeout(5000);
    socket.on("connect", () => socket.write(`GET ${target} HTTP/1.1\r\nHost: 127.0.0.1:${port}\r\nConnection: close\r\n\r\n`));
    socket.on("data", (chunk) => { data += chunk.toString("utf8"); });
    socket.on("end", () => {
      const match = data.match(/^HTTP\/1\.[01]\s+(\d+)/);
      if (!match) reject(new Error(`Neplatná HTTP odpoveď pre ${target}`));
      else resolve(Number(match[1]));
    });
    socket.on("timeout", () => {
      socket.destroy();
      reject(new Error(`Timeout HTTP odpovede pre ${target}`));
    });
    socket.on("error", reject);
  });
}

async function getFreePort() {
  return await new Promise((resolve, reject) => {
    const server = connectProbeServer();
    server.listen(0, "127.0.0.1", () => {
      const address = server.address();
      const port = address.port;
      server.close(() => resolve(port));
    });
    server.on("error", reject);
  });
}

function connectProbeServer() {
  return createServer();
}

