#!/usr/bin/env node
// refresh-claude-stats.mjs
// Recalcule complètement le cache de statistiques (~/.claude/stats-cache.json)
// à partir de tous les fichiers de session JSONL trouvés.
//
// Usage : node refresh-claude-stats.mjs
//
// Sources scannées :
//   - ~/.claude/projects/                    (CLI sessions Mac local)
//   - ~/.claude-island/archive/              (archive additive du miroir VM Mutagen,
//     alimentée par claude-stats-scheduler.sh ; repli sur projects/ si absente)
//   - ~/Library/.../local-agent-mode-sessions/ (Desktop agent mode)
//
// Le scan complet (~17k fichiers) prend ~1-2s. Conçu pour tourner via launchd
// toutes les heures. La stratégie "scellement par jour" a été abandonnée car
// la sync Mutagen asynchrone livre les sessions VM avec un délai variable —
// figer une journée trop tôt produisait des totaux fortement sous-estimés.
//
// Correctifs portés depuis claude-stats.py (sandbox Cerema, 2026-06) :
//   1. Scan récursif complet des projects/ — inclut les transcripts des
//      subagents (<session>/subagents/) et des workflows
//      (subagents/workflows/wf_*/), et les tokens des messages
//      isSidechain=true entrent dans les compteurs de tokens.
//   2. Dédup des blocs usage par message.id — une réponse multi-tool-calls
//      est écrite sur N lignes recopiant le même usage.

import { readFileSync, writeFileSync, openSync, readSync, closeSync, readdirSync, statSync, renameSync, unlinkSync, existsSync, mkdirSync } from 'fs';
import { join, basename } from 'path';
import { homedir } from 'os';
import { randomBytes } from 'crypto';

const CLAUDE_DIR = join(homedir(), '.claude');
// Le miroir Mutagen (~/.claude-island/projects) réplique les purges de la VM
// (cleanupPeriodDays 30 j côté sandbox — propagées malgré le mode one-way-safe,
// qui n'empêche que l'écrasement de modifications beta) : le total all-time
// BAISSAIT à chaque purge (17/07 : −18 sessions). On scanne donc l'archive
// additive alimentée par claude-stats-scheduler.sh (rsync sans suppression),
// avec repli sur le miroir tant que l'archive n'a pas encore été créée.
// Ne JAMAIS scanner les deux : les tokens sont dédupliqués globalement par
// message.id mais sessions/messages sont comptés par fichier (double compte).
const VM_MIRROR_DIR = join(homedir(), '.claude-island', 'projects');
const VM_ARCHIVE_DIR = join(homedir(), '.claude-island', 'archive');
const LOCAL_PROJECTS = join(CLAUDE_DIR, 'projects');
const CLI_PROJECT_ROOTS = [
  LOCAL_PROJECTS,
  existsSync(VM_ARCHIVE_DIR) ? VM_ARCHIVE_DIR : VM_MIRROR_DIR,
];
// Snapshot d'usage exporté depuis la VM (auto-snapshot.json reformaté) :
// restitue les tokens des sessions VM purgées AVANT la mise en place de
// l'archive additive (2026-07-18), dont plus aucun transcript n'existe.
// Absent → ingestion silencieusement sautée. Format attendu :
//   { "version": 1, "events": [ { "ts": "ISO-8601", "sid": "...",
//     "input": N, "output": N, "model": "claude-..." (optionnel) } ] }
const VM_SNAPSHOT_FILE = join(homedir(), '.claude-island', 'vm-usage-snapshot.json');
// Archive des jours consolidés (heatmap : activité + tokens/coût par jour), qui
// ne fait que grossir : un jour dont les transcripts ont disparu (purge, perte du
// miroir…) reste affiché et compté. Par jour, la version la plus riche gagne.
const DAILY_ARCHIVE_FILE = join(homedir(), '.claude-island', 'daily-archive.json');
const DESKTOP_AGENT_DIR = join(homedir(), 'Library', 'Application Support', 'Claude', 'local-agent-mode-sessions');
// CLAUDE_STATS_OUT : écrire ailleurs (tests) sans toucher au cache lu par l'app.
const CACHE_FILE = process.env.CLAUDE_STATS_OUT || join(CLAUDE_DIR, 'stats-cache.json');
// v3 (2026-09-23) : dailyModelTokens = input + cache_creation + output
// (intensité : tout ce qui entre neuf dans le modèle, sans les relectures de
// cache) au lieu de input + output ; ajout du coût équivalent API (USD).
const CACHE_VERSION = 3;

