// Offline bundling. No dev server, watcher or device connection.
const path = require("node:path");
const metro = require("metro");
const {getDefaultConfig, mergeConfig} = require("metro-config");

async function bundle() {
  const config = mergeConfig(await getDefaultConfig(__dirname), {
    maxWorkers: 2,
    watchFolders: [__dirname],
    reporter: {update() {}},
    cacheStores: [],
    fileMapCacheDirectory: path.join(__dirname,"filemap"),
    resolver: {
      useWatchman: false,
      resolverMainFields: ["react-native", "browser", "main"],
      unstable_conditionNames: ["require","react-native"],
    },
    serializer: {
      getPolyfills: require("@react-native/js-polyfills"),
    },
  });
  await metro.runBuild(config, {
    entry: "index.js", out: process.argv[2], platform: "ios", dev: false, minify: false,
    sourceMap: false, lazy: false,
  });
}
bundle().catch(error => { console.error(error.message); process.exitCode = 1; });
