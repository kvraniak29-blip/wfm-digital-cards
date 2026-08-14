import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";
import { pathToFileURL } from "node:url";
import sharp from "sharp";
import { loadCompany, parseArgs, slugify } from "./lib.mjs";
import { parseVCard } from "./vcard-parser.mjs";

export const FACE_TARGET_X = 0.5;
export const FACE_TARGET_Y = 0.45;
const MAX_DETECTION_WIDTH = 480;
const MIN_FACE_AREA_RATIO = 0.003;
const MAX_FACE_AREA_RATIO = 0.24;
const REVIEW_SCORE_RATIO = 1.25;

const args = parseArgs(process.argv.slice(2));
const command = process.argv[2];
const isMain = process.argv[1] ? import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href : false;

if (isMain) {
  try {
    if (command === "detect") {
      const photo = args.photo || process.argv[3];
      if (!photo) throw new Error("Použitie: node scripts/photo-crop.mjs detect --photo <subor>");
      console.log(JSON.stringify(await analyzePhotoCrop(photo), null, 2));
    } else if (command === "calibrate") {
      const folder = args.folder || process.argv[3];
      if (!folder) throw new Error("Použitie: node scripts/photo-crop.mjs calibrate --folder <Makleri> [--review <folder>]");
      console.log(JSON.stringify(await calibrateBrokerPhotos(folder, { reviewDir: args.review }), null, 2));
    } else {
      throw new Error("Použite príkaz detect alebo calibrate.");
    }
  } catch (error) {
    console.error(`FAIL ${error.message}`);
    process.exit(1);
  }
}

export async function analyzePhotoCrop(photoFile, options = {}) {
  const detected = await detectFaces(photoFile);
  const fallback = normalizePhotoPosition(options.fallback || "50% 50%");
  if (detected.status !== "AUTO") {
    return {
      status: "NEEDS_REVIEW",
      message: detected.message,
      image: detected.image,
      faces: detected.faces,
      face: detected.face,
      confidence: detected.confidence,
      photoPosition: fallback,
      photoPositionMode: "needs_review"
    };
  }
  const crop = calculateFaceObjectPosition({
    imageWidth: detected.image.width,
    imageHeight: detected.image.height,
    faceX: detected.face.x,
    faceY: detected.face.y,
    faceWidth: detected.face.width,
    faceHeight: detected.face.height,
    targetX: options.targetX ?? FACE_TARGET_X,
    targetY: options.targetY ?? FACE_TARGET_Y,
    containerAspectRatio: options.containerAspectRatio ?? 1
  });
  if (crop.x === 0 || crop.x === 100 || crop.y === 0 || crop.y === 100) {
    return {
      status: "NEEDS_REVIEW",
      message: "Tvár je príliš blízko okraja fotografie pre spoľahlivé automatické centrovanie bez zoomu. Skontrolujte výrez manuálne.",
      image: detected.image,
      faces: detected.faces,
      face: detected.face,
      confidence: detected.confidence,
      photoPosition: fallback,
      photoPositionMode: "needs_review",
      crop
    };
  }
  return {
    status: "AUTO",
    message: "Tvár nájdená.",
    image: detected.image,
    faces: detected.faces,
    face: detected.face,
    confidence: detected.confidence,
    photoPosition: crop.photoPosition,
    photoPositionMode: "auto",
    crop
  };
}