// ── Tarifs API (USD / million de tokens) et taux de change ─────────
// SOURCE UNIQUE : la table et le taux sont recopiés dans stats-cache.json
// (champ `pricing`), où l'app les lit pour chiffrer le compteur live et
// convertir en euros, et où le mod « fil » de Claude Code lit le taux.
// Taux : un par mois (moyenne BCE), dans ~/.claude-island/taux-mensuels.json, tenu
// par maj-tarifs.mjs. Chaque coût est converti au taux de son mois : un mois
// terminé ne bouge plus. `usdToEur` = taux du dernier mois connu (coûts du jour).
// Ordre significatif : le 1er motif contenu dans l'id du modèle l'emporte
// (le plus long d'abord : opus-5-5 avant opus-5, fable-5-2 avant fable-5).
// `long` : tarif des requêtes dont le prompt (entrée + cache) dépasse `above`.
// `since` (AAAA-MM-JJ, UTC) : tarif valable à partir de ce jour. Un même motif
// peut avoir plusieurs périodes, la plus récente d'abord ; sans `since`, le
// tarif vaut depuis toujours. Un changement de prix ne réécrit donc pas le passé.
//
// Le bloc entre les balises est réécrit chaque semaine par maj-tarifs.mjs
// (LaunchAgent com.claude.tarifs-hebdo) : ne pas l'éditer à la main.
// <tarifs>
const PRICING_SOURCE = 'platform.claude.com/docs/en/about-claude/pricing (2026-12-22)';
const WEB_SEARCH_USD = 10 / 1000;
const PRICING = [
  ['mythos-5-1', { input: 10, write5m: 12.5, write1h: 20, read: 0.25, output: 50 }],
  ['mythos-5-2', { input: 8, write5m: 10, write1h: 16, read: 0.2, output: 40 }],
  ['sonnet-4-5', { input: 3, write5m: 3.75, write1h: 6, read: 0.3, output: 15 }],
  ['sonnet-4-6', { input: 3, write5m: 3.75, write1h: 6, read: 0.3, output: 15 }],
  ['sonnet-5-5', { input: 2, write5m: 2.5, write1h: 4, read: 0.1, output: 10 }],
  ['sonnet-5-6', { input: 2, write5m: 2.5, write1h: 4, read: 0.1, output: 10 }],
  ['fable-5-1', { input: 10, write5m: 12.5, write1h: 20, read: 0.25, output: 50 }],
  ['fable-5-2', { input: 8, write5m: 10, write1h: 16, read: 0.2, output: 40 }],
  ['haiku-3-5', { input: 0.8, write5m: 1, write1h: 1.6, read: 0.08, output: 4 }],
  ['haiku-4-5', { input: 1, write5m: 1.25, write1h: 2, read: 0.1, output: 5 }],
  ['haiku-5-5', { input: 0.1, write5m: 0.125, write1h: 0.2, read: 0.01, output: 0.5, long: { above: 100000, input: 0.5, write5m: 0.625, write1h: 1, read: 0.05, output: 2.5 } }],
  ['mythos-5', { input: 10, write5m: 12.5, write1h: 20, read: 1, output: 50 }],
  ['opus-4-1', { input: 15, write5m: 18.75, write1h: 30, read: 1.5, output: 75 }],
  ['opus-4-5', { input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25 }],
  ['opus-4-6', { input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25 }],
  ['opus-4-7', { input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25 }],
  ['opus-4-8', { input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25 }],
  ['opus-5-5', { input: 4, write5m: 5, write1h: 8, read: 0.2, output: 20 }],
  ['opus-5-6', { input: 4, write5m: 5, write1h: 8, read: 0.2, output: 20 }],
  ['sonnet-4', { input: 3, write5m: 3.75, write1h: 6, read: 0.3, output: 15 }],
  ['sonnet-5', { input: 2, write5m: 2.5, write1h: 4, read: 0.2, output: 10 }],
  ['fable-5', { input: 10, write5m: 12.5, write1h: 20, read: 1, output: 50 }],
  ['opus-4', { input: 15, write5m: 18.75, write1h: 30, read: 1.5, output: 75 }],
  ['opus-5', { input: 5, write5m: 6.25, write1h: 10, read: 0.5, output: 25 }],
];
// </tarifs>
const unpricedModels = new Set();
// Modèles chiffrés au prix d'une version antérieure, faute de tarif à eux : « opus-5-6 »
// contient « opus-5 ». Prix provisoire, signalé, corrigé sur tout l'historique dès que
// maj-tarifs.mjs connaît le modèle.
const provisionalModels = new Map();

const TAUX_FILE = process.env.CLAUDE_TAUX_MENSUELS || join(homedir(), '.claude-island', 'taux-mensuels.json');
const USD_TO_EUR_REPLI = 0.9; // sans fichier de taux : moyenne BCE sept.-déc. 2026

function loadRates() {
  let parMois = {}, source = 'taux de repli';
  try {
    const t = JSON.parse(readFileSync(TAUX_FILE, 'utf-8'));
    parMois = Object.fromEntries(Object.entries(t.usdToEurByMonth)
      .filter(([m, v]) => /^\d{4}-\d{2}$/.test(m) && v > 0).sort(([a], [b]) => a.localeCompare(b)));
    if (Object.keys(parMois).length) source = t.source;
  } catch (e) { console.error(`Taux mensuels illisibles (${TAUX_FILE}) : ${e.message}`); }
  return { usdToEur: Object.values(parMois).at(-1) ?? USD_TO_EUR_REPLI, usdToEurSource: source, usdToEurByMonth: parMois };
}

// `day` : le jour (UTC) de la réponse ; absent, le tarif actuel.
function priceFor(model, day) {
  for (const [pattern, p] of PRICING) {
    if (model.includes(pattern) && (!p.since || !day || p.since <= day)) {
      // Un numéro de version suit le motif (une date, elle, a 8 chiffres).
      if (/^-\d{1,2}(?!\d)/.test(model.slice(model.indexOf(pattern) + pattern.length))) provisionalModels.set(model, pattern);
      return p;
    }
  }
  if (model !== '<synthetic>') unpricedModels.add(model);
  return null;
}

// Coût USD d'un bloc usage. `outputOnly` : ligne ultérieure d'un même
// message.id, dont seul le delta d'output est neuf.
function usageCost(model, usage, outputTokens, outputOnly, day) {
  let p = priceFor(model, day);
  if (!p) return 0;
  // Palier « long » (Haiku 5.5) : tout le prompt de la requête au-delà du seuil.
  if (p.long) {
    const prompt = (usage.input_tokens || 0) + (usage.cache_creation_input_tokens || 0)
                 + (usage.cache_read_input_tokens || 0);
    if (prompt > p.long.above) p = p.long;
  }
  // Fast mode : tarif ×2 sur toutes les catégories (Opus 5.5 / 5 / 4.8).
  const k = usage.speed === 'fast' ? 2 : 1;
  let usd = outputTokens * p.output;
  if (!outputOnly) {
    const cc = usage.cache_creation_input_tokens || 0;
    // Répartition par TTL ; absente sur les très vieux transcripts → 5 min.
    const w1h = usage.cache_creation?.ephemeral_1h_input_tokens || 0;
    const w5m = Math.max(0, cc - w1h);
    usd += (usage.input_tokens || 0) * p.input
         + w5m * p.write5m + w1h * p.write1h
         + (usage.cache_read_input_tokens || 0) * p.read;
    usd += (usage.server_tool_use?.web_search_requests || 0) * WEB_SEARCH_USD * 1e6;
  }
  return usd * k / 1e6;
}

