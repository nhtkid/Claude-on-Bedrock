#!/usr/bin/env node
// Keep `go test ./...` scoped to the gateway runner. The CDK npm package ships
// Go template source under node_modules with placeholder filenames that are not
// valid Go packages; a nested module boundary makes Go skip dependency internals.
//
// aws-cdk-lib 2.263.0 bundles brace-expansion 5.0.8 even when npm overrides the
// dependency to 5.0.9. Replace that same-major bundled copy after install until
// aws-cdk-lib publishes the patched bundle. This also makes npm audit inspect the
// code that is actually executed by the CDK toolchain.

const fs = require('node:fs');
const path = require('node:path');

const nodeModules = path.resolve(__dirname, '..', 'node_modules');
if (fs.existsSync(nodeModules)) {
  fs.writeFileSync(
    path.join(nodeModules, 'go.mod'),
    'module github.com/nhtkid/Claude-on-Bedrock/node-dependencies\n\ngo 1.22\n',
    { mode: 0o644 },
  );

  const fixedBraceExpansion = path.join(nodeModules, 'brace-expansion-patched');
  const bundledBraceExpansion = path.join(
    nodeModules,
    'aws-cdk-lib',
    'node_modules',
    'brace-expansion',
  );
  if (fs.existsSync(fixedBraceExpansion) && fs.existsSync(bundledBraceExpansion)) {
    fs.rmSync(bundledBraceExpansion, { recursive: true, force: true });
    fs.cpSync(fixedBraceExpansion, bundledBraceExpansion, { recursive: true });
  }
}