export async function detectFaces(photoFile) {
  const image = sharp(photoFile, { failOn: "none" }).rotate();
  const meta = await image.metadata();
  if (!meta.width || !meta.height) throw new Error(`Fotografia sa nedá načítať: ${photoFile}`);
  const scale = Math.min(1, MAX_DETECTION_WIDTH / meta.width);
  const width = Math.max(1, Math.round(meta.width * scale));
  const height = Math.max(1, Math.round(meta.height * scale));
  const { data, info } = await image
    .resize({ width, height, fit: "inside", withoutEnlargement: true })
    .removeAlpha()
    .raw()
    .toBuffer({ resolveWithObject: true });

  const mask = new Uint8Array(info.width * info.height);
  for (let y = 0; y < info.height; y += 1) {
    for (let x = 0; x < info.width; x += 1) {
      const index = (y * info.width + x) * info.channels;
      if (isSkinLike(data[index], data[index + 1], data[index + 2])) mask[y * info.width + x] = 1;
    }
  }

  const components = connectedComponents(mask, info.width, info.height)
    .map((component) => scoreComponent(component, info.width, info.height, scale))
    .filter((face) => face.areaRatio >= MIN_FACE_AREA_RATIO && face.areaRatio <= MAX_FACE_AREA_RATIO && face.confidence >= 0.42)
    .sort((a, b) => b.score - a.score);

  if (components.length === 0) {
    return {
      status: "NEEDS_REVIEW",
      message: "Tvár sa nepodarilo automaticky rozpoznať. Skontrolujte výrez manuálne.",
      image: { width: meta.width, height: meta.height },
      faces: [],
      face: null,
      confidence: 0
    };
  }

  if (components.length > 1 && components[1].score > 0 && components[0].score / components[1].score < REVIEW_SCORE_RATIO) {
    return {
      status: "NEEDS_REVIEW",
      message: "Fotografia obsahuje viac podobne významných tvárí. Skontrolujte výrez manuálne.",
      image: { width: meta.width, height: meta.height },
      faces: components,
      face: components[0],
      confidence: components[0].confidence
    };
  }

  return {
    status: "AUTO",
    message: "Tvár nájdená.",
    image: { width: meta.width, height: meta.height },
    faces: components,
    face: components[0],
    confidence: components[0].confidence
  };
}

export function calculateFaceObjectPosition(input) {
  const imageWidth = positiveNumber(input.imageWidth, "imageWidth");
  const imageHeight = positiveNumber(input.imageHeight, "imageHeight");
  const faceX = finiteNumber(input.faceX, "faceX");
  const faceY = finiteNumber(input.faceY, "faceY");
  const faceWidth = positiveNumber(input.faceWidth, "faceWidth");
  const faceHeight = positiveNumber(input.faceHeight, "faceHeight");
  const aspect = positiveNumber(input.containerAspectRatio ?? 1, "containerAspectRatio");
  const containerWidth = aspect >= 1 ? aspect : 1;
  const containerHeight = aspect >= 1 ? 1 : 1 / aspect;
  const targetX = clamp01(input.targetX ?? FACE_TARGET_X);
  const targetY = clamp01(input.targetY ?? FACE_TARGET_Y);
  const scale = Math.max(containerWidth / imageWidth, containerHeight / imageHeight);
  const renderedWidth = imageWidth * scale;
  const renderedHeight = imageHeight * scale;
  const faceCenterX = faceX + faceWidth / 2;
  const faceCenterY = faceY + faceHeight / 2;
  let x = solveObjectPosition(targetX * containerWidth, faceCenterX * scale, containerWidth, renderedWidth);
  let y = solveObjectPosition(targetY * containerHeight, faceCenterY * scale, containerHeight, renderedHeight);

  const box = simulateFace({ faceX, faceY, faceWidth, faceHeight, scale, x, y, containerWidth, containerHeight, renderedWidth, renderedHeight });
  if (box.top < 0.06 && renderedHeight > containerHeight) {
    y = clamp01(((0.06 * containerHeight) - faceY * scale) / (containerHeight - renderedHeight));
  }
  if (box.bottom > 0.96 && renderedHeight > containerHeight) {
    y = clamp01(((0.94 * containerHeight) - (faceY + faceHeight) * scale) / (containerHeight - renderedHeight));
  }

  const roundedX = roundPercent(x);
  const roundedY = roundPercent(y);
  return {
    x: roundedX,
    y: roundedY,
    photoPosition: `${formatPercent(roundedX)} ${formatPercent(roundedY)}`,
    targetX,
    targetY,
    containerAspectRatio: aspect
  };
}

export function normalizePhotoPosition(value) {
  const match = String(value || "").trim().match(/^(\d{1,3}(?:\.\d)?)%\s+(\d{1,3}(?:\.\d)?)%$/);
  if (!match) return "50% 50%";
  return `${formatPercent(clamp(Number(match[1]), 0, 100))} ${formatPercent(clamp(Number(match[2]), 0, 100))}`;
}

