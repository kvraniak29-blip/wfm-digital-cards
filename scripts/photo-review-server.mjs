import crypto from "node:crypto";
import fs from "node:fs/promises";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { calibrateBrokerPhotos, normalizePhotoPosition } from "./photo-crop.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const projectRoot = path.resolve(__dirname, "..");
const DEFAULT_HOST = "127.0.0.1";
const DEFAULT_PORT = 4174;
const REVIEW_VERSION = 1;
const DECISIONS = new Set(["KEEP", "APPLY_SUGGESTED", "MANUAL_ADJUST"]);

const args = parseArgs(process.argv.slice(2));
const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMain) {
  startPhotoReviewServer({
    folder: args.folder,
    reviewDir: args.review || path.join(projectRoot, "outputs", "photo-review"),
    host: args.host || DEFAULT_HOST,
    port: Number(args.port || DEFAULT_PORT),
    resultFile: args["result-file"]
  }).catch((error) => {
    console.error(`FAIL ${error.message}`);
    process.exit(1);
  });
}

export async function startPhotoReviewServer(options = {}) {
  const folder = options.folder ? path.resolve(options.folder) : "";
  if (!folder) throw new Error("Použitie: node scripts/photo-review-server.mjs --folder <Makleri> [--port 4174]");
  const host = options.host || DEFAULT_HOST;
  if (host !== DEFAULT_HOST) throw new Error("Photo review server smie počúvať iba na 127.0.0.1.");
  const reviewDir = path.resolve(options.reviewDir || path.join(projectRoot, "outputs", "photo-review"));
  await fs.mkdir(reviewDir, { recursive: true });
  const report = await buildReviewReport(folder, reviewDir);
  const stateFile = path.join(reviewDir, "review-state.json");
  const approvedFile = path.join(reviewDir, "approved-calibration.json");
  let state = await loadReviewState(stateFile, report);
  await saveReviewState(stateFile, state);

  const server = http.createServer(async (req, res) => {
    try {
      const requestUrl = new URL(req.url || "/", `http://${host}`);
      if (req.method === "GET" && (requestUrl.pathname === "/" || requestUrl.pathname === "/photo-review/" || requestUrl.pathname === "/photo-review")) {
        sendHtml(res, editorHtml());
        return;
      }
      if (req.method === "GET" && requestUrl.pathname === "/api/review") {
        state = await loadReviewState(stateFile, report);
        sendJson(res, { status: "PASS", report, state, paths: { reviewState: stateFile, approvedCalibration: approvedFile } });
        return;
      }
      if (req.method === "POST" && requestUrl.pathname === "/api/state") {
        const body = await readJsonBody(req);
        state = sanitizeReviewState(body?.state || body, report);
        await saveReviewState(stateFile, state);
        sendJson(res, { status: "PASS", approved: countApproved(state), total: report.brokers.length });
        return;
      }
      if (req.method === "POST" && requestUrl.pathname === "/api/complete") {
        state = await loadReviewState(stateFile, report);
        const fresh = await assertFreshReview(report);
        if (!fresh.ok) {
          sendJson(res, { status: "FAIL", code: "STALE_REVIEW", stale: fresh.stale }, 409);
          return;
        }
        if (!canFinalizeReview(state, report)) {
          sendJson(res, { status: "FAIL", code: "INCOMPLETE_REVIEW", approved: countApproved(state), total: report.brokers.length }, 409);
          return;
        }
        const approved = createApprovedCalibration(state, report, new Date().toISOString());
        await fs.writeFile(approvedFile, `${JSON.stringify(approved, null, 2)}\n`, "utf8");
        sendJson(res, { status: "PASS", file: approvedFile, approved });
        return;
      }
      if (req.method === "GET" && requestUrl.pathname.startsWith("/photo/")) {
        const slug = decodeURIComponent(requestUrl.pathname.slice("/photo/".length));
        const broker = report.brokers.find((item) => item.slug === slug);
        if (!broker?.photoFile) throw Object.assign(new Error("Fotografia neexistuje."), { statusCode: 404 });
        await sendFile(res, broker.photoFile);
        return;
      }
      sendText(res, "Not found", 404);
    } catch (error) {
      sendJson(res, { status: "FAIL", message: error.message }, error.statusCode || 500);
    }
  });

  const port = await listenOnFreePort(server, host, Number(options.port || DEFAULT_PORT));
  const url = `http://${host}:${port}/photo-review/`;
  if (options.resultFile) {
    await fs.mkdir(path.dirname(path.resolve(options.resultFile)), { recursive: true });
    await fs.writeFile(path.resolve(options.resultFile), `${JSON.stringify({ status: "PASS", url, pid: process.pid, reviewDir, total: report.brokers.length }, null, 2)}\n`, "utf8");
  }
  console.log(`PASS Photo review server: ${url}`);
  return { server, url, report, stateFile, approvedFile };
}

