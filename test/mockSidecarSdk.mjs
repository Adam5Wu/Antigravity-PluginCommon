/**
 * Contract-faithful Node.js sidecar_sdk test double for CI runs without the host SDK.
 */
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const PRELOAD_JS = readFileSync(join(__dirname, 'mockSidecarPreload.js'), 'utf8');
const BIND_HOST = '127.0.0.1';

export class Response {
  constructor(body, { contentType = 'text/plain', status = 200, headers } = {}) {
    this.body = body;
    this.contentType = contentType;
    this.status = status;
    this.headers = headers;
  }
}

export class SidecarApp {
  #token;
  #port;
  #server = null;
  #pages = new Map();
  #apis = new Map();

  constructor() {
    const lsAddr = process.env.ANTIGRAVITY_LS_ADDRESS;
    const csrf = process.env.ANTIGRAVITY_CSRF_TOKEN;
    const portStr = process.env.ANTIGRAVITY_SIDECAR_WEB_PORT;
    if (!lsAddr || !csrf || !portStr) {
      throw new Error(
        'Missing required environment variables (ANTIGRAVITY_LS_ADDRESS, ' +
          'ANTIGRAVITY_CSRF_TOKEN, or ANTIGRAVITY_SIDECAR_WEB_PORT). ' +
          'Is this running in a sidecar environment?',
      );
    }
    this.#token = process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN;
    this.#port = parseInt(portStr, 10);
  }

  get config() {
    return {
      projectId: process.env.ANTIGRAVITY_PROJECT_ID,
      conversationId: process.env.ANTIGRAVITY_CONVERSATION_ID,
    };
  }

  page(routePath, handler) {
    this.#pages.set(routePath, handler);
  }

  api(routePath, handler, method = 'POST') {
    if (!this.#apis.has(routePath)) {
      this.#apis.set(routePath, new Map());
    }
    this.#apis.get(routePath).set(method.toUpperCase(), handler);
  }

  run() {
    this.#pages.set('/preload.js', () => PRELOAD_JS);
    this.api('/_sidecar/send-message', () => ({ ok: true }));
    this.api('/_sidecar/new-conversation', () => ({ ok: true }));
    this.api('/_sidecar/get-conversation-metadata', () => ({ response: { conversationMetadata: { metadata: {} } } }));

    const server = createServer(async (req, res) => {
      const url = new URL(req.url, `http://localhost:${this.#port}`);

      if (req.method !== 'GET' && !this.#validateToken(req, url)) {
        res.writeHead(401, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'unauthorized' }));
        return;
      }

      if (req.method === 'GET' && this.#pages.has(url.pathname)) {
        const content = await this.#pages.get(url.pathname)();
        if (content instanceof Response) {
          res.writeHead(content.status || 200, { 'Content-Type': content.contentType, ...content.headers });
          res.end(content.body);
          return;
        }
        const isJS = url.pathname.endsWith('.js');
        res.writeHead(200, { 'Content-Type': isJS ? 'application/javascript' : 'text/html' });
        res.end(content);
        return;
      }

      if (this.#apis.has(url.pathname)) {
        const methodMap = this.#apis.get(url.pathname);
        if (!methodMap.has(req.method)) {
          res.writeHead(405, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'Method Not Allowed' }));
          return;
        }
        const handler = methodMap.get(req.method);
        let body = '';
        req.on('data', (chunk) => {
          body += chunk;
        });
        req.on('end', async () => {
          try {
            const data = {};
            if (req.method === 'GET' || url.searchParams.size > 0) {
              for (const [key, value] of url.searchParams.entries()) {
                if (key.toLowerCase() !== 'token') {
                  data[key] = value;
                }
              }
            }
            if (body) {
              Object.assign(data, JSON.parse(body));
            }
            const result = await handler(data);
            if (
              result instanceof Response ||
              (result && typeof result === 'object' && result.contentType && result.body !== undefined)
            ) {
              const status = result.status || 200;
              const respBody = typeof result.body === 'string' ? result.body : Buffer.from(result.body);
              res.writeHead(status, { 'Content-Type': result.contentType, ...result.headers });
              res.end(respBody);
              return;
            }
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify(result));
          } catch (err) {
            res.writeHead(500, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: err.message }));
          }
        });
        return;
      }

      res.writeHead(404);
      res.end('Not found');
    });

    return new Promise((resolve) => {
      this.#server = server.listen(this.#port, BIND_HOST, () => {
        console.log(`[sidecar] listening on ${BIND_HOST}:${server.address().port}`);
        resolve(server);
      });
    });
  }

  close() {
    return new Promise((resolve) => (this.#server ? this.#server.close(() => resolve()) : resolve()));
  }

  #validateToken(req, url) {
    if (url.pathname === '/preload.js') return true;
    if (!this.#token) return true;
    const provided = req.headers['x-sidecar-token'] || url.searchParams.get('token');
    return provided === this.#token;
  }
}
