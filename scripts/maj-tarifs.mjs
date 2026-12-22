#!/usr/bin/env node
// maj-tarifs.mjs
// Vérifie chaque semaine les tarifs de l'API et corrige le bloc <tarifs> de
// refresh-claude-stats.mjs quand ils ont changé ; tient à jour les taux USD → EUR.
//
// Usage : node maj-tarifs.mjs [--dry-run] [--retroactif]
//
// Un modèle dont le prix change reçoit une nouvelle période (`since` = jour de la
// détection) : le passé reste au prix d'alors. Un modèle nouveau vaut depuis toujours.
// --retroactif : le nouveau prix remplace l'ancien sur tout l'historique — pour
// réparer une erreur de la table, pas pour un vrai changement de tarif.
//
// Sources :
//   - tarifs : platform.claude.com/docs/en/about-claude/pricing.md (table « Model pricing »,
//     recherche web, contrôle du mode rapide ×2)
//   - taux   : API de la BCE, moyenne des cotations USD/EUR de chaque mois depuis
//     janvier 2026, écrite dans ~/.claude-island/taux-mensuels.json. Un coût est converti
//     au taux de son mois ; seul le mois en cours (moyenne à date) évolue encore.
//
// Effets, en cas de changement de tarif :
//   1. réécrit le bloc <tarifs> dans la copie du dépôt ET dans la copie exécutée
//      (~/.claude/scripts/refresh-claude-stats.mjs) ;
//   2. prévient par une notification macOS.
// Puis, à chaque passage réussi, changement ou non, recalcule les caches :
//   - refresh-claude-stats.mjs : tout l'historique est recalculé avec la
//     nouvelle grille (les transcriptions sont gardées), et stats-cache.json porte
//     la grille et les taux que lisent Claude Island, le mod « fil » et launchClaude ;
//   - couts.py --maj : coûts par projet de launchClaude (~/Outils/CLI/launchClaude).
// Réseau absent ou lent (réveil du Mac) : nouveaux essais après 1, 5 puis 15 minutes.
// En cas d'échec ou de lecture douteuse : notification d'erreur, rien n'est modifié.
// Les pannes annexes ne bloquent pas les tarifs, elles sont dites dans le journal :
//   - BCE injoignable : les taux connus sont gardés ;
//   - copie du dépôt introuvable (dossier déplacé) : la copie exécutée est mise à jour
//     seule, avec une notification. (Le 21/12/2026, ce cas a fait manquer Opus 5.6.)
// Journal : ~/.claude-island/tarifs-hebdo.log
//
// LaunchAgent : ~/Library/LaunchAgents/com.claude.tarifs-hebdo.plist (lundi 8 h)

import { readFileSync, writeFileSync, appendFileSync, copyFileSync, existsSync, mkdirSync, renameSync } from 'fs';
import { join } from 'path';
import { homedir, tmpdir } from 'os';
import { execFileSync } from 'child_process';

const DRY = process.argv.includes('--dry-run');
const RETROACTIF = process.argv.includes('--retroactif');
const HOME = homedir();
// TARIFS_CIBLES (chemins séparés par « : », la copie exécutée en dernier) : tester sur des copies.
const CIBLES = process.env.TARIFS_CIBLES ? process.env.TARIFS_CIBLES.split(':') : [
  join(HOME, 'Outils', 'ClaudeIsland', 'scripts', 'refresh-claude-stats.mjs'),
  join(HOME, '.claude', 'scripts', 'refresh-claude-stats.mjs'),
];
const EXECUTEE = CIBLES.at(-1);
const TAUX = process.env.CLAUDE_TAUX_MENSUELS || join(HOME, '.claude-island', 'taux-mensuels.json');
const PREMIER_MOIS = '2026-01'; // premières transcriptions : 19/01/2026
const COUTS_LAUNCHER = join(HOME, 'Outils', 'CLI', 'launchClaude', 'couts.py');
const JOURNAL = join(HOME, '.claude-island', 'tarifs-hebdo.log');
const URL_TARIFS = 'https://platform.claude.com/docs/en/about-claude/pricing.md';
const URL_BCE = 'https://data-api.ecb.europa.eu/service/data/EXR/D.USD.EUR.SP00.A';

const aujourdhui = new Date().toISOString().slice(0, 10);

