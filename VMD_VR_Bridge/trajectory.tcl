# Coordinate playback for the "Unity live" display route. Sourced by vmd_vr_bridge.tcl; this
# file sources cartoon.tcl and quicksurf.tcl for the NewCartoon and QuickSurf metadata.
#
# Commands implemented here (::vrbridge::handle_command passes them to trajectory_command):
#   TRAJ_OPEN <requestId> [subset]                  Check compatibility and open a snapshot.
#   TRAJ_READ <requestId> <token> <start> <count>   Read a bounded batch of coordinate frames.
#   TRAJ_CHECK <requestId> <token>                  Validate the snapshot; report VMD's frame.
#   TRAJ_SYNC <requestId> <token> <frame>           Set VMD's displayed frame.
#   TRAJ_STYLE <requestId> <repIndex> <method>      Change a drawing method; drop the snapshot.
# Every reply is one "TRAJJSON" line: a JSON object that starts with the request ID.
#
# A snapshot is what TRAJ_OPEN describes: the atoms, radii, colors and bonds that Unity draws
# for each visible representation. Unity then only reads coordinates.
# Each client owns its snapshot; changes to representation settings invalidate it. The next
# TRAJ_READ, TRAJ_CHECK or TRAJ_SYNC then fails and the client opens a new snapshot. The
# Unity side is Assets/Scripts/Trajectory/TrajectoryController.cs.
#
# Bounded coordinate reads. No render, temporary files, animate goto, or display update.
#
# Streamed subset: a client that sends "TRAJ_OPEN <requestId> subset" may receive coordinates for
# only the atoms its renderers use. When the visible reps use fewer atoms than the molecule has,
# the TRAJ_OPEN reply adds "streamed" (those atom indices, ascending), and every TRAJ_READ frame
# then holds "positions" for those atoms only plus "mean", the mean position of ALL atoms of that
# frame. The client puts the positions back at their atom indices and fills the other atoms so
# that the whole frame keeps that mean, because its renderers center the molecule on the mean of
# all atoms of the first frame. Without "subset", or when the reps use every atom, replies are
# exactly as before. So a large solvated system no longer sends its hidden solvent every frame,
# and nothing else changes.

# trajectory_sessions maps a client channel to its snapshot: a list of the token, the
# molecule ID, the trajectory_signature taken at TRAJ_OPEN, and the VMD selection text of the
# streamed atoms ("" when every atom is sent).
namespace eval ::vrbridge { variable trajectory_sessions; array set trajectory_sessions {} }
source [file join [file dirname [info script]] cartoon.tcl]
source [file join [file dirname [info script]] quicksurf.tcl]

# Drop a client's snapshot. Called by ::vrbridge::disconnect and ::vrbridge::stop.
proc ::vrbridge::trajectory_disconnect {channel} {
    variable trajectory_sessions
    catch {unset trajectory_sessions($channel)}
}

# Return a Tcl list of every VMD setting a snapshot depends on; a snapshot is invalid as soon
# as this list differs from the one stored at TRAJ_OPEN. It covers: the top molecule; for each
# molecule whether it is drawn and its atom, frame and rep counts; for each rep its
# visibility, style, selection, coloring, material, automatic selection and color updates,
# periodic images, smoothing and color-scale range; for each visible NewCartoon rep the
# backbone's secondary structure and the Structure colors; and the color definitions (color
# categories, colors and color scale) and material definitions.
# Unlike scene_signature in static_scene.tcl, the displayed frame is not part of it.
# Called by trajectory_metadata, and by trajectory_command for every TRAJ_READ, TRAJ_CHECK
# and TRAJ_SYNC.
proc ::vrbridge::trajectory_signature {} {
    set result [list [molinfo top]]
    foreach m [molinfo list] {
        lappend result $m [molinfo $m get {drawn numatoms numframes numreps}]
        set cartoon 0
        for {set r 0} {$r < [molinfo $m get numreps]} {incr r} {
            lappend result [mol showrep $m $r] [molinfo $m get [list [list rep $r] [list selection $r] [list color $r] [list material $r]]]
            lappend result [mol selupdate $r $m] [mol colupdate $r $m]
            lappend result [mol showperiodic $m $r] [mol smoothrep $m $r]
            # The color-scale range of the rep (trajectory_atom_colors).
            lappend result [mol scaleminmax $m $r]
            if {[mol showrep $m $r] && [lindex [lindex [molinfo $m get [list [list rep $r]]] 0] 0] eq "NewCartoon"} { set cartoon 1 }
        }
        # The structure codes are per molecule, so they are added once however many NewCartoon
        # reps it has (they were added per rep, which made every check slow with many reps).
        if {$cartoon} {
            lappend result [::vrbridge::cartoon_structure_signature $m]
            foreach name [colorinfo category Structure] { lappend result $name [color Structure $name] }
        }
    }
    # Color edits should also invalidate a running snapshot.
    foreach category {Name Type Element Resname Chain Segname Molecule Highlight} {
        foreach name [colorinfo category $category] { lappend result $category $name [color $category $name] }
    }
    foreach name [colorinfo category Restype] { lappend result Restype $name [colorinfo category Restype $name] }
    foreach name [colorinfo colors] { lappend result [colorinfo rgb $name] }
    # A few color-scale entries: a new scale method, midpoint or offset changes them.
    foreach index {33 289 544 800 1056} { lappend result [colorinfo rgb $index] }
    foreach name [material list] { lappend result $name [material settings $name] }
    return $result
}

