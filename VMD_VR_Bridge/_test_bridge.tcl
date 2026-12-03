# Self-contained tcltest regression tests for vmd_vr_bridge.tcl.
#
# Run in a separate VMD text process from the VMD_VR_Bridge directory, not in an active
# research session: the script ends with quit. From PowerShell (VMD 1.9.4 for Windows):
#   & 'C:\Program Files\VMD\vmd.exe' -dispdev text -e .\_test_bridge.tcl -eofexit
#
# Tests that need a molecule create and delete a tiny temporary PDB in the current directory.
# They never load, edit, or delete the MutLalpha files used by the research workflow.
# The tcltest report is written to _test_bridge_result_<pid>.txt next to this script, and a
# summary line is printed at the end. The bridge is started on ports 45455 and 45456.
#
# Tests currently cover:
# - Command handling: PING, HELLO, STATE, PLAY, PAUSE, FRAME, STEP, HIGHLIGHT, HELP, and
#   unknown commands
# - Selections: SELECT names, selection text and errors, define_selection; SELECTIONS with
#   define_selection, remove_selection, clear_selections and the order after a reload
# - Port configuration: default port, VMD_VR_PORT override, and invalid values
# - Frame control: valid frame seeking, stepping, boundary clamping, and invalid arguments
# - Highlighting: adding/clearing domain representations and rejecting invalid selections
# - TCP connection: client connection, READY/STATE greeting, HELLO handshake, command
#   responses, and client disconnection
# - State synchronization: polling broadcasts a STATE update when the VMD frame changes
# TOGGLE and GET_COORDS are not exercised here. The scene and TRAJ_ commands have their own
# scripts: _test_static_export.tcl, _test_trajectory.tcl and _test_cartoon.tcl.

package require tcltest 2.2

namespace eval ::vrbridge_test {
    # Path of the temporary PDB, and the VMD ID of the molecule loaded from it.
    variable fixture ""
    variable molid -1
    # Client socket of the TCP tests, and the port the bridge is started on for them.
    variable client ""
    variable port 45455
    # The line that socket_readable hands to await_line, or __EOF__ / __TIMEOUT__.
    variable awaited_line ""
}

# Write a two-atom temporary PDB, load it into VMD and duplicate frames
# so the molecule has three frames for frame/step tests. The residue numbers 1 and 331 put
# atom 0 in the bridge's N_DOMAIN selection and atom 1 in C_DOMAIN.
proc ::vrbridge_test::make_fixture {} {
    variable fixture
    variable molid

    set fixture [file normalize [file join [pwd] ".vrbridge_test_[pid].pdb"]]
    set handle [open $fixture w]
    puts $handle "ATOM      1  CA  ALA A   1       0.000   0.000   0.000  1.00  0.00           C"
    puts $handle "ATOM      2  CA  GLY A 331       4.000   0.000   0.000  1.00  0.00           C"
    puts $handle "TER"
    puts $handle "END"
    close $handle

    set molid [mol new $fixture type pdb waitfor all]
    # Add two frames to test normal and boundary behaviour.
    animate dup $molid
    animate dup $molid
    animate goto 0
}

# Stop animation, close the test client, stop the bridge, and delete the
# temporary molecule and PDB file so each test starts from a clean state.
proc ::vrbridge_test::cleanup {} {
    variable fixture
    variable molid
    variable client

    catch {animate pause}
    if {$client ne ""} {
        catch {close $client}
        set client ""
    }
    catch {::vrbridge::stop}
    if {$molid >= 0} {
        catch {mol delete $molid}
        set molid -1
    }
    if {$fixture ne ""} {
        catch {file delete -force $fixture}
        set fixture ""
    }
}

# File-event callback: store the next line read from the socket (or __EOF__)
# in awaited_line to wake up await_line.
proc ::vrbridge_test::socket_readable {channel} {
    variable awaited_line
    if {[gets $channel line] >= 0} {
        set awaited_line $line
    } elseif {[eof $channel]} {
        set awaited_line "__EOF__"
    }
}

# Wait for one line from the channel using the event loop.
# Returns the line, or __TIMEOUT__ / __EOF__ if nothing arrives.
proc ::vrbridge_test::await_line {channel {timeout_ms 1500}} {
    variable awaited_line
    set awaited_line ""
    fileevent $channel readable [list ::vrbridge_test::socket_readable $channel]
    set timer [after $timeout_ms [list set ::vrbridge_test::awaited_line "__TIMEOUT__"]]
    vwait ::vrbridge_test::awaited_line
    after cancel $timer
    fileevent $channel readable {}
    return $awaited_line
}

