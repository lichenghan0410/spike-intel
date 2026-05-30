/**
 * spike-intel / analyze.js  —  汇总低配 Intel spike 全矩阵
 *
 * 合并 whisper.cpp 栈(run-whispercpp.ps1) 与 OpenVINO GenAI 栈(run-genai.ps1)
 * 的结果，按 cfg=backend/model 聚合，给出与 ADR-005 两条红线对齐的判定：
 *   CER 红线  : ≤ 9%（exclPart3 口径 —— Part3 是整段长沉默 outlier，见 ADR-004）
 *   延迟门槛  : warm compute ≤ 2000ms（maxComputeMs 全样本最坏值）
 * 并打印 NPU/iGPU 实测利用率（判 NPU 是否成熟的关键证据）。
 *
 * 用法: node analyze.js   (自动读 results/*-latest.json)
 */
const fs = require('fs');
const path = require('path');

const RESULTS = 'D:\\Interview APP\\spike-intel\\results';
const PART3 = 'Part3-Speech-q1';
const CER_REDLINE = 9;      // %
const LAT_THRESHOLD = 2000; // ms

function loadRuns(file) {
  const p = path.join(RESULTS, file);
  if (!fs.existsSync(p)) return [];
  const j = JSON.parse(fs.readFileSync(p, 'utf-8').replace(/^﻿/, ''));
  return j.runs || [];
}

const runs = [...loadRuns('whispercpp-intel-latest.json'), ...loadRuns('genai-intel-latest.json')];
if (!runs.length) {
  console.error('无结果可分析。先跑 run-whispercpp.ps1 / run-genai.ps1。');
  process.exit(1);
}

const byCfg = {};
for (const r of runs) (byCfg[`${r.backend}/${r.model}`] ??= []).push(r);

const avg = a => a.length ? +(a.reduce((x, y) => x + y, 0) / a.length).toFixed(2) : null;
const rows = [];
for (const [cfg, rs] of Object.entries(byCfg)) {
  const ok = rs.filter(r => !r.emptyOrCrash && r.cerPct != null);
  const cersNo3 = ok.filter(r => r.sample !== PART3).map(r => r.cerPct);
  const computes = ok.map(r => r.computeMs).filter(v => v != null);
  const utilAvgs = rs.map(r => r.utilAvgPct).filter(v => v != null);
  const utilMaxs = rs.map(r => r.utilMaxPct).filter(v => v != null);
  const maxCompute = computes.length ? Math.max(...computes) : null;
  const avgCerNo3 = avg(cersNo3);

  rows.push({
    cfg,
    avgCerAll: avg(ok.map(r => r.cerPct)),
    avgCerNoPart3: avgCerNo3,
    part3Cer: rs.find(r => r.sample === PART3)?.cerPct ?? null,
    maxComputeMs: maxCompute,
    maxRtf: ok.length ? Math.max(...ok.map(r => r.rtf).filter(v => v != null)) : null,
    utilEngine: rs[0].utilEngine,
    utilAvgPct: utilAvgs.length ? avg(utilAvgs) : null,
    utilMaxPct: utilMaxs.length ? Math.max(...utilMaxs) : null,
    failures: rs.filter(r => r.emptyOrCrash).length,
    // 红线判定
    passCER: avgCerNo3 != null ? avgCerNo3 <= CER_REDLINE : null,
    passLatency: maxCompute != null ? maxCompute <= LAT_THRESHOLD : null,
    perSample: rs.map(r => ({ s: r.sample.split('-')[0], computeMs: r.computeMs, rtf: r.rtf, cer: r.cerPct, fail: !!r.emptyOrCrash })),
  });
}

// 排序：先达双红线的，再按延迟
rows.sort((a, b) => {
  const score = r => (r.passCER ? 0 : 2) + (r.passLatency ? 0 : 1);
  return score(a) - score(b) || (a.maxComputeMs ?? 9e9) - (b.maxComputeMs ?? 9e9);
});

const mark = b => b == null ? '—' : (b ? '✅' : '❌');
console.log('=== spike-intel 汇总 (warm compute = 模型已加载的单段推理) ===');
console.log(`红线: CER(exclPart3) ≤ ${CER_REDLINE}% , 延迟 maxCompute ≤ ${LAT_THRESHOLD}ms\n`);
for (const r of rows) {
  console.log(`${r.cfg}   CER:${mark(r.passCER)}  延迟:${mark(r.passLatency)}` + (r.failures ? `  (失败${r.failures}例)` : ''));
  console.log(`  avgCER(excl3)=${r.avgCerNoPart3}%  avgCER(all)=${r.avgCerAll}%  Part3=${r.part3Cer}%`);
  console.log(`  maxCompute=${r.maxComputeMs}ms  maxRTF=${r.maxRtf}  util[${r.utilEngine}] avg=${r.utilAvgPct}% max=${r.utilMaxPct}%`);
  for (const p of r.perSample)
    console.log(`    ${p.s.padEnd(6)} compute=${String(p.computeMs ?? 'x').padStart(5)}ms rtf=${String(p.rtf ?? 'x').padEnd(5)} cer=${p.cer ?? 'x'}%${p.fail ? ' FAIL' : ''}`);
  console.log('');
}

// 推荐
const winners = rows.filter(r => r.passCER && r.passLatency);
console.log('--- 结论候选（双红线均过）---');
if (winners.length) {
  for (const w of winners) console.log(`  ${w.cfg}: CER ${w.avgCerNoPart3}% / 最坏 ${w.maxComputeMs}ms / util ${w.utilAvgPct ?? '—'}%`);
  console.log(`  → 建议主路径: ${winners[0].cfg}（达标且通常 delta 最小者优先，见 ADR-005 权衡）`);
} else {
  console.log('  无配置同时过两红线。按 ADR-005: 守 CER 优先 —— 退近实时 small 或保留 Medium 选项。');
}

const outPath = path.join(RESULTS, 'summary.json');
fs.writeFileSync(outPath, JSON.stringify({
  generatedAt: new Date().toISOString(),
  redlines: { cerPct: CER_REDLINE, latencyMs: LAT_THRESHOLD },
  summary: rows, winners: winners.map(w => w.cfg), runs,
}, null, 2), 'utf-8');
console.log('\nsaved', outPath);
