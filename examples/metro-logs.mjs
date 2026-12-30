// An independent Node 24 client. Pass a trusted launch handshake and a
// fresh Metro status for the same app generation.
// Console values can be sensitive. This module never prints or stores them.
import {setTimeout as delay} from 'node:timers/promises';

function validate({hello, status}) {
  const port = hello?.metro_port;
  const app = hello?.metro_app_id;
  const device = status?.inspector_device_id;
  if (!Number.isInteger(port) || port < 1 || port > 65535 ||
      hello.offline !== true || hello.loopback_port !== port ||
      hello.fidelity?.metro !== 'react_native_dev_server' ||
      hello.can_drive !== true || !Array.isArray(hello.commands) ||
      !['metro', 'metro_reload'].every(command => hello.commands.includes(command)) ||
      status?.state !== 'development' || !Number.isSafeInteger(status.revision) ||
      status.revision < 1 || typeof app !== 'string' || !/^[A-Za-z0-9.-]+$/.test(app) ||
      typeof device !== 'string' || !/^[0-9a-f]{32}$/.test(device)) {
    throw new Error('Missing a confirmed Metro target');
  }
  return {port, device, app};
}

// Do not follow arbitrary inspector URLs or choose by order or display name.
export function inspectorEndpoint(context, pages) {
  const {port, device, app} = validate(context);
  if (!Array.isArray(pages)) throw new Error('Invalid Metro page list');
  const matches = pages.filter(page =>
    page?.reactNative?.logicalDeviceId === device && page.appId === app);
  if (!matches.length) return null;
  const [page] = matches;
  const number = typeof page.id === 'string' && page.id.match(/^[0-9a-f]{32}-(0|[1-9][0-9]*)$/)?.[1];
  const url = `ws://127.0.0.1:${port}/inspector/debug?device=${device}&page=${number}`;
  if (matches.length !== 1 || page.type !== 'node' || !number ||
      !Number.isSafeInteger(Number(number)) || page.id !== `${device}-${number}` ||
      page.webSocketDebuggerUrl !== url) {
    throw new Error('Ambiguous or invalid Metro target');
  }
  return url;
}

async function pages(port, signal) {
  const reply = await fetch(`http://127.0.0.1:${port}/json/list`, {redirect: 'error', signal});
  if (!reply.ok) throw new Error('Could not read Metro targets');
  const data = [];
  let length = 0;
  for await (const chunk of reply.body) {
    length += chunk.length;
    if (length > 256 * 1024) throw new Error('Too many Metro targets');
    data.push(chunk);
  }
  return JSON.parse(Buffer.concat(data).toString('utf8'));
}

// Call the returned close function before a reload, on generation change or
// when inspection ends. Re-read status and resolve a fresh page to reconnect.
export async function observeConsole(context, onEvent, onDisconnect = () => {}) {
  const {port} = validate(context);
  const signal = AbortSignal.timeout(8000);
  let url;
  while (!(url = inspectorEndpoint(context, await pages(port, signal)))) {
    await delay(100, undefined, {signal});
  }
  signal.throwIfAborted();
  // Metro validates inspector origins. Use the origin of the same trusted
  // loopback service from which we obtained this page.
  const ws = new WebSocket(url, {headers: {Origin: `http://127.0.0.1:${port}`}});
  let closed = false;
  const close = () => {
    if (!closed) {
      closed = true;
      ws.close();
    }
  };
  return new Promise((resolve, reject) => {
    let ready = false;
    const fail = () => {
      if (closed) return;
      signal.removeEventListener('abort', fail);
      close();
      if (ready) onDisconnect();
      else reject(new Error('Metro console disconnected'));
    };
    signal.addEventListener('abort', fail, {once: true});
    ws.onclose = ws.onerror = fail;
    ws.onopen = () => ws.send(JSON.stringify({id: 1, method: 'Runtime.enable'}));
    ws.onmessage = ({data}) => {
      if (typeof data !== 'string' || data.length > 1024 * 1024) return fail();
      let event;
      try {
        event = JSON.parse(data);
      } catch {
        return fail();
      }
      if (event?.id === 1) {
        if (event.error || !event.result) return fail();
        signal.removeEventListener('abort', fail);
        ready = true;
        resolve(close);
      } else if (ready && event?.method === 'Runtime.consoleAPICalled' &&
                 Array.isArray(event.params?.args)) {
        // Only already-sent primitives. Never evaluate expressions or fetch
        // object properties, source files or source maps.
        const values = event.params.args.slice(0, 16).map(arg => {
          if (typeof arg?.value === 'string') return arg.value.slice(0, 4096);
          if (['boolean', 'number'].includes(typeof arg?.value)) return arg.value;
          return null;
        });
        onEvent({type: event.params.type, values});
      }
    };
  });
}
