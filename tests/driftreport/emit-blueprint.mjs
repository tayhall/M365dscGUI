// Writes the Blueprint.json the page would download, so Pester can read it with Read-PEBlueprintFile.
// Usage: node emit-blueprint.mjs <path> <pinned module version>
import { createRequire } from 'node:module';
import { writeFileSync } from 'node:fs';
import { data } from './blueprint-data.mjs';

const require = createRequire(import.meta.url);
const R = require('../../src/PolicyEngine/Data/DriftReport.js');
data.Meta.ModuleVersion = process.argv[3];
const file = R.buildBlueprint(data, { keep: { 'AADConditionalAccessPolicy|New': 'tenant' }, mustBeEmpty: ['EXOTransportRule'] }, 'Ünï tester', new Date());
writeFileSync(process.argv[2], R.blueprintText(file), 'utf8');