// ── Comptes (~/.config/claude-comptes/comptes.json) ───────────────
// Chaque transcription contient des lignes `session-owner` portant l'accountUuid
// du compte connecté ; tout ce qui suit dans le fichier lui est attribué (une
// session reprise sur l'autre compte change donc de compte en cours de route).
// Les sous-agents n'ont pas ces lignes : ils héritent du compte de leur session
// parente au moment de leur premier message. Une session dupliquée (reprise sous
// l'autre compte, par exemple) recopie l'historique de l'originale : ces lignes,
// marquées `forkedFrom`, restent au compte de la session d'origine. Le compteur du
// jour de l'app (TodayTokensCache.swift) suit la même règle. Sans ligne session-owner (vieux
// transcripts, miroir VM, Desktop, snapshot VM) : premier compte de la liste.
// Un seul compte déclaré (ou pas de fichier) → pas de champ byAccount.
const ACCOUNTS_FILE = join(homedir(), '.config', 'claude-comptes', 'comptes.json');

function loadAccounts() {
  let list;
  try { list = JSON.parse(readFileSync(ACCOUNTS_FILE, 'utf-8')).comptes; } catch { return []; }
  if (!Array.isArray(list)) return [];
  return list.filter(a => a && typeof a.id === 'string').map(a => {
    const dir = (a.dossier || '~/.claude').replace(/^~(?=$|\/)/, homedir());
    // .claude.json : ~/.claude.json pour le dossier par défaut, sinon <dossier>/.claude.json
    const isDefault = dir.replace(/\/+$/, '') === CLAUDE_DIR;
    const globalConfig = isDefault ? join(homedir(), '.claude.json') : join(dir, '.claude.json');
    let uuid = null;
    try { uuid = JSON.parse(readFileSync(globalConfig, 'utf-8')).oauthAccount?.accountUuid || null; } catch {}
    return { id: a.id, uuid };
  });
}
const ACCOUNTS = loadAccounts();
const DEFAULT_ACCOUNT = ACCOUNTS[0]?.id ?? null;
const ACCOUNT_BY_UUID = new Map(ACCOUNTS.filter(a => a.uuid).map(a => [a.uuid, a.id]));
const accountOf = uuid => (uuid && ACCOUNT_BY_UUID.get(uuid)) || DEFAULT_ACCOUNT;

// ── Découverte des fichiers de session ─────────────────────────────

function findSessionFiles() {
  const files = [];
  for (const root of CLI_PROJECT_ROOTS) scanCliRoot(root, files);
  findDesktopAgentFiles(DESKTOP_AGENT_DIR, files);
  return files;
}

// Walk récursif complet : les transcripts des subagents (tool Agent) vivent
// sous <projet>/<session>/subagents/, et ceux des workflows encore plus bas
// (subagents/workflows/wf_*/agent-*.jsonl) — un scan à profondeur fixe les
// ratait entièrement (≈1M tokens/jour sur les grosses journées workflow).
// Les dossiers subagents/ survivent parfois à la purge du .jsonl parent
// (cleanupPeriodDays), donc le récursif récupère aussi des jours orphelins.
function scanCliRoot(rootDir, files) {
  let entries;
  try { entries = readdirSync(rootDir, { withFileTypes: true }); }
  catch { return; }
  for (const entry of entries) {
    const full = join(rootDir, entry.name);
    if (entry.isFile() && entry.name.endsWith('.jsonl')) files.push(full);
    else if (entry.isDirectory()) scanCliRoot(full, files);
  }
}

function findDesktopAgentFiles(dir, files) {
  let entries;
  try { entries = readdirSync(dir, { withFileTypes: true }); }
  catch { return; }
  for (const entry of entries) {
    const full = join(dir, entry.name);
    if (entry.isFile() && entry.name.endsWith('.jsonl')) files.push(full);
    else if (entry.isDirectory()) findDesktopAgentFiles(full, files);
  }
}

// ── Parsing JSONL ──────────────────────────────────────────────────

// Lecture par blocs : readFileSync + toString échoue au-delà de 512 Mo
// (ERR_STRING_TOO_LONG, vu le 07/11/2026 sur une session de 594 Mo).
// Chaque entrée est réduite aux seuls champs utilisés par computeStats
// pour ne pas garder en mémoire les contenus volumineux (tool results…).
const CHUNK_SIZE = 16 * 1024 * 1024;

function slimEntry(e) {
  const m = e.message;
  let message;
  if (m && typeof m === 'object') {
    message = { id: m.id, model: m.model, usage: m.usage };
    if (Array.isArray(m.content)) message.content = m.content.map(c => ({ type: c?.type }));
  }
  return {
    type: e.type, timestamp: e.timestamp, sessionId: e.sessionId,
    isSidechain: e.isSidechain, timeSavedMs: e.timeSavedMs, message,
    accountUuid: e.type === 'session-owner' ? e.accountUuid : undefined,
    copiedFrom: e.forkedFrom?.sessionId,
  };
}

