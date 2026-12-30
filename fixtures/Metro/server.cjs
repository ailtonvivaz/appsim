// Run the fixture with the same local dependencies as ReactCounter.
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const {once} = require('node:events');
const {createInterface} = require('node:readline');
const {createRequire} = require('node:module');
const base = path.resolve(__dirname, '../../build/react-counter');
const local = createRequire(path.join(base, 'package.json'));
const {createDevMiddleware} = local('@react-native/dev-middleware');
const host = '127.0.0.1';

async function main() {
  // Give Metro an unused local port. If the subsequent bind loses the race,
  // fail this run before advertising the endpoint to the fixture.
  const socket = net.createServer().listen(0, host);
  await once(socket, 'listening');
  const {port} = socket.address();
  socket.close();
  await once(socket, 'close');
  const serverBaseUrl = `http://${host}:${port}`;
  const dev = createDevMiddleware({serverBaseUrl});
  const project = fs.mkdtempSync(path.join(base, 'metro-'));
  process.on('exit', () => fs.rmSync(project, {recursive: true, force: true}));
  for (const file of ['index.js', 'CounterPanel.js', 'babel.config.js']) {
    fs.copyFileSync(path.join(__dirname, file), path.join(project, file));
  }
  // Metro watches all roots in its file map. Give it a private npm tree so
  // neither shared dependencies nor any checkout gets a watcher.
  const refresh = process.argv.includes('--refresh');
  if (refresh) {
    fs.cpSync(path.join(base, 'node_modules'), path.join(project, 'node_modules'), {
      recursive: true,
      mode: fs.constants.COPYFILE_FICLONE,
      filter: source => !fs.lstatSync(source).isSymbolicLink(),
    });
  }
  const fromProject = createRequire(path.join(project, 'index.js'));
  const metro = fromProject('metro');
  const {getDefaultConfig, mergeConfig} = fromProject('metro-config');
  const config = mergeConfig(await getDefaultConfig(project), {
    maxWorkers: 1,
    server: {port},
    watchFolders: refresh ? [project] : [project, path.join(base, 'node_modules')],
    reporter: {update() {}},
    cacheStores: [],
    fileMapCacheDirectory: project,
    resolver: {
      useWatchman: false,
      resolverMainFields: ['react-native', 'browser', 'main'],
      unstable_conditionNames: ['require', 'react-native'],
    },
    serializer: {getPolyfills: fromProject('@react-native/js-polyfills')},
    transformer: {assetRegistryPath: 'react-native/asset-registry'},
  });
  const {httpServer} = await metro.runServer(config, {
    host,
    watch: refresh,
    waitForBundler: true,
    websocketEndpoints: dev.websocketEndpoints,
    unstable_extraMiddleware: [(req, res, next) => {
      const route = req.url.split('?')[0];
      if (req.method === 'GET' && req.headers.host === `${host}:${port}`) {
        if (route === '/status') return res.end('packager-status:running');
        if (route === '/json/list') return dev.middleware(req, res, next);
        if (route === '/index.bundle') return next();
      }
      res.writeHead(404).end();
    }],
  });
  const stop = () => {
    httpServer.close();
    process.exit(0);
  };
  process.on('SIGTERM', stop);
  process.on('SIGINT', stop);
  const warm = await fetch(`${serverBaseUrl}/index.bundle?platform=ios&dev=true&lazy=true`,
    {redirect: 'error', signal: AbortSignal.timeout(60000)});
  if (!warm.ok) throw new Error(`Metro returned ${warm.status}: ${(await warm.text()).slice(0, 400)}`);
  await warm.arrayBuffer();
  console.log(JSON.stringify({port}));
  if (process.argv.includes('--check')) stop();
  if (process.argv.includes('--pipe')) {
    const control = createInterface({input: process.stdin});
    control.on('close', stop);
    control.on('line', line => {
      if (!refresh || line !== 'refresh') return;
      // The pipe accepts no source, path, URL or JavaScript from the caller.
      const file = path.join(project, 'CounterPanel.js');
      const source = fs.readFileSync(file, 'utf8');
      if (!source.includes('Before edit')) throw new Error('Fixture already updated');
      fs.writeFileSync(file, source.replace('Before edit', 'After edit'));
      console.log(JSON.stringify({updated: true}));
    });
  }
}

main().catch(error => {
  console.error(error.message);
  process.exit(1);
});