# Read bridge messages until one starts with expected_first_word and return it;
# error after 6 non-matching messages, a timeout, or EOF.
proc ::vrbridge_test::read_until {channel expected_first_word} {
    for {set attempt 0} {$attempt < 6} {incr attempt} {
        set line [::vrbridge_test::await_line $channel]
        if {$line eq "__TIMEOUT__" || $line eq "__EOF__"} {
            error "Timed out waiting for $expected_first_word (got $line)"
        }
        if {[lindex $line 0] eq $expected_first_word} {
            return $line
        }
    }
    error "Did not receive $expected_first_word within 6 bridge messages"
}

# Create the test molecule, start the bridge on the test port, and open a
# non-blocking TCP client connection to it.
proc ::vrbridge_test::connect_client {} {
    variable client
    variable port
    ::vrbridge_test::make_fixture
    ::vrbridge::start $port
    set client [socket 127.0.0.1 $port]
    fconfigure $client -blocking 0 -buffering line -translation lf -encoding utf-8
}

# Send one command line to the bridge and return the first reply starting
# with expected_first_word.
proc ::vrbridge_test::send_command {command expected_first_word} {
    variable client
    puts $client $command
    flush $client
    return [::vrbridge_test::read_until $client $expected_first_word]
}

# Reduce a SELJSON reply to {requestId label indices atomCount}, or {requestId ERROR message}.
# Reduce a SELJSON reply to SELECTIONS to {requestId names} or {requestId ERROR message}.
proc ::vrbridge_test::names_reply {reply} {
    if {![regexp {^SELJSON \{"requestId":"([^"]*)",(.*)\}$} $reply -> id body]} {
        return [list BAD $reply]
    }
    if {[regexp {"error":"([^"]*)"} $body -> message]} {
        return [list $id ERROR $message]
    }
    if {![regexp {"names":\[([^\]]*)\]} $body -> names]} {
        return [list BAD $reply]
    }
    return [list $id [string map {\" {} , { }} $names]]
}

proc ::vrbridge_test::selection_reply {reply} {
    if {![regexp {^SELJSON \{"requestId":"([^"]*)",(.*)\}$} $reply -> id body]} {
        return [list BAD $reply]
    }
    if {[regexp {"error":"([^"]*)"} $body -> message]} {
        return [list $id ERROR $message]
    }
    regexp {"label":"([^"]*)"} $body -> label
    regexp {"indices":\[([^\]]*)\]} $body -> indices
    regexp {"atomCount":([0-9]+)} $body -> count
    return [list $id $label [split $indices ,] $count]
}

# Poll the event loop until the bridge has exactly 'expected' connected clients.
# Returns 1 on success, 0 on timeout.
proc ::vrbridge_test::await_client_count {expected {timeout_ms 1500}} {
    set deadline [expr {[clock milliseconds] + $timeout_ms}]
    while {[llength $::vrbridge::clients] != $expected} {
        if {[clock milliseconds] >= $deadline} {
            return 0
        }
        set ::vrbridge_test::wait_tick 0
        after 10 [list set ::vrbridge_test::wait_tick 1]
        vwait ::vrbridge_test::wait_tick
    }
    return 1
}

# Read bridge messages until a STATE message reports expected_frame and return it;
# error after 10 non-matching messages, a timeout, or EOF.
proc ::vrbridge_test::read_state_frame {channel expected_frame} {
    for {set attempt 0} {$attempt < 10} {incr attempt} {
        set line [::vrbridge_test::await_line $channel]
        if {$line eq "__TIMEOUT__" || $line eq "__EOF__"} {
            error "Timed out waiting for STATE frame $expected_frame (got $line)"
        }
        if {[lindex $line 0] eq "STATE" && [lindex $line 2] == $expected_frame} {
            return $line
        }
    }
    error "Did not receive STATE frame $expected_frame within 10 bridge messages"
}

set ::vrbridge_test::bridge_path [file normalize \
    [file join [file dirname [info script]] vmd_vr_bridge.tcl]]
set ::vrbridge_test::report_path [file normalize \
    [file join [file dirname [info script]] [format "_test_bridge_result_%d.txt" [pid]]]]

# Send the tcltest output to the report file (.gitignore excludes these reports).
::tcltest::configure -verbose {pass error} -outfile $::vrbridge_test::report_path

if {![file exists $::vrbridge_test::bridge_path]} {
    error "Bridge script was not found next to this test: $::vrbridge_test::bridge_path"
}
source $::vrbridge_test::bridge_path

# The command, select and port-1.1 tests call the bridge's procs directly, without a socket.
::tcltest::test command-1.1 {PING, empty input, HELP and unknown command} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        list \
            [::vrbridge::handle_command PING] \
            [::vrbridge::handle_command ""] \
            [expr {[lsearch -exact [::vrbridge::handle_command HELP] FRAME] >= 0}] \
            [lindex [::vrbridge::handle_command UNKNOWN] 0]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {PONG {} 1 ERROR}

::tcltest::test command-1.2 {STATE reports the test molecule and three frames} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        set state [::vrbridge::handle_command STATE]
        list [lindex $state 0] \
            [expr {[lindex $state 1] == $::vrbridge_test::molid}] \
            [lindex $state 3]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {STATE 1 3}

::tcltest::test command-1.3 {FRAME and STEP seek and clamp to valid frames} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        list \
            [::vrbridge::handle_command "FRAME 1"] \
            [molinfo $::vrbridge_test::molid get frame] \
            [::vrbridge::handle_command "STEP 1"] \
            [::vrbridge::handle_command "STEP 99"] \
            [::vrbridge::handle_command "STEP -99"]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {{OK FRAME 1} 1 {OK FRAME 2} {OK FRAME 2} {OK FRAME 0}}

::tcltest::test command-1.4 {FRAME and STEP reject invalid arguments} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        list \
            [lindex [::vrbridge::handle_command "FRAME 3"] 0] \
            [lindex [::vrbridge::handle_command "STEP one"] 0]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {ERROR ERROR}

::tcltest::test command-1.5 {highlight adds and clears one representation} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        set initial [molinfo $::vrbridge_test::molid get numreps]
        set added [::vrbridge::handle_command "HIGHLIGHT C_DOMAIN"]
        set after_add [molinfo $::vrbridge_test::molid get numreps]
        set cleared [::vrbridge::handle_command "HIGHLIGHT ALL"]
        set after_clear [molinfo $::vrbridge_test::molid get numreps]
        list $added [expr {$after_add == $initial + 1}] \
            $cleared [expr {$after_clear == $initial}]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {{OK HIGHLIGHT C_DOMAIN} 1 {OK HIGHLIGHT ALL} 1}

::tcltest::test command-1.6 {unknown highlight is rejected} \
    -setup {::vrbridge_test::make_fixture} \
    -body {lindex [::vrbridge::handle_command "HIGHLIGHT UNKNOWN"] 0} \
    -cleanup {::vrbridge_test::cleanup} \
    -result ERROR

::tcltest::test command-1.7 {PLAY starts forward animation} \
    -setup {::vrbridge_test::make_fixture} \
    -body {::vrbridge::handle_command PLAY} \
    -cleanup {::vrbridge_test::cleanup} \
    -result {OK PLAY}

::tcltest::test command-1.8 {PAUSE stops animation} \
    -setup {
        ::vrbridge_test::make_fixture
        animate forward
    } \
    -body {::vrbridge::handle_command PAUSE} \
    -cleanup {::vrbridge_test::cleanup} \
    -result {OK PAUSE}

::tcltest::test command-1.9 {HELLO accepts the bridge protocol and reports a mismatch} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        list \
            [::vrbridge::handle_command "HELLO $::vrbridge::protocol_version"] \
            [::vrbridge::handle_command "HELLO 999"] \
            [lindex [::vrbridge::handle_command HELLO] 0] \
            [expr {[lsearch -exact [::vrbridge::handle_command HELP] HELLO] >= 0}]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result [list [list HELLO OK $::vrbridge::protocol_version] \
        [list HELLO MISMATCH $::vrbridge::protocol_version] ERROR 1]

::tcltest::test select-1.1 {SELECT resolves names and selection text without changing reps} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        set reps [molinfo $::vrbridge_test::molid get numreps]
        list \
            [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r1 N_DOMAIN"]] \
            [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r2 c_domain"]] \
            [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r3 resid 1 to 400"]] \
            [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r4 none"]] \
            [expr {[molinfo $::vrbridge_test::molid get numreps] == $reps}] \
            [expr {[lsearch -exact [::vrbridge::handle_command HELP] SELECT] >= 0}]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {{r1 N_DOMAIN 0 2} {r2 C_DOMAIN 1 2} {r3 {} {0 1} 2} {r4 {} {} 2} 1 1}