function parseSessionFile(filePath) {
  const entries = [];
  const pushLine = (buf) => {
    if (buf.length === 0) return;
    const line = buf.toString('utf-8');
    if (!line.trim()) return;
    try { entries.push(slimEntry(JSON.parse(line))); } catch {}
  };
  let fd;
  try { fd = openSync(filePath, 'r'); } catch { return entries; }
  try {
    const chunk = Buffer.allocUnsafe(CHUNK_SIZE);
    let rest = Buffer.alloc(0);
    let n;
    while ((n = readSync(fd, chunk, 0, CHUNK_SIZE, null)) > 0) {
      let buf = rest.length ? Buffer.concat([rest, chunk.subarray(0, n)]) : Buffer.from(chunk.subarray(0, n));
      let start = 0, nl;
      while ((nl = buf.indexOf(10, start)) !== -1) {
        pushLine(buf.subarray(start, nl));
        start = nl + 1;
      }
      rest = buf.subarray(start);
    }
    pushLine(rest);
  } finally { closeSync(fd); }
  return entries;
}

// Réplique exacte de isTranscriptMessage du binaire Claude Code
function isMessage(entry) {
  return entry.type === 'user' || entry.type === 'assistant' ||
         entry.type === 'attachment' || entry.type === 'system' ||
         entry.type === 'progress';
}

// ── Calcul des statistiques (réplique de qyR / DuA combinés) ──────

// Agrégats d'un périmètre (tous comptes, ou un compte).
function newBucket() {
  return {
    dailyActivity: new Map(), dailyModelTokens: new Map(), hourCounts: new Map(),
    modelUsage: {}, totalSessions: 0, totalMessages: 0,
    firstSessionDate: null, longestSession: null,
  };
}