export async function calibrateBrokerPhotos(parentFolder, options = {}) {
  const parent = path.resolve(parentFolder);
  const stat = await fs.stat(parent).catch(() => null);
  if (!stat?.isDirectory()) throw new Error(`Nadradený priečinok neexistuje: ${parent}`);
  const entries = (await fs.readdir(parent, { withFileTypes: true }))
    .filter((entry) => entry.isDirectory() && !entry.name.startsWith("."))
    .sort((a, b) => a.name.localeCompare(b.name, "sk"));
  const brokers = [];
  for (const entry of entries) {
    const folder = path.join(parent, entry.name);
    try {
      brokers.push(await calibrateBrokerFolder(folder));
    } catch (error) {
      brokers.push({
        folder,
        displayName: entry.name,
        slug: "",
        currentPosition: "50% 50%",
        suggestedPosition: "50% 50%",
        confidence: 0,
        mode: "NEEDS_REVIEW",
        recommendation: "NEEDS_REVIEW",
        status: "FAIL",
        detail: error.message
      });
    }
  }
  let reviewFile = "";
  if (options.reviewDir) reviewFile = await writePhotoReview(options.reviewDir, brokers);
  return {
    status: "PASS",
    folder: parent,
    total: brokers.length,
    autoChange: brokers.filter((item) => item.recommendation === "AUTO_CHANGE").length,
    keep: brokers.filter((item) => item.recommendation === "KEEP").length,
    manualKeep: brokers.filter((item) => item.recommendation === "MANUAL_KEEP").length,
    needsReview: brokers.filter((item) => item.recommendation === "NEEDS_REVIEW").length,
    reviewFile,
    brokers
  };
}

async function calibrateBrokerFolder(folder) {
  const files = (await fs.readdir(folder, { withFileTypes: true })).filter((entry) => entry.isFile()).map((entry) => entry.name);
  const vcfs = files.filter((file) => /\.vcf$/i.test(file));
  const photos = files.filter((file) => /\.(jpe?g|png)$/i.test(file));
  if (vcfs.length !== 1) throw new Error(`Priečinok musí obsahovať presne jeden VCF súbor. Nájdené: ${vcfs.length}`);
  if (photos.length !== 1) throw new Error(`Priečinok musí obsahovať presne jednu fotografiu JPG, JPEG alebo PNG. Nájdené: ${photos.length}`);
  const vcfFile = path.join(folder, vcfs[0]);
  const photoFile = path.join(folder, photos[0]);
  const brokerJsonFile = path.join(folder, "broker.json");
  const parsed = parseVCard(await fs.readFile(vcfFile, "utf8"));
  const overrides = await readOptionalJson(brokerJsonFile);
  const displayName = overrides.displayName || parsed.displayName || path.basename(folder);
  const slug = overrides.slug || slugify(displayName);
  const currentPosition = normalizePhotoPosition(overrides.photoPosition || "50% 50%");
  const explicitManual = String(overrides.photoPositionMode || "").toLowerCase() === "manual" || Boolean(overrides.photoPosition);
  const analysis = await analyzePhotoCrop(photoFile, { fallback: currentPosition });
  const photoHash = await fileSha256(photoFile);
  const brokerFingerprint = await createSourceFingerprint({ folder, vcfFile, brokerJsonFile, currentPosition, slug, displayName });
  const suggestedPosition = analysis.photoPosition;
  const recommendation = analysis.status !== "AUTO"
    ? "NEEDS_REVIEW"
    : explicitManual
      ? "MANUAL_KEEP"
      : currentPosition === suggestedPosition
        ? "KEEP"
        : "AUTO_CHANGE";
  return {
    folder,
    displayName,
    slug,
    photoFile,
    currentPosition,
    suggestedPosition,
    confidence: analysis.confidence,
    mode: explicitManual ? "MANUAL" : analysis.photoPositionMode.toUpperCase(),
    recommendation,
    status: analysis.status,
    detail: analysis.message,
    face: analysis.face,
    image: analysis.image,
    brokerFingerprint,
    photoHash
  };
}

