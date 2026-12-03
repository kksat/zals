const std = @import("std");
const ast = @import("../ast/root.zig");
const registry = @import("registry.zig");
const evaluator = @import("evaluator.zig");
const builtins = @import("builtins.zig");

const Case = struct {
    rule_id: []const u8,
    path: []const u8 = "/ws/site.yml",
    bad: []const u8,
    good: []const u8,
    bad_options: []const registry.RuleOptionOverride = &.{},
    good_options: []const registry.RuleOptionOverride = &.{},
    use_context: bool = false,
    bad_overlays: []const ast.SourceOverlay = &.{},
    good_overlays: []const ast.SourceOverlay = &.{},
};

fn evalCodes(
    alloc: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    rule_options: []const registry.RuleOptionOverride,
    use_context: bool,
    overlays: []const ast.SourceOverlay,
) !struct { codes: []const []const u8, runtime_error_count: usize } {
    var doc = try ast.build(alloc, path, std.fs.path.basename(path), source);
    defer doc.deinit();

    var rs = try registry.buildRuleSet(alloc, 1, .{
        .include_builtins = true,
        .rule_options = rule_options,
    });
    defer rs.deinit();
    try std.testing.expectEqual(@as(usize, 0), rs.errors.len);

    var wrs = try rs.cloneForWorker(alloc);
    defer wrs.deinit();

    const doc_ctx: ast.DocumentContext = if (use_context or overlays.len > 0)
        try ast.context.build(alloc, path, "/ws", overlays)
    else
        .{};

    const res = try evaluator.evaluateDocument(alloc, &doc, &wrs, .{}, doc_ctx, .utf16, null);
    for (res.runtime_errors) |re| {
        std.debug.print("RUNTIME ERROR in rule '{s}': {s}\n", .{ re.rule_id, re.message });
    }
    var codes = std.ArrayList([]const u8).empty;
    for (res.diagnostics) |d| {
        if (d.code) |c| try codes.append(alloc, c);
    }
    return .{
        .codes = try codes.toOwnedSlice(alloc),
        .runtime_error_count = res.runtime_errors.len,
    };
}

fn containsCode(codes: []const []const u8, expected: []const u8) bool {
    for (codes) |c| {
        if (std.mem.eql(u8, c, expected)) return true;
    }
    return false;
}

test "all 105 builtin rules load without errors and have unique ids" {
    try std.testing.expectEqual(@as(usize, 105), builtins.all.len);
    var rs = try registry.buildRuleSet(std.testing.allocator, 1, .{ .include_builtins = true });
    defer rs.deinit();
    try std.testing.expectEqual(@as(usize, 0), rs.errors.len);
    try std.testing.expectEqual(builtins.all.len, rs.rules.len);
}

