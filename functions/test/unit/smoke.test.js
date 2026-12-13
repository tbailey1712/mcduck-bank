test('functions package targets Node 22 and current SDKs', () => {
  const pkg = require('../../package.json');
  expect(pkg.engines.node).toBe('22');
  expect(pkg.dependencies['firebase-functions']).toMatch(/^\^7\./);
  expect(pkg.dependencies['firebase-admin']).toMatch(/^\^14\./);
});
