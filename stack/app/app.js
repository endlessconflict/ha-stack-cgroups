'use strict';
// ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
// API del proyecto HA. Un proceso primario (node:cluster) lanza N workers que comparten el puerto 3000.
// Cada worker tiene su propio bucle de eventos y usa el threadpool de libuv (UV_THREADPOOL_SIZE) para crypto.
const cluster = require('node:cluster');
const http = require('node:http');
const os = require('node:os');
const crypto = require('node:crypto');

const NOMBRE = process.env.APP_NOMBRE || os.hostname();
const PEDIDOS = process.env.APP_WORKERS || 'auto';
// En Node 22 availableParallelism() respeta la cuota cpu.max del cgroup (--cpus 2 -> 2).
const N = PEDIDOS === 'auto' ? os.availableParallelism() : Math.max(1, Number(PEDIDOS));
const dormir = ms => new Promise(r => setTimeout(r, ms));

if (cluster.isPrimary) primario(); else worker();

function primario() {
  process.title = 'app-primario';
  let saliendo = false;
  console.log(`[${NOMBRE}] primario pid=${process.pid}: ${N} workers (APP_WORKERS=${PEDIDOS}, ` +
    `availableParallelism=${os.availableParallelism()}, cpus=${os.cpus().length}, UV_THREADPOOL_SIZE=${process.env.UV_THREADPOOL_SIZE || 4})`);
  for (let i = 0; i < N; i++) cluster.fork();
  cluster.on('exit', (w, code, sig) => {
    console.log(`[${NOMBRE}] worker pid=${w.process.pid} terminó code=${code} sig=${sig}`);
    if (!saliendo) cluster.fork();                       // supervisor: un worker caído se reemplaza
    else if (Object.keys(cluster.workers).length === 0) process.exit(0);
  });
  const terminar = () => {
    if (saliendo) return;
    saliendo = true;
    console.log(`[${NOMBRE}] SIGTERM: drenando workers`);
    for (const w of Object.values(cluster.workers)) w.process.kill('SIGTERM');
    setTimeout(() => process.exit(0), 8000).unref();
  };
  process.on('SIGTERM', terminar);
  process.on('SIGINT', terminar);
}