test "rule conformance matrix positive and negative fixtures for every approved builtin" {
    const cases = [_]Case{
        .{
            .rule_id = "zals/parse-issue",
            .bad = "- hosts: all\n  tasks:\n    - name: missing action\n",
            .good = "- name: ok\n  hosts: all\n  tasks:\n    - name: ping\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "argument-specs[missing]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "other_key: 1\n",
            .good = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n",
        },
        .{
            .rule_id = "argument-specs[missing-file]",
            .path = "/ws/roles/demo/meta/main.yml",
            .use_context = true,
            .bad = "galaxy_info:\n  author: Jane\n  description: Demo\n  license: MIT\n  galaxy_tags: [web]\n",
            .good = "galaxy_info:\n  author: Jane\n  description: Demo\n  license: MIT\n  galaxy_tags: [web]\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/meta/main.yml", .bytes = "galaxy_info:\n  author: Jane\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/meta/main.yml", .bytes = "galaxy_info:\n  author: Jane\n" },
                .{ .path = "/ws/roles/demo/meta/argument_specs.yml", .bytes =
                \\argument_specs:
                \\  main:
                \\    options: {}
                \\
                },
            },
        },
        .{
            .rule_id = "argument-specs[entry-not-mapping]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main: just a string\n",
            .good = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n",
        },
        .{
            .rule_id = "argument-specs[option-not-mapping]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    options:\n      port: oops\n",
            .good = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n",
        },
        .{
            .rule_id = "argument-specs[unknown-entry-keys]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    short_description: Demo\n    unknown_key: oops\n    options: {}\n",
            .good =
            \\argument_specs:
            \\  main:
            \\    short_description: Demo
            \\    description: Valid.
            \\    author: Jane Doe
            \\    options: {}
            \\
            ,
        },
        .{
            .rule_id = "argument-specs[unknown-option-keys]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      conf:
            \\        type: dict
            \\        options:
            \\          mode:
            \\            tpyo_key: oops
            \\
            ,
            .good =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      conf:
            \\        type: dict
            \\        options:
            \\          mode:
            \\            type: str
            \\            choices: [a, b]
            \\
            ,
        },
        .{
            .rule_id = "argument-specs[default-and-required]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      conflict:
            \\        type: str
            \\        default: present
            \\        required: true
            \\
            ,
            .good =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      ok:
            \\        type: str
            \\        default: present
            \\        required: false
            \\
            ,
        },
        .{
            .rule_id = "argument-specs[secret-no-log]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    options:\n      demo_password:\n        type: str\n",
            .good =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      demo_password:
            \\        type: str
            \\        no_log: true
            \\
            ,
        },
        .{
            .rule_id = "argument-specs[markup-fqcn]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    description: Broken M(copy) reference.\n    options: {}\n",
            .good =
            \\argument_specs:
            \\  main:
            \\    description: Uses M(ansible.builtin.copy) and C(code).
            \\    options: {}
            \\
            ,
        },
        .{
            .rule_id = "argument-specs[defaults-extra-entry-point]",
            .path = "/ws/roles/demo/defaults/extra.yml",
            .bad = "extra_var: 1\n",
            .good = "extra_var: 1\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/meta/argument_specs.yml", .bytes =
                \\argument_specs:
                \\  main:
                \\    options: {}
                \\
                },
                .{ .path = "/ws/roles/demo/defaults/extra.yml", .bytes = "extra_var: 1\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/meta/argument_specs.yml", .bytes =
                \\argument_specs:
                \\  extra:
                \\    options:
                \\      extra_var:
                \\        type: int
                \\
                },
                .{ .path = "/ws/roles/demo/defaults/extra.yml", .bytes = "extra_var: 1\n" },
            },
        },
        .{
            .rule_id = "argument-specs[defaults-var-not-in-spec]",
            .path = "/ws/roles/demo/defaults/main.yml",
            .bad = "undocumented_var: 1\n",
            .good = "port: 80\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/meta/argument_specs.yml", .bytes =
                \\argument_specs:
                \\  main:
                \\    options:
                \\      port:
                \\        type: int
                \\
                },
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "undocumented_var: 1\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/meta/argument_specs.yml", .bytes =
                \\argument_specs:
                \\  main:
                \\    options:
                \\      port:
                \\        type: int
                \\
                },
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "port: 80\n" },
            },
        },
        .{
            .rule_id = "argument-specs[spec-default-not-in-defaults]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .use_context = true,
            .bad = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n        default: 80\n",
            .good = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n        default: 80\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "other: 1\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "port: 80\n" },
            },
        },
        .{
            .rule_id = "argument-specs[required-with-default]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    options:\n      token:\n        type: str\n        required: true\n",
            .good = "argument_specs:\n  main:\n    options:\n      token:\n        type: str\n        required: true\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "token: null\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "other: 1\n" },
            },
        },
        .{
            .rule_id = "argument-specs[spec-var-not-in-defaults]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    options:\n      opt_var:\n        type: str\n",
            .good = "argument_specs:\n  main:\n    options:\n      opt_var:\n        type: str\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "other: 1\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "opt_var: hello\n" },
            },
        },
        .{
            .rule_id = "argument-specs[default-value-mismatch]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n        default: 80\n",
            .good = "argument_specs:\n  main:\n    options:\n      port:\n        type: int\n        default: 80\n",
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "port: \"80\"\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "port: 80\n" },
            },
        },
        .{
            .rule_id = "argument-specs[default-template-mismatch]",
            .path = "/ws/roles/demo/meta/argument_specs.yml",
            .bad =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      cfg:
            \\        type: dict
            \\        default:
            \\          host: localhost
            \\
            ,
            .good =
            \\argument_specs:
            \\  main:
            \\    options:
            \\      cfg:
            \\        type: dict
            \\        default:
            \\          host: "{{ ansible_host }}"
            \\
            ,
            .bad_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "cfg:\n  host: \"{{ ansible_host }}\"\n" },
            },
            .good_overlays = &.{
                .{ .path = "/ws/roles/demo/defaults/main.yml", .bytes = "cfg:\n  host: \"{{ other_host }}\"\n" },
            },
        },
        .{
            .rule_id = "avoid-implicit",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: bad copy
            \\      ansible.builtin.copy:
            \\        dest: /tmp/a
            \\        mode: '0644'
            \\        content: 123
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: good copy
            \\      ansible.builtin.copy:
            \\        dest: /tmp/a
            \\        mode: '0644'
            \\        content: '123'
            \\
            ,
        },
        .{
            .rule_id = "command-instead-of-module",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: clone
            \\      ansible.builtin.command: git clone https://example.com/a.git
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: status
            \\      ansible.builtin.command: git status
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "command-instead-of-shell",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: plain echo
            \\      ansible.builtin.shell: echo hello
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: redirected
            \\      ansible.builtin.shell: echo hello > /tmp/out
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "complexity[play]",
            .bad = "- name: p1\n  hosts: all\n- name: p2\n  hosts: all\n",
            .good = "- name: p1\n  hosts: all\n",
            .bad_options = &.{.{
                .rule_id = "complexity",
                .entries = &.{.{ .key = "max_plays", .value = .{ .int_v = 1 } }},
            }},
            .good_options = &.{.{
                .rule_id = "complexity",
                .entries = &.{.{ .key = "max_plays", .value = .{ .int_v = 1 } }},
            }},
        },
        .{
            .rule_id = "complexity[tasks]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t1
            \\      ansible.builtin.ping:
            \\    - name: t2
            \\      ansible.builtin.ping:
            \\
            ,
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: t1\n      ansible.builtin.ping:\n",
            .bad_options = &.{.{
                .rule_id = "complexity",
                .entries = &.{.{ .key = "max_tasks", .value = .{ .int_v = 1 } }},
            }},
            .good_options = &.{.{
                .rule_id = "complexity",
                .entries = &.{.{ .key = "max_tasks", .value = .{ .int_v = 1 } }},
            }},
        },
        .{
            .rule_id = "complexity[nesting]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - block:
            \\        - block:
            \\            - block:
            \\                - name: deep
            \\                  ansible.builtin.ping:
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - block:
            \\        - name: shallow
            \\          ansible.builtin.ping:
            \\
            ,
        },
        .{
            .rule_id = "deprecated-bare-vars",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: loop bare
            \\      ansible.builtin.debug:
            \\        msg: '{{ item }}'
            \\      with_items: my_list
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: loop templated
            \\      ansible.builtin.debug:
            \\        msg: '{{ item }}'
            \\      with_items: '{{ my_list }}'
            \\
            ,
        },
        .{
            .rule_id = "deprecated-local-action",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: local\n      local_action: ansible.builtin.ping\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: delegated
            \\      ansible.builtin.ping:
            \\      delegate_to: localhost
            \\
            ,
        },
        .{
            .rule_id = "deprecated-module",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: old ec2
            \\      ec2:
            \\        instance_type: t2.micro
            \\
            ,
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: ping\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "empty-string-compare",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: cmp
            \\      ansible.builtin.ping:
            \\      when: my_var == ""
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: cmp
            \\      ansible.builtin.ping:
            \\      when: my_var | length == 0
            \\
            ,
        },
        .{
            .rule_id = "fqcn[keyword]",
            .bad = "- import_playbook: other.yml\n",
            .good = "- ansible.builtin.import_playbook: other.yml\n",
        },
        .{
            .rule_id = "galaxy-version-incorrect",
            .path = "/ws/galaxy.yml",
            .bad =
            \\namespace: acme
            \\name: demo
            \\version: '0.1.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[tags]",
            .path = "/ws/galaxy.yml",
            .bad = "namespace: acme\nname: demo\nversion: '1.0.0'\nrepository: https://example.com\nlicense: [MIT]\n",
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[tags-format]",
            .path = "/ws/galaxy.yml",
            .bad =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [Bad-Tag]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [good_tag]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[tags-length]",
            .path = "/ws/galaxy.yml",
            .bad =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [a]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [ab]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[tags-count]",
            .path = "/ws/galaxy.yml",
            .bad =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [t1, t2, t3, t4, t5, t6, t7, t8, t9, t10, t11, t12, t13, t14, t15, t16, t17, t18, t19, t20, t21]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [t1, t2]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[version-missing]",
            .path = "/ws/galaxy.yml",
            .bad = "namespace: acme\nname: demo\ntags: [linux]\nrepository: https://example.com\nlicense: [MIT]\n",
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[invalid-dependency-version]",
            .path = "/ws/galaxy.yml",
            .bad =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\dependencies:
            \\  ansible.posix: '   '
            \\
            ,
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\dependencies:
            \\  ansible.posix: '>=1.0.0'
            \\
            ,
        },
        .{
            .rule_id = "galaxy[no-repository]",
            .path = "/ws/galaxy.yml",
            .bad = "namespace: acme\nname: demo\nversion: '1.0.0'\ntags: [linux]\nlicense: [MIT]\n",
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license: [MIT]
            \\
            ,
        },
        .{
            .rule_id = "galaxy[no-license]",
            .path = "/ws/galaxy.yml",
            .bad = "namespace: acme\nname: demo\nversion: '1.0.0'\ntags: [linux]\nrepository: https://example.com\n",
            .good =
            \\namespace: acme
            \\name: demo
            \\version: '1.0.0'
            \\tags: [linux]
            \\repository: https://example.com
            \\license_file: LICENSE
            \\
            ,
        },
        .{
            .rule_id = "ignore-errors",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: risky
            \\      ansible.builtin.ping:
            \\      ignore_errors: true
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: registered
            \\      ansible.builtin.ping:
            \\      ignore_errors: true
            \\      register: res
            \\
            ,
        },
        .{
            .rule_id = "inline-env-var",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: env
            \\      ansible.builtin.command: FOO=1 echo hi
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: env
            \\      ansible.builtin.command: echo hi
            \\      environment:
            \\        FOO: '1'
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "jinja-template-extension",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: tpl
            \\      ansible.builtin.template:
            \\        src: app.conf
            \\        dest: /etc/app.conf
            \\        mode: '0644'
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: tpl
            \\      ansible.builtin.template:
            \\        src: app.conf.j2
            \\        dest: /etc/app.conf
            \\        mode: '0644'
            \\
            ,
        },
        .{
            .rule_id = "key-order[play]",
            .bad = "- hosts: all\n  name: out of order\n  tasks: []\n",
            .good = "- name: in order\n  hosts: all\n  tasks: []\n",
        },
        .{
            .rule_id = "key-order[task]",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - ansible.builtin.ping:\n      name: late name\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: early name\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "latest[git]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: git head
            \\      ansible.builtin.git:
            \\        repo: https://example.com/r.git
            \\        dest: /tmp/r
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: git pinned
            \\      ansible.builtin.git:
            \\        repo: https://example.com/r.git
            \\        dest: /tmp/r
            \\        version: v1.2.3
            \\
            ,
        },
        .{
            .rule_id = "latest[hg]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: hg tip
            \\      community.general.hg:
            \\        repo: https://example.com/r
            \\        dest: /tmp/r
            \\        revision: tip
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: hg pinned
            \\      hg:
            \\        repo: https://example.com/r
            \\        dest: /tmp/r
            \\        revision: 1234abcd
            \\
            ,
        },
        .{
            .rule_id = "literal-compare",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: lit
            \\      ansible.builtin.ping:
            \\      when: flag == true
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: lit
            \\      ansible.builtin.ping:
            \\      when: flag | bool
            \\
            ,
        },
        .{
            .rule_id = "meta-incorrect",
            .path = "/ws/roles/demo/meta/main.yml",
            .bad = "galaxy_info:\n  author: your name\n  description: ok\n  license: MIT\n  galaxy_tags: [web]\n",
            .good = "galaxy_info:\n  author: Alice\n  description: real role\n  license: MIT\n  galaxy_tags: [web]\n",
        },
        .{
            .rule_id = "meta-no-tags",
            .path = "/ws/roles/demo/meta/main.yml",
            .bad = "galaxy_info:\n  author: Alice\n  description: real role\n  license: MIT\n",
            .good = "galaxy_info:\n  author: Alice\n  description: real role\n  license: MIT\n  galaxy_tags: [web]\n",
        },
        .{
            .rule_id = "meta-video-links",
            .path = "/ws/roles/demo/meta/main.yml",
            .bad =
            \\galaxy_info:
            \\  author: Alice
            \\  description: real
            \\  license: MIT
            \\  galaxy_tags: [web]
            \\  video_links:
            \\    - url: https://example.com/bad
            \\      title: bad
            \\
            ,
            .good =
            \\galaxy_info:
            \\  author: Alice
            \\  description: real
            \\  license: MIT
            \\  galaxy_tags: [web]
            \\  video_links:
            \\    - url: https://www.youtube.com/watch?v=abc123
            \\      title: demo
            \\
            ,
        },
        .{
            .rule_id = "name[play]",
            .bad = "- hosts: all\n  tasks: []\n",
            .good = "- name: named play\n  hosts: all\n  tasks: []\n",
        },
        .{
            .rule_id = "name[missing]",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - ansible.builtin.ping:\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: ping hosts\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "name[unique]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: same
            \\      ansible.builtin.ping:
            \\    - name: same
            \\      ansible.builtin.ping:
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: first
            \\      ansible.builtin.ping:
            \\    - name: second
            \\      ansible.builtin.ping:
            \\
            ,
        },
        .{
            .rule_id = "name[template]",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: '{{ svc }} restart'\n      ansible.builtin.ping:\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: 'Restart {{ svc }}'\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "no-changed-when",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: run\n      ansible.builtin.command: echo hi\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: run
            \\      ansible.builtin.command: echo hi
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "no-free-form",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: free form copy
            \\      ansible.builtin.copy: src=a dest=b mode=0644
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: mapping copy
            \\      ansible.builtin.copy:
            \\        src: a
            \\        dest: b
            \\        mode: '0644'
            \\
            ,
        },
        .{
            .rule_id = "no-free-form[raw]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: raw kv
            \\      ansible.builtin.raw: echo hi executable=/bin/bash
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: raw clean
            \\      ansible.builtin.raw: echo hi
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "no-free-form[raw-non-string]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: raw map
            \\      ansible.builtin.raw:
            \\        cmd: echo hi
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: raw str
            \\      ansible.builtin.raw: echo hi
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "no-handler",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: reload
            \\      ansible.builtin.ping:
            \\      when: res.changed
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  handlers:
            \\    - name: reload
            \\      ansible.builtin.ping:
            \\      when: res.changed
            \\
            ,
        },
        .{
            .rule_id = "no-jinja-when",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: templated when
            \\      ansible.builtin.ping:
            \\      when: '{{ ready }}'
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: plain when
            \\      ansible.builtin.ping:
            \\      when: ready
            \\
            ,
        },
        .{
            .rule_id = "no-log-password",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: user pass
            \\      ansible.builtin.user:
            \\        name: bob
            \\        password: secret
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: user pass
            \\      ansible.builtin.user:
            \\        name: bob
            \\        password: secret
            \\      no_log: true
            \\
            ,
        },
        .{
            .rule_id = "no-prompting",
            .bad = "- name: p\n  hosts: all\n  vars_prompt:\n    - name: pw\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: timed pause
            \\      ansible.builtin.pause:
            \\        seconds: 5
            \\
            ,
        },
        .{
            .rule_id = "no-relative-paths",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: rel copy
            \\      ansible.builtin.copy:
            \\        src: ../files/a
            \\        dest: /tmp/a
            \\        mode: '0644'
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: clean copy
            \\      ansible.builtin.copy:
            \\        src: files/a
            \\        dest: /tmp/a
            \\        mode: '0644'
            \\
            ,
        },
        .{
            .rule_id = "no-same-owner",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: sync
            \\      synchronize:
            \\        src: /a
            \\        dest: /b
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: sync
            \\      synchronize:
            \\        src: /a
            \\        dest: /b
            \\        owner: false
            \\        group: false
            \\
            ,
        },
        .{
            .rule_id = "no-tabs",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: tabbed
            \\      ansible.builtin.debug:
            \\        msg: "a\tb"
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: spaced
            \\      ansible.builtin.debug:
            \\        msg: "a b"
            \\
            ,
        },
        .{
            .rule_id = "only-builtins",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: ufw
            \\      community.general.ufw:
            \\        state: enabled
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: ufw allowed
            \\      community.general.ufw:
            \\        state: enabled
            \\
            ,
            .good_options = &.{.{
                .rule_id = "only-builtins",
                .entries = &.{.{ .key = "allow_list", .value = .{ .string_list_v = &.{"community.general.ufw"} } }},
            }},
        },
        .{
            .rule_id = "package-latest",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: install pkg
            \\      ansible.builtin.apt:
            \\        name: curl
            \\        state: latest
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: install pkg
            \\      ansible.builtin.apt:
            \\        name: curl
            \\        state: present
            \\
            ,
        },
        .{
            .rule_id = "partial-become[play]",
            .bad = "- name: p\n  hosts: all\n  become_user: root\n  tasks: []\n",
            .good = "- name: p\n  hosts: all\n  become: true\n  become_user: root\n  tasks: []\n",
        },
        .{
            .rule_id = "partial-become[task]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\      become_user: root
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\      become: true
            \\      become_user: root
            \\
            ,
        },
        .{
            .rule_id = "playbook-extension",
            .path = "/ws/site.txt",
            .bad = "- name: p\n  hosts: all\n  tasks: []\n",
            .good = "key: value\n",
        },
        .{
            .rule_id = "risky-file-permissions",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: copy no mode
            \\      ansible.builtin.copy:
            \\        src: a
            \\        dest: /tmp/a
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: copy with mode
            \\      ansible.builtin.copy:
            \\        src: a
            \\        dest: /tmp/a
            \\        mode: '0644'
            \\
            ,
        },
        .{
            .rule_id = "risky-shell-pipe",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: piped
            \\      ansible.builtin.shell: cat /etc/hosts | grep localhost
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: piped safe
            \\      ansible.builtin.shell: set -o pipefail && cat /etc/hosts | grep localhost
            \\      changed_when: false
            \\
            ,
        },
        .{
            .rule_id = "role-name[path]",
            .bad = "- name: p\n  hosts: all\n  roles:\n    - ../roles/web\n",
            .good = "- name: p\n  hosts: all\n  roles:\n    - web\n",
        },
        .{
            .rule_id = "run-once[play]",
            .bad = "- name: p\n  hosts: all\n  strategy: free\n  run_once: true\n  tasks: []\n",
            .good = "- name: p\n  hosts: all\n  strategy: linear\n  run_once: true\n  tasks: []\n",
        },
        .{
            .rule_id = "run-once[task]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  strategy: free
            \\  tasks:
            \\    - name: once
            \\      ansible.builtin.ping:
            \\      run_once: true
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  strategy: linear
            \\  tasks:
            \\    - name: once
            \\      ansible.builtin.ping:
            \\      run_once: true
            \\
            ,
        },
        .{
            .rule_id = "schema[moves]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: old sudo
            \\      ansible.builtin.ping:
            \\      sudo: true
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: become
            \\      ansible.builtin.ping:
            \\      become: true
            \\
            ,
        },
        .{
            .rule_id = "var-naming[non-string]",
            .path = "/ws/vars/main.yml",
            .bad = "123: bad\n",
            .good = "good_var: ok\n",
        },
        .{
            .rule_id = "var-naming[non-ascii]",
            .path = "/ws/vars/main.yml",
            .bad = "café: bad\n",
            .good = "cafe: ok\n",
        },
        .{
            .rule_id = "var-naming[no-keyword]",
            .path = "/ws/vars/main.yml",
            .bad = "import: bad\n",
            .good = "import_name: ok\n",
        },
        .{
            .rule_id = "action-keyword",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: a\n      action: ansible.builtin.ping\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: a\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "action-missing-module",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: a\n      local_action:\n        src: a\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: a
            \\      local_action:
            \\        module: ansible.builtin.copy
            \\        src: a
            \\
            ,
        },
        .{
            .rule_id = "action-value-type",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.package: 22\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.package:
            \\        name: curl
            \\        state: present
            \\
            ,
        },
        .{
            .rule_id = "task-keyword-in-args",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.pip:
            \\        name: curl
            \\        check_mode: true
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.pip:
            \\        name: curl
            \\      check_mode: true
            \\
            ,
        },
        .{
            .rule_id = "static-obsolete",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.include_tasks: f.yml
            \\      static: false
            \\
            ,
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.include_tasks: f.yml\n",
        },
        .{
            .rule_id = "with-items",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.debug:
            \\        msg: hi
            \\      with_items: [1, 2]
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.debug:
            \\        msg: hi
            \\      loop: [1, 2]
            \\
            ,
        },
        .{
            .rule_id = "debugger[task]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      debugger: on_failed
            \\      ansible.builtin.ping:
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      debugger: never
            \\      ansible.builtin.ping:
            \\
            ,
        },
        .{
            .rule_id = "debugger[play]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  debugger: on_failed
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  debugger: never
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\
            ,
        },
        .{
            .rule_id = "debug-module",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.debug:\n        msg: hi\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "debug-var-type",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.debug:
            \\        var:
            \\          - bad
            \\          - good
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.debug:
            \\        var: test_list
            \\
            ,
        },
        .{
            .rule_id = "set-fact-empty",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.set_fact:\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.set_fact:
            \\        my_fact: my_value
            \\
            ,
        },
        .{
            .rule_id = "meta-module-params",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.meta: bad_action\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.meta: flush_handlers\n",
        },
        .{
            .rule_id = "include-inline-params",
            .bad = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.include_tasks: f.yml a=b\n",
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.include_tasks:
            \\        file: f.yml
            \\
            ,
        },
        .{
            .rule_id = "vars-syntax",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.add_host:
            \\        name: "{{ item }}"
            \\      vars:
            \\        flash_hosts = ["test_01", "test_02"]
            \\      loop: "{{ flash_hosts }}"
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.add_host:
            \\        name: "{{ item }}"
            \\      vars:
            \\        flash_hosts:
            \\          - test_01
            \\          - test_02
            \\      loop: "{{ flash_hosts }}"
            \\
            ,
        },
        .{
            .rule_id = "vars-list-deprecated",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\      vars:
            \\        - dir_loc: /etc/motd
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\      vars:
            \\        dir_loc: /etc/motd
            \\
            ,
        },
        .{
            .rule_id = "hosts-missing",
            .bad = "- name: p\n  tasks:\n    - name: t\n      ansible.builtin.ping:\n",
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "dash-in-hostname",
            .bad = "- name: p\n  hosts: host-with-dash\n  tasks: []\n",
            .good = "- name: p\n  hosts: hostwithoutdash\n  tasks: []\n",
        },
        .{
            .rule_id = "play-collections[string]",
            .bad = "- name: p\n  hosts: all\n  collections: ns.collection\n  tasks: []\n",
            .good = "- name: p\n  hosts: all\n  collections:\n    - ns.collection\n  tasks: []\n",
        },
        .{
            .rule_id = "play-collections[invalid]",
            .bad = "- name: p\n  hosts: all\n  collections:\n    ns.collection: 2.1.7\n  tasks: []\n",
            .good = "- name: p\n  hosts: all\n  collections:\n    - ns.collection\n  tasks: []\n",
        },
        .{
            .rule_id = "mixed-roles-tasks",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  roles:
            \\    - web
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.ping:
            \\
            ,
            .good = "- name: p\n  hosts: all\n  tasks:\n    - name: t\n      ansible.builtin.ping:\n",
        },
        .{
            .rule_id = "hardcoded-secret[task]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.uri:
            \\        url: https://x
            \\        password: hardcoded
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.uri:
            \\        url: https://x
            \\        password: "{{ vault_pw }}"
            \\
            ,
        },
        .{
            .rule_id = "hardcoded-secret[variable]",
            .path = "/ws/vars/main.yml",
            .bad = "service_now_password: hardcoded\n",
            .good = "service_now_password: \"{{ var_defined_in_vault_file }}\"\n",
        },
        .{
            .rule_id = "jinja-leading-space",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: " {{ path }}"
            \\        mode: '0644'
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: "{{ path }}"
            \\        mode: '0644'
            \\
            ,
        },
        .{
            .rule_id = "jinja-spacing",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.debug:
            \\        msg: "{{x}}"
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.debug:
            \\        msg: "{{ x }}"
            \\
            ,
        },
        .{
            .rule_id = "mode[format]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: /etc/file.txt
            \\        mode: "44"
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: /etc/file.txt
            \\        mode: "0644"
            \\
            ,
        },
        .{
            .rule_id = "mode[variables]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: /etc/file.txt
            \\        mode: "{{ mode }}"
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: /etc/file.txt
            \\        mode: "0644"
            \\
            ,
        },
        .{
            .rule_id = "mode[decimal]",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: /etc/file.txt
            \\        mode: 511
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.file:
            \\        path: /etc/file.txt
            \\        mode: 0777
            \\
            ,
        },
        .{
            .rule_id = "inline-shell-params",
            .bad =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.shell: echo hi executable=/bin/bash
            \\      changed_when: false
            \\
            ,
            .good =
            \\- name: p
            \\  hosts: all
            \\  tasks:
            \\    - name: t
            \\      ansible.builtin.shell:
            \\        cmd: echo hi
            \\        executable: /bin/bash
            \\      changed_when: false
            \\
            ,
        },
    };

    try std.testing.expectEqual(builtins.all.len, cases.len);

    for (cases) |c| {
        var bad_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer bad_arena.deinit();
        const bad_res = try evalCodes(
            bad_arena.allocator(),
            c.path,
            c.bad,
            c.bad_options,
            c.use_context,
            c.bad_overlays,
        );
        try std.testing.expectEqual(@as(usize, 0), bad_res.runtime_error_count);
        if (!containsCode(bad_res.codes, c.rule_id)) {
            std.debug.print(
                "EXPECTED rule '{s}' to fire on bad fixture, got {d} codes\n",
                .{ c.rule_id, bad_res.codes.len },
            );
            return error.TestExpectedEqual;
        }

        var good_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer good_arena.deinit();
        const good_res = try evalCodes(
            good_arena.allocator(),
            c.path,
            c.good,
            c.good_options,
            c.use_context,
            c.good_overlays,
        );
        try std.testing.expectEqual(@as(usize, 0), good_res.runtime_error_count);
        if (containsCode(good_res.codes, c.rule_id)) {
            std.debug.print("EXPECTED rule '{s}' NOT to fire on good fixture\n", .{c.rule_id});
            return error.TestUnexpectedResult;
        }
    }
}