export async function buildReviewReport(folder, reviewDir = path.join(projectRoot, "outputs", "photo-review")) {
  const calibration = await calibrateBrokerPhotos(folder);
  const brokers = calibration.brokers.map((broker) => ({
    displayName: broker.displayName,
    slug: broker.slug,
    photoFile: broker.photoFile,
    currentPosition: normalizePhotoPosition(broker.currentPosition),
    suggestedPosition: normalizePhotoPosition(broker.suggestedPosition),
    confidence: broker.confidence || 0,
    mode: broker.mode || "NEEDS_REVIEW",
    recommendation: broker.recommendation || "NEEDS_REVIEW",
    status: broker.status || "NEEDS_REVIEW",
    detail: broker.detail || "",
    face: broker.face || null,
    image: broker.image || null,
    brokerFingerprint: broker.brokerFingerprint || "",
    photoHash: broker.photoHash || ""
  }));
  const report = {
    version: REVIEW_VERSION,
    status: "PASS",
    generatedAt: new Date().toISOString(),
    folder: path.resolve(folder),
    reviewDir: path.resolve(reviewDir),
    total: brokers.length,
    brokers
  };
  await fs.mkdir(report.reviewDir, { recursive: true });
  await fs.writeFile(path.join(report.reviewDir, "calibration-report.json"), `${JSON.stringify(redactLocalPaths(report), null, 2)}\n`, "utf8");
  return report;
}

export function createInitialReviewState(report) {
  return {
    version: REVIEW_VERSION,
    reportFingerprint: createReportFingerprint(report),
    updatedAt: new Date().toISOString(),
    brokers: report.brokers.map((broker) => initialBrokerState(broker))
  };
}

export function sanitizeReviewState(input, report) {
  const initial = createInitialReviewState(report);
  const bySlug = new Map(Array.isArray(input?.brokers) ? input.brokers.map((item) => [item?.slug, item]) : []);
  return {
    ...initial,
    updatedAt: new Date().toISOString(),
    brokers: report.brokers.map((broker) => {
      const saved = bySlug.get(broker.slug);
      if (!saved) return initialBrokerState(broker);
      const current = normalizePhotoPosition(saved.current || broker.currentPosition);
      const suggested = normalizePhotoPosition(saved.suggested || broker.suggestedPosition);
      const final = normalizePhotoPosition(saved.final || initialBrokerState(broker).final);
      const decision = DECISIONS.has(saved.decision) ? saved.decision : initialBrokerState(broker).decision;
      const approved = Boolean(saved.approved) && saved.brokerFingerprint === broker.brokerFingerprint && saved.photoHash === broker.photoHash;
      return {
        slug: broker.slug,
        current,
        suggested,
        final,
        decision,
        approved,
        brokerFingerprint: broker.brokerFingerprint,
        photoHash: broker.photoHash
      };
    })
  };
}

export async function loadReviewState(file, report) {
  try {
    const parsed = JSON.parse(await fs.readFile(file, "utf8"));
    return sanitizeReviewState(parsed, report);
  } catch {
    return createInitialReviewState(report);
  }
}

export async function saveReviewState(file, state) {
  await fs.mkdir(path.dirname(file), { recursive: true });
  await fs.writeFile(file, `${JSON.stringify(state, null, 2)}\n`, "utf8");
}

