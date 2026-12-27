// LX06 on-box LX Music source runner (QuickJS + curl)
// Usage: /usr/bin/qjs /usr/libexec/webui/lx_runner.js <job.json> <source.js>
import * as os from 'os';
import * as std from 'std';

// ---- pure JS MD5 (UTF-8) ----
function md5(s) {
  s = String(s);
  const bytes = [];
  for (let i = 0; i < s.length; i++) {
    let c = s.charCodeAt(i);
    if (c < 0x80) bytes.push(c);
    else if (c < 0x800) bytes.push(0xc0 | (c >> 6), 0x80 | (c & 63));
    else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
      const c2 = s.charCodeAt(++i);
      const cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
      bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
    } else bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
  }
  const origLen = bytes.length;
  bytes.push(0x80);
  while ((bytes.length % 64) !== 56) bytes.push(0);
  const bitLen = origLen * 8;
  bytes.push(bitLen & 255, (bitLen >>> 8) & 255, (bitLen >>> 16) & 255, (bitLen >>> 24) & 255, 0, 0, 0, 0);
  const K = new Array(64);
  for (let i = 0; i < 64; i++) K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) >>> 0;
  let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
  const rotl = (x, n) => ((x << n) | (x >>> (32 - n))) >>> 0;
  for (let off = 0; off < bytes.length; off += 64) {
    const M = new Array(16);
    for (let j = 0; j < 16; j++) M[j] = (bytes[off + j * 4] | (bytes[off + j * 4 + 1] << 8) | (bytes[off + j * 4 + 2] << 16) | (bytes[off + j * 4 + 3] << 24)) >>> 0;
    let A = a0, B = b0, C = c0, D = d0;
    for (let i = 0; i < 64; i++) {
      let F, g;
      if (i < 16) { F = (B & C) | (~B & D); g = i; }
      else if (i < 32) { F = (D & B) | (~D & C); g = (5 * i + 1) % 16; }
      else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16; }
      else { F = C ^ (B | ~D); g = (7 * i) % 16; }
      F = (F + A + K[i] + M[g]) >>> 0;
      A = D; D = C; C = B; B = (B + rotl(F, [[7,12,17,22],[5,9,14,20],[4,11,16,23],[6,10,15,21]][Math.floor(i/16)][i % 4])) >>> 0;
    }
    a0 = (a0 + A) >>> 0; b0 = (b0 + B) >>> 0; c0 = (c0 + C) >>> 0; d0 = (d0 + D) >>> 0;
  }
  const hex = (n) => { let r = ''; for (let i = 0; i < 4; i++) r += ((n >>> (i * 8)) & 255).toString(16).padStart(2, '0'); return r; };
  return hex(a0) + hex(b0) + hex(c0) + hex(d0);
}


