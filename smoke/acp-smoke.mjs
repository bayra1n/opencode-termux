#!/usr/bin/env node
// Smoke test of an OpenCode Termux build, driven the way an ACP client that embeds it (DSH's OpenCode app) does.
//
//   node acp-smoke.mjs <release-dir> [--out report.json] [--expect-version 2.6.4] [--no-fetch] [--keep]
//                      [--root DIR --keep-session | --root DIR --resume-id ID]   (upgrade test: one version makes a
//                      session in DIR and keeps it, the next one resumes it from the same, migrated, database)
//
// <release-dir> is the unpacked release zip: opencode2 (wrapper), opencode2.bin, libopentui.so (optional).
// It runs `opencode2.bin` directly, as that client does, with the same kind of environment: a built env (no
// inherited secrets), LD_LIBRARY_PATH / OPENTUI_LIB_PATH = the release dir, isolated XDG dirs and OPENCODE_TEST_HOME,
// no project config, no self-update, and the v2 config in OPENCODE_CONFIG_CONTENT. Then, over ACP (newline-delimited
// JSON-RPC on stdio), exactly the calls the client makes, minus any prompt:
//   initialize -> session/new -> session/set_config_option (an offered model, then an unoffered one: refused)
//   -> a second process: initialize -> session/resume -> session/delete
// plus `--version` (binary and wrapper), `models opencode`, the process tree and RSS. No prompt is sent, no
// credential is used, nothing is written outside a temp dir under $TMPDIR (removed unless --keep).
// Network: OpenCode's own model-catalog fetch (https://models.opencode.ai / opencode.ai) unless --no-fetch.
// Exit 0 = every required check passed. The JSON report (--out) is what FEASIBILITY.md and CI record.
import { spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { performance } from 'node:perf_hooks'

const args = process.argv.slice(2)
const flag = (name) => args.includes(name)
const opt = (name) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined }
const dir = args[0] && !args[0].startsWith('--') ? resolve(args[0]) : undefined
if (!dir) { console.error('usage: acp-smoke.mjs <release-dir> [--out report.json] [--expect-version V] [--no-fetch] [--keep] [--root DIR] [--keep-session] [--resume-id ID]'); process.exit(2) }
const BIN = join(dir, 'opencode2.bin')
const WRAPPER = join(dir, 'opencode2')
const expectVersion = opt('--expect-version')
const TIMEOUT = Number(process.env.SMOKE_TIMEOUT_MS || 180_000)   // qemu emulation is slow; native is seconds
// Local emulation only: a command prefix that runs an aarch64 bionic program on another host,
// e.g. "qemu-aarch64 -L <termux rootfs>", and the same for a Termux sh script. CI on arm64 leaves both unset.
const words = (v) => String(v || '').split(' ').filter(Boolean)
const EXEC_PREFIX = words(process.env.SMOKE_EXEC_PREFIX)
const SH_PREFIX = words(process.env.SMOKE_SH_PREFIX)
const via = (prefix, file, argv) => (prefix.length ? [prefix[0], [...prefix.slice(1), file, ...argv]] : [file, argv])

// The client's v2 config: every action asks, these tools are denied, and doom_loop is denied last
const OFF = ['skill', 'subagent', 'task', 'execute', 'question', 'todowrite', 'todoread', 'session_move', 'session_rename', 'models', 'list_mcp_resources', 'read_mcp_resource']
const CONFIG = {
  $schema: 'https://opencode.ai/config.json', update: 'disable', share: 'disabled', snapshots: false, lsp: false, formatter: false, warming: false,
  permissions: [{ action: '*', resource: '*', effect: 'ask' }, ...OFF.map(action => ({ action, resource: '*', effect: 'deny' })), { action: 'doom_loop', resource: '*', effect: 'deny' }],
}
const ALLOWLISTED = ['opencode/hy4-flash-free', 'opencode/muse-ember-1.1-free', 'opencode/subq-savant-1.4-free']
const MODEL_GONE_RE = /model not found: opencode\//i   // how the client recognises a model that went away