export function setDecision(state, slug, decision) {
  const item = state.brokers.find((entry) => entry.slug === slug);
  if (!item || !DECISIONS.has(decision)) return state;
  if (decision === "KEEP") item.final = item.current;
  if (decision === "APPLY_SUGGESTED") item.final = item.suggested;
  item.decision = decision;
  item.approved = false;
  state.updatedAt = new Date().toISOString();
  return state;
}

export function setManualPosition(state, slug, x, y) {
  const item = state.brokers.find((entry) => entry.slug === slug);
  if (!item) return state;
  item.final = `${formatSliderValue(x)}% ${formatSliderValue(y)}%`;
  item.decision = "MANUAL_ADJUST";
  item.approved = false;
  state.updatedAt = new Date().toISOString();
  return state;
}

export function approveBroker(state, slug) {
  const item = state.brokers.find((entry) => entry.slug === slug);
  if (item) {
    item.approved = true;
    state.updatedAt = new Date().toISOString();
  }
  return state;
}

export function canFinalizeReview(state, report) {
  return report.brokers.length > 0 && countApproved(state) === report.brokers.length;
}

export function createApprovedCalibration(state, report, approvedAt) {
  if (!canFinalizeReview(state, report)) throw new Error("Review nie je kompletne schválený.");
  return {
    status: "APPROVED",
    version: REVIEW_VERSION,
    approvedAt,
    reportFingerprint: createReportFingerprint(report),
    brokers: report.brokers.map((broker) => {
      const item = state.brokers.find((entry) => entry.slug === broker.slug);
      return {
        slug: broker.slug,
        photoPosition: normalizePhotoPosition(item.final),
        decision: item.decision,
        brokerFingerprint: broker.brokerFingerprint,
        photoHash: broker.photoHash
      };
    })
  };
}

export async function assertFreshReview(report) {
  const stale = [];
  for (const broker of report.brokers) {
    if (!broker.photoFile) continue;
    const photoHash = await fileSha256(broker.photoFile).catch(() => "");
    if (photoHash !== broker.photoHash) stale.push({ slug: broker.slug, field: "photoHash", expected: broker.photoHash, current: photoHash });
  }
  return { ok: stale.length === 0, stale };
}

function initialBrokerState(broker) {
  const useSuggested = broker.recommendation === "AUTO_CHANGE";
  return {
    slug: broker.slug,
    current: normalizePhotoPosition(broker.currentPosition),
    suggested: normalizePhotoPosition(broker.suggestedPosition),
    final: normalizePhotoPosition(useSuggested ? broker.suggestedPosition : broker.currentPosition),
    decision: useSuggested ? "APPLY_SUGGESTED" : "KEEP",
    approved: false,
    brokerFingerprint: broker.brokerFingerprint,
    photoHash: broker.photoHash
  };
}

function countApproved(state) {
  return state.brokers.filter((item) => item.approved).length;
}

function createReportFingerprint(report) {
  const payload = report.brokers.map((broker) => ({ slug: broker.slug, current: broker.currentPosition, suggested: broker.suggestedPosition, brokerFingerprint: broker.brokerFingerprint, photoHash: broker.photoHash }));
  return crypto.createHash("sha256").update(JSON.stringify(payload)).digest("hex");
}

function formatSliderValue(value) {
  const number = Math.min(100, Math.max(0, Number(value)));
  return Number.isInteger(number) ? String(number) : number.toFixed(1).replace(/\.0$/, "");
}

async function fileSha256(file) {
  return crypto.createHash("sha256").update(await fs.readFile(file)).digest("hex");
}

function redactLocalPaths(report) {
  return {
    ...report,
    brokers: report.brokers.map((broker) => ({ ...broker, photoFile: broker.photoFile ? path.basename(broker.photoFile) : "" }))
  };
}

function editorHtml() {
  return `<!doctype html><html lang="sk"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>WFM Photo Calibration Editor</title><style>${EDITOR_CSS}</style></head><body><div id="app">Načítavam editor...</div><script>${CLIENT_JS}</script></body></html>`;
}