# Coloring methods the live renderers support (NewCartoon also supports Structure, see
# cartoon.tcl). Each gives an atom a color that does not change during playback, so it is looked
# up once per snapshot. The rules were taken from VMD 1.9.4a53 itself: its Wavefront export
# names each material by color index, and _test_trajectory.tcl compares these colors with it.
# - By category: ColorID, Name and Type (first character), Element, ResName, Chain, SegName,
#   ResType (the residue's Restype class, then that class's color), Molecule (the molecule ID in
#   the Molecule category), Backbone (Highlight Proback / Nucback for backbone atoms, Nonback
#   otherwise).
# - ResID: color index resid mod 32 (not mod 16 as the 1.9.3 User's Guide says).
# - By value, on the color scale: Beta, Occupancy, Mass, Charge, Index, Fragment. The range is
#   the rep's "mol scaleminmax" (by default the whole molecule's minimum and maximum, not the
#   selection's), and value v maps to color index 33 + int((v - min) * (1023 / (max - min))),
#   computed in single precision as VMD does;
#   an empty range gives the middle of the scale.
namespace eval ::vrbridge {
    # Sizes in angstroms for one screen pixel of a Lines width and a Points size, which VMD gives
    # in pixels (see trajectory_metadata). 0.1 is the line radius vr_prepare used for EGFR's
    # membrane before Lines were drawn live.
    variable line_radius 0.1
    variable point_radius 0.3
    variable atom_colorings {ColorID Name Type Element ResName ResType ResID Chain SegName Molecule Backbone Beta Occupancy Mass Charge Index Fragment}
    variable scale_properties {Beta beta Occupancy occupancy Mass mass Charge charge Index index Fragment fragment}
}

# x rounded to the nearest single-precision float, as VMD stores and computes it.
proc ::vrbridge::float32 {x} {
    binary scan [binary format f $x] f rounded
    return $rounded
}