function journal(ligne) {
  const texte = `${new Date().toISOString()} ${ligne}`;
  console.log(texte);
  if (DRY) return;
  try { mkdirSync(join(HOME, '.claude-island'), { recursive: true }); appendFileSync(JOURNAL, texte + '\n'); } catch {}
}

function notifier(titre, message) {
  if (DRY) return;
  const q = s => JSON.stringify(s.slice(0, 230));
  try { execFileSync('osascript', ['-e', `display notification ${q(message)} with title ${q(titre)}`]); } catch {}
}

const ATTENTES_MIN = [1, 5, 15];

async function lire(url) {
  for (let essai = 0; ; essai++) {
    try {
      const r = await fetch(url, { headers: { 'User-Agent': 'claude-island-tarifs/1.0' }, signal: AbortSignal.timeout(30_000) });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      return await r.text();
    } catch (e) {
      const attente = ATTENTES_MIN[essai];
      if (DRY || attente === undefined) throw new Error(`${url} : ${e.message}`);
      journal(`nouvel essai dans ${attente} min - ${url} : ${e.message}`);
      await new Promise(ok => setTimeout(ok, attente * 60_000));
    }
  }
}

/** Recalcule stats-cache.json, puis les coûts par projet de launchClaude. */
function recalculer() {
  const sortie = execFileSync(process.execPath, [EXECUTEE], { encoding: 'utf-8' }).trim();
  journal(`recalcul : ${sortie}`);
  if (!existsSync(COUTS_LAUNCHER)) return;
  // Un échec ici ne remet pas en cause la mise à jour des tarifs.
  try {
    execFileSync('/usr/bin/env', ['python3', COUTS_LAUNCHER, '--maj'], { encoding: 'utf-8' });
    journal('recalcul : coûts par projet de launchClaude à jour');
  } catch (e) { journal(`ALERTE coûts de launchClaude non recalculés : ${e.message}`); }
}

// ── Taux BCE ──────────────────────────────────────────────────────────
async function tauxBce() {
  const csv = await lire(`${URL_BCE}?startPeriod=${PREMIER_MOIS}-01&format=csvdata`);
  const lignes = csv.trim().split('\n');
  const tete = lignes.shift().split(',');
  const iD = tete.indexOf('TIME_PERIOD'), iV = tete.indexOf('OBS_VALUE');
  const obs = lignes.map(l => l.split(',')).map(c => ({ date: c[iD], v: Number(c[iV]) })).filter(o => o.v > 0);
  if (obs.length < 40) throw new Error(`BCE : ${obs.length} cotations seulement`);
  const parMois = {};
  for (const o of obs) (parMois[o.date.slice(0, 7)] ??= []).push(1 / o.v);
  const usdToEurByMonth = Object.fromEntries(Object.entries(parMois).sort(([a], [b]) => a.localeCompare(b))
    .map(([m, v]) => [m, Math.round(v.reduce((s, x) => s + x, 0) / v.length * 10000) / 10000]));
  return { source: `moyennes mensuelles BCE, cotations jusqu'au ${obs.at(-1).date}`, usdToEurByMonth };
}

/** Écrit les taux mensuels ; un mois absent de la réponse de la BCE est gardé. */
function ecrireTaux(bce) {
  let avant = {};
  try { avant = JSON.parse(readFileSync(TAUX, 'utf-8')).usdToEurByMonth ?? {}; } catch {}
  const mois = Object.fromEntries(Object.entries({ ...avant, ...bce.usdToEurByMonth }).sort(([a], [b]) => a.localeCompare(b)));
  writeFileSync(`${TAUX}.tmp`, JSON.stringify({ source: bce.source, usdToEurByMonth: mois }, null, 2) + '\n');
  renameSync(`${TAUX}.tmp`, TAUX);
  for (const [m, v] of Object.entries(mois)) if (avant[m] !== v) journal(`taux ${m} : ${avant[m] ?? 'nouveau'} → ${v}`);
}

// ── Grille de prix ────────────────────────────────────────────────────
const prix = cellule => {
  const m = /\$\s*([\d.,]+)/.exec(cellule);
  return m ? Number(m[1].replace(/,/g, '')) : NaN;
};

function tableApres(md, titre) {
  const i = md.indexOf(titre);
  if (i < 0) throw new Error(`section « ${titre} » introuvable`);
  const lignes = md.slice(i).split('\n');
  const debut = lignes.findIndex(l => l.startsWith('|'));
  const table = [];
  for (const l of lignes.slice(debut)) { if (!l.startsWith('|')) break; table.push(l); }
  return table.slice(2).map(l => l.split('|').slice(1, -1).map(c => c.trim()));
}