const EDITOR_CSS = `
:root{color-scheme:dark;--bg:#061827;--panel:#0b253d;--panel2:#0e304d;--line:rgba(255,255,255,.14);--text:#f6fbff;--muted:#bed0dd;--accent:#27c4b8;--warn:#f2b84b;--bad:#ff6b6b;--ok:#70e08c}*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font-family:Segoe UI,Arial,sans-serif}.topbar{position:sticky;top:0;z-index:10;background:rgba(6,24,39,.96);border-bottom:1px solid var(--line);padding:14px 20px;box-shadow:0 8px 24px rgba(0,0,0,.28)}.topline{display:flex;gap:16px;align-items:center;justify-content:space-between;flex-wrap:wrap}.title{font-size:20px;font-weight:700}.progress{font-weight:700;color:var(--accent)}.filters{display:flex;gap:8px;flex-wrap:wrap;margin-top:10px}.filters button,.finish,.card button,.modal button{border:1px solid var(--line);background:#102f49;color:var(--text);border-radius:6px;padding:9px 11px;cursor:pointer}.filters button.active,.card button.active{background:var(--accent);color:#052238;font-weight:700}.finish:disabled{opacity:.45;cursor:not-allowed}.save{color:var(--muted);font-size:13px}.wrap{max-width:1540px;margin:0 auto;padding:20px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(330px,1fr));gap:16px}.card{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:14px;box-shadow:0 12px 34px rgba(0,0,0,.22)}.card.needs{border-color:rgba(242,184,75,.78)}.head{display:flex;justify-content:space-between;gap:10px;align-items:flex-start}.name{font-weight:800}.slug{font-size:12px;color:var(--muted);margin-top:3px}.badges{display:flex;gap:6px;flex-wrap:wrap;justify-content:flex-end}.badge{font-size:11px;border-radius:999px;padding:3px 7px;background:#173a58;color:#d9edf7;font-weight:700}.badge.warn{background:var(--warn);color:#201400}.badge.ok{background:var(--ok);color:#062312}.badge.pending{background:#2c4157}.previews{display:grid;grid-template-columns:repeat(3,1fr);gap:10px;margin:14px 0}.preview{text-align:center}.label{font-size:11px;color:var(--muted);font-weight:800;margin-bottom:6px}.avatar{width:100px;height:100px;max-width:100%;border-radius:50%;object-fit:cover;border:3px solid var(--accent);background:#04111d;cursor:pointer}.final .avatar{border-color:#fff}.meta{font-size:12px;color:var(--muted);line-height:1.45}.hint{font-size:12px;color:#dbeaf4;margin:8px 0;min-height:34px}.slider{display:grid;grid-template-columns:92px 1fr 52px;gap:8px;align-items:center;margin:8px 0}.slider input{width:100%;accent-color:var(--accent)}.actions{display:grid;grid-template-columns:repeat(3,1fr);gap:7px;margin:12px 0}.approve{width:100%;font-weight:800}.approve.done{background:var(--ok);color:#062312}.modalBg{position:fixed;inset:0;background:rgba(0,0,0,.72);z-index:30;display:none;align-items:center;justify-content:center;padding:20px}.modal{width:min(1120px,100%);max-height:92vh;overflow:auto;background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:18px}.modalTop{display:flex;justify-content:space-between;gap:12px;align-items:center;margin-bottom:14px}.modalViews{display:grid;grid-template-columns:repeat(3,1fr);gap:18px}.modal .avatar{width:220px;height:220px}.whole{display:none;position:relative}.whole img{max-width:100%;max-height:460px;border-radius:6px}.faceBox{position:absolute;border:2px solid var(--warn);pointer-events:none}.target{position:absolute;width:10px;height:10px;border-radius:50%;background:var(--accent);transform:translate(-50%,-50%)}@media(max-width:760px){.grid{grid-template-columns:1fr}.modalViews{grid-template-columns:1fr}.actions{grid-template-columns:1fr}.topline{align-items:flex-start}.avatar{width:92px;height:92px}}`;

