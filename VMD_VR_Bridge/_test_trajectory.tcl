# Regression test for the coordinate commands (trajectory.tcl and quicksurf.tcl): TRAJ_OPEN,
# TRAJ_READ, TRAJ_CHECK, TRAJ_SYNC and TRAJ_STYLE through ::vrbridge::handle_command, without
# a TCP client. Small real-VMD coordinate regression fixture. Never invokes Wavefront.
#
# Run in a separate VMD text process, with VMD_COORDINATE_TEST_ROOT naming a writable output
# directory; it is created when missing. From PowerShell, in VMD_VR_Bridge:
#   $env:VMD_COORDINATE_TEST_ROOT = Join-Path $env:TEMP 'VMDCoordinateTests'
#   & 'C:\Program Files\VMD\vmd.exe' -dispdev text -e ./_test_trajectory.tcl -eofexit
# The script ends with quit.
#
# Fixture: a molecule of two bonded atoms with eight frames, written to that directory and
# deleted at the end.
# It checks: VDW, CPK, Licorice, Bonds, Lines, Points and QuickSurf metadata (explicit and default
# parameters); batched reads that leave VMD's frame unchanged; the per-request frame limit;
# snapshots being private to a client; frame synchronization; invalidation after a selection
# change; the "supported":false reply for an unsupported coloring, drawing method and dynamic
# selection; and removal of the snapshot on disconnect. The colors themselves are compared with
# VMD's in _test_colors.tcl.
#
# Output: PASS and FAIL lines on the VMD console, and in that directory vdw.json, cpk.json,
# quicksurf.json (TRAJ_OPEN replies), frames.json (a TRAJ_READ reply) and bridge-result.txt
# with the passed and failed counts. The Unity checks CoordinatePlaybackChecks.cs and
# QuickSurfPlaybackChecks.cs under Unity_VR_Client/Tests/ read the JSON files.
source [file join [file dirname [info script]] vmd_vr_bridge.tcl]
set out $::env(VMD_COORDINATE_TEST_ROOT)
file mkdir $out
set pdb [file join $out coordinate-test.pdb]
set f [open $pdb w]
puts $f "ATOM      1  C   ALA A   1       0.000   0.000   0.000  1.00  0.00           C"
puts $f "ATOM      2  O   ALA A   1       1.300   0.000   0.000  1.00  0.00           O"
puts $f END
close $f
set m [mol new $pdb type pdb waitfor all]
for {set i 1} {$i < 8} {incr i} { animate dup $m }
# Bond the two atoms (for the CPK check) and give every frame its own coordinates.
set sel [atomselect $m all]
$sel setbonds {{1} {0}}
for {set i 0} {$i < 8} {incr i} {
    $sel frame $i
    $sel set {x y z} [list [list $i 0 0] [list [expr {$i+1.3}] 0 $i]]
}
$sel delete
molinfo $m set frame 0
mol modstyle 0 $m VDW 1.0 12
set passed 0
set failed 0
# Record one check; value is its boolean result. A failed check is counted and the run goes on.
proc check {name value} {
    if {$value} { incr ::passed; puts "PASS $name" } else { incr ::failed; puts "FAIL $name" }
}
# Save the JSON payload of a TRAJJSON reply (the text after the 9-character prefix) as
# <out>/<name>.
proc save_json {name line} {
    set f [open [file join $::out $name] w]; puts $f [string range $line 9 end]; close $f
}
if {[catch {
    # The second argument of handle_command stands in for the client's channel: "client"
    # owns the snapshots below, and "other" is a second client without one.
    set open [::vrbridge::handle_command "TRAJ_OPEN open" client]
    puts $open
    check vdw-supported [string match {*"supported":true*} $open]
    save_json vdw.json $open
    set token [lindex $::vrbridge::trajectory_sessions(client) 0]
    set read [::vrbridge::handle_command "TRAJ_READ read $token 0 4" client]
    save_json frames.json $read
    check batch-success [string match {*"ok":true*} $read]
    check frame-unchanged [expr {[molinfo $m get frame] == 0}]
    # A count above the per-request limit of four frames is refused.
    check bounds-rejected [string match {*"error":*} [::vrbridge::handle_command "TRAJ_READ bad $token 0 100" client]]
    check wrong-owner-rejected [string match {*"error":*} [::vrbridge::handle_command "TRAJ_READ bad $token 0 1" other]]
    ::vrbridge::handle_command "TRAJ_SYNC sync $token 2" client
    check pause-sync [expr {[molinfo $m get frame] == 2}]
    # TRAJ_STYLE drops the snapshot; the new CPK snapshot must contain the bond.
    ::vrbridge::handle_command "TRAJ_STYLE style 0 CPK" client
    set open [::vrbridge::handle_command "TRAJ_OPEN cpk" client]
    puts $open
    save_json cpk.json $open
    check cpk-supported [string match {*"supported":true*"bonds":\[0,1\]*} $open]
    set token [lindex $::vrbridge::trajectory_sessions(client) 0]
    # A selection change in VMD invalidates the token; a new snapshot has the new selection.
    mol modselect 0 $m "index 0"
    check selection-invalidates [string match {*"error":*} [::vrbridge::handle_command "TRAJ_CHECK changed $token" client]]
    set selected [::vrbridge::handle_command "TRAJ_OPEN selected" client]
    check selection-preserved [string match {*"indices":\[0\]*"bonds":\[\]*} $selected]
    # Streamed subset: with only atom 0 drawn, "TRAJ_OPEN ... subset" streams atom 0 alone, and
    # each frame carries atom 0's position plus the mean of both atoms. Frame 3 has atom 0 at
    # (3, 0, 0) and atom 1 at (4.3, 0, 3), so the mean is (3.65, 0, 1.5). Without "subset" the
    # reply has no "streamed" field and frames carry every atom, as before.
    set subset [::vrbridge::handle_command "TRAJ_OPEN subset subset" client]
    check subset-streamed [string match {*"supported":true*"streamed":\[0\]*} $subset]
    set token [lindex $::vrbridge::trajectory_sessions(client) 0]
    set read [::vrbridge::handle_command "TRAJ_READ subsetread $token 3 1" client]
    check subset-read [regexp {"positions":\[3(\.0+)?,0(\.0+)?,0(\.0+)?\],"mean":\[3\.6[45]\d*,0(\.0+)?,1\.5\d*\]} $read]
    check subset-rejects-other-words [string match {*"error":*} [::vrbridge::handle_command "TRAJ_OPEN badword other" client]]
    set plain [::vrbridge::handle_command "TRAJ_OPEN plain" client]
    check plain-open-unchanged [expr {[string match {*"supported":true*} $plain] && ![string match {*"streamed"*} $plain]}]
    set token [lindex $::vrbridge::trajectory_sessions(client) 0]
    check plain-read-unchanged [string match {*"positions":\[3*,0*,0*,4.3*,0*,3*\]\}\]*} [::vrbridge::handle_command "TRAJ_READ plainread $token 3 1" client]]
    # QuickSurf with explicit parameters, then with the alternate spelling and no parameters.
    mol modselect 0 $m all
    mol modstyle 0 $m QuickSurf 1.0 0.5 1.0 1
    set surface [::vrbridge::handle_command "TRAJ_OPEN surface" client]
    puts $surface
    save_json quicksurf.json $surface
    check quicksurf-supported [string match {*"supported":true*"reps":\[\]*"cartoons":\[\]*"quicksurfs":\[\{"id":0,"indices":\[0,1\]*"radiusScale":1.0,"isovalue":0.5,"gridSpacing":1.0,"quality":1*} $surface]
    # Every atom drawn: a subset request gets the usual reply, without "streamed".
    check subset-all-atoms [expr {![string match {*"streamed"*} [::vrbridge::handle_command "TRAJ_OPEN surfacesubset subset" client]]}]
    set token [lindex $::vrbridge::trajectory_sessions(client) 0]
    check quicksurf-reads-coordinates [string match {*"ok":true*} [::vrbridge::handle_command "TRAJ_READ surfaceread $token 0 4" client]]
    mol modstyle 0 $m Quicksurf
    check quicksurf-defaults [string match {*"radiusScale":1.0,"isovalue":0.5,"gridSpacing":1.0,"quality":0*} [::vrbridge::handle_command "TRAJ_OPEN defaults" client]]
    # Color-scale coloring is supported (its colors are checked against VMD in _test_colors.tcl).
    mol modcolor 0 $m Beta
    check quicksurf-beta-supported [string match {*"supported":true*} [::vrbridge::handle_command "TRAJ_OPEN beta" client]]
    # Scenes that the coordinate route cannot draw are reported as unsupported.
    mol modcolor 0 $m Pos
    check quicksurf-color-fallback [string match {*"supported":false*Color method Pos*} [::vrbridge::handle_command "TRAJ_OPEN pos" client]]
    mol modcolor 0 $m Name
    # Licorice: spheres and bonds of the style's radius on every atom; radii are 1, so the radius
    # is sphereScale. A bare "Licorice" means VMD's default 0.3.
    mol modstyle 0 $m Licorice 0.4 12 12
    check licorice-supported [string match {*"supported":true*"method":"Licorice","indices":\[0,1\],"radii":\[1.0,1.0\]*"bonds":\[0,1\],"sphereScale":0.4,"bondRadius":0.4*} [::vrbridge::handle_command "TRAJ_OPEN licorice" client]]
    mol modstyle 0 $m Licorice
    check licorice-default [string match {*"method":"Licorice"*"sphereScale":0.3,"bondRadius":0.3*} [::vrbridge::handle_command "TRAJ_OPEN licoricedefault" client]]
    # Bonds: bond cylinders only (sphereScale 0).
    mol modstyle 0 $m Bonds 0.2 12
    check bonds-supported [string match {*"supported":true*"method":"Bonds"*"bonds":\[0,1\],"sphereScale":0,"bondRadius":0.2*} [::vrbridge::handle_command "TRAJ_OPEN bonds" client]]
    # Lines: thin bonds (0.1 A per pixel of width), and a sphere twice that radius only for atoms
    # without a bond in the selection; both atoms are bonded here.
    mol modstyle 0 $m Lines 2
    check lines-supported [string match {*"supported":true*"method":"Lines","indices":\[0,1\],"radii":\[0,0\]*"bonds":\[0,1\],"sphereScale":0.4,"bondRadius":0.2*} [::vrbridge::handle_command "TRAJ_OPEN lines" client]]
    mol modselect 0 $m "index 0"
    mol modstyle 0 $m Lines
    check lines-lone-atom [string match {*"method":"Lines","indices":\[0\],"radii":\[1\]*"bonds":\[\],"sphereScale":0.2,"bondRadius":0.1*} [::vrbridge::handle_command "TRAJ_OPEN lineslone" client]]
    mol modselect 0 $m all
    # Points: one disc per atom, 0.3 A per pixel of size, no bonds.
    mol modstyle 0 $m Points 2
    check points-supported [string match {*"supported":true*"method":"Points","indices":\[0,1\],"radii":\[1.0,1.0\]*"bonds":\[\],"sphereScale":0.6,"bondRadius":0*} [::vrbridge::handle_command "TRAJ_OPEN points" client]]
    mol modstyle 0 $m HBonds
    check other-representation-fallback [string match {*"supported":false*Representation HBonds*} [::vrbridge::handle_command "TRAJ_OPEN fallback" client]]
    mol modstyle 0 $m VDW
    mol selupdate 0 $m on
    check dynamic-selection-fallback [string match {*"supported":false*} [::vrbridge::handle_command "TRAJ_OPEN dynamic" client]]
    mol selupdate 0 $m off
    # Drawing-method cycle (TRAJ_STYLE) on a rep with tuned QuickSurf parameters. The fixture has
    # no CA atoms, so NewCartoon cannot draw it.
    mol representation QuickSurf 1.5 0.5 3.0 1
    mol selection all
    mol addrep $m
    set tuned [expr {[molinfo $m get numreps] - 1}]
    proc style_of {m r} { return [lindex [molinfo $m get [list [list rep $r]]] 0] }
    ::vrbridge::handle_command "TRAJ_STYLE cycle1 $tuned VDW" client
    check cycle-fixed-style [expr {[style_of $m $tuned] eq "VDW 1.0 12"}]
    ::vrbridge::handle_command "TRAJ_STYLE cycle2 $tuned QuickSurf" client
    check cycle-quicksurf-keeps-original-parameters [string match {QuickSurf 1.5 0.5 3.0 1*} [style_of $m $tuned]]
    ::vrbridge::handle_command "TRAJ_STYLE cycle3 $tuned CPK" client
    ::vrbridge::handle_command "TRAJ_STYLE cycle4 $tuned NewCartoon" client
    check cycle-newcartoon-skip-restores-original [string match {QuickSurf 1.5 0.5 3.0 1*} [style_of $m $tuned]]
    ::vrbridge::handle_command "TRAJ_STYLE cycle5 $tuned VDW" client
    ::vrbridge::handle_command "TRAJ_STYLE cycle6 $tuned Original" client
    check cycle-original-restores [string match {QuickSurf 1.5 0.5 3.0 1*} [style_of $m $tuned]]
    mol delrep $tuned $m
    # Disconnecting a client removes its snapshot.
    ::vrbridge::handle_command "TRAJ_OPEN owner" client
    ::vrbridge::trajectory_disconnect client
    check disconnect-releases [expr {![info exists ::vrbridge::trajectory_sessions(client)]}]
} error]} { incr failed; puts "FAIL exception $error\n$::errorInfo" }
puts "COORDINATE TESTS: $passed passed, $failed failed"
set f [open [file join $out bridge-result.txt] w]; puts $f "$passed $failed"; close $f
mol delete $m
file delete $pdb
quit
