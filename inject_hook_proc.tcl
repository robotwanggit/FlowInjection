#
# Flow injection and hook utilities for Tcl-based IC design flows.
#
# Plan:
# 1) Provide one public proc: inject_hook_proc
# 2) Support hook lifecycle: add / modify / delete / list / clear
# 3) Support targets:
#    - command:<cmdName>
#    - proc:<procName>
#    - method:<className>::<methodName>
#    - auto-detect plain command names
# 4) Support injection directions: before / after / replace
# 5) Support call-site filters:
#    - -arg_filter script
#    - -stack_filter script
# 6) Preserve command behavior and class inheritance behavior.
#

namespace eval ::FlowInjection {
    variable next_id
    variable hooks_by_id
    variable target_index
    variable method_hook_ids
    variable wrapped_commands
    variable wrapper_counter
    variable method_filter_name
    variable logger_command
    variable mirror_puts_to_logger
    variable puts_bridge_depth
    variable puts_saved_cmd
    variable puts_mirror_guard
    variable call_context_stack

    # Idempotent initialization: sourcing this file multiple times must not reset runtime state.
    if {![info exists next_id]} { set next_id 0 }
    if {![info exists hooks_by_id]} { set hooks_by_id [dict create] }
    if {![info exists target_index]} { set target_index [dict create] }
    if {![info exists method_hook_ids]} { set method_hook_ids {} }
    if {![info exists wrapped_commands]} { set wrapped_commands [dict create] }
    if {![info exists wrapper_counter]} { set wrapper_counter 0 }
    if {![info exists method_filter_name]} { set method_filter_name "__flowinject_filter__" }
    if {![info exists logger_command]} { set logger_command {} }
    if {![info exists mirror_puts_to_logger]} { set mirror_puts_to_logger 1 }
    if {![info exists puts_bridge_depth]} { set puts_bridge_depth 0 }
    if {![info exists puts_saved_cmd]} { set puts_saved_cmd "" }
    if {![info exists puts_mirror_guard]} { set puts_mirror_guard 0 }
    if {![info exists call_context_stack]} { set call_context_stack {} }
}

proc ::FlowInjection::require_mode {mode} {
    if {$mode ni {before after replace}} {
        error "invalid hook mode \"$mode\": expected before, after, or replace"
    }
}

proc ::FlowInjection::is_oo_class {name} {
    if {[catch {info object isa class $name} isClass]} {
        return 0
    }
    return $isClass
}

proc ::FlowInjection::resolve_command_name {name} {
    set resolved [namespace which -command $name]
    if {$resolved eq "" && ![string match "::*" $name]} {
        set resolved [namespace which -command ::$name]
    }
    return $resolved
}

proc ::FlowInjection::target_key {targetDef} {
    set type [dict get $targetDef target_type]
    if {$type eq "method"} {
        return "method::[dict get $targetDef class]::[dict get $targetDef method]"
    }
    return "command::[dict get $targetDef target]"
}

proc ::FlowInjection::parse_method_spec {spec} {
    if {[llength $spec] == 2} {
        lassign $spec className methodName
    } else {
        set splitPos [string last "::" $spec]
        if {$splitPos < 0} {
            error "invalid method target \"$spec\": expected method:<class>::<method>"
        }
        set className [string range $spec 0 [expr {$splitPos - 1}]]
        set methodName [string range $spec [expr {$splitPos + 2}] end]
    }

    if {$methodName eq ""} {
        error "invalid method target \"$spec\": method name is empty"
    }

    set className [::FlowInjection::resolve_command_name $className]
    if {$className eq "" || ![::FlowInjection::is_oo_class $className]} {
        error "invalid method target \"$spec\": class does not exist"
    }

    if {[lsearch -exact [info class methods $className -all] $methodName] < 0} {
        error "invalid method target \"$spec\": method \"$methodName\" not found on class \"$className\""
    }

    return [dict create target_type method class $className method $methodName target "${className}::${methodName}"]
}