function computeStats(files) {
  const all = newBucket();
  // Ventilation par compte : seulement si plusieurs comptes sont déclarés.
  const perAccount = ACCOUNTS.length > 1 ? new Map(ACCOUNTS.map(a => [a.id, newBucket()])) : null;
  const bucketsFor = acc => {
    const b = perAccount?.get(acc);
    return b ? [all, b] : [all];
  };
  let totalSpeculationTimeSavedMs = 0;
  // Dédup globale des blocs usage, partagée entre tous les fichiers du scan.
  // Une réponse de l'agent est écrite sur PLUSIEURS lignes JSONL partageant le
  // même message.id, sous deux formes :
  //   a) tool-calls parallèles → chaque ligne recopie le bloc `usage` complet
  //      à l'identique (output_tokens constant) ;
  //   b) blocs successifs d'une réponse streamée (texte puis tool_use) → input_tokens
  //      et cache_* restent constants mais output_tokens CROÎT ligne après ligne,
  //      seule la DERNIÈRE ligne porte l'usage final.
  // On garde donc l'usage FINAL = le plus grand output_tokens vu pour la clé :
  // input/cache comptés une seule fois (1re rencontre), puis on ajoute uniquement
  // le delta d'output révélé par les lignes suivantes. « First wins » figeait
  // l'output au tout début (~31 % de sous-comptage un jour chargé de workflows) ;
  // tout sommer recomptait les doublons (jusqu'à ×3 d'inflation). Les blocs
  // `content` restent comptés par ligne (toolCallCount). Clé = message.id,
  // fallback (sessionId, timestamp). Valeur = output_tokens déjà comptabilisé.
  const seenUsage = new Map();
  // Par jour, sur les transcripts scannés : input+output, écritures de cache
  // et coût — ratios servant à estimer au prorata le snapshot VM (sans cache).
  const dayProfile = new Map();
  // Compte de chaque session principale au fil du temps : [{ from, account }],
  // pour attribuer les sous-agents (fichiers sans ligne session-owner).
  const sessionTimeline = new Map();
  const accountAt = (sid, ts) => {
    const tl = sessionTimeline.get(sid);
    if (!tl) return DEFAULT_ACCOUNT;
    let acc = tl[0].account;
    for (const step of tl) { if (step.from <= ts) acc = step.account; else break; }
    return acc;
  };

  // Pulsation (record de débit des ailes) : un appel = [début ms, fin ms, tokens,
  // indice de compte], à plat. Début = ligne horodatée précédente du fichier.
  const pulseEvents = [];
  const accountIndex = new Map(ACCOUNTS.map((a, i) => [a.id, i]));

  // Sessions principales d'abord : les sous-agents ont besoin de leur chronologie.
  const isSub = f => f.includes('/subagents/');
  files = [...files.filter(f => !isSub(f)), ...files.filter(isSub)];

  // Lignes recopiées d'une autre session : comptées après toutes les autres, donc
  // seulement si l'originale a disparu.
  const copiedMessages = [];

  // Tokens et coût d'un message assistant (dédupliqués).
  const countUsage = (msg, account, sessionId, otherSource) => {
    if (msg.type !== 'assistant') return;
    const usage = msg.message?.usage;
    const model = msg.message?.model;
    if (!usage || !model) return;
    const msgDate = new Date(msg.timestamp);
    if (isNaN(msgDate.getTime())) return;

    const mid = msg.message?.id;
    const key = mid ? `msg:${mid}` : `${msg.sessionId || sessionId}|${msg.timestamp}`;
    const out = usage.output_tokens || 0;
    const prevOut = seenUsage.get(key);
    // Doublon strict ou état antérieur du streaming → rien de neuf à compter.
    if (prevOut !== undefined && out <= prevOut) return;

    // 1re rencontre : compter input + cache une fois, et l'output vu.
    // Lignes suivantes (output plus grand) : n'ajouter que le delta d'output.
    const firstSeen = prevOut === undefined;
    const addedInput = firstSeen ? (usage.input_tokens || 0) : 0;
    const addedCacheCreation = firstSeen ? (usage.cache_creation_input_tokens || 0) : 0;
    const addedOutput = firstSeen ? out : out - prevOut;
    const addedCost = usageCost(model, usage, addedOutput, !firstSeen, msgDate.toISOString().slice(0, 10));
    seenUsage.set(key, out);
    const buckets = bucketsFor(account);
    for (const b of buckets) {
      const mu = modelUsageEntry(b.modelUsage, model);
      if (firstSeen) {
        mu.cacheReadInputTokens += usage.cache_read_input_tokens || 0;
        mu.cacheCreationInputTokens += addedCacheCreation;
        mu.webSearchRequests += usage.server_tool_use?.web_search_requests || 0;
      }
      mu.inputTokens += addedInput;
      mu.outputTokens += addedOutput;
      mu.costUSD += addedCost;
    }

    // Intensité : input + écritures de cache + output (lectures exclues).
    const addedTotal = addedInput + addedCacheCreation + addedOutput;
    if (addedTotal > 0) {
      const end = msgDate.getTime();
      const prev = msg.prevTs ? Date.parse(msg.prevTs) : NaN;
      const start = Number.isFinite(prev) ? Math.min(end, Math.max(prev, end - PULSE_MAX_CALL_MS)) : end;
      pulseEvents.push(start, end, addedTotal, accountIndex.get(account) ?? 0);
    }
    if (addedTotal > 0 || addedCost > 0) {
      const day = msgDate.toISOString().split('T')[0];
      for (const b of buckets) addDay(b.dailyModelTokens, day, model, addedTotal, addedCost, otherSource);
      const prof = dayProfile.get(day) || { io: 0, cacheCreation: 0, cost: 0 };
      prof.io += addedInput + addedOutput;
      prof.cacheCreation += addedCacheCreation;
      prof.cost += addedCost;
      dayProfile.set(day, prof);
    }
  };

  for (const file of files) {
    // Sessions de la VM et de Claude Desktop : part comptée à côté (otherSourcesUSD).
    const otherSource = !file.startsWith(LOCAL_PROJECTS + '/');
    const entries = parseSessionFile(file);
    const sessionId = basename(file, '.jsonl');

    // Compte de chaque message : dernière ligne session-owner vue dans le fichier ;
    // avant la première (ou sans aucune), compte de la session parente (sous-agent)
    // ou compte par défaut.
    const messages = [];
    const sub = isSub(file);
    let owner = null;
    const timeline = [];
    let pendingOwner = null;
    let lastTs = null;
    for (const e of entries) {
      // Début d'un appel = dernière requête (ligne user : prompt ou résultat d'outil,
      // ou api-request) ; les lignes attachment/progress, écrites après, sont ignorées.
      if (e.type === 'assistant' && e.message?.usage) e.prevTs = lastTs;
      if (e.timestamp && (e.type === 'user' || e.type === 'api-request' || e.type === 'assistant')) lastTs = e.timestamp;
      if (e.type === 'session-owner') {
        owner = accountOf(e.accountUuid);
        pendingOwner = owner;
        continue;
      }
      if (isMessage(e)) {
        e.account = owner ?? (sub ? accountAt(e.sessionId || sessionId, e.timestamp || '') : DEFAULT_ACCOUNT);
        if (!sub && pendingOwner && e.timestamp
            && (timeline.length === 0 || timeline[timeline.length - 1].account !== pendingOwner)) {
          timeline.push({ from: e.timestamp, account: pendingOwner });
        }
        pendingOwner = null;
        messages.push(e);
      } else if (e.type === 'speculation-accept' && e.timeSavedMs) {
        totalSpeculationTimeSavedMs += e.timeSavedMs;
      }
    }
    if (!sub && timeline.length) sessionTimeline.set(sessionId, timeline);

    // ── Tokens : tous les messages assistant, sidechains inclus ──
    // Les transcripts subagents/workflows portent isSidechain=true sur
    // toutes leurs lignes ; les exclure ferait perdre leurs tokens.
    for (const msg of messages) {
      if (!sub && msg.copiedFrom) copiedMessages.push({ msg, sessionId, otherSource });
      else countUsage(msg, msg.account, sessionId, otherSource);
    }

    // ── Activité (sessions, messages, heures) : messages principaux ──
    const main = messages.filter(m => !m.isSidechain);
    if (main.length === 0) continue;

    const first = main[0];
    const last = main[main.length - 1];
    const firstDate = new Date(first.timestamp);
    const lastDate = new Date(last.timestamp);
    if (isNaN(firstDate.getTime()) || isNaN(lastDate.getTime())) continue;
    const dateStr = firstDate.toISOString().split('T')[0];

    const duration = lastDate.getTime() - firstDate.getTime();
    let toolCalls = 0;
    for (const msg of main) {
      if (msg.type !== 'assistant') continue;
      const content = msg.message?.content;
      if (Array.isArray(content)) {
        for (const item of content) {
          if (item.type === 'tool_use') toolCalls++;
        }
      }
    }

    // La session (activité, heure, durée) compte pour le compte de son 1er message.
    for (const b of bucketsFor(first.account)) {
      if (!b.longestSession || duration > b.longestSession.duration) {
        b.longestSession = { sessionId, duration, messageCount: main.length, timestamp: first.timestamp };
      }
      if (!b.firstSessionDate || first.timestamp < b.firstSessionDate) b.firstSessionDate = first.timestamp;
      b.totalSessions++;
      b.totalMessages += main.length;

      const daily = b.dailyActivity.get(dateStr) || { date: dateStr, messageCount: 0, sessionCount: 0, toolCallCount: 0 };
      daily.sessionCount++;
      daily.messageCount += main.length;
      daily.toolCallCount += toolCalls;
      b.dailyActivity.set(dateStr, daily);

      b.hourCounts.set(firstDate.getHours(), (b.hourCounts.get(firstDate.getHours()) || 0) + 1);
    }
  }

  for (const { msg, sessionId, otherSource } of copiedMessages) {
    const known = sessionTimeline.has(msg.copiedFrom);
    countUsage(msg, known ? accountAt(msg.copiedFrom, msg.timestamp || '') : msg.account, sessionId, otherSource);
  }

  // ── Snapshot VM : tokens des sessions purgées avant l'archive locale ──
  // Exclusion par sid : tout sid dont un transcript vivant a été scanné est
  // ignoré (le transcript fait foi → pas de double compte, idempotent, et la
  // VM peut exporter TOUTES ses sessions sans filtrage). N'alimente que les
  // compteurs de TOKENS (modelUsage, dailyModelTokens) : le snapshot ne
  // distingue pas tours principaux et sidechains, donc sessions/messages/
  // heures restent basés sur les seuls transcripts.
  const scannedSids = new Set(files.map(f => basename(f, '.jsonl')));
  // Snapshot VM (sessions purgées, toutes antérieures au second compte) : compte par défaut.
  const vmSnapshot = ingestVmSnapshot(scannedSids, bucketsFor(DEFAULT_ACCOUNT), dayProfile);

  const out = {
    version: CACHE_VERSION,
    lastComputedDate: new Date().toISOString().split('T')[0],
    ...serializeBucket(all),
    tokenMetric: 'input+cacheCreation+output',
    pricing: {
      source: PRICING_SOURCE,
      ...loadRates(),
      webSearchUSD: WEB_SEARCH_USD,
      models: PRICING.map(([match, p]) => ({ match, ...p })),
    },
    unpricedModels: [...unpricedModels],
    provisionalModels: Object.fromEntries(provisionalModels),
    totalSpeculationTimeSavedMs,
    // Traçabilité de l'ingestion snapshot VM (champ ignoré par StatsReader).
    vmSnapshotIngested: vmSnapshot,
    // Record de débit (tokens/s) : échelle absolue du VU-mètre de la pulsation.
    pulseRecord: computePulseRecord(pulseEvents, perAccount ? ACCOUNTS.map(a => a.id) : []),
  };
  // Même structure par compte (panneaux étendus de Claude Island : C / M / Σ).
  if (perAccount) {
    out.byAccount = Object.fromEntries([...perAccount].map(([id, b]) => [id, serializeBucket(b)]));
  }
  return out;
}

