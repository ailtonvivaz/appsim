import assert from 'node:assert/strict';
import test from 'node:test';
import {inspectorEndpoint} from '../examples/metro-logs.mjs';

const bundle = 'org.example.counter';
const device = 'a'.repeat(32);
const hello = {
  offline: true, can_drive: true, loopback_port: 8081, metro_port: 8081,
  metro_app_id: bundle,
  commands: ['metro', 'metro_reload'], fidelity: {metro: 'react_native_dev_server'},
};
const status = {state: 'development', revision: 1, inspector_device_id: device};
const context = {hello, status};
const page = {
  type: 'node', appId: bundle, id: `${device}-1`,
  reactNative: {logicalDeviceId: device},
  webSocketDebuggerUrl: `ws://127.0.0.1:8081/inspector/debug?device=${device}&page=1`,
};

test('resolve by generation and bundle even when the first page has the same app ID', () => {
  const other = {...page, reactNative: {logicalDeviceId: 'b'.repeat(32)}};
  assert.equal(inspectorEndpoint(context, [other]), null);
  assert.equal(inspectorEndpoint(context, [{...page, appId: 'another'}]), null);
  assert.equal(inspectorEndpoint(context, [other, page]), page.webSocketDebuggerUrl);
  assert.throws(() => inspectorEndpoint(context, [page, page]));
});

test('reject a changed host, port, page or unsolicited debugger parameter', () => {
  const url = page.webSocketDebuggerUrl;
  for (const webSocketDebuggerUrl of [
    url.replace('127.0.0.1', 'example.org'), url.replace('8081', '8082'),
    url.replace('page=1', 'page=2'), url + '&other=true',
  ]) {
    assert.throws(() => inspectorEndpoint(context, [{...page, webSocketDebuggerUrl}]));
  }
});

test('a port alone, a bundled load and an observer are insufficient', () => {
  for (const override of [
    {hello: {metro_port: 8081}}, {hello: {...hello, loopback_port: 8082}},
    {hello: {...hello, metro_app_id: null}},
    {hello: {...hello, can_drive: false}}, {hello: {...hello, offline: false}},
    {status: {...status, state: 'bundled'}}, {status: {...status, revision: 0}},
  ]) {
    assert.throws(() => inspectorEndpoint({...context, ...override}, [page]));
  }
});