proc ::FlowInjection::normalize_target {spec} {
    if {[string match "command:*" $spec]} {
        set rawName [string range $spec 8 end]
        set resolved [::FlowInjection::resolve_command_name $rawName]
        if {$resolved eq ""} {
            error "command target \"$rawName\" does not exist"
        }
        return [dict create target_type command target $resolved]
    }

    if {[string match "proc:*" $spec]} {
        set rawName [string range $spec 5 end]
        set resolved [::FlowInjection::resolve_command_name $rawName]
        if {$resolved eq "" || [info procs $resolved] eq ""} {
            error "proc target \"$rawName\" does not exist"
        }
        return [dict create target_type proc target $resolved]
    }

    if {[string match "method:*" $spec]} {
        set rawMethod [string range $spec 7 end]
        return [::FlowInjection::parse_method_spec $rawMethod]
    }

    set resolved [::FlowInjection::resolve_command_name $spec]
    if {$resolved ne ""} {
        if {[info procs $resolved] ne ""} {
            return [dict create target_type proc target $resolved]
        }
        return [dict create target_type command target $resolved]
    }

    if {[string first "::" $spec] >= 0} {
        return [::FlowInjection::parse_method_spec $spec]
    }

    error "target \"$spec\" does not match a command/proc/method"
}

proc ::FlowInjection::unique_wrapper_name {} {
    variable wrapper_counter
    while {1} {
        incr wrapper_counter
        set candidate "::FlowInjection::__wrapped_original_$wrapper_counter"
        if {[::FlowInjection::resolve_command_name $candidate] eq ""} {
            return $candidate
        }
    }
}

proc ::FlowInjection::ensure_command_wrapped {targetName} {
    variable wrapped_commands
    if {[dict exists $wrapped_commands $targetName]} {
        return
    }

    # Recovery path: if the target is already a FlowInjection wrapper but the
    # internal map was lost (for example, from sourcing an older script version),
    # rebuild mapping and avoid nested wrappers.
    if {[info procs $targetName] ne ""} {
        set body [string trim [info body $targetName]]
        set matched [regexp {^return \[::FlowInjection::invoke_wrapped_command\s+(\S+)\s+(\S+)\s+(?:\{\*\})?\$args\]$} $body -> wrappedTarget wrappedOriginal]
        if {$matched && $wrappedTarget eq $targetName && [::FlowInjection::resolve_command_name $wrappedOriginal] ne ""} {
            dict set wrapped_commands $targetName $wrappedOriginal
            return
        }
    }

    if {[::FlowInjection::resolve_command_name $targetName] eq ""} {
        error "command \"$targetName\" does not exist for wrapping"
    }

    set originalName [::FlowInjection::unique_wrapper_name]
    rename $targetName $originalName

    set wrapperBody "return \[::FlowInjection::invoke_wrapped_command [list $targetName] [list $originalName] {*}\$args\]"
    proc $targetName {args} $wrapperBody

    dict set wrapped_commands $targetName $originalName
}

proc ::FlowInjection::unwrap_command_if_idle {targetName} {
    variable wrapped_commands
    variable target_index

    if {![dict exists $wrapped_commands $targetName]} {
        return
    }

    set key "command::$targetName"
    if {[dict exists $target_index $key] && [llength [dict get $target_index $key]] > 0} {
        return
    }

    set originalName [dict get $wrapped_commands $targetName]

    if {[::FlowInjection::resolve_command_name $targetName] ne ""} {
        rename $targetName {}
    }
    if {[::FlowInjection::resolve_command_name $originalName] ne ""} {
        rename $originalName $targetName
    }
    dict unset wrapped_commands $targetName
}

proc ::FlowInjection::current_method_name {} {
    if {[catch {uplevel 1 {self call}} callInfo]} {
        error "unable to resolve current TclOO method name"
    }
    lassign $callInfo chain _
    foreach frame $chain {
        if {[llength $frame] >= 2 && [lindex $frame 0] eq "method"} {
            return [lindex $frame 1]
        }
    }

    set words [uplevel 1 {info level 0}]
    if {[llength $words] >= 2} {
        return [lindex $words 1]
    }

    error "unable to resolve current TclOO method name"
}