// ── Pulsation : record de débit ────────────────────────────────────
// Même calcul que PulseMonitor (Claude Island) : tokens de chaque appel étalés
// sur sa durée, grille de barres de 2 s alignée sur l'horloge, débit = moyenne
// glissante sur 20 s (10 barres). Record = maximum jamais atteint, par périmètre.
const PULSE_BUCKET_MS = 2000;
const PULSE_WINDOW_BUCKETS = 10;
const PULSE_MAX_CALL_MS = 5 * 60 * 1000;

function computePulseRecord(ev, accountIds) {
  const nAcc = accountIds.length;
  const scopes = nAcc + 1;               // comptes, puis Σ
  const best = Array.from({ length: scopes }, () => ({ rate: 0, at: null }));
  // Traitement par jour (UTC) de fin d'appel : une grille d'une journée
  // (+ durée maximale d'un appel en tête) suffit.
  const byDay = new Map();
  for (let i = 0; i < ev.length; i += 4) {
    const d = Math.floor(ev[i + 1] / 86400000);
    let list = byDay.get(d);
    if (!list) byDay.set(d, list = []);
    list.push(i);
  }
  const n = Math.ceil((86400000 + PULSE_MAX_CALL_MS) / PULSE_BUCKET_MS) + 1;
  const grids = Array.from({ length: scopes }, () => new Float64Array(n));
  const spread = (g, base, s, e, tok) => {
    const lo = Math.floor((s - base) / PULSE_BUCKET_MS), hi = Math.floor((e - base) / PULSE_BUCKET_MS);
    if (e - s < 1 || lo === hi) { g[hi] += tok; return; }
    for (let b = lo; b <= hi; b++) {
      const a = base + b * PULSE_BUCKET_MS;
      const overlap = Math.min(a + PULSE_BUCKET_MS, e) - Math.max(a, s);
      if (overlap > 0) g[b] += tok * overlap / (e - s);
    }
  };
  for (const [d, idxs] of byDay) {
    const base = d * 86400000 - PULSE_MAX_CALL_MS;
    for (const g of grids) g.fill(0);
    for (const i of idxs) {
      const s = ev[i], e = ev[i + 1], tok = ev[i + 2], a = ev[i + 3];
      if (nAcc) spread(grids[a], base, s, e, tok);
      spread(grids[nAcc], base, s, e, tok);
    }
    for (let k = 0; k < scopes; k++) {
      const g = grids[k];
      let sum = 0;
      for (let b = 0; b < n; b++) {
        sum += g[b];
        if (b >= PULSE_WINDOW_BUCKETS) sum -= g[b - PULSE_WINDOW_BUCKETS];
        const rate = sum / (PULSE_WINDOW_BUCKETS * PULSE_BUCKET_MS / 1000);
        if (rate > best[k].rate) best[k] = { rate, at: base + (b + 1) * PULSE_BUCKET_MS };
      }
    }
  }
  const fmt = r => ({ rate: Math.round(r.rate * 10) / 10, at: r.at ? new Date(r.at).toISOString() : null });
  const out = { bucketSeconds: PULSE_BUCKET_MS / 1000, windowSeconds: PULSE_WINDOW_BUCKETS * PULSE_BUCKET_MS / 1000, all: fmt(best[nAcc]) };
  if (nAcc) out.byAccount = Object.fromEntries(accountIds.map((id, i) => [id, fmt(best[i])]));
  return out;
}

function modelUsageEntry(modelUsage, model) {
  if (!modelUsage[model]) {
    modelUsage[model] = {
      inputTokens: 0, outputTokens: 0,
      cacheReadInputTokens: 0, cacheCreationInputTokens: 0,
      webSearchRequests: 0, costUSD: 0,
      contextWindow: 0, maxOutputTokens: 0
    };
  }
  return modelUsage[model];
}

