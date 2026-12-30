// Resolve only the dependencies already installed for the optional fixture.
const path = require('node:path');
const fs = require('node:fs');
const base = process.cwd();
const local = require('node:module').createRequire(path.join(base, 'package.json'));
const metro = local('metro');
const {getDefaultConfig, mergeConfig} = local('metro-config');

async function run() {
  const out = process.argv[2];
  const fileMapCacheDirectory = path.resolve(path.dirname(out), '../filemap');
  fs.mkdirSync(fileMapCacheDirectory, {recursive: true});
  const config = mergeConfig(await getDefaultConfig(base), {
    maxWorkers: 2,
    watchFolders: [base, __dirname],
    reporter: {update() {}},
    cacheStores: [],
    fileMapCacheDirectory,
    resolver: {
      useWatchman: false,
      nodeModulesPaths: [path.join(base, 'node_modules')],
      resolverMainFields: ['react-native', 'browser', 'main'],
      unstable_conditionNames: ['require', 'react-native'],
    },
    serializer: {getPolyfills: local('@react-native/js-polyfills')},
  });
  await metro.runBuild(config, {
    entry: path.join(__dirname, 'index.js'), out, platform: 'ios',
    dev: false, minify: false, sourceMap: false, lazy: false,
  });
}
run().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
