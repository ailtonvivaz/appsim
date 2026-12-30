// The host test supplies synthetic fixture data only. Keep all other
// JavaScript console values out of test output, even on a timeout.
import {observeConsole} from '../examples/metro-logs.mjs';

const timeout = setTimeout(() => process.exit(1), 15000);
let input = '';
for await (const chunk of process.stdin) input += chunk;
const {loaded, ...context} = JSON.parse(input);
const close = await observeConsole(context, ({type, values}) => {
  if (type !== 'log' || values[0] !== 'metro-fixture') return;
  if (values[1] !== loaded) throw new Error('Received a different app’s event');
  console.log('seen');
  clearTimeout(timeout);
  close();
});
console.log('ready');
