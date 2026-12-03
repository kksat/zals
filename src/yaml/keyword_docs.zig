//! Keyword hover text, ported from upstream utils/ansible.ts.

const std = @import("std");

const Entry = struct { name: []const u8, text: []const u8 };

const entries = [_]Entry{
    .{ .name = "action", .text =
    \\The ‘action’ to execute for a task, it normally translates into a C(module) or action plugin.
    },
    .{ .name = "always", .text =
    \\List of tasks, in a block, that execute no matter if there is an error in the block or not.
    },
    .{ .name = "any_errors_fatal", .text =
    \\Force any un-handled task errors on any host to propagate to all hosts and end the play.
    },
    .{ .name = "args", .text =
    \\A secondary way to add arguments into a task. Takes a dictionary in which keys map to options and values.
    },
    .{ .name = "async", .text =
    \\Run a task asynchronously if the C(action) supports this; value is maximum runtime in seconds.
    },
    .{ .name = "become", .text =
    \\Boolean that controls if privilege escalation is used or not on Task execution. Implemented by the become
    \\plugin. See `Become Plugins`.
    },
    .{ .name = "become_exe", .text =
    \\Path to the executable used to elevate privileges. Implemented by the become plugin. See `Become Plugins`.
    },
    .{ .name = "become_flags", .text =
    \\A string of flag(s) to pass to the privilege escalation program when become is True.
    },
    .{ .name = "become_method", .text = "Which method of privilege escalation to use (such as sudo or su)." },
    .{ .name = "become_user", .text =
    \\User that you ‘become’ after using privilege escalation. The remote/login user must have permissions to
    \\become this user.
    },
    .{ .name = "block", .text = "List of tasks in a block." },
    .{
        .name = "changed_when",
        .text = "Conditional expression that overrides the task’s normal ‘changed’ status.",
    },
    .{ .name = "check_mode", .text =
    \\A boolean that controls if a task is executed in ‘check’ mode. See
    \\`Validating tasks: check mode and diff mode`.
    },
    .{ .name = "collections", .text =
    \\List of collection namespaces to search for modules, plugins, and roles. See
    \\`Using collections in a Playbook`.
    },
    .{ .name = "connection", .text =
    \\Allows you to change the connection plugin used for tasks to execute on the target. See
    \\`Using connection plugins`.
    },
    .{ .name = "debugger", .text = "Enable debugging tasks based on state of the task result. See `Debugging tasks`." },
    .{ .name = "delay", .text =
    \\Number of seconds to delay between retries. This setting is only used in combination with until.
    },
    .{ .name = "delegate_facts", .text =
    \\Boolean that allows you to apply facts to a delegated host instead of inventory_hostname.
    },
    .{ .name = "delegate_to", .text =
    \\Host to execute task instead of the target (inventory_hostname). Connection vars from the delegated host will
    \\also be used for the task.
    },
    .{ .name = "diff", .text = "Toggle to make tasks return ‘diff’ information or not." },
    .{ .name = "environment", .text =
    \\A dictionary that gets converted into environment vars to be provided for the task upon execution. This can
    \\ONLY be used with modules. This isn’t supported for any other type of plugins nor Ansible itself nor its
    \\configuration, it just sets the variables for the code responsible for executing the task. This is not a
    \\recommended way to pass in confidential data.
    },
    .{ .name = "fact_path", .text =
    \\Set the fact path option for the fact gathering plugin controlled by gather_facts.
    },
    .{
        .name = "failed_when",
        .text = "Conditional expression that overrides the task’s normal ‘failed’ status.",
    },
    .{ .name = "force_handlers", .text =
    \\Will force notified handler execution for hosts even if they failed during the play. Will not trigger if the
    \\play itself fails.
    },
    .{ .name = "gather_facts", .text =
    \\A boolean that controls if the play will automatically run the ‘setup’ task to gather facts for the hosts.
    },
    .{ .name = "gather_subset", .text =
    \\Allows you to pass subset options to the fact gathering plugin controlled by gather_facts.
    },
    .{ .name = "gather_timeout", .text =
    \\Allows you to set the timeout for the fact gathering plugin controlled by gather_facts.
    },
    .{ .name = "handlers", .text =
    \\A section with tasks that are treated as handlers, these won’t get executed normally, only when notified
    \\after each section of tasks is complete. A handler’s listen field cannot use templates.
    },
    .{ .name = "hosts", .text =
    \\A list of groups, hosts or host pattern that translates into a list of hosts that are the play’s target.
    },
    .{ .name = "ignore_errors", .text =
    \\Boolean that allows you to ignore task failures and continue with play. It does not affect connection errors.
    },
    .{ .name = "ignore_unreachable", .text =
    \\Boolean that allows you to ignore task failures due to an unreachable host and continue with the play. This
    \\does not affect other task errors (see ignore_errors) but is useful for groups of volatile/ephemeral hosts.
    },
    .{ .name = "listen", .text = "A list of topic names that this handler will listen for." },
    .{ .name = "local_action", .text = "Same as action but also implies delegate_to: localhost" },
    .{ .name = "loop", .text =
    \\Takes a list for the task to iterate over, saving each list element into the item variable (configurable via
    \\loop_control)
    },
    .{ .name = "loop_control", .text = "Several keys here allow you to modify/set loop behavior in a task." },
    .{ .name = "max_fail_percentage", .text =
    \\Can be used to abort the run after a given percentage of hosts in the current batch has failed. This only
    \\works on linear or linear derived strategies.
    },
    .{ .name = "module_defaults", .text = "Specifies default parameter values for modules." },
    .{ .name = "name", .text = "Identifier. Can be used for documentation, or in tasks/handlers." },
    .{ .name = "no_log", .text = "Boolean that controls information disclosure." },
    .{ .name = "notify", .text = "List of handlers to notify when the task returns a ‘changed=True’ status." },
    .{ .name = "order", .text =
    \\Controls the sorting of hosts as they are used for executing the play. Possible values are inventory
    \\(default), sorted, reverse_sorted, reverse_inventory and shuffle.
    },
    .{ .name = "poll", .text = "Sets the polling interval in seconds for async tasks (default 10s)." },
    .{ .name = "port", .text = "Used to override the default port used in a connection." },
    .{ .name = "post_tasks", .text = "A list of tasks to execute after the tasks section." },
    .{ .name = "pre_tasks", .text = "A list of tasks to execute before roles." },
    .{ .name = "register", .text = "Name of variable that will contain task status and module return data." },
    .{ .name = "remote_user", .text = "User used to log into the target via the connection plugin." },
    .{ .name = "rescue", .text = "List of tasks in a block that run if there is a task error in the main block list." },
    .{ .name = "retries", .text =
    \\Number of retries before giving up in a until loop. This setting is only used in combination with until.
    },
    .{ .name = "roles", .text = "List of roles to be imported into the play" },
    .{ .name = "run_once", .text =
    \\Boolean that will bypass the host loop, forcing the task to attempt to execute on the first host available
    \\and afterwards apply any results and facts to all active hosts in the same batch.
    },
    .{ .name = "serial", .text =
    \\Explicitly define how Ansible batches the execution of the current play on the play’s target
    },
    .{ .name = "strategy", .text = "Allows you to choose the strategy plugin used for the play." },
    .{ .name = "tags", .text =
    \\Tags applied to the task or included tasks, this allows selecting subsets of tasks from the command line.
    },
    .{ .name = "tasks", .text =
    \\Main list of tasks to execute in the play, they run after roles and before post_tasks.
    },
    .{ .name = "throttle", .text =
    \\Limit number of concurrent task runs on task, block and playbook level. This is independent of the forks and
    \\serial settings, but cannot be set higher than those limits. For example, if forks is set to 10 and the
    \\throttle is set to 15, at most 10 hosts will be operated on in parallel.
    },
    .{ .name = "timeout", .text =
    \\Time limit for task to execute in, if exceeded Ansible will interrupt and fail the task.
    },
    .{ .name = "until", .text =
    \\This keyword implies a ‘retries loop’ that will go on until the condition supplied here is met or we hit the
    \\retries limit.
    },
    .{ .name = "vars", .text = "Dictionary/map of variables" },
    .{ .name = "vars_files", .text = "List of files that contain vars to include in the play." },
    .{ .name = "vars_prompt", .text = "List of variables to prompt for." },
    .{ .name = "when", .text = "Conditional expression, determines if an iteration of a task is run or not." },
};

pub fn hover(name: []const u8) ?[]const u8 {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e.text;
    return null;
}