::tcltest::test select-1.2 {SELECT reports errors in its own reply} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        list \
            [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r5"]] \
            [lrange [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r6 ( index 0"]] 0 1] \
            [lindex [::vrbridge::handle_command "SELECT bad/id N_DOMAIN"] 0]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {{r5 ERROR {Usage: SELECT requestId <name|selection>}} {r6 ERROR} ERROR}

::tcltest::test select-1.3 {SELECT without a molecule} \
    -body {::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r7 all"]} \
    -result {r7 ERROR {No molecule is loaded in VMD}}

::tcltest::test select-1.4 {define_selection adds names for SELECT and rejects invalid ones} \
    -setup {::vrbridge_test::make_fixture} \
    -body {
        list \
            [::vrbridge::define_selection my_pair {index 0 1}] \
            [::vrbridge_test::selection_reply [::vrbridge::handle_command "SELECT r8 MY_PAIR"]] \
            [catch {::vrbridge::define_selection ALL all}] \
            [catch {::vrbridge::define_selection {bad name} all}] \
            [catch {::vrbridge::define_selection EMPTY { }}]
    } \
    -cleanup {
        catch {::vrbridge::remove_selection MY_PAIR}
        ::vrbridge_test::cleanup
    } \
    -result {MY_PAIR {r8 MY_PAIR {0 1} 2} 1 1 1}

::tcltest::test selections-1.1 {SELECTIONS reports the built-in names in order} \
    -body {
        list \
            [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s1"]] \
            [expr {[lsearch -exact [::vrbridge::handle_command HELP] SELECTIONS] >= 0}]
    } \
    -result {{s1 {N_DOMAIN C_DOMAIN LINKER}} 1}

::tcltest::test selections-1.2 {define_selection appends and keeps a redefined name's place; remove_selection drops it} \
    -body {
        ::vrbridge::define_selection b_part {index 1}
        ::vrbridge::define_selection a_part {index 0}
        set added [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s2"]]
        ::vrbridge::define_selection B_PART {index 0 1}
        ::vrbridge::remove_selection a_part
        list $added [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s3"]] \
            [catch {::vrbridge::remove_selection a_part}] [catch {::vrbridge::remove_selection ALL}]
    } \
    -cleanup {
        catch {::vrbridge::remove_selection A_PART}
        catch {::vrbridge::remove_selection B_PART}
    } \
    -result {{s2 {N_DOMAIN C_DOMAIN LINKER B_PART A_PART}} {s3 {N_DOMAIN C_DOMAIN LINKER B_PART}} 1 1}

::tcltest::test selections-1.3 {clear_selections empties the list; a reload puts the built-in names first} \
    -setup {
        set ::vrbridge_test::saved_selections [array get ::vrbridge::selections]
        set ::vrbridge_test::saved_order $::vrbridge::selection_order
    } \
    -body {
        set removed [::vrbridge::clear_selections]
        set empty [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s4"]]
        set all [info exists ::vrbridge::selections(ALL)]
        ::vrbridge::define_selection X_PART {index 0}
        set own [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s5"]]
        # What sourcing the bridge again does: array set restores the built-in names, then the
        # order is merged.
        array set ::vrbridge::selections $::vrbridge_test::saved_selections
        ::vrbridge::merge_selection_order
        list $removed $empty $all $own [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s6"]]
    } \
    -cleanup {
        ::vrbridge::clear_selections
        array set ::vrbridge::selections $::vrbridge_test::saved_selections
        set ::vrbridge::selection_order $::vrbridge_test::saved_order
    } \
    -result {3 {s4 {}} 1 {s5 X_PART} {s6 {N_DOMAIN C_DOMAIN LINKER X_PART}}}

::tcltest::test selections-1.4 {SELECTIONS argument errors} \
    -body {
        list \
            [lindex [::vrbridge::handle_command SELECTIONS] 0] \
            [lindex [::vrbridge::handle_command "SELECTIONS bad/id"] 0] \
            [::vrbridge_test::names_reply [::vrbridge::handle_command "SELECTIONS s7 extra"]]
    } \
    -result {ERROR ERROR {s7 ERROR {Usage: SELECTIONS requestId}}}

::tcltest::test port-1.1 {configured_port uses 45454 unless VMD_VR_PORT is set} \
    -setup {
        set ::vrbridge_test::saved_env [array get ::env VMD_VR_PORT]
        unset -nocomplain ::env(VMD_VR_PORT)
    } \
    -body {
        set default [::vrbridge::configured_port]
        set ::env(VMD_VR_PORT) " 45460 "
        set override [::vrbridge::configured_port]
        set ::env(VMD_VR_PORT) 70000
        set invalid [catch {::vrbridge::configured_port}]
        list $default $override $invalid
    } \
    -cleanup {
        unset -nocomplain ::env(VMD_VR_PORT)
        array set ::env $::vrbridge_test::saved_env
    } \
    -result {45454 45460 1}

::tcltest::test port-1.2 {start without a port listens on VMD_VR_PORT} \
    -setup {
        set ::vrbridge_test::saved_env [array get ::env VMD_VR_PORT]
        set ::env(VMD_VR_PORT) 45456
    } \
    -body {
        set rejected [catch {::vrbridge::start 0}]
        set started [::vrbridge::start]
        set probe [socket 127.0.0.1 45456]
        close $probe
        list $rejected $started
    } \
    -cleanup {
        ::vrbridge_test::cleanup
        unset -nocomplain ::env(VMD_VR_PORT)
        array set ::env $::vrbridge_test::saved_env
    } \
    -result {1 45456}

# The tcp tests start the bridge and talk to it through a real client socket.
::tcltest::test tcp-1.1 {client receives greeting and initial state} \
    -setup {::vrbridge_test::connect_client} \
    -body {
        set ready [::vrbridge_test::read_until $::vrbridge_test::client READY]
        set state [::vrbridge_test::read_until $::vrbridge_test::client STATE]
        list $ready [lindex $state 0]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {{READY VMD_VR_BRIDGE 1} STATE}

::tcltest::test tcp-1.2 {client can send PING and FRAME} \
    -setup {::vrbridge_test::connect_client} \
    -body {
        list \
            [::vrbridge_test::send_command PING PONG] \
            [::vrbridge_test::send_command "FRAME 1" OK]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {PONG {OK FRAME 1}}

::tcltest::test tcp-1.5 {client handshake over TCP} \
    -setup {::vrbridge_test::connect_client} \
    -body {
        list \
            [::vrbridge_test::send_command "HELLO $::vrbridge::protocol_version" HELLO] \
            [::vrbridge_test::send_command PING PONG]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result [list [list HELLO OK $::vrbridge::protocol_version] PONG]

::tcltest::test tcp-1.6 {SELECT over TCP} \
    -setup {::vrbridge_test::connect_client} \
    -body {::vrbridge_test::selection_reply [::vrbridge_test::send_command "SELECT r9 C_DOMAIN" SELJSON]} \
    -cleanup {::vrbridge_test::cleanup} \
    -result {r9 C_DOMAIN 1 2}

::tcltest::test tcp-1.3 {closing a client disconnects it from the bridge} \
    -setup {::vrbridge_test::connect_client} \
    -body {
        ::vrbridge_test::read_until $::vrbridge_test::client READY
        close $::vrbridge_test::client
        set ::vrbridge_test::client ""
        ::vrbridge_test::await_client_count 0
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result 1

::tcltest::test tcp-1.4 {poll broadcasts STATE after the frame changes} \
    -setup {::vrbridge_test::connect_client} \
    -body {
        ::vrbridge_test::read_until $::vrbridge_test::client READY
        ::vrbridge_test::read_state_frame $::vrbridge_test::client 0
        animate goto 1
        display update
        set state [::vrbridge_test::read_state_frame $::vrbridge_test::client 1]
        list [lindex $state 0] [lindex $state 2] \
            [expr {$state eq $::vrbridge::last_state}]
    } \
    -cleanup {::vrbridge_test::cleanup} \
    -result {STATE 1 1}

# Print a summary line and the report path, then leave VMD.
set ::vrbridge_test::passed $::tcltest::numTests(Passed)
set ::vrbridge_test::failed $::tcltest::numTests(Failed)
::tcltest::cleanupTests
puts "VMD-VR bridge test summary: $::vrbridge_test::passed passed, $::vrbridge_test::failed failed"
puts "Test report: $::vrbridge_test::report_path"
quit