async function writePhotoReview(reviewDir, brokers) {
  const outDir = path.resolve(reviewDir);
  await fs.mkdir(outDir, { recursive: true });
  await fs.rm(path.join(outDir, "assets"), { recursive: true, force: true });
  await fs.mkdir(path.join(outDir, "assets"), { recursive: true });
  const cards = [];
  for (const broker of brokers) {
    const safeSlug = broker.slug || slugify(broker.displayName) || `broker-${cards.length + 1}`;
    let imageName = "";
    if (broker.photoFile) {
      imageName = `${safeSlug}.jpg`;
      await sharp(broker.photoFile).rotate().jpeg({ quality: 88, mozjpeg: true }).toFile(path.join(outDir, "assets", imageName));
    }
    cards.push(renderReviewCard(broker, imageName));
  }
  const file = path.join(outDir, "index.html");
  await fs.writeFile(file, reviewHtml(cards), "utf8");
  return file;
}

function reviewHtml(cards) {
  return `<!doctype html>
<html lang="sk"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>WFM Photo Calibration Review</title>
<style>body{margin:0;background:#071d31;color:#fff;font-family:Segoe UI,Arial,sans-serif}main{max-width:1200px;margin:0 auto;padding:24px}h1{margin:0 0 18px;font-size:28px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(270px,1fr));gap:16px}.card{border:1px solid rgba(255,255,255,.14);background:#0b253d;border-radius:8px;padding:14px}.name{font-weight:700;margin-bottom:10px}.pair{display:grid;grid-template-columns:1fr 1fr;gap:10px}.avatar{width:112px;height:112px;border-radius:50%;object-fit:cover;border:3px solid #23a8a0;background:#061626}.label{font-size:12px;color:#c9d8e6;margin:6px 0 3px}.meta{font-size:13px;color:#d8e7f3;line-height:1.45;margin-top:10px}.badge{display:inline-block;padding:2px 7px;border-radius:999px;background:#23a8a0;color:#052238;font-weight:700}</style>
</head><body><main><h1>WFM Photo Calibration Review</h1><div class="grid">${cards.join("\n")}</div></main></body></html>
`;
}

function renderReviewCard(broker, imageName) {
  const src = imageName ? `assets/${imageName}` : "";
  const imgCurrent = src ? `<img class="avatar" src="${src}" style="object-position:${escapeHtml(broker.currentPosition)}" alt="">` : "";
  const imgSuggested = src ? `<img class="avatar" src="${src}" style="object-position:${escapeHtml(broker.suggestedPosition)}" alt="">` : "";
  return `<section class="card"><div class="name">${escapeHtml(broker.displayName)} <span class="badge">${escapeHtml(broker.recommendation)}</span></div><div class="pair"><div><div class="label">CURRENT</div>${imgCurrent}</div><div><div class="label">SUGGESTED</div>${imgSuggested}</div></div><div class="meta">Slug: ${escapeHtml(broker.slug)}<br>Current: ${escapeHtml(broker.currentPosition)}<br>Suggested: ${escapeHtml(broker.suggestedPosition)}<br>Confidence: ${Math.round((broker.confidence || 0) * 100)} %<br>Mode: ${escapeHtml(broker.mode)}<br>Status: ${escapeHtml(broker.status)}<br>${escapeHtml(broker.detail || "")}</div></section>`;
}

function connectedComponents(mask, width, height) {
  const seen = new Uint8Array(mask.length);
  const components = [];
  const queue = [];
  for (let i = 0; i < mask.length; i += 1) {
    if (!mask[i] || seen[i]) continue;
    let minX = width;
    let minY = height;
    let maxX = 0;
    let maxY = 0;
    let count = 0;
    queue.length = 0;
    queue.push(i);
    seen[i] = 1;
    for (let q = 0; q < queue.length; q += 1) {
      const current = queue[q];
      const x = current % width;
      const y = Math.floor(current / width);
      minX = Math.min(minX, x);
      minY = Math.min(minY, y);
      maxX = Math.max(maxX, x);
      maxY = Math.max(maxY, y);
      count += 1;
      if (x > 0) pushNeighbor(queue, seen, mask, current - 1);
      if (x + 1 < width) pushNeighbor(queue, seen, mask, current + 1);
      if (y > 0) pushNeighbor(queue, seen, mask, current - width);
      if (y + 1 < height) pushNeighbor(queue, seen, mask, current + width);
    }
    components.push({ minX, minY, maxX, maxY, count });
  }
  return components;
}

function pushNeighbor(queue, seen, mask, index) {
  if (mask[index] && !seen[index]) {
    seen[index] = 1;
    queue.push(index);
  }
}