function motif(nom) {
  return nom.replace(/\([^)]*\)/g, '').replace(/^Claude\s+/i, '').trim().toLowerCase().replace(/[\s.]+/g, '-');
}

function grilleDuSite(md) {
  const modeles = new Map();
  for (const [nom, input, w5m, w1h, read, output] of tableApres(md, '## Model pricing')) {
    const p = { input: prix(input), write5m: prix(w5m), write1h: prix(w1h), read: prix(read), output: prix(output) };
    const long = /for prompts over ([\d,]+) tokens/i.exec(nom);
    const m = motif(nom.replace(/\(\[[^\]]*\]\([^)]*\)\)/g, ''));
    if (long) {
      const base = modeles.get(m);
      if (!base) throw new Error(`palier long sans palier de base : ${nom}`);
      base.long = { above: Number(long[1].replace(/,/g, '')), ...p };
    } else modeles.set(m, p);
  }
  const ws = /\$([\d.]+) USD per 1,000 searches/.exec(md);
  // Mode rapide : Claude Island compte ×2 ; on vérifie seulement que c'est toujours vrai.
  const alertes = [];
  try {
    for (const [nom, input, output] of tableApres(md, '### Fast mode pricing')) {
      for (const m of nom.split('/').map(n => motif(n))) {
        const b = modeles.get(m);
        if (b && (prix(input) !== 2 * b.input || prix(output) !== 2 * b.output))
          alertes.push(`mode rapide de ${m} : ${prix(input)}/${prix(output)} au lieu de ×2`);
      }
    }
  } catch (e) { alertes.push(`table du mode rapide illisible (${e.message})`); }
  return { modeles, webSearch: ws ? Number(ws[1]) / 1000 : NaN, alertes };
}

// ── Bloc <tarifs> ─────────────────────────────────────────────────────
const OUVRE = '// <tarifs>\n', FERME = '// </tarifs>';

function blocActuel(source) {
  const i = source.indexOf(OUVRE), j = source.indexOf(FERME);
  if (i < 0 || j < i) throw new Error('balises <tarifs> introuvables dans refresh-claude-stats.mjs');
  const corps = source.slice(i + OUVRE.length, j);
  // Le bloc ne contient que des constantes littérales écrites par ce script.
  const v = new Function(`${corps}; return { PRICING_SOURCE, WEB_SEARCH_USD, PRICING };`)();
  return { i, j, ...v };
}

const nombre = n => String(Math.round(n * 10000) / 10000);
const valeur = v => (typeof v === 'object' ? objet(v) : typeof v === 'string' ? `'${v}'` : nombre(v));
const objet = p => `{ ${Object.entries(p).map(([k, v]) => `${k}: ${valeur(v)}`).join(', ')} }`;
/** Le tarif seul, sans sa date : ce qui se compare au site. */
const tarif = ({ since, ...p }) => p;
/** Le plus long motif d'abord, puis la période la plus récente d'abord (sans `since` en dernier). */
const ordre = (a, b) =>
  b[0].length - a[0].length || a[0].localeCompare(b[0]) || (b[1].since ?? '').localeCompare(a[1].since ?? '');

function ecrireBloc({ source, webSearch, grille }) {
  const lignes = [...grille].sort(ordre);
  return [
    `const PRICING_SOURCE = '${source}';`,
    `const WEB_SEARCH_USD = ${nombre(webSearch * 1000)} / 1000;`,
    'const PRICING = [',
    ...lignes.map(([m, p]) => `  ['${m}', ${objet(p)}],`),
    '];',
    '',
  ].join('\n');
}

function verifier(modeles, webSearch, tauxParMois) {
  const probleme = [];
  if (modeles.size < 10) probleme.push(`${modeles.size} modèles lus seulement`);
  if (!modeles.has('opus-5-5')) probleme.push('Opus 5.5 absent de la table');
  for (const [m, p] of modeles) {
    for (const t of [p, p.long].filter(Boolean))
      for (const k of ['input', 'write5m', 'write1h', 'read', 'output'])
        if (!(t[k] > 0 && t[k] < 1000)) probleme.push(`${m}.${k} illisible (${t[k]})`);
    if (p.read >= p.input || p.output <= p.input) probleme.push(`${m} : grille incohérente`);
  }
  if (!(webSearch > 0 && webSearch < 1)) probleme.push(`recherche web illisible (${webSearch})`);
  for (const [m, taux] of Object.entries(tauxParMois))
    if (!(taux > 0.5 && taux < 1.5)) probleme.push(`taux invraisemblable en ${m} (${taux})`);
  return probleme;
}