proc ::FlowInjection::ensure_method_filter {className} {
    variable method_filter_name

    if {[lsearch -exact [info class methods $className -all] $method_filter_name] < 0} {
        set methodBody [format {
            set methodName [::FlowInjection::current_method_name]
            return [::FlowInjection::invoke_method_filter %s [self] [self class] $methodName {*}$args]
        } [list $className]]
        oo::define $className method $method_filter_name {args} $methodBody
    }

    set filters [info class filters $className]
    if {[lsearch -exact $filters $method_filter_name] < 0} {
        lappend filters $method_filter_name
        oo::define $className filter $filters
    }
}

proc ::FlowInjection::to_boolean {value context} {
    if {[catch {expr {$value ? 1 : 0}} result]} {
        error "$context must evaluate to a boolean value, got \"$value\""
    }
    return $result
}

proc ::FlowInjection::push_call_context {context} {
    variable call_context_stack
    lappend call_context_stack $context
}

proc ::FlowInjection::pop_call_context {} {
    variable call_context_stack
    if {[llength $call_context_stack] == 0} {
        return
    }
    set call_context_stack [lrange $call_context_stack 0 end-1]
}

proc ::FlowInjection::current_call_context {} {
    variable call_context_stack
    if {[llength $call_context_stack] == 0} {
        error "hook_call_original can only be used inside an active hook body"
    }
    return [lindex $call_context_stack end]
}

proc ::FlowInjection::call_original {args} {
    set context [::FlowInjection::current_call_context]
    set kind [dict get $context kind]

    if {[llength $args] == 0} {
        if {[info exists ::hook_args]} {
            set callArgs $::hook_args
        } else {
            set callArgs {}
        }
    } else {
        set callArgs $args
    }

    switch -exact -- $kind {
        command {
            set originalCmd [dict get $context original_cmd]
            set code [catch {uplevel 1 [linsert $callArgs 0 $originalCmd]} result options]
            if {$code != 0} {
                return -options $options $result
            }
            return $result
        }
        method {
            error "hook_call_original currently supports command/proc hooks only"
        }
        default {
            error "unsupported hook call context \"$kind\""
        }
    }
}

if {[::FlowInjection::resolve_command_name ::hook_call_original] eq ""} {
    interp alias {} ::hook_call_original {} ::FlowInjection::call_original
}

proc ::FlowInjection::resolve_logger_command {} {
    variable logger_command

    if {[llength $logger_command] > 0} {
        set cmdName [lindex $logger_command 0]
        if {[::FlowInjection::resolve_command_name $cmdName] ne ""} {
            return $logger_command
        }
    }

    foreach candidate {::log log} {
        if {[::FlowInjection::resolve_command_name $candidate] ne ""} {
            return [list $candidate]
        }
    }

    return {}
}