const CLIENT_JS = `
let report=null;let state=null;let filter='all';let saveTimer=null;let modalSlug=null;let viewMode='circle';
const app=document.getElementById('app');
function posParts(pos){const m=String(pos||'50% 50%').match(/([0-9.]+)%\\s+([0-9.]+)%/);return m?[Number(m[1]),Number(m[2])]:[50,50];}
function esc(s){return String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
function broker(slug){return report.brokers.find(b=>b.slug===slug)}
function item(slug){return state.brokers.find(b=>b.slug===slug)}
function approvedCount(){return state.brokers.filter(b=>b.approved).length}
function filtered(){return report.brokers.filter(b=>{const i=item(b.slug);if(filter==='all')return true;if(filter==='unresolved')return !i.approved;if(filter==='approved')return i.approved;return b.recommendation===filter;});}
async function load(){const r=await fetch('/api/review');const j=await r.json();if(j.status!=='PASS')throw new Error(j.message||'Load failed');report=j.report;state=j.state;render();}
function render(){app.innerHTML='<header class="topbar"><div class="topline"><div><div class="title">WFM Photo Calibration Editor</div><div class="save" id="saveStatus">Pripravené</div></div><div class="progress">Schválené: '+approvedCount()+' / '+report.total+' &nbsp; Zostáva: '+(report.total-approvedCount())+'</div><button class="finish" id="finish" '+(approvedCount()===report.total?'':'disabled')+'>Dokončiť kontrolu fotografií</button></div><div class="filters">'+filterButton('all','Všetci')+filterButton('unresolved','Nevyriešené')+filterButton('NEEDS_REVIEW','NEEDS_REVIEW')+filterButton('AUTO_CHANGE','AUTO_CHANGE')+filterButton('MANUAL_KEEP','MANUAL_KEEP')+filterButton('approved','Schválené')+'</div></header><main class="wrap"><div class="grid">'+filtered().map(cardHtml).join('')+'</div></main><div class="modalBg" id="modalBg"></div>';bind();}
function filterButton(id,label){return '<button data-filter="'+id+'" class="'+(filter===id?'active':'')+'">'+label+'</button>'}
function cardHtml(b){const i=item(b.slug);const p=posParts(i.final);const needs=b.recommendation==='NEEDS_REVIEW';const manual=b.recommendation==='MANUAL_KEEP';const auto=b.recommendation==='AUTO_CHANGE';return '<section class="card '+(needs?'needs':'')+'" data-slug="'+esc(b.slug)+'"><div class="head"><div><div class="name">'+esc(b.displayName)+'</div><div class="slug">'+esc(b.slug)+'</div></div><div class="badges"><span class="badge '+(needs?'warn':'')+'">'+esc(b.recommendation)+'</span><span class="badge '+(i.approved?'ok':'pending')+'">'+(i.approved?'SCHVÁLENÉ':'PENDING')+'</span></div></div><div class="previews">'+preview(b,'CURRENT',i.current,'')+preview(b,'SUGGESTED',i.suggested,'')+preview(b,'FINAL',i.final,'final')+'</div><div class="meta">Current: '+esc(i.current)+'<br>Suggested: '+esc(i.suggested)+'<br>Final: <strong>'+esc(i.final)+'</strong><br>Confidence: '+Math.round((b.confidence||0)*100)+' %</div><div class="hint">'+(needs?'VYŽADUJE KONTROLU. ':manual?'Existuje manuálne nastavenie. Automatický návrh ho neprepíše bez vášho rozhodnutia. ':auto?'NAVRHOVANÉ - ešte neschválené. ':'')+esc(b.detail||'')+'</div>'+sliders(b.slug,p[0],p[1])+'<div class="actions"><button data-decision="KEEP" class="'+(i.decision==='KEEP'?'active':'')+'">Ponechať aktuálne</button><button data-decision="APPLY_SUGGESTED" class="'+(i.decision==='APPLY_SUGGESTED'?'active':'')+'">Použiť návrh</button><button data-decision="MANUAL_ADJUST" class="'+(i.decision==='MANUAL_ADJUST'?'active':'')+'">Ručne upraviť</button></div><button class="approve '+(i.approved?'done':'')+'" data-approve="1">'+(i.approved?'✓ SCHVÁLENÉ':'Schváliť')+'</button></section>'}
function preview(b,label,pos,cls){return '<div class="preview '+cls+'"><div class="label">'+label+'</div><img class="avatar" data-open="'+esc(b.slug)+'" src="/photo/'+encodeURIComponent(b.slug)+'" style="object-fit:cover;object-position:'+esc(pos)+'" alt="'+esc(label+' '+b.displayName)+'"></div>'}
function sliders(slug,x,y){return '<div class="slider"><label>Horizontálne</label><input data-axis="x" data-slug="'+esc(slug)+'" type="range" min="0" max="100" step="0.5" value="'+x+'"><span data-value="x">'+x+'%</span></div><div class="slider"><label>Vertikálne</label><input data-axis="y" data-slug="'+esc(slug)+'" type="range" min="0" max="100" step="0.5" value="'+y+'"><span data-value="y">'+y+'%</span></div>'}
function bind(){document.querySelectorAll('[data-filter]').forEach(b=>b.onclick=()=>{filter=b.dataset.filter;render()});document.querySelectorAll('[data-decision]').forEach(b=>b.onclick=()=>{const slug=b.closest('.card').dataset.slug;decision(slug,b.dataset.decision)});document.querySelectorAll('[data-approve]').forEach(b=>b.onclick=()=>{const i=item(b.closest('.card').dataset.slug);i.approved=true;queueSave();render()});document.querySelectorAll('input[type=range]').forEach(input=>input.oninput=()=>manual(input.dataset.slug));document.querySelectorAll('[data-open]').forEach(img=>img.onclick=()=>openModal(img.dataset.open));document.getElementById('finish').onclick=finish;const bg=document.getElementById('modalBg');bg.onclick=e=>{if(e.target===bg){modalSlug=null;render()}};if(modalSlug)drawModal();}
function decision(slug,d){const i=item(slug);if(d==='KEEP')i.final=i.current;if(d==='APPLY_SUGGESTED')i.final=i.suggested;i.decision=d;i.approved=false;queueSave();render();}
function manual(slug){const xs=document.querySelector('input[data-slug="'+CSS.escape(slug)+'"][data-axis="x"]');const ys=document.querySelector('input[data-slug="'+CSS.escape(slug)+'"][data-axis="y"]');const i=item(slug);i.final=Number(xs.value).toString().replace(/\\.0$/,'')+'% '+Number(ys.value).toString().replace(/\\.0$/,'')+'%';i.decision='MANUAL_ADJUST';i.approved=false;document.querySelectorAll('[data-value="x"]').forEach(v=>{if(v.closest('.card')?.dataset.slug===slug)v.textContent=xs.value+'%'});document.querySelectorAll('[data-value="y"]').forEach(v=>{if(v.closest('.card')?.dataset.slug===slug)v.textContent=ys.value+'%'});document.querySelectorAll('.card[data-slug="'+CSS.escape(slug)+'"] .final .avatar').forEach(img=>img.style.objectPosition=i.final);queueSave();}
function queueSave(){const s=document.getElementById('saveStatus');if(s)s.textContent='Ukladám...';clearTimeout(saveTimer);saveTimer=setTimeout(save,400)}
async function save(){try{const r=await fetch('/api/state',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({state})});if(!r.ok)throw new Error(await r.text());document.getElementById('saveStatus').textContent='Uložené'}catch(e){document.getElementById('saveStatus').textContent='Chyba pri ukladaní'}}
function openModal(slug){modalSlug=slug;render()}
function drawModal(){const b=broker(modalSlug),i=item(modalSlug),p=posParts(i.final);const bg=document.getElementById('modalBg');bg.style.display='flex';bg.innerHTML='<div class="modal"><div class="modalTop"><div><strong>'+esc(b.displayName)+'</strong><div class="slug">'+esc(b.slug)+'</div></div><div><button id="circleMode">Kruhový výrez</button> <button id="wholeMode">Celá fotografia</button> <button id="closeModal">Zavrieť</button></div></div><div class="modalViews" id="modalViews">'+preview(b,'CURRENT',i.current,'')+preview(b,'SUGGESTED',i.suggested,'')+preview(b,'FINAL',i.final,'final')+'</div><div class="whole" id="whole"><img src="/photo/'+encodeURIComponent(b.slug)+'" alt="Celá fotografia"><div id="faceBox" class="faceBox"></div><div id="target" class="target"></div></div>'+sliders(b.slug,p[0],p[1])+'</div>';document.getElementById('closeModal').onclick=()=>{modalSlug=null;render()};document.getElementById('circleMode').onclick=()=>{viewMode='circle';drawModal()};document.getElementById('wholeMode').onclick=()=>{viewMode='whole';drawModal()};bg.querySelectorAll('input[type=range]').forEach(input=>input.oninput=()=>{manual(input.dataset.slug);modalSlug=input.dataset.slug;drawModal()});if(viewMode==='whole'){document.getElementById('modalViews').style.display='none';document.getElementById('whole').style.display='block';setTimeout(()=>drawDebug(b),50)}}
function drawDebug(b){if(!b.face||!b.image)return;const whole=document.getElementById('whole'),img=whole.querySelector('img'),box=document.getElementById('faceBox'),target=document.getElementById('target');const sx=img.clientWidth/b.image.width,sy=img.clientHeight/b.image.height;box.style.left=(b.face.x*sx)+'px';box.style.top=(b.face.y*sy)+'px';box.style.width=(b.face.width*sx)+'px';box.style.height=(b.face.height*sy)+'px';target.style.left=(img.clientWidth*.5)+'px';target.style.top=(img.clientHeight*.45)+'px'}
async function finish(){if(approvedCount()!==report.total)return;const keep=state.brokers.filter(b=>b.decision==='KEEP').length,sug=state.brokers.filter(b=>b.decision==='APPLY_SUGGESTED').length,man=state.brokers.filter(b=>b.decision==='MANUAL_ADJUST').length;if(!confirm('Kalibrácia fotografií\\n\\nPonechať aktuálne: '+keep+'\\nPoužiť automatický návrh: '+sug+'\\nManuálne upravené: '+man+'\\n\\nSchválené: '+approvedCount()+' / '+report.total+'\\n\\nUložiť schválenú kalibráciu?'))return;const r=await fetch('/api/complete',{method:'POST'});const j=await r.json();if(j.status==='PASS')alert('Schválená kalibrácia uložená.');else alert((j.code||'FAIL')+': '+(j.message||'kontrola zlyhala'));}
load().catch(e=>{app.textContent='FAIL '+e.message});
`;

