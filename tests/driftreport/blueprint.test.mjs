import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { data } from './blueprint-data.mjs';

const require = createRequire(import.meta.url);
const R = require('../../src/PolicyEngine/Data/DriftReport.js');
const now = new Date('2026-12-24T12:00:00.123Z');
const build = (keep, mustBeEmpty = [], by = 'andrew') => R.buildBlueprint(data, { keep, mustBeEmpty }, by, now);
const ids = (file) => file.Records.map((r) => `${r.ResourceType}|${r.Key}`);

test('ticking a policy adds its groups, transitively, and says which item needs them', () => {
  const c = R.blueprintClosure(data.Candidates, { 'AADConditionalAccessPolicy|New': 'tenant' });
  assert.deepEqual(c.ids.sort(), ['AADConditionalAccessPolicy|New', 'AADGroup|Global-base', 'AADGroup|Global-pilot']);
  assert.equal(c.addedBy['AADGroup|Global-pilot'], 'AADConditionalAccessPolicy|New');
  assert.equal(c.addedBy['AADGroup|Global-base'], 'AADGroup|Global-pilot');
});

test('a needed item cannot be dropped while its user is kept', () => {
  const file = build({ 'AADConditionalAccessPolicy|New': 'tenant' });
  assert.deepEqual(ids(file), ['AADConditionalAccessPolicy|New', 'AADGroup|Global-base', 'AADGroup|Global-pilot']);
});

test("keeping 'blueprint' keeps the old record, 'tenant' takes the new one, unticking removes it", () => {
  assert.equal(build({ 'AADConditionalAccessPolicy|Block': 'blueprint' }).Records[0].Properties.State, 'enabled');
  assert.equal(build({ 'AADConditionalAccessPolicy|Block': 'tenant' }).Records[0].Properties.State, 'disabled');
  assert.deepEqual(ids(build({ 'AADGroup|gone': 'blueprint' })), ['AADGroup|gone']);
  assert.deepEqual(ids(build({})), []);
});

test('a blocked item cannot be taken from the tenant, and an unmet need stops the save', () => {
  assert.throws(() => build({ 'AADGroup|Twice': 'tenant' }), /Twice.*more than once/);
  assert.throws(() => build({ 'AADConditionalAccessPolicy|Ghostly': 'tenant' }), /Ghostly.*AADGroup\|Ghost/);
});

test('must be empty is refused for a type that has a chosen item', () => {
  assert.throws(() => build({ 'AADGroup|Global-base': 'tenant' }, ['AADGroup']), /AADGroup/);
  assert.deepEqual(build({}, ['EXOTransportRule', 'AADGroup']).Meta.MustBeEmpty, ['AADGroup', 'EXOTransportRule']);
});

test('the file is shaped and sorted as Save-PEBlueprintFile writes it', () => {
  const file = build({ 'AADGroup|gone': 'blueprint', 'AADGroup|Global-base': 'tenant', 'AADConditionalAccessPolicy|Block': 'tenant' });
  assert.deepEqual(ids(file), ['AADConditionalAccessPolicy|Block', 'AADGroup|Global-base', 'AADGroup|gone']);
  assert.deepEqual(Object.keys(file), ['Meta', 'Records']);
  assert.deepEqual(Object.keys(file.Meta), ['Format', 'TenantId', 'ModuleVersion', 'SourceTenant', 'SavedBy', 'ExportedAt', 'MustBeEmpty']);
  assert.deepEqual(Object.keys(file.Records[0]), ['ResourceType', 'Key', 'Workload', 'TenantId', 'Properties']);
  assert.equal(file.Meta.ExportedAt, '2026-12-24T12:00:00Z');
  assert.equal(file.Records[0].TenantId, 'blueprint.invalid');
});

test('the person saving must be named', () => {
  assert.throws(() => build({}, [], '  '), /Saved by/);
});

test('the Blueprint screen has its own address', () => {
  assert.equal(R.routeToHash({ view: 'blueprint' }), '#/blueprint');
  assert.equal(R.parseRoute('#/blueprint').view, 'blueprint');
});
