source [file join [file dirname [info script]] inject_hook_proc.tcl]

proc ::fail {message} {
    error $message
}

proc ::assert_equal {name expected actual} {
    if {$expected ne $actual} {
        ::fail "$name failed: expected <$expected>, got <$actual>"
    }
}

proc ::assert_list_equal {name expected actual} {
    if {[llength $expected] != [llength $actual]} {
        ::fail "$name failed: expected length [llength $expected], got [llength $actual]. expected=<$expected> actual=<$actual>"
    }
    if {$expected ne $actual} {
        ::fail "$name failed: expected <$expected>, got <$actual>"
    }
}

namespace eval ::HookProcTests {
    variable trace {}
    variable tool_log {}

    proc reset_trace {} {
        variable trace
        set trace {}
    }

    proc reset_tool_log {} {
        variable tool_log
        set tool_log {}
    }

    proc adder {a b} {
        lappend ::HookProcTests::trace "orig:$a,$b"
        return [expr {$a + $b}]
    }

    proc from_caller {a b} {
        return [::HookProcTests::adder $a $b]
    }

    proc echo_args {args} {
        lappend ::HookProcTests::trace "echo:[join $args ,]"
        return $args
    }
}

#
# Test 1: basic command before/after hooks
#
inject_hook_proc clear
::HookProcTests::reset_trace
set beforeId [inject_hook_proc add before {::HookProcTests::adder} {
    lappend ::HookProcTests::trace "before:[join $hook_args ,]"
}]
set afterId [inject_hook_proc add after {::HookProcTests::adder} {
    lappend ::HookProcTests::trace "after:[join $hook_args ,]"
}]
set sum [::HookProcTests::adder 2 3]
::assert_equal "Test1 result" 5 $sum
::assert_list_equal "Test1 trace" {before:2,3 orig:2,3 after:2,3} $::HookProcTests::trace
::assert_list_equal "Test1 list target size" 2 [llength [inject_hook_proc list ::HookProcTests::adder]]

#
# Test 2: arg_filter and stack_filter
#
inject_hook_proc clear
::HookProcTests::reset_trace
inject_hook_proc add before {::HookProcTests::adder} -arg_filter {expr {[lindex $args 0] == 7}} {
    lappend ::HookProcTests::trace "arg-filter-hit"
}
inject_hook_proc add before {::HookProcTests::adder} -stack_filter {expr {[lsearch -glob $stack "*from_caller*"] >= 0}} {
    lappend ::HookProcTests::trace "stack-filter-hit"
}
::HookProcTests::adder 7 1
::HookProcTests::from_caller 5 1
::assert_list_equal "Test2 trace" {arg-filter-hit orig:7,1 stack-filter-hit orig:5,1} $::HookProcTests::trace

#
# Test 3: replace, modify, delete
#
inject_hook_proc clear
::HookProcTests::reset_trace
set replaceId [inject_hook_proc add replace {::HookProcTests::adder} {
    return 100
}]
set v1 [::HookProcTests::adder 1 1]
::assert_equal "Test3 replace result" 100 $v1
::assert_list_equal "Test3 replace skips original" {} $::HookProcTests::trace

inject_hook_proc modify $replaceId -body {
    return 101
}
set v2 [::HookProcTests::adder 1 1]
::assert_equal "Test3 modify result" 101 $v2

set listed [inject_hook_proc list ::HookProcTests::adder]
::assert_equal "Test3 list length" 1 [llength $listed]
::assert_equal "Test3 list id" $replaceId [dict get [lindex $listed 0] id]

inject_hook_proc delete $replaceId
::HookProcTests::reset_trace
set v3 [::HookProcTests::adder 1 1]
::assert_equal "Test3 delete restores command" 2 $v3
::assert_list_equal "Test3 original restored" {orig:1,1} $::HookProcTests::trace

#
# Test 4: source file twice should be safe
#
inject_hook_proc clear
::HookProcTests::reset_trace
set h4a [inject_hook_proc add before {::HookProcTests::adder} {
    lappend ::HookProcTests::trace "before-double-source"
}]
set script_path [file join [file dirname [info script]] inject_hook_proc.tcl]
source $script_path
set h4b [inject_hook_proc add after {::HookProcTests::adder} {
    lappend ::HookProcTests::trace "after-double-source"
}]
set v4 [::HookProcTests::adder 3 4]
::assert_equal "Test4 result" 7 $v4
::assert_list_equal "Test4 trace" {before-double-source orig:3,4 after-double-source} $::HookProcTests::trace
inject_hook_proc delete [list $h4a $h4b]

#
# Test 5: recover map if wrapper bookkeeping was lost
#
inject_hook_proc clear
::HookProcTests::reset_trace
inject_hook_proc add before {::HookProcTests::adder} {
    lappend ::HookProcTests::trace "hook-before"
}

# Simulate old broken re-source behavior that resets maps but leaves wrapped procs.
namespace eval ::FlowInjection {
    set hooks_by_id [dict create]
    set target_index [dict create]
    set method_hook_ids {}
    set wrapped_commands [dict create]
}

source $script_path
inject_hook_proc add after {::HookProcTests::adder} {
    lappend ::HookProcTests::trace "hook-after"
}
set v5 [::HookProcTests::adder 8 1]
::assert_equal "Test5 result" 9 $v5
::assert_list_equal "Test5 trace" {orig:8,1 hook-after} $::HookProcTests::trace
inject_hook_proc clear