function scoreComponent(component, width, height, scale) {
  const boxWidth = component.maxX - component.minX + 1;
  const boxHeight = component.maxY - component.minY + 1;
  const areaRatio = component.count / (width * height);
  const aspect = boxWidth / boxHeight;
  const aspectScore = clamp01(1 - Math.abs(aspect - 0.78) / 0.75);
  const centerX = (component.minX + boxWidth / 2) / width;
  const centerY = (component.minY + boxHeight / 2) / height;
  const centerDistance = Math.hypot(centerX - 0.5, centerY - 0.42);
  const centerScore = clamp01(1 - centerDistance / 0.72);
  const sizeScore = clamp01(areaRatio / 0.08);
  const confidence = clamp01(0.28 + aspectScore * 0.28 + centerScore * 0.22 + sizeScore * 0.22);
  const score = component.count * (0.55 + confidence) * (0.7 + centerScore);
  return {
    x: component.minX / scale,
    y: component.minY / scale,
    width: boxWidth / scale,
    height: boxHeight / scale,
    faceCenterX: (component.minX + boxWidth / 2) / scale,
    faceCenterY: (component.minY + boxHeight / 2) / scale,
    confidence,
    score,
    areaRatio
  };
}

function isSkinLike(r, g, b) {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const rgbRule = r > 70 && g > 40 && b > 25 && max - min > 18 && Math.abs(r - g) > 8 && r > g && r > b;
  const y = 0.299 * r + 0.587 * g + 0.114 * b;
  const cb = 128 - 0.168736 * r - 0.331264 * g + 0.5 * b;
  const cr = 128 + 0.5 * r - 0.418688 * g - 0.081312 * b;
  return rgbRule || (y > 55 && cb >= 77 && cb <= 135 && cr >= 133 && cr <= 180);
}

function solveObjectPosition(target, faceCenter, container, rendered) {
  if (Math.abs(container - rendered) < 1e-9) return clamp01(target / container);
  return clamp01((target - faceCenter) / (container - rendered));
}

function simulateFace({ faceX, faceY, faceWidth, faceHeight, scale, x, y, containerWidth, containerHeight, renderedWidth, renderedHeight }) {
  const offsetX = (containerWidth - renderedWidth) * x;
  const offsetY = (containerHeight - renderedHeight) * y;
  return {
    top: (faceY * scale + offsetY) / containerHeight,
    bottom: ((faceY + faceHeight) * scale + offsetY) / containerHeight
  };
}

function finiteNumber(value, name) {
  const number = Number(value);
  if (!Number.isFinite(number)) throw new Error(`${name} musí byť číslo.`);
  return number;
}

function positiveNumber(value, name) {
  const number = finiteNumber(value, name);
  if (number <= 0) throw new Error(`${name} musí byť kladné číslo.`);
  return number;
}

function roundPercent(value) {
  return clamp(Math.round(value * 1000) / 10, 0, 100);
}

function formatPercent(value) {
  return Number.isInteger(value) ? `${value}%` : `${value.toFixed(1)}%`;
}

function clamp01(value) {
  return clamp(Number(value), 0, 1);
}

function clamp(value, min, max) {
  if (!Number.isFinite(value)) return min;
  return Math.min(max, Math.max(min, value));
}

async function fileSha256(file) {
  return crypto.createHash("sha256").update(await fs.readFile(file)).digest("hex");
}

async function createSourceFingerprint({ folder, vcfFile, brokerJsonFile, currentPosition, slug, displayName }) {
  const brokerJsonHash = await fileSha256(brokerJsonFile).catch(() => "");
  const vcfHash = await fileSha256(vcfFile).catch(() => "");
  return crypto.createHash("sha256").update(JSON.stringify({
    folderName: path.basename(folder),
    slug,
    displayName,
    currentPosition,
    brokerJsonHash,
    vcfHash
  })).digest("hex");
}
async function readOptionalJson(file) {
  try {
    return JSON.parse(await fs.readFile(file, "utf8"));
  } catch {
    return {};
  }
}

function escapeHtml(value) {
  return String(value ?? "").replace(/[&<>"']/g, (char) => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
    "'": "&#39;"
  })[char]);
}

