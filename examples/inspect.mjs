// Read a simulator build from Node.js without launching it. No npm dependencies.
import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { resolve } from 'node:path';

function inspect(cli, app) {
  const request = {
    v: 1, id: randomBytes(12).toString('hex'), cmd: 'inspect',
    auth: randomBytes(32).toString('hex'), args: { path: resolve(app) },
  };
  const child = spawnSync(resolve(cli), ['request'], {
    input: JSON.stringify(request) + '\n', encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'ignore'], maxBuffer: 4 * 1024 * 1024, timeout: 60_000,
  });
  if (child.error || child.signal || !child.stdout?.endsWith('\n')) {
    throw new Error('Inspection did not finish');
  }
  const lines = child.stdout.split('\n');
  if (lines.length !== 2) throw new Error('Expected one response');
  const reply = JSON.parse(lines[0]);
  if (reply?.id !== request.id || reply.v !== request.v ||
      'chunk' in reply || ('ok' in reply) === ('error' in reply)) {
    throw new Error('Wrong response');
  }
  if ('error' in reply || child.status !== 0) throw new Error('Build rejected');
  const { build, architecture, platform } = reply.ok;
  if (typeof build !== 'string' || !/^[a-f0-9]{64}$/.test(build) ||
      architecture !== 'arm64' || platform !== 'ios-simulator') {
    throw new Error('Unexpected build');
  }
  return { build, architecture, platform };
}

if (process.argv.length !== 4) {
  console.error('Usage: node examples/inspect.mjs PATH_TO_APPSIM PATH_TO_APP');
  process.exitCode = 2;
} else {
  try {
    console.log(JSON.stringify(inspect(process.argv[2], process.argv[3])));
  } catch {
    // A malformed response could contain secrets or bundle data.
    console.error('Inspection failed. Check the CLI and the arm64 iOS Simulator build.');
    process.exitCode = 1;
  }
}
