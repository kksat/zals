import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";

const pkgPath = path.resolve(process.cwd(), "package.json");
const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf-8"));

test("manifest has required identity", () => {
  assert.equal(pkg.publisher, "kksat");
  assert.equal(pkg.name, "zals");
  assert.equal(pkg.displayName, "Ansible Language Server (zals)");
});

test("manifest uses the selected Zig ember PNG at marketplace icon resolution", () => {
  assert.equal(pkg.icon, "images/zig-ember.png");
  const icon = fs.readFileSync(path.resolve(process.cwd(), pkg.icon));
  assert.deepEqual(icon.subarray(0, 8), Buffer.from("89504e470d0a1a0a", "hex"));
  assert.equal(icon.readUInt32BE(16), 256);
  assert.equal(icon.readUInt32BE(20), 256);
  const selectedLogo = path.resolve(
    process.cwd(), "../../docs/design/yaml-rhythm/sizes/256/02-zig-ember.png",
  );
  assert.deepEqual(icon, fs.readFileSync(selectedLogo));
});

test("manifest scopes task-file patterns to roles, playbooks, and collections", () => {
  const patterns = pkg.contributes?.languages?.[0]?.filenamePatterns;
  assert.ok(patterns, "languages[0].filenamePatterns should exist");

  const expected = [
    "**/playbooks/**/*.yml",
    "**/playbooks/**/*.yaml",
    "**/*playbook*.yml",
    "**/*playbook*.yaml",
    "**/roles/**/main.yml",
    "**/roles/**/main.yaml",
    "**/roles/**/tasks/**/*.yml",
    "**/roles/**/tasks/**/*.yaml",
    "**/roles/**/handlers/**/*.yml",
    "**/roles/**/handlers/**/*.yaml",
    "**/roles/**/defaults/**/*.yml",
    "**/roles/**/defaults/**/*.yaml",
    "**/roles/**/vars/**/*.yml",
    "**/roles/**/vars/**/*.yaml",
    "**/roles/**/meta/*.yml",
    "**/roles/**/meta/*.yaml",
    "**/ansible_collections/**/meta/*.yml",
    "**/ansible_collections/**/meta/*.yaml",
    "**/host_vars/**/*.yml",
    "**/host_vars/**/*.yaml",
    "**/group_vars/**/*.yml",
    "**/group_vars/**/*.yaml",
    "**/molecule/*/molecule.yml",
    "**/molecule/*/molecule.yaml",
  ];
  assert.deepEqual([...patterns].sort(), [...expected].sort());

  for (const directory of ["tasks", "handlers", "defaults", "vars"]) {
    assert.ok(
      !patterns.includes(`**/${directory}/**/*.yml`),
      `**/${directory}/**/*.yml must stay scoped to roles`,
    );
  }
  assert.ok(
    !patterns.includes("**/meta/*.yml") && !patterns.includes("**/meta/*.yaml"),
    "meta patterns must stay scoped to roles and collections",
  );
});

test("manifest disables untrusted workspaces", () => {
  assert.equal(pkg.capabilities?.untrustedWorkspaces?.supported, false);
});

test("manifest requires VS Code engine ^1.82.0", () => {
  assert.equal(pkg.engines?.vscode, "^1.82.0");
});

test("manifest contributes only language client and no commands", () => {
  assert.equal(pkg.contributes?.commands, undefined);
});

test("manifest contributes exactly the 16 approved settings", () => {
  const properties = pkg.contributes?.configuration?.properties;
  assert.ok(properties, "configuration.properties should exist");

  const keys = Object.keys(properties).sort();
  const expectedKeys = [
    "ansible.ansible.path",
    "ansible.ansible.useFullyQualifiedCollectionNames",
    "ansible.completion.provideModuleOptionAliases",
    "ansible.completion.provideRedirectModules",
    "ansible.validation.cel.allowWorkspaceRules",
    "ansible.validation.cel.disabledRules",
    "ansible.validation.cel.enabled",
    "ansible.validation.cel.globalRuleFiles",
    "ansible.validation.cel.rules",
    "ansible.validation.cel.workspaceRuleFiles",
    "ansible.validation.enabled",
    "ansible.validation.lint.arguments",
    "ansible.validation.lint.autoFixOnSave",
    "ansible.validation.lint.enabled",
    "ansible.validation.lint.path",
    "ansible.validation.schema.enabled",
  ].sort();

  assert.deepEqual(keys, expectedKeys);

  // Assert no python configuration is present
  const pythonKeys = keys.filter((k) => k.startsWith("ansible.python."));
  assert.deepEqual(pythonKeys, []);
});

test("manifest contributes language and grammar", () => {
  const languages = pkg.contributes?.languages;
  assert.equal(languages?.length, 1);
  assert.equal(languages[0].id, "ansible");

  const expectedFilenames = [
    "site.yml",
    "site.yaml",
    "galaxy.yml",
    "galaxy.yaml",
    "execution-environment.yml",
    "execution-environment.yaml",
    "requirements.yml",
    "requirements.yaml",
  ];
  assert.deepEqual(languages[0].filenames.sort(), expectedFilenames.sort());

  const grammars = pkg.contributes?.grammars;
  assert.equal(grammars?.length, 1);
  assert.equal(grammars[0].language, "ansible");
  assert.equal(grammars[0].scopeName, "source.ansible");
});
