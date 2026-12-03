# Regression test for the live route's coloring methods: every color that
# ::vrbridge::trajectory_atom_colors (trajectory.tcl) gives an atom must be the color VMD itself
# draws that atom with. VMD's color comes from its POV-Ray scene export, which writes one
# VMD_sphere(<x,y,z>, radius, rgbt<r,g,b,t>) per drawn atom; the test matches each sphere to its
# atom by position and compares the r g b with the bridge's.
# VMD 1.9.4a53 in text mode crashes at random during or after a scene export (Wavefront or POV-Ray,
# with or without CUDA and threads; seen on Windows 11), more often the more exports a process
# makes. So every case is a copy of the fixture, 100 A apart, and the scene is exported only
# twice: once, and once more with another color scale method. "vr test" runs the script again
# when VMD dies before writing its results.
#
# Run in a separate VMD text process, with VMD_COORDINATE_TEST_ROOT naming a writable output
# directory; it is created when missing. From PowerShell, in VMD_VR_Bridge:
#   $env:VMD_COORDINATE_TEST_ROOT = Join-Path $env:TEMP 'VMDCoordinateTests'
#   & 'C:\Program Files\VMD\vmd.exe' -dispdev text -e ./_test_colors.tcl -eofexit
# The script ends with quit. "vr test" runs it with the other bridge tests.
#
# Fixture: a two-residue peptide with real bond lengths (so VMD flags its backbone), a water
# oxygen, a sodium ion and an unknown residue, with varied resid, beta, occupancy and charge.
# Each case is drawn as a VDW rep of radius 0.1.
# Output: PASS and FAIL lines on the VMD console and colors-result.txt (passed and failed
# counts) in that directory. The PDB and POV files are deleted at the end.
source [file join [file dirname [info script]] vmd_vr_bridge.tcl]
set out $::env(VMD_COORDINATE_TEST_ROOT)
file mkdir $out
set pdb [file join $out colors-test.pdb]
set pov [file join $out colors-test.pov]
set f [open $pdb w]
# name resname chain resid x y z
foreach row {
    {N   ALA A   1 0.00 0.00 0.00}
    {CA  ALA A   1 1.46 0.00 0.00}
    {C   ALA A   1 2.00 1.42 0.00}
    {O   ALA A   1 1.25 2.39 0.00}
    {N   GLU A  40 3.33 1.55 0.00}
    {CA  GLU A  40 3.97 2.85 0.00}
    {C   GLU A  40 5.48 2.70 0.00}
    {O   GLU A  40 6.10 1.65 0.00}
    {CB  GLU A  40 3.50 3.70 1.20}
    {OH2 TIP3 W 100 20.0 0.00 0.00}
    {SOD SOD I  -5 25.0 0.00 0.00}
    {XX  UNK X 1000 30.0 0.00 0.00}
} {
    lassign $row name resname chain resid x y z
    incr serial
    puts $f [format "ATOM  %5d %-4s %-4s%1s%4d    %8.3f%8.3f%8.3f%6.2f%6.2f          %2s" $serial $name $resname $chain $resid $x $y $z 1.0 0.0 [string index $name 0]]
}
puts $f END
close $f
axes location off
# Write the POV-Ray scene file only; do not start POV-Ray.
render options POV3 ""
set passed 0
set failed 0
proc check {name value} {
    if {$value} { incr ::passed; puts "PASS $name" } else { incr ::failed; puts "FAIL $name" }
}

# Load one copy of the fixture, with its beta, occupancy and charge values, moved 100 A along x
# per 'slot', with no rep. Returns its molecule ID.
proc load_copy {pdb slot} {
    set c [mol new $pdb type pdb waitfor all]
    mol delrep 0 $c
    set s [atomselect $c all]
    $s set beta {0 5 10 20 30 40 50 60 70 80 90 100}
    $s set occupancy {0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9 1.0 0.25 0.75}
    # 1.0 lies exactly at the middle of -2..4, where the default scale is white.
    $s set charge {-2 -1 -0.5 0 0.5 1 1.5 2 2.5 3 3.5 4}
    $s moveby [list [expr {100.0 * $slot}] 0 0]
    $s delete
    return $c
}

# Export every drawn molecule to POV-Ray with an identity view, so sphere centers are atom
# coordinates (POV flips z). Returns a list of {x y z r g b}, one per drawn sphere.
proc render_spheres {pov} {
    set identity {{1 0 0 0} {0 1 0 0} {0 0 1 0} {0 0 0 1}}
    foreach c [molinfo list] {
        foreach matrix {center_matrix rotate_matrix scale_matrix global_matrix} { molinfo $c set $matrix [list $identity] }
    }
    # Build the reps' geometry first; in text mode the export can otherwise come out empty.
    display update
    render POV3 $pov
    set h [open $pov r]
    set spheres {}
    set number {(-?[0-9.]+)}
    while {[gets $h line] >= 0} {
        if {[regexp "^VMD_sphere\\(<$number,$number,$number>,$number,rgbt<$number,$number,$number,$number>\\)" $line -> x y z radius r g b t]} {
            lappend spheres [list $x $y [expr {-$z}] $r $g $b]
        }
    }
    close $h
    return $spheres
}