function worker() {
  process.title = 'app-worker';
  const mysql = require('mysql2/promise');
  const Redis = require('ioredis');
  const etiqueta = `[${NOMBRE}/${process.pid}]`;

  // ---------- MySQL: el primario es el nodo con read_only=0 (descubrimiento del lado del cliente) ----------
  const DB_NODOS = (process.env.DB_NODOS || '').split(',');
  const TAM_POOL = Number(process.env.DB_POOL || 8);
  const clave = require('node:fs').readFileSync(process.env.DB_PASS_FILE || '/run/secrets/app_db', 'utf8').trim();
  const pools = DB_NODOS.map(host => mysql.createPool({
    host, port: 3306, user: 'app', password: clave, database: 'tienda',
    connectionLimit: TAM_POOL, maxIdle: TAM_POOL, idleTimeout: 30000, connectTimeout: 1000,
    enableKeepAlive: true, waitForConnections: true, queueLimit: 0,
  }));
  let primarioDb = -1;
  let enCurso = null;

  function descubrir() {
    if (enCurso) return enCurso;
    enCurso = Promise.all(pools.map(p => p.query('SELECT @@global.read_only AS ro, @@server_id AS id')
      .then(([f]) => f[0]).catch(() => null)))
      .then(r => {
        const i = r.findIndex(x => x && Number(x.ro) === 0);
        if (i !== primarioDb) console.log(`${etiqueta} primario MySQL: ${i < 0 ? 'ninguno' : DB_NODOS[i]}`);
        primarioDb = i;
        return i;
      })
      .finally(() => { enCurso = null; });
    return enCurso;
  }
  setInterval(() => { descubrir().catch(() => {}); }, 1000).unref();
  descubrir().catch(() => {});

  const TRANSITORIOS = new Set(['ECONNREFUSED', 'ECONNRESET', 'ETIMEDOUT', 'EHOSTUNREACH', 'EPIPE',
    'PROTOCOL_CONNECTION_LOST', 'ER_OPTION_PREVENTS_STATEMENT', 'ER_SERVER_SHUTDOWN', 'ER_CON_COUNT_ERROR']);
  const transitorio = e => TRANSITORIOS.has(e.code) || [1290, 1836, 1053, 2013, 2006, 4031].includes(e.errno) ||
    /closed state|Connection lost|connect ETIMEDOUT/i.test(e.message || '');

  // Ejecuta en el primario. Durante una conmutación reintenta hasta 10 s: el cliente espera en lugar de fallar.
  async function db(q, params) {
    const limite = Date.now() + 10000;
    for (;;) {
      const i = primarioDb >= 0 ? primarioDb : await descubrir();
      if (i >= 0) {
        try {
          const [filas] = await pools[i].query(q, params);
          return { filas, nodo: DB_NODOS[i] };
        } catch (e) {
          if (!transitorio(e)) throw e;
          primarioDb = -1;
        }
      }
      if (Date.now() > limite) throw new Error('sin primario MySQL');
      await dormir(200);
    }
  }

  // ---------- Redis: la dirección del maestro se pide a los Sentinel ----------
  const redis = new Redis({
    sentinels: (process.env.SENTINELAS || '').split(',').map(host => ({ host, port: 26379 })),
    name: 'mymaster',
    sentinelRetryStrategy: () => 100,
    retryStrategy: () => 100,
    connectTimeout: 300,               // la IP de un contenedor detenido no responde: fallar rápido y reintentar
    maxRetriesPerRequest: 25,          // 25 x (300 + 100) ms: una orden puede esperar ~10 s a que haya maestro
    enableOfflineQueue: true,
    failoverDetector: true,            // se suscribe a +switch-master de los Sentinel
    reconnectOnError: e => (String(e.message).startsWith('READONLY') ? 2 : false),
  });
  let redisDir = '';
  redis.on('ready', () => {
    const s = redis.stream;
    redisDir = s ? `${s.remoteAddress}:${s.remotePort}` : '';
    console.log(`${etiqueta} Redis maestro: ${redisDir}`);
  });
  redis.on('error', () => {});
  // Si +switch-master llega justo mientras ioredis consulta a un Sentinel, la conexión pasa a 'end' y la librería ya
  // no reintenta: el worker quedaría sin Redis hasta reiniciarlo. Se vuelve a conectar, salvo en el apagado ordenado.
  let cerrando = false;
  redis.on('end', () => { if (!cerrando) setTimeout(() => redis.connect().catch(() => {}), 100); });
  async function incrementar(k) {      // esa misma carrera corta la orden en espera: se repite hasta 10 s
    const limite = Date.now() + 10000;
    for (;;) {
      try { return await redis.incr(k); } catch (e) {
        if (e.message !== 'Connection is closed.' || Date.now() > limite) throw e;
        await dormir(100);
      }
    }
  }
  // El temporizador se cancela apenas gana la orden: si quedara vivo 3 s, retendría (vía Promise.race) el valor
  // ganador de cada petición. A miles de req/s eso son cientos de MB y V8 aborta con "heap out of memory".
  const conTimeout = (p, ms) => {
    let t;
    const limite = new Promise((_, mal) => { t = setTimeout(() => mal(new Error('timeout')), ms); });
    return Promise.race([p, limite]).finally(() => clearTimeout(t));
  };

  let hits = 0, misses = 0;

  async function producto(id, usarCache) {
    const k = `prod:${id}`;
    if (usarCache) {
      try {
        const v = await conTimeout(redis.get(k), 3000);
        if (v) { hits++; return { producto: JSON.parse(v), fuente: 'redis' }; }
      } catch { /* sin Redis se sirve desde MySQL: degradación, no error */ }
      misses++;
    }
    const { filas, nodo } = await db('SELECT id, nombre, categoria, precio, stock, descripcion FROM productos WHERE id = ?', [id]);
    if (!filas.length) return null;
    if (usarCache) redis.set(k, JSON.stringify(filas[0]), 'EX', 300).catch(() => {});
    return { producto: filas[0], fuente: nodo };
  }

  // Página del catálogo guardada como JSON en Redis; el worker la parsea, ordena y resume (CPU en el bucle de eventos).
  const TAM = Number(process.env.CATALOGO_TAM || 100);
  async function catalogo(pagina) {
    const k = `cat:${TAM}:${pagina}`;
    let txt = null;
    try { txt = await conTimeout(redis.get(k), 3000); } catch { /* sigue con MySQL */ }
    if (txt) hits++;
    else {
      misses++;
      const { filas } = await db('SELECT id, nombre, categoria, precio, stock, descripcion FROM productos WHERE id > ? ORDER BY id LIMIT ?', [pagina * TAM, TAM]);
      txt = JSON.stringify(filas);
      redis.set(k, txt, 'EX', 600).catch(() => {});
    }
    const items = JSON.parse(txt).sort((a, b) => a.precio - b.precio);
    return {
      pagina, n: items.length,
      total: items.reduce((s, x) => s + Number(x.precio), 0).toFixed(2),
      baratos: items.slice(0, 5).map(x => x.id),
      firma: crypto.createHash('sha256').update(txt).digest('hex').slice(0, 16),
    };
  }

  // Alta idempotente: el cliente puede mandar su propio id; repetir la petición no duplica el pedido.
  async function crearPedido(c) {
    const id = c.id || crypto.randomUUID();
    const prod = Number(c.producto) || 1 + Math.floor(Math.random() * 200000);
    const { nodo } = await db('INSERT INTO pedidos (id, producto_id, cantidad, instancia) VALUES (?, ?, ?, ?) ' +
      'ON DUPLICATE KEY UPDATE id = id', [id, prod, Number(c.cantidad) || 1, NOMBRE]);
    redis.incr(`ventas:${prod}`).catch(() => {});
    return { id, db: nodo };
  }

  // pbkdf2 asíncrono: corre en un hilo del threadpool de libuv, no en el bucle de eventos.
  const hash = n => new Promise((ok, mal) =>
    crypto.pbkdf2('clave', 'sal', n, 32, 'sha256', (e, k) => (e ? mal(e) : ok(k.toString('hex').slice(0, 16)))));

  const leerCuerpo = req => new Promise(ok => {
    let b = '';
    req.on('data', d => { if (b.length < 4096) b += d; });
    req.on('end', () => { try { ok(b ? JSON.parse(b) : {}); } catch { ok({}); } });
  });

  function enviar(res, codigo, obj) {
    const cuerpo = JSON.stringify({ ...obj, instancia: NOMBRE });
    res.writeHead(codigo, { 'Content-Type': 'application/json', 'X-Instancia': `${NOMBRE}/${process.pid}` });
    res.end(cuerpo);
  }

  const server = http.createServer(async (req, res) => {
    const u = new URL(req.url, 'http://x');
    const p = u.pathname;
    try {
      if (p === '/salud') return enviar(res, 200, { ok: true, pid: process.pid });
      if (p === '/api/estado') return enviar(res, 200, {
        pid: process.pid, workers: N, threadpool: Number(process.env.UV_THREADPOOL_SIZE || 4),
        db_primario: DB_NODOS[primarioDb] || null, redis: redisDir, hits, misses, uptime_s: Math.round(process.uptime()),
      });
      if (p.startsWith('/api/producto/')) {
        const r = await producto(Number(p.split('/')[3]), u.searchParams.get('cache') !== '0');
        return r ? enviar(res, 200, r) : enviar(res, 404, { error: 'producto no existe' });
      }
      if (p === '/api/catalogo') return enviar(res, 200, await catalogo(Number(u.searchParams.get('pagina') ?? Math.floor(Math.random() * 20))));
      if (p === '/api/pedido' && req.method === 'POST') return enviar(res, 201, await crearPedido(await leerCuerpo(req)));
      if (p.startsWith('/api/pedido/')) {
        const { filas, nodo } = await db('SELECT id, producto_id, cantidad, instancia, creado FROM pedidos WHERE id = ?', [p.split('/')[3]]);
        return filas.length ? enviar(res, 200, { pedido: filas[0], db: nodo }) : enviar(res, 404, { error: 'pedido no existe' });
      }
      if (p === '/api/cache') return enviar(res, 200, { valor: await incrementar('sondeo:contador'), redis: redisDir });
      if (p === '/api/hash') return enviar(res, 200, { hash: await hash(Number(u.searchParams.get('n') || 5000)) });
      return enviar(res, 404, { error: 'ruta no encontrada' });
    } catch (e) {
      return enviar(res, 503, { error: e.message });
    }
  });
  server.keepAliveTimeout = 65000;   // mayor que el keepalive de nginx (60 s): evita reusar un socket que Node ya cerró
  server.headersTimeout = 66000;
  server.listen(Number(process.env.PORT || 3000));

  process.on('SIGTERM', () => {     // apagado ordenado: deja de aceptar, termina lo que está en curso y cierra pools
    cerrando = true;
    server.close(() => {
      redis.quit().catch(() => {});
      Promise.allSettled(pools.map(p => p.end())).finally(() => process.exit(0));
    });
    server.closeIdleConnections();
    setTimeout(() => process.exit(0), 5000).unref();
  });
}