proc ::FlowInjection::emit_to_tool_log {message} {
    set loggerCmd [::FlowInjection::resolve_logger_command]
    if {[llength $loggerCmd] == 0} {
        return 0
    }

    set code [catch {uplevel #0 [linsert $loggerCmd end $message]} _]
    return [expr {$code == 0}]
}

proc ::FlowInjection::hook_puts {savedPuts args} {
    variable mirror_puts_to_logger
    variable puts_mirror_guard

    set code [catch {uplevel #0 [linsert $args 0 $savedPuts]} result options]

    if {$code == 0 && $mirror_puts_to_logger && !$puts_mirror_guard} {
        set puts_mirror_guard 1
        set msg [lindex $args end]
        if {$msg ne ""} {
            catch {::FlowInjection::emit_to_tool_log $msg}
        }
        set puts_mirror_guard 0
    }

    if {$code != 0} {
        return -options $options $result
    }
    return $result
}

proc ::FlowInjection::begin_puts_bridge {} {
    variable mirror_puts_to_logger
    variable puts_bridge_depth
    variable puts_saved_cmd

    if {!$mirror_puts_to_logger} {
        return
    }

    incr puts_bridge_depth
    if {$puts_bridge_depth > 1} {
        return
    }

    if {[::FlowInjection::resolve_command_name ::puts] eq ""} {
        set puts_saved_cmd ""
        return
    }

    set puts_saved_cmd "::FlowInjection::__saved_puts_for_hook"
    while {[::FlowInjection::resolve_command_name $puts_saved_cmd] ne ""} {
        append puts_saved_cmd "_"
    }

    rename ::puts $puts_saved_cmd
    set wrapperBody [format {return [::FlowInjection::hook_puts %s {*}$args]} [list $puts_saved_cmd]]
    proc ::puts {args} $wrapperBody
}

proc ::FlowInjection::end_puts_bridge {} {
    variable mirror_puts_to_logger
    variable puts_bridge_depth
    variable puts_saved_cmd

    if {!$mirror_puts_to_logger} {
        return
    }
    if {$puts_bridge_depth <= 0} {
        return
    }

    incr puts_bridge_depth -1
    if {$puts_bridge_depth > 0} {
        return
    }

    if {[::FlowInjection::resolve_command_name ::puts] ne ""} {
        rename ::puts {}
    }
    if {$puts_saved_cmd ne "" && [::FlowInjection::resolve_command_name $puts_saved_cmd] ne ""} {
        rename $puts_saved_cmd ::puts
    }
    set puts_saved_cmd ""
}

proc ::FlowInjection::capture_stack {} {
    set stack {}
    for {set i -1} {1} {incr i -1} {
        if {[catch {set frame [info frame $i]}]} {
            break
        }
        if {![dict exists $frame cmd]} {
            continue
        }
        set cmd [dict get $frame cmd]
        if {[catch {set cmdName [lindex $cmd 0]}]} {
            set cmdName [lindex [split $cmd] 0]
        }
        if {[string match "::FlowInjection::*" $cmdName]} {
            continue
        }
        lappend stack $cmd
    }
    return $stack
}

proc ::FlowInjection::evaluate_filter {script args stack target type contextLabel} {
    if {$script eq ""} {
        return 1
    }

    set lambda [list {args stack target target_type} $script]
    set code [catch {apply $lambda $args $stack $target $type} value options]
    if {$code != 0} {
        return -options $options $value
    }
    return [::FlowInjection::to_boolean $value $contextLabel]
}

proc ::FlowInjection::run_hook_body {hook args stack} {
    set target [dict get $hook target]
    set type [dict get $hook target_type]
    set mode [dict get $hook mode]
    set body [dict get $hook body]

    set trackedVars {hook_target hook_type hook_mode hook_args hook_stack}
    array set previous {}
    foreach varName $trackedVars {
        if {[info exists ::$varName]} {
            set previous($varName) [set ::$varName]
        } else {
            set previous($varName) __FLOWINJECTION_UNSET__
        }
    }

    set ::hook_target $target
    set ::hook_type $type
    set ::hook_mode $mode
    set ::hook_args $args
    set ::hook_stack $stack

    set bridgeCode [catch {::FlowInjection::begin_puts_bridge} bridgeResult bridgeOptions]
    if {$bridgeCode != 0} {
        foreach varName $trackedVars {
            if {$previous($varName) eq "__FLOWINJECTION_UNSET__"} {
                catch {unset ::$varName}
            } else {
                set ::$varName $previous($varName)
            }
        }
        return -options $bridgeOptions $bridgeResult
    }

    set code [catch {uplevel #0 $body} result options]
    set closeCode [catch {::FlowInjection::end_puts_bridge} closeResult closeOptions]

    foreach varName $trackedVars {
        if {$previous($varName) eq "__FLOWINJECTION_UNSET__"} {
            catch {unset ::$varName}
        } else {
            set ::$varName $previous($varName)
        }
    }

    if {$closeCode != 0} {
        return -options $closeOptions $closeResult
    }
    if {$code != 0} {
        return -options $options $result
    }
    return $result
}

proc ::FlowInjection::split_hooks_by_mode {hooks} {
    set beforeHooks {}
    set replaceHooks {}
    set afterHooks {}

    foreach hook $hooks {
        switch -exact -- [dict get $hook mode] {
            before {lappend beforeHooks $hook}
            replace {lappend replaceHooks $hook}
            after {lappend afterHooks $hook}
            default {error "unknown hook mode in registry"}
        }
    }

    return [list $beforeHooks $replaceHooks $afterHooks]
}

proc ::FlowInjection::matching_command_hooks {targetName args stack} {
    variable target_index
    variable hooks_by_id

    set key "command::$targetName"
    set matched {}
    if {![dict exists $target_index $key]} {
        return $matched
    }

    foreach hookId [dict get $target_index $key] {
        set hook [dict get $hooks_by_id $hookId]
        set target [dict get $hook target]
        set type [dict get $hook target_type]
        set argFilter [dict get $hook arg_filter]
        set stackFilter [dict get $hook stack_filter]

        if {![::FlowInjection::evaluate_filter $argFilter $args $stack $target $type "arg_filter"]} {
            continue
        }
        if {![::FlowInjection::evaluate_filter $stackFilter $args $stack $target $type "stack_filter"]} {
            continue
        }

        lappend matched $hook
    }

    return $matched
}

proc ::FlowInjection::matching_method_hooks {filterClass objectName className methodName args stack} {
    variable hooks_by_id
    variable method_hook_ids

    set matched {}
    foreach hookId $method_hook_ids {
        if {![dict exists $hooks_by_id $hookId]} {
            continue
        }

        set hook [dict get $hooks_by_id $hookId]
        if {[dict get $hook method] ne $methodName} {
            continue
        }

        set hookClass [dict get $hook class]
        if {$hookClass ne $filterClass} {
            continue
        }
        if {![info object isa typeof $objectName $hookClass]} {
            continue
        }

        set target [dict get $hook target]
        set type [dict get $hook target_type]
        set argFilter [dict get $hook arg_filter]
        set stackFilter [dict get $hook stack_filter]

        if {![::FlowInjection::evaluate_filter $argFilter $args $stack $target $type "arg_filter"]} {
            continue
        }
        if {![::FlowInjection::evaluate_filter $stackFilter $args $stack $target $type "stack_filter"]} {
            continue
        }

        lappend matched $hook
    }

    return $matched
}

proc ::FlowInjection::invoke_wrapped_command {targetName originalName args} {
    ::FlowInjection::push_call_context [dict create kind command original_cmd $originalName]
    set code [catch {
        set stack [::FlowInjection::capture_stack]
        set hooks [::FlowInjection::matching_command_hooks $targetName $args $stack]
        lassign [::FlowInjection::split_hooks_by_mode $hooks] beforeHooks replaceHooks afterHooks

        foreach hook $beforeHooks {
            ::FlowInjection::run_hook_body $hook $args $stack
        }

        if {[llength $replaceHooks] > 0} {
            foreach hook $replaceHooks {
                set result [::FlowInjection::run_hook_body $hook $args $stack]
            }
        } else {
            set innerCode [catch {uplevel 1 [linsert $args 0 $originalName]} innerResult innerOptions]
            if {$innerCode != 0} {
                return -options $innerOptions $innerResult
            }
            set result $innerResult
        }

        foreach hook $afterHooks {
            ::FlowInjection::run_hook_body $hook $args $stack
        }

        return $result
    } result options]
    ::FlowInjection::pop_call_context

    if {$code != 0} {
        return -options $options $result
    }
    return $result
}

proc ::FlowInjection::invoke_method_filter {filterClass objectName className methodName args} {
    ::FlowInjection::push_call_context [dict create kind method]
    set code [catch {
        set stack [::FlowInjection::capture_stack]
        set hooks [::FlowInjection::matching_method_hooks $filterClass $objectName $className $methodName $args $stack]
        lassign [::FlowInjection::split_hooks_by_mode $hooks] beforeHooks replaceHooks afterHooks

        foreach hook $beforeHooks {
            ::FlowInjection::run_hook_body $hook $args $stack
        }

        if {[llength $replaceHooks] > 0} {
            foreach hook $replaceHooks {
                set result [::FlowInjection::run_hook_body $hook $args $stack]
            }
        } else {
            set innerCode [catch {uplevel 1 [list next {*}$args]} innerResult innerOptions]
            if {$innerCode != 0} {
                return -options $innerOptions $innerResult
            }
            set result $innerResult
        }

        foreach hook $afterHooks {
            ::FlowInjection::run_hook_body $hook $args $stack
        }

        return $result
    } result options]
    ::FlowInjection::pop_call_context

    if {$code != 0} {
        return -options $options $result
    }
    return $result
}

proc ::FlowInjection::create_hook {mode targetSpec body argFilter stackFilter name} {
    variable next_id
    variable hooks_by_id
    variable target_index
    variable method_hook_ids

    ::FlowInjection::require_mode $mode
    set targetDef [::FlowInjection::normalize_target $targetSpec]

    set type [dict get $targetDef target_type]
    if {$type in {command proc}} {
        ::FlowInjection::ensure_command_wrapped [dict get $targetDef target]
    } else {
        ::FlowInjection::ensure_method_filter [dict get $targetDef class]
    }

    incr next_id
    set hookId "hook$next_id"

    set hook [dict create \
        id $hookId \
        seq $next_id \
        name $name \
        mode $mode \
        body $body \
        arg_filter $argFilter \
        stack_filter $stackFilter]
    set hook [dict merge $hook $targetDef]

    dict set hooks_by_id $hookId $hook
    set key [::FlowInjection::target_key $targetDef]
    dict lappend target_index $key $hookId
    if {$type eq "method"} {
        lappend method_hook_ids $hookId
    }

    return $hookId
}

proc ::FlowInjection::remove_from_list {items value} {
    set out {}
    foreach item $items {
        if {$item ne $value} {
            lappend out $item
        }
    }
    return $out
}

proc ::FlowInjection::delete_hook {hookId} {
    variable hooks_by_id
    variable target_index
    variable method_hook_ids

    if {![dict exists $hooks_by_id $hookId]} {
        error "hook \"$hookId\" does not exist"
    }

    set hook [dict get $hooks_by_id $hookId]
    set key [::FlowInjection::target_key $hook]

    if {[dict exists $target_index $key]} {
        set ids [dict get $target_index $key]
        set ids [::FlowInjection::remove_from_list $ids $hookId]
        if {[llength $ids] == 0} {
            dict unset target_index $key
        } else {
            dict set target_index $key $ids
        }
    }

    if {[dict get $hook target_type] eq "method"} {
        set method_hook_ids [::FlowInjection::remove_from_list $method_hook_ids $hookId]
    }

    dict unset hooks_by_id $hookId

    if {[dict get $hook target_type] in {command proc}} {
        ::FlowInjection::unwrap_command_if_idle [dict get $hook target]
    }

    return $hookId
}

proc ::FlowInjection::modify_hook {hookId updates} {
    variable hooks_by_id

    if {![dict exists $hooks_by_id $hookId]} {
        error "hook \"$hookId\" does not exist"
    }

    set hook [dict get $hooks_by_id $hookId]
    dict for {key value} $updates {
        if {$key eq "mode"} {
            ::FlowInjection::require_mode $value
        }
        dict set hook $key $value
    }

    dict set hooks_by_id $hookId $hook
    return $hook
}

proc ::FlowInjection::list_hooks {{targetSpec ""}} {
    variable hooks_by_id
    variable target_index

    if {$targetSpec eq ""} {
        set hookList {}
        foreach hookId [dict keys $hooks_by_id] {
            lappend hookList [dict get $hooks_by_id $hookId]
        }
        return [lsort -command {apply {{a b} {expr {[dict get $a seq] - [dict get $b seq]}}}} $hookList]
    }

    set targetDef [::FlowInjection::normalize_target $targetSpec]
    set key [::FlowInjection::target_key $targetDef]
    if {![dict exists $target_index $key]} {
        return {}
    }

    set hookList {}
    foreach hookId [dict get $target_index $key] {
        lappend hookList [dict get $hooks_by_id $hookId]
    }
    return $hookList
}

proc ::FlowInjection::clear_hooks {{targetSpec ""}} {
    variable hooks_by_id
    variable target_index

    if {$targetSpec eq ""} {
        set allIds [dict keys $hooks_by_id]
        foreach hookId $allIds {
            ::FlowInjection::delete_hook $hookId
        }
        return $allIds
    }

    set targetDef [::FlowInjection::normalize_target $targetSpec]
    set key [::FlowInjection::target_key $targetDef]
    if {![dict exists $target_index $key]} {
        return {}
    }

    set ids [dict get $target_index $key]
    foreach hookId [list {*}$ids] {
        ::FlowInjection::delete_hook $hookId
    }
    return $ids
}

proc ::inject_hook_proc {operation args} {
    switch -exact -- $operation {
        add {
            if {[llength $args] < 3} {
                error "usage: inject_hook_proc add <before|after|replace> <targetList> ?-arg_filter script? ?-stack_filter script? ?-name text? <body>"
            }

            set mode [lindex $args 0]
            set targets [lindex $args 1]
            set body [lindex $args end]
            set optArgs [lrange $args 2 end-1]

            array set opts {-arg_filter {} -stack_filter {} -name {}}
            for {set i 0} {$i < [llength $optArgs]} {incr i} {
                set opt [lindex $optArgs $i]
                if {$opt ni {-arg_filter -stack_filter -name}} {
                    error "unknown option \"$opt\" for add"
                }
                incr i
                if {$i >= [llength $optArgs]} {
                    error "missing value for option \"$opt\""
                }
                set opts($opt) [lindex $optArgs $i]
            }

            set created {}
            foreach targetSpec $targets {
                lappend created [::FlowInjection::create_hook $mode $targetSpec $body $opts(-arg_filter) $opts(-stack_filter) $opts(-name)]
            }

            if {[llength $created] == 1} {
                return [lindex $created 0]
            }
            return $created
        }

        modify {
            if {[llength $args] < 1} {
                error "usage: inject_hook_proc modify <hookId> ?-mode value? ?-body script? ?-arg_filter script? ?-stack_filter script? ?-name text?"
            }

            set hookId [lindex $args 0]
            set optArgs [lrange $args 1 end]
            if {[llength $optArgs] % 2 != 0} {
                error "modify expects option/value pairs"
            }

            set updates [dict create]
            foreach {opt value} $optArgs {
                switch -exact -- $opt {
                    -mode {dict set updates mode $value}
                    -body {dict set updates body $value}
                    -arg_filter {dict set updates arg_filter $value}
                    -stack_filter {dict set updates stack_filter $value}
                    -name {dict set updates name $value}
                    default {error "unknown option \"$opt\" for modify"}
                }
            }

            return [::FlowInjection::modify_hook $hookId $updates]
        }

        delete {
            if {[llength $args] != 1} {
                error "usage: inject_hook_proc delete <hookId|hookIdList>"
            }

            set deleted {}
            foreach hookId [lindex $args 0] {
                lappend deleted [::FlowInjection::delete_hook $hookId]
            }
            return $deleted
        }

        list {
            if {[llength $args] > 1} {
                error "usage: inject_hook_proc list ?targetSpec?"
            }
            if {[llength $args] == 0} {
                return [::FlowInjection::list_hooks]
            }
            return [::FlowInjection::list_hooks [lindex $args 0]]
        }

        clear {
            if {[llength $args] > 1} {
                error "usage: inject_hook_proc clear ?targetSpec?"
            }
            if {[llength $args] == 0} {
                return [::FlowInjection::clear_hooks]
            }
            return [::FlowInjection::clear_hooks [lindex $args 0]]
        }

        default {
            error "unknown operation \"$operation\": expected add, modify, delete, list, or clear"
        }
    }
}