#
# Test 6: class method hook with inheritance
#
inject_hook_proc clear
::HookProcTests::reset_trace
oo::class create ::HookProcTests::Base {
    method run {x} {
        lappend ::HookProcTests::trace "base:$x"
        return "base:$x"
    }
}
oo::class create ::HookProcTests::Derived {
    superclass ::HookProcTests::Base
}
set obj1 [::HookProcTests::Derived new]
inject_hook_proc add before {method:::HookProcTests::Base::run} {
    lappend ::HookProcTests::trace "before:[lindex $hook_args 0]"
}
inject_hook_proc add after {method:::HookProcTests::Base::run} {
    lappend ::HookProcTests::trace "after:[lindex $hook_args 0]"
}
set r1 [$obj1 run 9]
::assert_equal "Test6 method result" "base:9" $r1
::assert_list_equal "Test6 method trace" {before:9 base:9 after:9} $::HookProcTests::trace
rename $obj1 {}
rename ::HookProcTests::Derived {}
rename ::HookProcTests::Base {}

#
# Test 7: multiple inheritance + existing class filter
#
inject_hook_proc clear
::HookProcTests::reset_trace
oo::class create ::HookProcTests::MultiA {
    method mix {x} {
        lappend ::HookProcTests::trace "mix:$x"
        return "A:$x"
    }
    method user_filter {args} {
        lappend ::HookProcTests::trace "user-filter"
        return [next {*}$args]
    }
    filter user_filter
}
oo::class create ::HookProcTests::MultiB {
    method extra {x} {
        lappend ::HookProcTests::trace "extra:$x"
        return "B:$x"
    }
}
oo::class create ::HookProcTests::MultiC {
    superclass ::HookProcTests::MultiA ::HookProcTests::MultiB
}
set obj2 [::HookProcTests::MultiC new]
inject_hook_proc add before {method:::HookProcTests::MultiA::mix} {
    lappend ::HookProcTests::trace "hook-mix"
}
inject_hook_proc add before {method:::HookProcTests::MultiB::extra} {
    lappend ::HookProcTests::trace "hook-extra"
}
set r2 [$obj2 mix 4]
set r3 [$obj2 extra 5]
::assert_equal "Test7 mix result" "A:4" $r2
::assert_equal "Test7 extra result" "B:5" $r3
::assert_list_equal "Test7 trace" {user-filter hook-mix mix:4 user-filter hook-extra extra:5} $::HookProcTests::trace
rename $obj2 {}
rename ::HookProcTests::MultiC {}
rename ::HookProcTests::MultiB {}
rename ::HookProcTests::MultiA {}

#
# Test 8: puts inside hook is mirrored to tool logger command
#
inject_hook_proc clear
::HookProcTests::reset_trace
::HookProcTests::reset_tool_log
set had_log [expr {[info commands ::log] ne ""}]
if {$had_log} {
    rename ::log ::HookProcTests::__saved_log_cmd
}
proc ::log {msg} {
    lappend ::HookProcTests::tool_log $msg
}
inject_hook_proc add before {::HookProcTests::adder} {
    puts "hook-log-before"
}
inject_hook_proc add after {::HookProcTests::adder} {
    puts "hook-log-after"
}
set v8 [::HookProcTests::adder 10 1]
::assert_equal "Test8 result" 11 $v8
::assert_list_equal "Test8 tool log" {hook-log-before hook-log-after} $::HookProcTests::tool_log
rename ::log {}
if {$had_log} {
    rename ::HookProcTests::__saved_log_cmd ::log
}

#
# Test 9: replace mode supports -arg_filter
#
inject_hook_proc clear
::HookProcTests::reset_trace
inject_hook_proc add replace {::HookProcTests::adder} -arg_filter {expr {[lindex $args 0] == 99}} {
    lappend ::HookProcTests::trace "replace-hit"
    return 999
}
set v9a [::HookProcTests::adder 99 1]
set v9b [::HookProcTests::adder 2 3]
::assert_equal "Test9 filtered replace hit" 999 $v9a
::assert_equal "Test9 filtered replace miss uses original" 5 $v9b
::assert_list_equal "Test9 trace" {replace-hit orig:2,3} $::HookProcTests::trace

#
# Test 10: replace mode can call original without exposing wrapped_commands
#
inject_hook_proc clear
::HookProcTests::reset_trace
inject_hook_proc add replace {::HookProcTests::echo_args} {
    set new_args [concat $hook_args {-new_added_arguments}]
    return [hook_call_original {*}$new_args]
}
set v10 [::HookProcTests::echo_args -arguments A]
::assert_list_equal "Test10 result" {-arguments A -new_added_arguments} $v10
::assert_list_equal "Test10 trace" {echo:-arguments,A,-new_added_arguments} $::HookProcTests::trace

#
# Test 11: hook_call_original outside hook body should error
#
set code11 [catch {hook_call_original a b} err11]
::assert_equal "Test11 error code" 1 $code11
::assert_equal "Test11 error text" "hook_call_original can only be used inside an active hook body" $err11

inject_hook_proc clear
puts "All tests passed"