async function listenOnFreePort(server, host, startPort) {
  for (let port = startPort; port < startPort + 300; port += 1) {
    try {
      await new Promise((resolve, reject) => {
        const onError = (error) => {
          server.off("listening", onListening);
          reject(error);
        };
        const onListening = () => {
          server.off("error", onError);
          resolve();
        };
        server.once("error", onError);
        server.once("listening", onListening);
        server.listen(port, host);
      });
      return port;
    } catch (error) {
      if (error.code !== "EADDRINUSE") throw error;
    }
  }
  throw new Error("Nenašiel sa voľný localhost port pre photo review server.");
}

async function sendFile(res, file) {
  const data = await fs.readFile(file);
  res.writeHead(200, { "content-type": "image/jpeg", "cache-control": "no-store" });
  res.end(data);
}

function sendHtml(res, html) {
  res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
  res.end(html);
}
function sendJson(res, value, status = 200) {
  res.writeHead(status, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
  res.end(JSON.stringify(value));
}
function sendText(res, value, status = 200) {
  res.writeHead(status, { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" });
  res.end(value);
}
function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let body = "";
    req.on("data", (chunk) => { body += chunk; if (body.length > 2_000_000) reject(new Error("Request body je príliš veľký.")); });
    req.on("end", () => { try { resolve(body ? JSON.parse(body) : {}); } catch (error) { reject(error); } });
    req.on("error", reject);
  });
}
function parseArgs(argv) {
  const parsed = {};
  for (let i = 0; i < argv.length; i += 1) {
    const item = argv[i];
    if (item.startsWith("--")) parsed[item.slice(2)] = argv[i + 1]?.startsWith("--") ? true : argv[++i];
  }
  return parsed;
}