# VMD's r g b for each atom of selection sel, as one flat list, from the spheres of
# render_spheres; -1 -1 -1 for an atom without exactly one sphere at its position.
proc vmd_colors {spheres sel} {
    set result {}
    foreach p [$sel get {x y z}] {
        lassign $p ax ay az
        set found {}
        foreach sphere $spheres {
            lassign $sphere x y z r g b
            if {($x-$ax)**2 + ($y-$ay)**2 + ($z-$az)**2 <= 0.0004} { lappend found [list $r $g $b] }
        }
        lappend result {*}[expr {[llength $found] == 1 ? [lindex $found 0] : {-1 -1 -1}}]
    }
    return $result
}

# Whether two flat r g b lists agree within 0.002 per component (POV writes three decimals).
proc same_colors {a b} {
    if {[llength $a] != [llength $b]} { return 0 }
    foreach x $a y $b { if {abs($x - $y) > 0.002} { return 0 } }
    return 1
}

# Compare the bridge's colors with VMD's for every case; 'suffix' names the run.
proc check_cases {cases spheres suffix} {
    foreach case $cases {
        lassign $case name c coloring selection
        set sel [atomselect $c $selection]
        set expected [vmd_colors $spheres $sel]
        set actual [::vrbridge::trajectory_atom_colors $sel $coloring $c 0]
        $sel delete
        set ok [same_colors $actual $expected]
        check "$name$suffix" $ok
        if {!$ok} { puts "  VMD rgb:    $expected\n  bridge rgb: $actual" }
    }
}

if {[catch {
    # First the checks that export nothing, on one copy at the origin, deleted afterwards.
    set m [load_copy $pdb 0]
    # The new colorings reach TRAJ_OPEN for each live renderer; Volume still falls back.
    mol representation NewCartoon 0.3 10 4.1 0
    mol color ResID
    mol selection protein
    mol addrep $m
    check newcartoon-resid-supported [string match {*"supported":true*"cartoons":\[\{*} [::vrbridge::handle_command "TRAJ_OPEN cartoon" client]]
    mol modcolor 0 $m Beta
    check newcartoon-beta-supported [string match {*"supported":true*"cartoons":\[\{*} [::vrbridge::handle_command "TRAJ_OPEN cartoonbeta" client]]
    mol modstyle 0 $m QuickSurf 1.0 0.5 1.0 1
    mol modcolor 0 $m Index
    check quicksurf-index-supported [string match {*"supported":true*"quicksurfs":\[\{*} [::vrbridge::handle_command "TRAJ_OPEN surface" client]]
    mol modstyle 0 $m Licorice 0.3 12 12
    mol modcolor 0 $m ResType
    check licorice-restype-supported [string match {*"supported":true*"method":"Licorice"*} [::vrbridge::handle_command "TRAJ_OPEN licorice" client]]
    mol modcolor 0 $m Volume 0
    check volume-falls-back [string match {*"supported":false*} [::vrbridge::handle_command "TRAJ_OPEN volume" client]]
    # Changing the color scale invalidates a running snapshot.
    mol modcolor 0 $m Beta
    ::vrbridge::handle_command "TRAJ_OPEN scale" client
    set token [lindex $::vrbridge::trajectory_sessions(client) 0]
    color scale method BGR
    check color-scale-change-invalidates [string match {*"error":"Trajectory settings changed"*} [::vrbridge::handle_command "TRAJ_CHECK scalecheck $token" client]]
    color scale method RWB
    ::vrbridge::trajectory_disconnect client
    mol delete $m

    # Then the colors against VMD's export.
    # One copy of the fixture per case, side by side, so that one export shows every case: each
    # export risks the VMD crash described in the header.
    # A case: name, molecule, coloring, selection of its single VDW rep.
    set cases {}
    set slot 0
    foreach coloring {{ColorID 4} Name Type Element ResName ResType ResID Chain SegName Molecule Backbone Beta Occupancy Mass Charge Index Fragment} {
        set c [load_copy $pdb $slot]
        incr slot
        lappend cases [list "color-[lindex $coloring 0]" $c $coloring all]
    }
    # A rep whose selection is part of the molecule still uses the molecule's range, as VMD does.
    set c [load_copy $pdb $slot]; incr slot
    lappend cases [list color-scale-range-of-molecule $c Beta "index 0 to 3"]
    # A range set by the user (Graphics > Representations > Trajectory > Color Scale Data Range).
    set c [load_copy $pdb $slot]; incr slot
    lappend cases [list color-scale-user-range $c Beta "index 0 to 3"]
    foreach case $cases {
        lassign $case name c coloring selection
        mol representation VDW 0.1 12
        mol color {*}$coloring
        mol selection $selection
        mol material Opaque
        mol addrep $c
    }
    mol scaleminmax [lindex $cases end 1] 0 0 40
    set first [lindex $cases 0 1]
    set firstAll [atomselect $first all]
    check fixture-has-protein-backbone [expr {[lsearch -exact [$firstAll get backbone] 1] >= 0}]
    $firstAll delete
    set spheres [render_spheres $pov]
    check_cases $cases $spheres ""
    # Another color scale method: the value colorings again.
    color scale method BGR
    set scaled {}
    foreach case $cases { if {[lindex $case 2 0] in {Beta Occupancy Mass Charge Index Fragment}} { lappend scaled $case } }
    check_cases $scaled [render_spheres $pov] "-BGR"
    color scale method RWB
} error]} { incr failed; puts "FAIL exception $error\n$::errorInfo" }
# Results first: VMD may crash after the exports (see the header), and "vr test" only needs this
# file. The molecules go with the process.
puts "COLOR TESTS: $passed passed, $failed failed"
set f [open [file join $out colors-result.txt] w]; puts $f "$passed $failed"; close $f
file delete $pdb $pov
quit