// ---- AES encrypt (ECB/CBC, PKCS7) for lx.utils.crypto.aesEncrypt ----
// Standard LX sources (wy eapi) need it; QuickJS has no crypto.
function _bytesOf(v) {
  if (v == null) return [];
  if (typeof v === 'string') { const b=[]; for (let i=0;i<v.length;i++){let c=v.charCodeAt(i); if(c<0x80)b.push(c); else if(c<0x800)b.push(0xc0|(c>>6),0x80|(c&63)); else if(c>=0xd800&&c<=0xdbff&&i+1<v.length){const c2=v.charCodeAt(++i);const cp=0x10000+((c-0xd800)<<10)+(c2-0xdc00);b.push(0xf0|(cp>>18),0x80|((cp>>12)&63),0x80|((cp>>6)&63),0x80|(cp&63));} else b.push(0xe0|(c>>12),0x80|((c>>6)&63),0x80|(c&63));} return b; }
  if (Array.isArray(v)) return v.map(x=>x&255);
  if (typeof v === 'object' && typeof v.length === 'number') { const b=[]; for(let i=0;i<v.length;i++) b.push(v[i]&255); return b; }
  return _bytesOf(String(v));
}
const _AES_SBOX = (() => {
  const s = new Array(256); let p=1,q=1;
  do { p = p ^ ((p<<1)&255) ^ (p&0x80 ? 0x1b : 0); q ^= q<<1; q ^= q<<2; q ^= q<<4; q &= 255; if (q&0x80) q ^= 0x09; q &= 255;
    const x = q ^ ((q<<1)|(q>>7)) ^ ((q<<2)|(q>>6)) ^ ((q<<3)|(q>>5)) ^ ((q<<4)|(q>>4));
    s[p] = (x ^ 0x63) & 255;
  } while (p !== 1);
  s[0] = 0x63; return s;
})();
function _aesEncryptBlock(block, roundKeys) {
  const s = block.slice();
  const addRK = (r) => { for (let i=0;i<16;i++) s[i] ^= roundKeys[r*16+i]; };
  const xtime = (x) => ((x<<1) ^ (x&0x80 ? 0x1b : 0)) & 255;
  addRK(0);
  const rounds = roundKeys.length/16 - 1;
  for (let r=1;r<=rounds;r++) {
    for (let i=0;i<16;i++) s[i] = _AES_SBOX[s[i]];
    const t = s.slice();
    for (let row=0;row<4;row++) for (let col=0;col<4;col++) s[col*4+row] = t[((col+row)%4)*4+row];
    if (r < rounds) for (let col=0;col<4;col++) {
      const a=s[col*4],b=s[col*4+1],c=s[col*4+2],d=s[col*4+3];
      s[col*4]   = xtime(a) ^ (xtime(b)^b) ^ c ^ d;
      s[col*4+1] = a ^ xtime(b) ^ (xtime(c)^c) ^ d;
      s[col*4+2] = a ^ b ^ xtime(c) ^ (xtime(d)^d);
      s[col*4+3] = (xtime(a)^a) ^ b ^ c ^ xtime(d);
    }
    addRK(r);
  }
  return s;
}
function aesEncrypt(data, mode, key, iv) {
  const kb = _bytesOf(key);
  if (![16,24,32].includes(kb.length)) throw new Error('aes key length');
  const Nk = kb.length/4, Nr = Nk+6;
  const w = kb.slice();
  const rcon = [1,2,4,8,16,32,64,128,27,54,108,216,171,77];
  for (let i=Nk;i<4*(Nr+1);i++) {
    let t = w.slice((i-1)*4, i*4);
    if (i % Nk === 0) t = [_AES_SBOX[t[1]] ^ rcon[i/Nk-1], _AES_SBOX[t[2]], _AES_SBOX[t[3]], _AES_SBOX[t[0]]];
    else if (Nk > 6 && i % Nk === 4) t = t.map(x=>_AES_SBOX[x]);
    for (let j=0;j<4;j++) w.push(w[(i-Nk)*4+j] ^ t[j]);
  }
  let plain = _bytesOf(data);
  const pad = 16 - (plain.length % 16);
  for (let i=0;i<pad;i++) plain.push(pad);
  const m = String(mode||'aes-128-ecb').toLowerCase();
  let prev = _bytesOf(iv || '');
  while (prev.length < 16) prev.push(0);
  const out = [];
  for (let off=0;off<plain.length;off+=16) {
    let block = plain.slice(off, off+16);
    if (m.includes('cbc')) block = block.map((x,i)=>x ^ prev[i]);
    const enc = _aesEncryptBlock(block, w);
    prev = enc;
    for (const x of enc) out.push(x);
  }
  return new Uint8Array(out);
}
function _bufToString(buf, enc) {
  const b = _bytesOf(buf);
  if (enc === 'hex') return b.map(x=>x.toString(16).padStart(2,'0')).join('');
  if (enc === 'base64') { const A='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'; let o=''; for(let i=0;i<b.length;i+=3){const a=b[i],c=b[i+1],d=b[i+2]; o+=A[a>>2]+A[((a&3)<<4)|((c||0)>>4)]+(c===undefined?'=':A[((c&15)<<2)|((d||0)>>6)])+(d===undefined?'=':A[d&63]);} return o; }
  let o=''; for (let i=0;i<b.length;) { const c=b[i++]; if(c<0x80)o+=String.fromCharCode(c); else if(c<0xe0)o+=String.fromCharCode(((c&31)<<6)|(b[i++]&63)); else if(c<0xf0)o+=String.fromCharCode(((c&15)<<12)|((b[i++]&63)<<6)|(b[i++]&63)); else { const cp=((c&7)<<18)|((b[i++]&63)<<12)|((b[i++]&63)<<6)|(b[i++]&63); const v=cp-0x10000; o+=String.fromCharCode(0xd800|(v>>10),0xdc00|(v&1023)); } }
  return o;
}
function _bufFrom(v, enc) {
  if (typeof v === 'string' && enc === 'hex') { const b=[]; for(let i=0;i+1<v.length;i+=2)b.push(parseInt(v.substr(i,2),16)); return new Uint8Array(b); }
  if (typeof v === 'string' && enc === 'base64') { const A='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'; const b=[]; let acc=0,bits=0; for(const ch of v){const idx=A.indexOf(ch); if(idx<0)continue; acc=(acc<<6)|idx; bits+=6; if(bits>=8){bits-=8;b.push((acc>>bits)&255);}} return new Uint8Array(b); }
  return new Uint8Array(_bytesOf(v));
}