test "cross-file argument-specs edge cases: literals, cross-type, nested templates, directory defaults, missing spec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const spec_path = "/ws/roles/demo/meta/argument_specs.yml";
    const spec_src =
        \\argument_specs:
        \\  main:
        \\    options:
        \\      same_quoted:
        \\        type: str
        \\        default: "present"
        \\      same_null:
        \\        type: str
        \\        default: null
        \\      cross_int_float:
        \\        type: int
        \\        default: 1
        \\      cross_bool_str:
        \\        type: bool
        \\        default: true
        \\      nested_tpl_vs_lit:
        \\        type: list
        \\        default:
        \\          - a
        \\          - "{{ dyn }}"
        \\      both_tpl:
        \\        type: str
        \\        default: "{{ a }}"
        \\      dir_merged:
        \\        type: int
        \\        default: 8080
        \\      nested_parent:
        \\        type: dict
        \\        default:
        \\          inner: ok
        \\        options:
        \\          inner:
        \\            type: str
        \\            default: ok
        \\            required: false
        \\
    ;
    const overlays = [_]ast.SourceOverlay{
        .{ .path = spec_path, .bytes = spec_src },
        .{
            .path = "/ws/roles/demo/defaults/main/01_base.yml",
            .bytes =
            \\same_quoted: present
            \\same_null: ~
            \\cross_int_float: 1.0
            \\cross_bool_str: "true"
            \\nested_tpl_vs_lit:
            \\  - a
            \\  - b
            \\both_tpl: "{{ b }}"
            \\dir_merged: 80
            \\nested_parent:
            \\  inner: ok
            \\
            ,
        },
        .{
            .path = "/ws/roles/demo/defaults/main/02_override.yml",
            .bytes = "dir_merged: 8080\n",
        },
    };

    var doc = try ast.build(a, spec_path, "roles/demo/meta/argument_specs.yml", spec_src);
    defer doc.deinit();
    var rs = try registry.buildRuleSet(a, 1, .{ .include_builtins = true });
    defer rs.deinit();
    var wrs = try rs.cloneForWorker(a);
    defer wrs.deinit();
    const doc_ctx = try ast.context.build(a, spec_path, "/ws", &overlays);

    const res = try evaluator.evaluateDocument(a, &doc, &wrs, .{}, doc_ctx, .utf16, null);
    try std.testing.expectEqual(@as(usize, 0), res.runtime_errors.len);

    var val_mismatch_count: usize = 0;
    var tpl_mismatch_count: usize = 0;
    var missing_default_count: usize = 0;
    for (res.diagnostics) |d| {
        const code = d.code orelse continue;
        if (std.mem.eql(u8, code, "argument-specs[default-value-mismatch]")) {
            val_mismatch_count += 1;
            try std.testing.expectEqual(@import("../lsp/types.zig").DiagnosticSeverity.err, d.severity.?);
        } else if (std.mem.eql(u8, code, "argument-specs[default-template-mismatch]")) {
            tpl_mismatch_count += 1;
            try std.testing.expectEqual(@import("../lsp/types.zig").DiagnosticSeverity.information, d.severity.?);
        } else if (std.mem.eql(u8, code, "argument-specs[spec-default-not-in-defaults]")) {
            missing_default_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), val_mismatch_count);
    try std.testing.expectEqual(@as(usize, 1), tpl_mismatch_count);
    try std.testing.expectEqual(@as(usize, 0), missing_default_count);

    const legacy_defaults_path = "/ws/roles/legacy/defaults/main.yml";
    const legacy_res = try evalCodes(a, legacy_defaults_path, "legacy_var: 1\n", &.{}, true, &.{
        .{ .path = legacy_defaults_path, .bytes = "legacy_var: 1\n" },
    });
    try std.testing.expectEqual(@as(usize, 0), legacy_res.runtime_error_count);
    try std.testing.expect(!containsCode(legacy_res.codes, "argument-specs[defaults-var-not-in-spec]"));
    try std.testing.expect(!containsCode(legacy_res.codes, "argument-specs[defaults-extra-entry-point]"));
    try std.testing.expect(containsCode(legacy_res.codes, "argument-specs[missing-file]"));
}