// --root: a state dir that outlives the run (never removed here); otherwise a fresh temp dir
const ROOT = opt('--root')
const root = ROOT ? (mkdirSync(resolve(ROOT), { recursive: true }), resolve(ROOT)) : mkdtempSync(join(process.env.TMPDIR || tmpdir(), 'oc-smoke-'))
const RESUME_ID = opt('--resume-id')
if (RESUME_ID !== undefined && !/^[A-Za-z0-9_-]{1,80}$/.test(RESUME_ID)) { console.error('bad --resume-id'); process.exit(2) }
const P = Object.fromEntries(['config', 'data', 'state', 'cache', 'home', 'work'].map(k => [k, join(root, k)]))
for (const p of Object.values(P)) mkdirSync(p, { recursive: true })
mkdirSync(join(P.config, 'opencode'), { recursive: true })
writeFileSync(join(P.config, 'opencode', 'opencode.json'), '{"$schema":"https://opencode.ai/config.json"}\n')
writeFileSync(join(P.config, 'opencode', 'AGENTS.md'), 'acp-smoke: no prompt is sent.\n')

const pass = (k) => !/key|secret|token|passw|auth|cookie|credential/i.test(k)
const base = {}
for (const k of ['PATH', 'LANG', 'TERM', 'TZ', 'PREFIX', 'TMPDIR', 'ANDROID_ROOT', 'ANDROID_DATA']) if (process.env[k] && pass(k)) base[k] = process.env[k]
// termux-exec, as the client passes it on: only the one Termux library
const pre = process.env.LD_PRELOAD
if (pre && /^\/[^:\s]*\/lib\/libtermux-exec[^/:\s]*\.so$/.test(pre) && existsSync(pre)) base.LD_PRELOAD = pre
const env = {
  ...base, HOME: P.home, USER: 'smoke',
  LD_LIBRARY_PATH: dir, OPENTUI_LIB_PATH: join(dir, 'libopentui.so'),
  OPENCODE_EXPERIMENTAL_DISABLE_FILEWATCHER: 'true', OPENCODE_DISABLE_FILEWATCHER: 'true',
  XDG_CONFIG_HOME: P.config, XDG_DATA_HOME: P.data, XDG_STATE_HOME: P.state, XDG_CACHE_HOME: P.cache,
  OPENCODE_TEST_HOME: P.home, OPENCODE_DISABLE_PROJECT_CONFIG: '1', OPENCODE_DISABLE_AUTOUPDATE: '1',
  OPENCODE_CONFIG_CONTENT: JSON.stringify(CONFIG),
  ...flag('--no-fetch') ? { OPENCODE_DISABLE_MODELS_FETCH: '1' } : {},
}

const report = { started: new Date().toISOString(), dir, emulated: EXEC_PREFIX.length > 0, node: process.version, platform: process.platform, arch: process.arch, checks: {}, facts: {} }
const fails = []
const check = (name, ok, detail) => { report.checks[name] = { ok: Boolean(ok), ...detail !== undefined ? { detail } : {} }; if (!ok) fails.push(name); console.log(`[smoke] ${ok ? 'ok  ' : 'FAIL'} ${name}${detail !== undefined ? `: ${typeof detail === 'string' ? detail : JSON.stringify(detail)}` : ''}`) }
const fact = (name, v) => { report.facts[name] = v; console.log(`[smoke] fact ${name}: ${typeof v === 'string' ? v : JSON.stringify(v)}`) }
const ms = (t0) => Math.round(performance.now() - t0)

function run(file, argv0, timeout = TIMEOUT, prefix = EXEC_PREFIX) {
  const t0 = performance.now()
  const [cmd, argv] = via(prefix, file, argv0)
  const r = spawnSync(cmd, argv, { env, cwd: P.work, encoding: 'utf8', timeout, maxBuffer: 16 << 20 })
  return { code: r.status, signal: r.signal, out: (r.stdout || '').trim(), err: (r.stderr || '').trim(), ms: ms(t0), error: r.error?.message }
}