const jobFile = scriptArgs[1];
const srcFile = scriptArgs[2];
const job = JSON.parse(std.loadFile(jobFile));
const sourceCode = std.loadFile(srcFile);
const seq = os.getpid();
const timeout = Math.min(12, Math.max(2, job.timeout || 8));

let handlers = {};
let inited = null;

function parseHeaders(raw) {
  const h = {};
  const lines = String(raw || '').split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const p = lines[i].indexOf(':');
    if (p > 0) {
      const k = lines[i].slice(0, p).trim().toLowerCase();
      const v = lines[i].slice(p + 1).trim();
      if (k === 'set-cookie') h[k] = (h[k] ? h[k] + '; ' : '') + v;
      else h[k] = v;
    }
  }
  return h;
}


// ---- host polyfills: QuickJS has os.setTimeout but no global timers/URL.
// Standard LX sources (e.g. allinone) use setTimeout/clearTimeout and
// new URL(); without these they die with "'setTimeout' is not defined".
globalThis.setTimeout = (fn, ms, ...a) => os.setTimeout(() => fn(...a), Math.max(0, ms|0));
globalThis.clearTimeout = (id) => { try { os.clearTimeout(id); } catch (_) {} };
globalThis.setInterval = (fn, ms, ...a) => {
  const box = { id: 0, dead: false };
  const tick = () => { if (box.dead) return; try { fn(...a); } catch (_) {} if (!box.dead) box.id = os.setTimeout(tick, Math.max(1, ms|0)); };
  box.id = os.setTimeout(tick, Math.max(1, ms|0));
  return box;
};
globalThis.clearInterval = (box) => { if (box && typeof box === 'object') { box.dead = true; try { os.clearTimeout(box.id); } catch (_) {} } };
class LxURL {
  constructor(url, base) {
    let u = String(url == null ? '' : url).trim();
    if (base !== undefined && base !== null && String(base) !== '') {
      const b = new LxURL(String(base));
      if (/^https?:\/\//i.test(u)) { /* absolute */ }
      else if (u.startsWith('//')) u = b.protocol + u;
      else if (u.startsWith('/')) u = b.origin + u;
      else if (u.startsWith('?')) u = b.origin + b.pathname + u;
      else if (u.startsWith('#')) u = b.origin + b.pathname + b.search + u;
      else if (u === '') u = b.href;
      else {
        let dir = b.pathname.replace(/[^/]*$/, '');
        let rel = u;
        while (rel.startsWith('../')) { rel = rel.slice(3); dir = dir.replace(/[^/]+\/$/, ''); }
        if (rel.startsWith('./')) rel = rel.slice(2);
        u = b.origin + dir + rel;
      }
    }
    const m = u.match(/^(https?):\/\/([^/?#]+)([^?#]*)(\?[^#]*)?(#.*)?$/i);
    if (!m) throw new TypeError('Invalid URL: ' + u);
    this.protocol = m[1].toLowerCase() + ':';
    this.host = m[2];
    const hp = this.host.match(/^(.*):(\d+)$/);
    this.hostname = hp ? hp[1] : this.host;
    this.port = hp ? hp[2] : '';
    this.pathname = m[3] || '/';
    this.search = m[4] || '';
    this.hash = m[5] || '';
    this.origin = this.protocol + '//' + this.host;
    this.href = this.origin + this.pathname + this.search + this.hash;
    const sp = this.search.replace(/^\?/, '');
    const params = {};
    if (sp) for (const kv of sp.split('&')) { const i = kv.indexOf('='); const k = decodeURIComponent(i >= 0 ? kv.slice(0, i) : kv); params[k] = i >= 0 ? decodeURIComponent(kv.slice(i + 1).replace(/\+/g, ' ')) : ''; }
    this.searchParams = { get: (k) => (k in params ? params[k] : null), has: (k) => k in params, toString: () => sp };
  }
  toString() { return this.href; }
}
globalThis.URL = LxURL;
globalThis.URLSearchParams = class {
  constructor(init) {
    this._p = {};
    if (typeof init === 'string') {
      for (const kv of init.replace(/^\?/, '').split('&')) { if (!kv) continue; const i = kv.indexOf('='); this._p[decodeURIComponent(i >= 0 ? kv.slice(0, i) : kv)] = i >= 0 ? decodeURIComponent(kv.slice(i + 1).replace(/\+/g, ' ')) : ''; }
    } else if (init && typeof init === 'object') { for (const k of Object.keys(init)) this._p[k] = String(init[k]); }
  }
  get(k) { return k in this._p ? this._p[k] : null; }
  has(k) { return k in this._p; }
  set(k, v) { this._p[k] = String(v); }
  append(k, v) { this._p[k] = String(v); }
  delete(k) { delete this._p[k]; }
  toString() { return Object.keys(this._p).map(k => encodeURIComponent(k) + '=' + encodeURIComponent(this._p[k])).join('&'); }
};

function lxRequest(url, options, cb) {
  const opt = options || {};
  const method = opt.method || 'GET';
  const hdrFile = `/tmp/lx_h_${seq}`;
  const bodyFile = `/tmp/lx_b_${seq}`;
  const mUp = String(method).toUpperCase();
  if (!['GET','POST','PUT','HEAD'].includes(mUp)) return cb(new Error('bad method'), null);
  if (!/^https?:\/\//i.test(String(url))) return cb(new Error('bad url'), null);
  const _host = (String(url).match(/^https?:\/\/(?:[^@/]*@)?(\[[^\]]+\]|[^\/:?#]+)/i) || [])[1] || '';
  if (/^(localhost|.*\.local)$/i.test(_host) || /^127\./.test(_host) || /^10\./.test(_host) || /^192\.168\./.test(_host) || /^169\.254\./.test(_host) || /^172\.(1[6-9]|2\d|3[01])\./.test(_host) || _host === '[::1]' || _host === '0.0.0.0') return cb(new Error('blocked private host'), null);
  const reqTimeout = Math.max(1, Math.min(timeout, Math.ceil((Number(opt.timeout) > 0 ? Number(opt.timeout) : timeout * 1000) / 1000)));
  const args = ['curl', '-sS', '--proto', '=http,https', '--proto-redir', '=http,https', '--max-filesize', '4194304', '--max-redirs', '5', '--connect-timeout', String(Math.min(2, reqTimeout)), '-m', String(reqTimeout), '-X', mUp, '-D', hdrFile, '-o', bodyFile];
  if (opt.headers) {
    if (Array.isArray(opt.headers)) {
      for (const item of opt.headers) {
        if (item && item.key) args.push('-H', `${String(item.key).replace(/[\r\n:]/g,'')}: ${String(item.value == null ? '' : item.value).replace(/[\r\n]/g,' ')}`);
      }
    } else if (typeof opt.headers === 'object') {
      for (const k of Object.keys(opt.headers)) args.push('-H', `${String(k).replace(/[\r\n:]/g,'')}: ${String(opt.headers[k]).replace(/[\r\n]/g,' ')}`);
    }
  }
  if (opt.body !== undefined && opt.body !== null) {
    args.push('--data-binary', typeof opt.body === 'string' ? opt.body : JSON.stringify(opt.body));
  } else if (opt.form && typeof opt.form === 'object') {
    args.push('--data-binary', Object.keys(opt.form).map(k => encodeURIComponent(k) + '=' + encodeURIComponent(opt.form[k])).join('&'));
  }
  args.push('--', String(url));
  let rc = -1;
  try { rc = os.exec(args); } catch (e) { os.remove(hdrFile); os.remove(bodyFile); return cb(e, null); }
  const hdr = std.loadFile(hdrFile) || '';
  const m = hdr.match(/HTTP\/\S+\s+(\d+)/);
  const statusCode = m ? parseInt(m[1], 10) : 0;
  const raw = std.loadFile(bodyFile) || '';
  let body = raw;
  try { body = JSON.parse(raw); } catch (_) {}
  os.remove(hdrFile); os.remove(bodyFile);
  cb(rc === 0 ? null : new Error('curl rc=' + rc), {
    statusCode, statusMessage: '', headers: parseHeaders(hdr), body,
    raw, bytes: raw.length,
  });
  return () => {}; // abort handle (curl is synchronous; nothing to abort)
}

globalThis.lx = {
  EVENT_NAMES: { inited: 'inited', request: 'request', updateAlert: 'updateAlert' },
  request: lxRequest,
  on: (evt, fn) => { handlers[evt] = fn; },
  send: (evt, data) => { if (evt === 'inited') inited = data; },
  utils: {
    crypto: { md5: (s) => md5(s), aesEncrypt: (d, m, k, iv) => aesEncrypt(d, m, k, iv) },
    buffer: { from: (s, enc) => _bufFrom(s, enc), bufToString: (b, enc) => _bufToString(b, enc) },
    stringify: JSON.stringify, parse: JSON.parse,
  },
  env: 'node', version: '99.0.0',
  currentScriptInfo: { version: job.script_version || '1.0.0', tag: job.source_id || '' },
};
globalThis.console = { log() {}, warn() {}, error() {}, group() {}, groupEnd() {} };
globalThis.Buffer = { from: (s, enc) => _bufFrom(s, enc) };
globalThis.fetch = undefined;

try {
  std.evalScript(sourceCode, { filename: srcFile });
} catch (e) {
  print(JSON.stringify({ ok: false, stage: 'load', error: String(e) }));
  std.exit(0);
}

try {
  if (handlers.inited) Promise.resolve(handlers.inited({})).catch(() => {});
} catch (_) {}

const req = handlers.request;
if (!req) {
  print(JSON.stringify({ ok: false, stage: 'no_handler', sources: inited }));
  std.exit(0);
}

// Normalize search/musicUrl here (qjs ~10ms) so the shell side needs no
// jq at all: each jq call costs ~520ms on this box and was the dominant
// search latency (2026-12-26). Output shapes consumed by lx_source_lib:
//   search   -> {ok:true,action,source,count,songs:[normalized...]}
//   musicUrl -> {ok:true,action,source,url}
function _pick(o, keys, dflt) {
  for (const k of keys) { const v = o ? o[k] : undefined; if (v !== undefined && v !== null && v !== '') return v; }
  return dflt;
}
function _normSongs(result) {
  let list = [];
  if (Array.isArray(result)) list = result;
  else if (result && typeof result === 'object') {
    list = result.songs || result.list || result.data || [];
    if (!Array.isArray(list)) list = [];
  }
  return list.slice(0, 12).map((x) => {
    x = (x && typeof x === 'object') ? x : {};
    let singer = _pick(x, ['singer', 'artists', 'author', 'artist'], '');
    if (Array.isArray(singer)) singer = singer.map((a) => (a && typeof a === 'object') ? (a.name || '') : String(a)).join(' / ');
    return {
      id: String(_pick(x, ['id', 'songId', 'hash', 'mid'], '')),
      name: String(_pick(x, ['name', 'title', 'songname'], '')),
      singer: String(singer),
      album: String(_pick(x, ['albumName', 'album'], '')),
      source: String(x.source || job.source || 'kw'),
      meta: (x.meta && typeof x.meta === 'object') ? x.meta : {},
      hash: x.hash || '', songmid: x.songmid || '',
      interval: x.interval || '', img: x.img || '',
    };
  });
}
Promise.resolve(req({ action: job.action, source: job.source, info: job.info || {} }))
  .then((result) => {
    let payload;
    if (job.action === 'search') {
      const songs = _normSongs(result);
      payload = { ok: true, action: job.action, source: job.source, count: songs.length, songs };
    } else if (job.action === 'musicUrl') {
      let url = '';
      if (typeof result === 'string') url = result;
      else if (result && typeof result === 'object') url = result.url || result.link || '';
      payload = { ok: true, action: job.action, source: job.source, url: String(url || '') };
    } else {
      payload = { ok: true, action: job.action, source: job.source, result };
    }
    const out = JSON.stringify(payload);
    print(out.length > 120000 ? out.slice(0, 120000) : out);
  })
  .catch((e) => {
    print(JSON.stringify({ ok: false, stage: 'request', error: String(e && e.message || e) }));
  });