# Per-atom RGB for the coloring methods listed above.
# sel: an atom selection. coloring: the rep's coloring string, such as "ColorID 1" or "Name".
# m, rep: the molecule ID and rep index, needed by the color-scale methods for the rep's range.
# Returns a flat list of r g b values, three per selected atom. Any other method raises an
# error, which makes TRAJ_OPEN report the scene as unsupported.
# Called by trajectory_metadata, by quicksurf_metadata in quicksurf.tcl and by cartoon_metadata
# in cartoon.tcl.
proc ::vrbridge::trajectory_atom_colors {sel coloring {m ""} {rep ""}} {
    variable scale_properties
    set category [lindex $coloring 0]
    # rgb caches the r g b list per looked-up key (a color name, index or category value).
    set rgb [dict create]
    set colors {}
    switch -- $category {
        ColorID {
            set color [colorinfo rgb [lindex $coloring 1]]
            for {set i 0} {$i < [$sel num]} {incr i} { lappend colors {*}$color }
        }
        Name - Type - Element - ResName - Chain - SegName {
            # The atom property to read and the color category to look it up in. The category
            # names Resname and Segname differ in case from the coloring methods ResName and
            # SegName; Name and Type are looked up by their first character.
            set property [string tolower $category]
            if {$category eq "ResName"} { set category Resname }
            if {$category eq "SegName"} { set category Segname }
            foreach value [$sel get $property] {
                if {$category in {Name Type}} { set value [string index $value 0] }
                if {![dict exists $rgb $value]} { dict set rgb $value [colorinfo rgb [color $category $value]] }
                lappend colors {*}[dict get $rgb $value]
            }
        }
        ResType {
            foreach resname [$sel get resname] {
                if {![dict exists $rgb $resname]} {
                    if {[catch {color Restype $resname} class]} { set class Unassigned }
                    dict set rgb $resname [colorinfo rgb [colorinfo category Restype $class]]
                }
                lappend colors {*}[dict get $rgb $resname]
            }
        }
        ResID {
            foreach resid [$sel get resid] {
                set index [expr {int($resid) % 32}]
                if {![dict exists $rgb $index]} { dict set rgb $index [colorinfo rgb $index] }
                lappend colors {*}[dict get $rgb $index]
            }
        }
        Molecule {
            set color [colorinfo rgb [color Molecule [$sel molid]]]
            for {set i 0} {$i < [$sel num]} {incr i} { lappend colors {*}$color }
        }
        Backbone {
            foreach name {Proback Nucback Nonback} { dict set rgb $name [colorinfo rgb [color Highlight $name]] }
            foreach row [$sel get {backbone nucleic}] {
                lassign $row backbone nucleic
                set name [expr {!$backbone ? "Nonback" : ($nucleic ? "Nucback" : "Proback")}]
                lappend colors {*}[dict get $rgb $name]
            }
        }
        default {
            if {![dict exists $scale_properties $category]} { error "Color method $category uses the existing renderer" }
            if {$m eq "" || $rep eq ""} { error "Color method $category needs the rep's color scale range" }
            # VMD computes in single precision: scale = 1023 / (max - min), then
            # index = 33 + (int)((value - min) * scale). In double precision a value at the
            # maximum of 0..100 would get 1056; VMD gives 1055 (1023 / 100 rounds down).
            lassign [mol scaleminmax $m $rep] low high
            set low [::vrbridge::float32 $low]
            set span [::vrbridge::float32 [expr {[::vrbridge::float32 $high] - $low}]]
            set scale [expr {$span > 0 ? [::vrbridge::float32 [expr {1023.0 / $span}]] : 0}]
            foreach value [$sel get [dict get $scale_properties $category]] {
                if {$span > 0} {
                    set offset [::vrbridge::float32 [expr {$value - $low}]]
                    set index [expr {33 + int([::vrbridge::float32 [expr {$offset * $scale}]])}]
                    set index [expr {min(1056, max(33, $index))}]
                } else {
                    set index 544
                }
                if {![dict exists $rgb $index]} { dict set rgb $index [colorinfo rgb $index] }
                lappend colors {*}[dict get $rgb $index]
            }
        }
    }
    return $colors
}