/** /proc: the pids under `pid` (children of children too), with their RSS in MB and their command. */
function tree(pid) {
  const kids = new Map()
  for (const d of readdirSync('/proc')) {
    if (!/^\d+$/.test(d)) continue
    try {
      const st = readFileSync(`/proc/${d}/stat`, 'utf8'); const ppid = Number(st.slice(st.lastIndexOf(')') + 2).split(' ')[1])
      kids.set(ppid, [...kids.get(ppid) || [], Number(d)])
    } catch { /* gone */ }
  }
  const out = []; const walk = (p) => {
    let rss, cmd
    try { rss = Math.round(Number(/VmRSS:\s+(\d+)/.exec(readFileSync(`/proc/${p}/status`, 'utf8'))?.[1] || 0) / 1024) } catch { rss = undefined }
    try { cmd = readFileSync(`/proc/${p}/cmdline`, 'utf8').split('\0').filter(Boolean).slice(0, 6).join(' ').replaceAll(root, '$ROOT') } catch { cmd = undefined }
    out.push({ pid: p, rssMb: rss, cmd }); for (const k of kids.get(p) || []) walk(k)
  }
  walk(pid); return out
}

class Acp {
  constructor(cwd) {
    this.child = spawn(...via(EXEC_PREFIX, BIN, ['acp']), { env, cwd, stdio: ['pipe', 'pipe', 'pipe'], detached: true })
    this.id = 0; this.pending = new Map(); this.buf = ''; this.stderr = []; this.updates = []; this.requests = []
    this.child.stdout.setEncoding('utf8')
    this.child.stdout.on('data', (d) => { this.buf += d; let i; while ((i = this.buf.indexOf('\n')) >= 0) { const line = this.buf.slice(0, i); this.buf = this.buf.slice(i + 1); if (line.trim()) this.onLine(line) } })
    this.child.stderr.setEncoding('utf8')
    this.child.stderr.on('data', (d) => { for (const l of d.split('\n')) if (l.trim()) this.stderr.push(l.slice(0, 300)) ; this.stderr.splice(0, Math.max(0, this.stderr.length - 40)) })
    this.exited = new Promise((r) => this.child.on('exit', (code, signal) => { this.exit = { code, signal }; for (const p of this.pending.values()) p.reject(new Error(`exited ${code ?? signal}`)); r() }))
  }
  onLine(line) {
    let m; try { m = JSON.parse(line) } catch { this.stderr.push(`non-JSON on stdout: ${line.slice(0, 200)}`); return }
    if (m.id !== undefined && m.method === undefined) { const p = this.pending.get(m.id); if (!p) return; this.pending.delete(m.id); m.error ? p.reject(Object.assign(new Error(m.error.message), { code: m.error.code, data: m.error.data })) : p.resolve(m.result); return }
    if (m.method === 'session/update') { this.updates.push(m.params?.update?.sessionUpdate); return }
    if (m.method !== undefined && m.id !== undefined) {   // a request to us: refuse permissions, as the client's one-shot does
      this.requests.push(m.method)
      if (m.method === 'session/request_permission') { const o = (m.params?.options || []).find(x => String(x.kind).startsWith('reject')); this.send({ jsonrpc: '2.0', id: m.id, result: o ? { outcome: { outcome: 'selected', optionId: o.optionId } } : { outcome: { outcome: 'cancelled' } } }) }
      else this.send({ jsonrpc: '2.0', id: m.id, error: { code: -32601, message: `${m.method} is not supported by this client` } })
    }
  }
  send(m) { this.child.stdin.write(`${JSON.stringify(m)}\n`) }
  request(method, params, timeout = TIMEOUT) {
    const id = ++this.id
    return new Promise((resolve, reject) => {
      const t = setTimeout(() => { this.pending.delete(id); reject(new Error(`no answer to ${method} in ${timeout} ms`)) }, timeout)
      this.pending.set(id, { resolve: (v) => { clearTimeout(t); resolve(v) }, reject: (e) => { clearTimeout(t); reject(e) } })
      this.send({ jsonrpc: '2.0', id, method, params })
    })
  }
  async stop() {
    const pids = this.child.pid ? tree(this.child.pid).map(p => p.pid) : []
    for (const sig of ['SIGTERM', 'SIGKILL']) {
      try { process.kill(-this.child.pid, sig) } catch { /* gone */ }
      for (const p of pids) { try { process.kill(p, sig) } catch { /* gone */ } }
      if (await Promise.race([this.exited.then(() => true), new Promise(r => setTimeout(() => r(false), 3000))])) break
    }
    await new Promise(r => setTimeout(r, 500))
    return pids.filter(p => existsSync(`/proc/${p}`))
  }
}

