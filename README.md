# inject_hook_proc (Tcl Flow Injection / Hook Utility)

`inject_hook_proc` lets you inject logic into existing Tcl commands, procs, and TclOO class methods without manually rewriting every call site.

Typical uses in IC design flows:
- add behavior before a command
- add behavior after a command
- replace a command call with custom logic
- conditionally inject based on arguments or calling stack

The implementation is in `inject_hook_proc.tcl` and exports one public proc:

- `inject_hook_proc`

---

## 1. Quick Start

```tcl
source inject_hook_proc.tcl
```

Check it is loaded:

```tcl
info commands inject_hook_proc
```

Expected output includes `inject_hook_proc`.

Safe to source multiple times:
- `inject_hook_proc.tcl` uses idempotent initialization.
- Existing hook/wrapper runtime state is preserved on re-source.
- `puts` inside hook bodies is mirrored to tool logger command when available (`::log` or `log`).

---

## 2. API Overview

```tcl
inject_hook_proc add    <before|after|replace> <targetList> ?options? <body>
inject_hook_proc modify <hookId> ?-mode v? ?-body script? ?-arg_filter script? ?-stack_filter script? ?-name text?
inject_hook_proc delete <hookId|hookIdList>
inject_hook_proc list   ?targetSpec?
inject_hook_proc clear  ?targetSpec?
```

### Operations

- `add`: create one or more hooks.
- `modify`: change mode/body/filter/name of an existing hook.
- `delete`: remove one or more hooks by id.
- `list`: return hook dictionaries.
- `clear`: remove all hooks, or hooks only for one target.

### Hook modes (used with `add`)

- `before`: run body before original target executes.
- `after`: run body after original target executes.
- `replace`: do not execute original target automatically; body is responsible for behavior/return value.

Note: `replace` is a mode of `add`, not a standalone operation.

### `replace` body helper: `hook_call_original`

Inside an `add replace` body, use `hook_call_original` to invoke the original command/proc safely.

```tcl
hook_call_original ?arg1 arg2 ...?
```

- With arguments: calls original with provided args.
- Without arguments: calls original with current `hook_args`.
- Valid only inside an active hook body.
- Intended for command/proc hooks.

Recommended pattern:

```tcl
inject_hook_proc add replace {place_opt_design} {
    set new_args [concat $hook_args {-new_added_arguments}]
    return [hook_call_original {*}$new_args]
}
```

---

## 3. Target Syntax

`targetList` is a Tcl list. Each entry can be:

- plain command/proc name (auto-detected):
  - `place_opt_design`
  - `::ns::my_proc`
- explicit command:
  - `command:place_opt_design`
- explicit proc:
  - `proc:::ns::my_proc`
- TclOO method:
  - `method:::MyClass::run`

You can add one hook definition to multiple targets in one call:

```tcl
inject_hook_proc add before {cmdA cmdB cmdC} {
    puts "before $hook_target"
}
```

---

## 4. Hook Body Context Variables

Inside hook body, these globals are available:

- `hook_target`: normalized target name.
- `hook_type`: `command`, `proc`, or `method`.
- `hook_mode`: `before`, `after`, or `replace`.
- `hook_args`: argument list of current call.
- `hook_stack`: captured call stack commands (for diagnostics/filtering).

Example:

```tcl
inject_hook_proc add before {place_opt_design} {
    puts "target=$hook_target type=$hook_type args=$hook_args"
}
```

---

## 5. Options for `add`

- `-arg_filter <script>`
- `-stack_filter <script>`
- `-name <text>`

`-arg_filter` and `-stack_filter` are boolean scripts evaluated with:

- `args`: current call args
- `stack`: current stack snapshot
- `target`: target name
- `target_type`: target type

Only when both filters pass (or are omitted), the hook runs.

Example:

```tcl
inject_hook_proc add before {place_opt_design} \
    -arg_filter {expr {[lsearch -exact $args -fast] >= 0}} \
    -stack_filter {expr {[lsearch -glob $stack "*run_stage*"] >= 0}} \
{
    puts "only for fast mode called from run_stage"
}
```

---

## 6. Core Usage Examples

## Example A: Before/After for a proc

```tcl
proc flow_step {x y} {
    puts "original: [expr {$x + $y}]"
    return [expr {$x + $y}]
}

set h1 [inject_hook_proc add before {flow_step} {
    puts "before flow_step args=$hook_args"
}]

set h2 [inject_hook_proc add after {flow_step} {
    puts "after flow_step"
}]

flow_step 2 3
```

## Example B: Replace `place_opt_design` and add pre/post hooks + extra argument

This is the pattern you asked for:

`pre_hook commands; place_opt_design ... -new_added_arguments; post_hook commands`

```tcl
proc pre_hook {} {
    puts "pre hook"
}

proc post_hook {} {
    puts "post hook"
}

set place_hook_id [inject_hook_proc add replace {place_opt_design} {
    pre_hook

    # User-friendly helper: call original command safely from replace body.
    set new_args [concat $hook_args {-new_added_arguments}]

    try {
        set result [hook_call_original {*}$new_args]
    } finally {
        post_hook
    }

    return $result
}]
```

Delete later:

```tcl
inject_hook_proc delete $place_hook_id
```

`hook_call_original` can only be used inside an active hook body.  
If called with no arguments, it reuses current `hook_args`.
It is intended for command/proc hooks.

## Example C: Hook class method (works with inheritance)

```tcl
oo::class create BaseFlow {
    method run {stage} {
        puts "BaseFlow run $stage"
        return ok
    }
}

oo::class create DerivedFlow {
    superclass BaseFlow
}

inject_hook_proc add before {method:::BaseFlow::run} {
    puts "before method run: args=$hook_args"
}

set obj [DerivedFlow new]
$obj run place
```

---

## 7. Manage Hooks

List all hooks:

```tcl
inject_hook_proc list
```

List hooks for one target:

```tcl
inject_hook_proc list place_opt_design
inject_hook_proc list method:::BaseFlow::run
```

Modify hook body or mode:

```tcl
inject_hook_proc modify $place_hook_id -body {
    puts "new replacement logic"
    return 0
}
```

Clear all hooks:

```tcl
inject_hook_proc clear
```

Clear only one target:

```tcl
inject_hook_proc clear place_opt_design
```

---

## 8. Behavior Notes

- Hooks on the same target run in creation order.
- `before` hooks run first, then `replace` (if any), otherwise original target, then `after`.
- If one or more `replace` hooks exist for a target, original target is skipped unless replacement body calls it explicitly.
- `delete`/`clear` automatically restore original command/proc definitions when no hooks remain on that target.
- Method hooks are class-based and apply to subclass objects too.
- Hook-body `puts` is still printed to console and also mirrored to tool logger by default.
- If your tool uses a different logger command, set it explicitly:

```tcl
set ::FlowInjection::logger_command {::your_logger_cmd}
```

- To disable mirroring:

```tcl
set ::FlowInjection::mirror_puts_to_logger 0
```

---

## 9. Troubleshooting

- `unknown operation "replace"`:
  - Use `inject_hook_proc add replace ...`, not `inject_hook_proc replace ...`.
- `target "... does not match ..."`:
  - Verify command/proc/class/method exists before adding hook.
- Method target errors:
  - Ensure class is TclOO class and method exists (`info class methods <class> -all`).

---

## 10. Validation

A comprehensive test script is provided:

```tcl
tclsh test_inject_hook_proc.tcl
```

Expected output:

```text
All tests passed
```