# Build the body of the TRAJ_OPEN reply for client owner and store its new snapshot in
# trajectory_sessions.
# Returns the JSON fields, without the enclosing braces: supported, token, molecule,
# atomCount, frameCount, frame (VMD's displayed frame), matrix (the molecule's
# global * scale * rotate * center matrix as 16 numbers), reps (the VDW, CPK, Licorice, Bonds,
# Lines and Points reps), cartoons (see cartoon.tcl) and quicksurfs (see quicksurf.tcl).
# The scene qualifies when the top molecule is the only drawn molecule and has atoms and
# frames, and every visible rep uses VDW, CPK, Licorice, Bonds, Lines, Points, NewCartoon or
# QuickSurf with a fixed selection, a supported coloring (see trajectory_atom_colors), no periodic images, no
# smoothing and an opaque material. Otherwise an error is
# raised; trajectory_command reports it as "supported":false with the message, and Unity then
# shows the scene through the VMD mesh route.
# subset: 1 when the client accepts a streamed subset (see the header); the reply then adds
# "streamed" when the reps use fewer atoms than the molecule has.
# Called by trajectory_command for TRAJ_OPEN.
proc ::vrbridge::trajectory_metadata {owner {subset 0}} {
    variable trajectory_sessions
    set m [::vrbridge::top_molecule]
    foreach other [molinfo list] {
        if {$other != $m && [molinfo $other get drawn]} { error "Multiple visible molecules use the existing representation renderer" }
    }
    if {![molinfo $m get drawn]} { error "Top molecule is hidden" }
    set n [molinfo $m get numatoms]
    set total [molinfo $m get numframes]
    if {$n < 1 || $total < 1} { error "No trajectory coordinates loaded" }
    set reps {}
    set cartoons {}
    set surfaces {}
    # NewCartoon reps share the molecule's backbone data; compute it once for this snapshot.
    ::vrbridge::cartoon_cache_begin
    set code [catch {
    for {set r 0} {$r < [molinfo $m get numreps]} {incr r} {
        if {![mol showrep $m $r]} { continue }
        lassign [molinfo $m get [list [list rep $r] [list selection $r] [list color $r] [list material $r]]] style selection coloring material
        set method [lindex $style 0]
        # animation/render.tcl's "mol representation Quicksurf" keeps VMD's alternate spelling.
        if {[string equal -nocase $method QuickSurf]} { set method QuickSurf }
        if {$method ni {VDW CPK Licorice Bonds Lines Points NewCartoon QuickSurf}} { error "Representation $method uses the existing renderer" }
        if {[mol selupdate $r $m] || [mol colupdate $r $m]} { error "Dynamic selections/colors use the existing renderer" }
        if {[mol showperiodic $m $r] ni {{} none} || [mol smoothrep $m $r] != 0} { error "Periodic images/smoothing use the existing renderer" }
        # Element 5 of the material settings is read as the opacity.
        set settings [material settings $material]
        if {[lindex $settings 5] < 0.999} { error "Transparent materials use the existing renderer" }
        if {$method eq "NewCartoon"} {
            lappend cartoons [::vrbridge::cartoon_metadata $m $selection $coloring $style $r]
            continue
        }
        if {$method eq "QuickSurf"} {
            lappend surfaces [::vrbridge::quicksurf_metadata $m $selection $coloring $style $r]
            continue
        }
        # VDW, CPK, Licorice, Bonds, Lines and Points: the selected atoms' indices, radii and
        # colors. CPK, Licorice, Bonds and Lines add the bonds between selected atoms as index
        # pairs, each bond once (lower index first).
        set sel [atomselect $m $selection]
        set code [catch {
            set indices [$sel get index]
            set radii [$sel get radius]
            set colors [::vrbridge::trajectory_atom_colors $sel $coloring $m $r]
            set bonds {}
            if {$method ni {VDW Points}} {
                set selected [dict create]
                foreach i $indices { dict set selected $i 1 }
                foreach i $indices neighbors [$sel getbonds] {
                    foreach j $neighbors {
                        if {$j > $i && [dict exists $selected $j]} { lappend bonds $i $j }
                    }
                }
            }
            # Unity draws a sphere of radius radii[i] * sphereScale per atom (none when
            # sphereScale is 0) and bond cylinders of radius bondRadius. Measured from VMD's own
            # Wavefront export (see trajectory_atom_colors):
            # - VDW: style element 1 scales the atom radii.
            # - CPK: element 1 scales the radii and element 2 is the bond radius, both times 0.25,
            #   as in VMD's CPK drawing code (see the links at the end of
            #   docs/COORDINATE_PLAYBACK.md).
            # - Licorice: element 1 is the radius of every sphere, bonded or not, and of the bonds.
            # - Bonds: element 1 is the bond radius; no spheres, so an atom without a bond in the
            #   selection is not drawn.
            # A bare "Licorice" or "Bonds" style means VMD's default radius, 0.3.
            # Lines and Points are sized in screen pixels in VMD (style element 1: line width,
            # point size; 1 when bare), which means nothing in a headset, so they get fixed sizes
            # in angstroms per pixel (line_radius, point_radius in the namespace):
            # - Lines: thin bond cylinders; an atom without a bond in the selection, which VMD
            #   draws as a dot, gets a sphere twice the line radius (radii 1, bonded atoms 0).
            # - Points: one sphere per atom, which Unity draws as a camera-facing disc.
            set sphere [lindex $style 1]
            set bond 0
            switch -- $method {
                CPK {
                    set sphere [expr {$sphere * 0.25}]
                    set bond [expr {[lindex $style 2] * 0.25}]
                }
                Licorice - Bonds {
                    set bond [lindex $style 1]
                    if {$bond eq ""} { set bond 0.3 }
                    set sphere [expr {$method eq "Licorice" ? $bond : 0}]
                    set radii [lrepeat [llength $indices] 1.0]
                }
                Lines {
                    variable line_radius
                    set width [lindex $style 1]
                    if {$width eq ""} { set width 1 }
                    set bond [expr {$line_radius * $width}]
                    set sphere [expr {2 * $bond}]
                    set bonded [dict create]
                    foreach {i j} $bonds { dict set bonded $i 1; dict set bonded $j 1 }
                    set radii {}
                    foreach i $indices { lappend radii [expr {[dict exists $bonded $i] ? 0 : 1}] }
                }
                Points {
                    variable point_radius
                    set size [lindex $style 1]
                    if {$size eq ""} { set size 1 }
                    set sphere [expr {$point_radius * $size}]
                    set radii [lrepeat [llength $indices] 1.0]
                }
            }
            lappend reps [format {{"id":%d,"method":"%s","indices":[%s],"radii":[%s],"colors":[%s],"bonds":[%s],"sphereScale":%s,"bondRadius":%s}} $r $method [join $indices ,] [join $radii ,] [join $colors ,] [join $bonds ,] $sphere $bond]
        } message options]
        $sel delete
        if {$code} { return -options $options $message }
    }
    } loopMessage loopOptions]
    ::vrbridge::cartoon_cache_end
    if {$code} { return -options $loopOptions $loopMessage }
    if {![llength $reps] && ![llength $cartoons] && ![llength $surfaces]} { error "No visible coordinate representations" }
    # Every snapshot gets a new token; TRAJ_READ, TRAJ_CHECK and TRAJ_SYNC must present it.
    set token [clock clicks]
    # The atoms the client's renderers read: every index listed in the reps' "indices" (bonds
    # pair selected atoms) and the cartoons' "indices", "carbons" and "oxygens" (-1 means none).
    set streamed {}
    set streamedText ""
    if {$subset} {
        set used [dict create]
        foreach json [concat $reps $cartoons $surfaces] {
            foreach {whole list} [regexp -all -inline {"(?:indices|carbons|oxygens)":\[([^\]]*)\]} $json] {
                foreach atom [split $list ,] { if {$atom ne "" && $atom >= 0} { dict set used $atom 1 } }
            }
        }
        if {[dict size $used] < $n} {
            set streamed [lsort -integer [dict keys $used]]
            set streamedText [::vrbridge::trajectory_index_text $streamed]
        }
    }
    set trajectory_sessions($owner) [list $token $m [::vrbridge::trajectory_signature] $streamedText]
    set matrix [transmult [lindex [molinfo $m get global_matrix] 0] [lindex [molinfo $m get scale_matrix] 0] [lindex [molinfo $m get rotate_matrix] 0] [lindex [molinfo $m get center_matrix] 0]]
    set result [format {"supported":true,"token":"%s","molecule":%d,"atomCount":%d,"frameCount":%d,"frame":%d,"matrix":[%s],"reps":[%s],"cartoons":[%s],"quicksurfs":[%s]} $token $m $n $total [molinfo $m get frame] [join [concat {*}$matrix] ,] [join $reps ,] [join $cartoons ,] [join $surfaces ,]]
    if {$streamedText ne ""} { append result [format {,"streamed":[%s]} [join $streamed ,]] }
    return $result
}

