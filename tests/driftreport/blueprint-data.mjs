// The candidates the Blueprint edit tests and emit-blueprint.mjs share (the shape of the report-blueprint block).
const item = (type, name, extra = {}) => ({
  Id: `${type}|${name}`, ResourceType: type, Key: name, Workload: 'Entra ID', InBlueprint: false, Changed: false, Blocked: false,
  Needs: [], BlueprintNeeds: [], Missing: [], Blueprint: null, Tenant: { DisplayName: name }, ...extra,
});

export const data = {
  Meta: { ModuleVersion: null, SourceTenant: 'Dev', MustBeEmpty: [] },
  Candidates: [
    item('AADConditionalAccessPolicy', 'Block', { InBlueprint: true, Changed: true, Blueprint: { DisplayName: 'Block', State: 'enabled' }, Tenant: { DisplayName: 'Block', State: 'disabled' } }),
    item('AADConditionalAccessPolicy', 'New', { Needs: ['AADGroup|Global-pilot'] }),
    item('AADConditionalAccessPolicy', 'Ghostly', { Missing: ['AADGroup|Ghost'] }),
    item('AADGroup', 'Global-pilot', { Needs: ['AADGroup|Global-base'] }),
    item('AADGroup', 'Global-base'),
    item('AADGroup', 'Twice', { Blocked: true }),
    item('AADGroup', 'gone', { InBlueprint: true, Tenant: null, Blueprint: { DisplayName: 'gone' } }),
  ],
};