function serializeBucket(b) {
  // Jours présents uniquement via des tokens subagents/workflows (sessions
  // principales purgées) : créer une entrée d'activité vide pour que la
  // heatmap, construite sur dailyActivity, affiche ces jours orphelins.
  // (Couvre aussi les jours issus du snapshot VM.)
  for (const date of b.dailyModelTokens.keys()) {
    if (!b.dailyActivity.has(date)) {
      b.dailyActivity.set(date, { date, messageCount: 0, sessionCount: 0, toolCallCount: 0 });
    }
  }
  return {
    dailyActivity: [...b.dailyActivity.values()].sort((x, y) => x.date.localeCompare(y.date)),
    dailyModelTokens: [...b.dailyModelTokens.entries()]
      .map(([date, d]) => ({
        date, tokensByModel: d.tokensByModel, costUSD: round2(d.costUSD),
        // Coût par modèle (panneau « Modèles » de l'app) — champ optionnel.
        costByModel: Object.fromEntries(Object.entries(d.costByModel).map(([m, c]) => [m, round2(c)])),
        // Part de costUSD hors ~/.claude/projects (VM, Desktop) : ligne « VM et Desktop »
        // de launchClaude, qui ne compte lui-même que les sessions locales.
        otherSourcesUSD: round2(d.otherSourcesUSD),
      }))
      .sort((x, y) => x.date.localeCompare(y.date)),
    modelUsage: Object.fromEntries(Object.entries(b.modelUsage)
      .map(([m, u]) => [m, { ...u, costUSD: round2(u.costUSD) }])),
    totalCostUSD: round2(Object.values(b.modelUsage).reduce((s, u) => s + u.costUSD, 0)),
    totalSessions: b.totalSessions,
    totalMessages: b.totalMessages,
    longestSession: b.longestSession,
    firstSessionDate: b.firstSessionDate,
    hourCounts: Object.fromEntries(b.hourCounts),
  };
}

function addDay(dailyModelTokens, day, model, tokens, cost, otherSource) {
  const d = dailyModelTokens.get(day) || { tokensByModel: {}, costByModel: {}, costUSD: 0, otherSourcesUSD: 0 };
  d.tokensByModel[model] = (d.tokensByModel[model] || 0) + tokens;
  d.costByModel[model] = (d.costByModel[model] || 0) + cost;
  d.costUSD += cost;
  if (otherSource) d.otherSourcesUSD += cost;
  dailyModelTokens.set(day, d);
}

const round2 = x => Math.round(x * 100) / 100;

// ── Ingestion du snapshot d'usage VM ───────────────────────────────

// Le snapshot ne porte que input/output : écritures de cache et coût sont
// estimés au prorata du profil des transcripts scannés le MÊME jour UTC
// (même époque de modèles et d'usage), repli sur le profil agrégé de toute la
// période du snapshot pour les jours trop maigres. Estimation, pas mesure.
const PROFILE_MIN_IO = 100_000;

function ingestVmSnapshot(scannedSids, buckets, dayProfile) {
  if (!existsSync(VM_SNAPSHOT_FILE)) return null;
  let snap;
  try {
    snap = JSON.parse(readFileSync(VM_SNAPSHOT_FILE, 'utf-8'));
  } catch (e) {
    console.error(`Snapshot VM illisible (${VM_SNAPSHOT_FILE}) : ${e.message}`);
    return null;
  }
  if (!Array.isArray(snap?.events)) {
    console.error(`Snapshot VM sans tableau "events" (${VM_SNAPSHOT_FILE})`);
    return null;
  }

  // Profil global sur les jours couverts par le snapshot (repli).
  const snapDays = new Set();
  for (const e of snap.events) {
    const d = new Date(e?.ts);
    if (!isNaN(d.getTime())) snapDays.add(d.toISOString().split('T')[0]);
  }
  const global = { io: 0, cacheCreation: 0, cost: 0 };
  for (const day of snapDays) {
    const p = dayProfile.get(day);
    if (p) { global.io += p.io; global.cacheCreation += p.cacheCreation; global.cost += p.cost; }
  }
  const ratios = day => {
    const p = dayProfile.get(day);
    const src = p && p.io >= PROFILE_MIN_IO ? p : global;
    return src.io > 0 ? { cc: src.cacheCreation / src.io, cost: src.cost / src.io } : { cc: 0, cost: 0 };
  };

  const ingestedSids = new Set();
  let events = 0;
  let tokens = 0;
  let estimatedCacheCreation = 0;
  let estimatedCostUSD = 0;
  for (const e of snap.events) {
    if (!e || typeof e.sid !== 'string' || scannedSids.has(e.sid)) continue;
    const date = new Date(e.ts);
    if (isNaN(date.getTime())) continue;
    const input = Number(e.input) || 0;
    const output = Number(e.output) || 0;
    if (input + output <= 0) continue;

    // Le snapshot ne porte pas toujours le modèle : clé de repli explicite,
    // visible comme telle dans modelUsage plutôt que d'inventer un modèle.
    const model = (typeof e.model === 'string' && e.model) ? e.model : 'vm-archive';
    const day = date.toISOString().split('T')[0];
    const r = ratios(day);
    const cacheCreation = Math.round((input + output) * r.cc);
    const cost = (input + output) * r.cost;
    for (const b of buckets) {
      const mu = modelUsageEntry(b.modelUsage, model);
      mu.inputTokens += input;
      mu.outputTokens += output;
      mu.cacheCreationInputTokens += cacheCreation;
      mu.costUSD += cost;
      addDay(b.dailyModelTokens, day, model, input + output + cacheCreation, cost, true);
    }
    estimatedCacheCreation += cacheCreation;
    estimatedCostUSD += cost;

    ingestedSids.add(e.sid);
    events++;
    tokens += input + output;
  }
  return {
    sessions: ingestedSids.size, events, tokens,
    estimatedCacheCreation, estimatedCostUSD: round2(estimatedCostUSD),
  };
}