# Return VMD selection text for an ascending list of atom indices, as compact
# "index a to b c ..." ranges. Called by trajectory_metadata for the streamed atoms.
proc ::vrbridge::trajectory_index_text {indices} {
    set parts {}
    set start [lindex $indices 0]
    set prev $start
    foreach i [lrange $indices 1 end] {
        if {$i == $prev + 1} { set prev $i; continue }
        lappend parts [expr {$start == $prev ? $start : "$start to $prev"}]
        set start $i
        set prev $i
    }
    lappend parts [expr {$start == $prev ? $start : "$start to $prev"}]
    return "index [join $parts { }]"
}

# Handle the TRAJ_ commands.
# command: the command name in upper case. args: the words after it, starting with the
# request ID (an ordinary parameter here, because it is not the last one). owner: the
# client's channel, the key into trajectory_sessions.
# Returns "TRAJJSON" followed by a JSON object with requestId and either the command's result
# fields or "error". VMDClient matches a reply to its request by that leading requestId.
# TrajectoryController compares the error texts "Trajectory snapshot expired" and
# "Trajectory settings changed" literally and opens a new snapshot when it receives one.
# Called by ::vrbridge::handle_command.
proc ::vrbridge::trajectory_command {command args owner} {
    variable trajectory_sessions
    set id [lindex $args 0]
    if {[catch {
        ::vrbridge::scene_request_id $id
        switch -- $command {
            TRAJ_OPEN {
                if {[llength $args] == 2 && [lindex $args 1] eq "subset"} {
                    set subset 1
                } elseif {[llength $args] == 1} {
                    set subset 0
                } else { error "Usage: TRAJ_OPEN requestId ?subset?" }
                # A scene that cannot be drawn from coordinates is a normal reply
                # ("supported":false), not an "error" reply.
                if {[catch {::vrbridge::trajectory_metadata $owner $subset} data]} {
                    catch {unset trajectory_sessions($owner)}
                    set data "\"supported\":false,\"message\":[::vrbridge::scene_json_string $data]"
                }
            }
            TRAJ_STYLE {
                if {[llength $args] != 3} { error "Usage: TRAJ_STYLE requestId repIndex method" }
                ::vrbridge::scene_set_representation [lindex $args 1] [lindex $args 2]
                # The old snapshot no longer matches; the client sends TRAJ_OPEN again.
                catch {unset trajectory_sessions($owner)}
                set data {"ok":true}
            }
            TRAJ_READ - TRAJ_CHECK - TRAJ_SYNC {
                # All three require the client's current token and an unchanged signature.
                if {![info exists trajectory_sessions($owner)]} { error "Trajectory snapshot expired" }
                lassign $trajectory_sessions($owner) token m signature streamedText
                if {[lindex $args 1] ne $token || $signature ne [::vrbridge::trajectory_signature]} { error "Trajectory settings changed" }
                if {$command eq "TRAJ_CHECK"} {
                    if {[llength $args] != 2} { error "Usage: TRAJ_CHECK requestId token" }
                    set data [format {"ok":true,"frame":%d} [molinfo $m get frame]]
                } elseif {$command eq "TRAJ_SYNC"} {
                    if {[llength $args] != 3} { error "Usage: TRAJ_SYNC requestId token frame" }
                    set frame [::vrbridge::integer_in_range [lindex $args 2] 0 [expr {[molinfo $m get numframes]-1}] frame]
                    molinfo $m set frame $frame
                    set data {"ok":true}
                } else {
                    if {[llength $args] != 4} { error "Usage: TRAJ_READ requestId token start count" }
                    set start [::vrbridge::integer_in_range [lindex $args 2] 0 [expr {[molinfo $m get numframes]-1}] start]
                    # At most 4 frames, about 1M floats, per response. A large single frame is allowed.
                    # TrajectoryController applies the same limit when it chooses count.
                    # With a streamed subset the limit counts the streamed atoms.
                    set sent [molinfo $m get numatoms]
                    if {$streamedText ne ""} {
                        set counted [atomselect $m $streamedText]
                        set sent [$counted num]
                        $counted delete
                    }
                    set maximum [expr {max(1,min(4,1000000 / (3 * $sent)))}]
                    set count [::vrbridge::integer_in_range [lindex $args 3] 1 $maximum count]
                    set count [expr {min($count,[molinfo $m get numframes]-$start)}]
                    # Read through an atom selection that is moved from frame to frame, so
                    # VMD's displayed frame does not change.
                    set sel [atomselect $m all frame $start]
                    set part ""
                    set code [catch {
                        set frames {}
                        if {$streamedText eq ""} {
                            for {set f $start} {$f < $start+$count} {incr f} {
                                $sel frame $f
                                set flat [concat {*}[$sel get {x y z}]]
                                lappend frames [format {{"positions":[%s]}} [join $flat ,]]
                            }
                        } else {
                            # Streamed subset: those atoms' positions, plus the mean of all atoms.
                            set part [atomselect $m $streamedText frame $start]
                            for {set f $start} {$f < $start+$count} {incr f} {
                                $sel frame $f
                                $part frame $f
                                set flat [concat {*}[$part get {x y z}]]
                                lappend frames [format {{"positions":[%s],"mean":[%s]}} [join $flat ,] [join [measure center $sel] ,]]
                            }
                        }
                        set data [format {"ok":true,"start":%d,"frames":[%s]} $start [join $frames ,]]
                    } message options]
                    $sel delete
                    if {$part ne ""} { $part delete }
                    if {$code} { return -options $options $message }
                }
            }
        }
    } message]} { set data "\"error\":[::vrbridge::scene_json_string $message]" }
    return "TRAJJSON [format {{"requestId":%s,%s}} [::vrbridge::scene_json_string $id] $data]"
}