const initParams = { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false }, clientInfo: { name: 'opencode-termux', version: 'acp-smoke' } }
const modelOptions = (r) => {
  const o = r?.configOptions?.find(x => x.id === 'model'); if (!o) return { offered: [], current: undefined }
  const offered = (o.options || []).flatMap(x => (Array.isArray(x.options) ? x.options : [x])).map(x => x.value).filter(v => typeof v === 'string')
  return { offered, current: typeof o.currentValue === 'string' ? o.currentValue : undefined }
}
const shape = (v) => (v && typeof v === 'object' && !Array.isArray(v) ? Object.keys(v).sort() : typeof v)

let live   // the ACP process in use, so a failure can show its stderr
try {
  check('files', existsSync(BIN), { bin: existsSync(BIN), wrapper: existsSync(WRAPPER), libopentui: existsSync(join(dir, 'libopentui.so')) })

  const v = run(BIN, ['--version'], 120_000)
  fact('version', v.out.split('\n')[0]); fact('version_ms', v.ms)
  check('--version', v.code === 0 && /\bv?\d+\.\d+\.\d+/.test(v.out) && (!expectVersion || v.out.includes(expectVersion)), v.code === 0 ? v.out.split('\n')[0] : (v.err || v.error || `exit ${v.code ?? v.signal}`).slice(0, 300))
  // under user-mode qemu the wrapper's own `exec opencode2.bin` reaches the host kernel, which cannot run it
  if (existsSync(WRAPPER) && EXEC_PREFIX.length > 0) fact('wrapper --version', 'skipped (emulated: no binfmt for the exec inside the wrapper)')
  else if (existsSync(WRAPPER)) {
    const w = run(WRAPPER, ['--version'], 120_000, SH_PREFIX)
    check('wrapper --version', w.code === 0 && w.out.split('\n')[0] === v.out.split('\n')[0], w.out.split('\n')[0] || (w.err || w.error || '').slice(0, 300))
  }
  const h = run(BIN, ['acp', '--help'], 120_000)
  fact('acp_help', (h.out || h.err).split('\n').filter(l => /--|acp/.test(l)).slice(0, 12))

  // first process: initialize, session/new, model choice, a refused model
  const a = live = new Acp(P.work)
  let t0 = performance.now()
  const init = await a.request('initialize', initParams)
  fact('initialize_ms', ms(t0))
  check('initialize', init?.protocolVersion === 1, { protocolVersion: init?.protocolVersion, agent: init?.agentInfo, authMethods: (init?.authMethods || []).map(m => m.id) })
  fact('initialize_keys', shape(init)); fact('agentCapabilities', init?.agentCapabilities)
  t0 = performance.now()
  const sn = await a.request('session/new', { cwd: P.work, mcpServers: [] })
  fact('session_new_ms', ms(t0))
  const mo = modelOptions(sn)
  check('session/new', typeof sn?.sessionId === 'string', { sessionId: typeof sn?.sessionId, configOptions: (sn?.configOptions || []).map(o => o.id) })
  fact('session_new_keys', shape(sn)); fact('models_offered', mo.offered); fact('model_current', mo.current)
  fact('modes', (sn?.configOptions || []).find(o => o.id === 'mode')?.options?.map(o => o.value) ?? sn?.modes?.availableModes?.map(m => m.id))
  check('free models offered', mo.offered.some(m => /^opencode\/.*(free|pickle)/.test(m)), `${mo.offered.length} offered`)
  fact('allowlisted_offered', ALLOWLISTED.filter(m => mo.offered.includes(m)))
  const pick = ALLOWLISTED.find(m => mo.offered.includes(m)) ?? mo.offered.find(m => m !== mo.current) ?? mo.offered[0]
  if (pick) {
    t0 = performance.now()
    const sc = await a.request('session/set_config_option', { sessionId: sn.sessionId, configId: 'model', value: pick })
    check('set_config_option model', modelOptions(sc).current === pick, { value: pick, current: modelOptions(sc).current, ms: ms(t0) })
  }
  try {
    await a.request('session/set_config_option', { sessionId: sn.sessionId, configId: 'model', value: 'opencode/zz-not-a-model' })
    check('unoffered model refused', false, 'accepted')
  } catch (e) { check('unoffered model refused', MODEL_GONE_RE.test(e.message), { code: e.code, message: String(e.message).slice(0, 200) }) }
  await new Promise(r => setTimeout(r, 1500))
  const procs = tree(a.child.pid)
  fact('process_tree', procs); fact('rss_total_mb', procs.reduce((s, p) => s + (p.rssMb || 0), 0))
  fact('updates_seen', [...new Set(a.updates)]); fact('client_requests_seen', [...new Set(a.requests)])
  const left = await a.stop()
  check('stop leaves nothing', left.length === 0, left)
  fact('stderr_tail_1', a.stderr.slice(-8))

  // second process: resume the session from OpenCode's own database, then delete it (one-shot cleanup)
  const b = live = new Acp(P.work)
  await b.request('initialize', initParams)
  t0 = performance.now()
  try {
    const rs = await b.request('session/resume', { sessionId: sn.sessionId, cwd: P.work, mcpServers: [] })
    check('session/resume (new process)', rs !== undefined, { ms: ms(t0), keys: shape(rs), model: modelOptions(rs).current })
  } catch (e) { check('session/resume (new process)', false, String(e.message).slice(0, 200)) }
  if (RESUME_ID) {   // a session another (older) version created in the same --root
    t0 = performance.now()
    try {
      const ro = await b.request('session/resume', { sessionId: RESUME_ID, cwd: P.work, mcpServers: [] })
      check('session/resume (older version\'s session)', ro !== undefined, { ms: ms(t0), keys: shape(ro), model: modelOptions(ro).current })
    } catch (e) { check('session/resume (older version\'s session)', false, String(e.message).slice(0, 200)) }
  }
  if (flag('--keep-session')) fact('session_id', sn.sessionId)
  else try { await b.request('session/delete', { sessionId: sn.sessionId }, 30_000); fact('session_delete', 'answered') } catch (e) { fact('session_delete', `error: ${String(e.message).slice(0, 160)}`) }
  const left2 = await b.stop()
  check('stop leaves nothing (2nd)', left2.length === 0, left2)
  fact('stderr_tail_2', b.stderr.slice(-8))

  // listing models without credentials (the CLI's own command; --standalone: a private server that exits with it,
  // never OpenCode's background service, which `models` would otherwise start and leave running)
  const m = run(BIN, ['models', '--standalone'], 180_000)
  const ids = m.out.split('\n').map(l => l.trim()).filter(l => /^opencode\//.test(l))
  fact('models_cli', { code: m.code, count: ids.length, free: ids.filter(i => /free|pickle/.test(i)), err: m.code === 0 ? undefined : (m.err || m.error || '').slice(0, 300) })
  fact('db_files', readdirSync(join(P.data, 'opencode')).filter(f => /\.db$/.test(f)))
} catch (e) {
  check('unexpected error', false, String(e?.stack || e).slice(0, 600))
  if (live) { fact('stderr_tail_failed', live.stderr.slice(-20)); fact('process_tree_failed', live.child.pid ? tree(live.child.pid) : []); await live.stop() }
} finally {
  report.finished = new Date().toISOString(); report.ok = fails.length === 0; report.failed = fails
  const out = opt('--out'); if (out) writeFileSync(out, `${JSON.stringify(report, null, 2)}\n`)
  if (!flag('--keep') && !ROOT) rmSync(root, { recursive: true, force: true })
  console.log(`[smoke] ${report.ok ? 'PASS' : `FAIL (${fails.join(', ')})`}`)
  process.exit(report.ok ? 0 : 1)
}