// ── Principal ─────────────────────────────────────────────────────────
try {
  if (!existsSync(EXECUTEE)) throw new Error(`copie exécutée introuvable : ${EXECUTEE}`);
  const cibles = CIBLES.filter(c => existsSync(c));
  for (const c of CIBLES.filter(c => !cibles.includes(c))) {
    journal(`ALERTE copie introuvable, non mise à jour : ${c}`);
    notifier('Tarifs Claude : à vérifier', `Copie introuvable (dossier déplacé ?) : ${c}`);
  }
  const [md, bce] = await Promise.all([
    lire(URL_TARIFS),
    tauxBce().catch(e => { journal(`ALERTE taux BCE non lus, taux connus gardés : ${e.message}`); return null; }),
  ]);
  const site = grilleDuSite(md);
  const probleme = verifier(site.modeles, site.webSearch, bce?.usdToEurByMonth ?? {});
  if (probleme.length) throw new Error(`lecture douteuse, rien modifié : ${probleme.join(' ; ')}`);

  if (DRY) console.log(bce);
  else if (bce) ecrireTaux(bce);

  const source = readFileSync(cibles[0], 'utf-8');
  const actuel = blocActuel(source);
  let grille = [...actuel.PRICING].sort(ordre);
  const changements = [];
  for (const [m, p] of site.modeles) {
    const avant = grille.find(([x]) => x === m)?.[1];
    if (!avant) {
      changements.push(`nouveau modèle ${m}`);
      grille.push([m, p]);
    } else if (JSON.stringify(tarif(avant)) !== JSON.stringify(p)) {
      if (RETROACTIF) {
        changements.push(`${m} (rétroactif) : ${objet(tarif(avant))} → ${objet(p)}`);
        grille = grille.filter(([x]) => x !== m);
        grille.push([m, p]);
      } else {
        changements.push(`${m} à partir du ${aujourdhui} : ${objet(tarif(avant))} → ${objet(p)}`);
        grille = grille.filter(([x, q]) => x !== m || q.since !== aujourdhui);
        grille.push([m, { ...p, since: aujourdhui }]);
      }
    }
  }
  if (site.webSearch !== actuel.WEB_SEARCH_USD) changements.push(`recherche web : ${actuel.WEB_SEARCH_USD} → ${site.webSearch} $`);
  for (const a of site.alertes) journal(`ALERTE ${a}`);
  if (site.alertes.length) notifier('Tarifs Claude : à vérifier', site.alertes.join(' ; '));

  if (changements.length === 0) {
    journal(`RAS - grille inchangée (${bce?.source ?? 'taux BCE non lus'})`);
    if (!DRY) recalculer();
    process.exit(0);
  }

  const bloc = ecrireBloc({
    source: `platform.claude.com/docs/en/about-claude/pricing (${aujourdhui})`,
    webSearch: site.webSearch,
    grille,
  });
  const nouveau = source.slice(0, actuel.i + OUVRE.length) + bloc + source.slice(actuel.j);
  // Le fichier réécrit doit rester du JavaScript valide avant de remplacer quoi que ce soit.
  const essai = join(tmpdir(), `refresh-claude-stats-${process.pid}.mjs`);
  writeFileSync(essai, nouveau);
  execFileSync(process.execPath, ['--check', essai]);
  blocActuel(nouveau);

  if (DRY) {
    console.log(changements.join('\n'));
    console.log(bloc);
    process.exit(0);
  }
  for (const cible of cibles) {
    copyFileSync(cible, `${cible}.bak-${aujourdhui}`);
    writeFileSync(cible, nouveau);
  }
  for (const c of changements) journal(`CORRIGÉ ${c}`);
  recalculer();
  notifier('Tarifs Claude mis à jour', `${changements.length} changement(s) : ${changements.join(' ; ')}`);
} catch (e) {
  journal(`ERREUR ${e.message}`);
  notifier('Tarifs Claude : échec de la vérification', e.message);
  process.exit(1);
}