// ── Cache I/O ──────────────────────────────────────────────────────

function saveCacheToFile(data, path) {
  if (!existsSync(CLAUDE_DIR)) mkdirSync(CLAUDE_DIR, { recursive: true });
  const tmp = `${path}.${randomBytes(8).toString('hex')}.tmp`;
  try {
    writeFileSync(tmp, JSON.stringify(data, null, 2), { encoding: 'utf-8', mode: 0o600 });
    renameSync(tmp, path);
  } catch (e) {
    try { unlinkSync(tmp); } catch {}
    throw e;
  }
}

// ── Archive des jours consolidés ───────────────────────────────────

function dayTokens(m) {
  return m ? Object.values(m.tokensByModel || {}).reduce((s, v) => s + v, 0) : 0;
}

/// Fusionne une tranche (Σ ou un compte) avec son archive : retourne
/// l'archive mise à jour et réécrit dailyActivity / dailyModelTokens.
/// `kept` = jours où l'archive l'emporte. Pour un compte, on passe ceux de la tranche Σ :
/// le choix se fait sur le total du jour, sinon des tokens réattribués à l'autre compte
/// resteraient aussi comptés dans l'ancien.
function mergeSlice(slice, archived, keptInAll = null) {
  const days = new Map(Object.entries(archived || {}));
  const fresh = new Map();
  for (const a of slice.dailyActivity) fresh.set(a.date, { activity: a, modelTokens: null });
  for (const m of slice.dailyModelTokens) {
    const d = fresh.get(m.date) || { activity: { date: m.date, messageCount: 0, sessionCount: 0, toolCallCount: 0 }, modelTokens: null };
    d.modelTokens = m;
    fresh.set(m.date, d);
  }
  const restored = [...days.keys()].filter(date => !fresh.has(date)).length;
  const kept = new Set();
  if (keptInAll) {
    for (const date of [...days.keys()]) if (!keptInAll.has(date)) days.delete(date);
    for (const [date, d] of fresh) if (!keptInAll.has(date) || !days.has(date)) days.set(date, d);
  } else {
    for (const date of days.keys()) if (!fresh.has(date)) kept.add(date);
    for (const [date, d] of fresh) {
      const old = days.get(date);
      // Le recalcul l'emporte sauf s'il a perdu des tokens (transcripts disparus).
      if (!old || dayTokens(d.modelTokens) >= dayTokens(old.modelTokens)) days.set(date, d);
      else kept.add(date);
    }
  }
  const sorted = [...days.entries()].sort(([x], [y]) => x.localeCompare(y));
  slice.dailyActivity = sorted.map(([, d]) => d.activity);
  slice.dailyModelTokens = sorted.filter(([, d]) => d.modelTokens).map(([, d]) => d.modelTokens);
  return { archive: Object.fromEntries(sorted), restored, kept };
}

function mergeDailyArchive(cache) {
  let archive = { version: 1, all: {}, byAccount: {} };
  if (existsSync(DAILY_ARCHIVE_FILE)) {
    try { archive = JSON.parse(readFileSync(DAILY_ARCHIVE_FILE, 'utf-8')); }
    catch (e) {
      // Archive illisible : ne jamais l'écraser (elle peut être la seule trace).
      console.error(`Archive des jours illisible, non modifiée : ${e.message}`);
      return 0;
    }
  }
  const all = mergeSlice(cache, archive.all);
  const byAccount = { ...(archive.byAccount || {}) };
  for (const [id, slice] of Object.entries(cache.byAccount || {})) {
    byAccount[id] = mergeSlice(slice, byAccount[id], all.kept).archive;
  }
  const dir = join(homedir(), '.claude-island');
  if (!existsSync(dir)) mkdirSync(dir, { recursive: true });
  const tmp = `${DAILY_ARCHIVE_FILE}.${randomBytes(8).toString('hex')}.tmp`;
  try {
    writeFileSync(tmp, JSON.stringify({ version: 1, updated: new Date().toISOString(), all: all.archive, byAccount }), { encoding: 'utf-8', mode: 0o600 });
    renameSync(tmp, DAILY_ARCHIVE_FILE);
  } catch (e) {
    try { unlinkSync(tmp); } catch {}
    console.error(`Archive des jours non écrite : ${e.message}`);
  }
  return all.restored;
}

// ── Main ──────────────────────────────────────────────────────────

const files = findSessionFiles();
if (files.length === 0) {
  console.log('Aucun fichier de session trouvé.');
  process.exit(0);
}

const cache = computeStats(files);
const restoredDays = mergeDailyArchive(cache);
saveCacheToFile(cache, CACHE_FILE);
const snapInfo = cache.vmSnapshotIngested
  ? `, snapshot VM: +${cache.vmSnapshotIngested.sessions} sids purgés / ${(cache.vmSnapshotIngested.tokens / 1e6).toFixed(2)}M tokens (≈ ${cache.vmSnapshotIngested.estimatedCostUSD.toFixed(0)} $ estimés)`
  : '';
if (cache.unpricedModels.length) {
  console.error(`Modèles sans tarif (coût compté 0) : ${cache.unpricedModels.join(', ')}`);
}
for (const [model, pattern] of Object.entries(cache.provisionalModels)) {
  console.error(`Tarif provisoire : ${model} compté au prix de ${pattern} ; lancer maj-tarifs.mjs`);
}
if (restoredDays) console.log(`Archive des jours : ${restoredDays} jour(s) réinjecté(s) (absents des transcripts).`);
console.log(`→ ${cache.totalSessions} sessions, ${cache.totalMessages} messages, coût API ≈ ${cache.totalCostUSD.toFixed(0)} $, lastComputedDate: ${cache.lastComputedDate}${snapInfo}`);
