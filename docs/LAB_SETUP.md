# Running the viewer with a headset

How to run the VR viewer with a PC VR headset, tested at the NCSU D. H. Hill Jr. Library Gaming & VR Studio. The bundle's `INSTRUCTIONS.txt` is the short version of this page.

## Tested hardware

| Headset | Connection | PC | Result |
| --- | --- | --- | --- |
| Valve Index | SteamVR | NVIDIA RTX 5080 (plus an Intel integrated GPU) | Works (2026-11-10 to 2026-11-18). Placement and controls were tuned here. |
| Meta Quest | Meta Horizon Link, USB cable | NVIDIA RTX 4060 (8 GB) | Works (2026-11-23). |
| Meta Quest | Air Link, Steam Link app | | Untested. |

The same Windows player serves every headset. The PC runs VMD and the viewer and renders the picture; the headset only displays it and sends head and controller input. A standalone app inside the Quest cannot reach the VMD bridge, which listens only on `127.0.0.1`.

## Before going

1. Close the Unity Editor and run `vr deploy` in the repository root (`-Target index` or `-Target quest` to pack only that headset's launchers). It writes `Unity_VR_Client/Builds/deploy/VMD_VR_Lab_<date>_<commit>.zip`; see [Build, run, deploy](../README.md#build-run-deploy).
2. Upload the zip to Google Drive. The lab PC needs no Unity, Git or repository checkout.
3. Studio access requires a Wolfpack One Card, the VR orientation and the signed user agreement.

## At the lab: Valve Index with SteamVR

1. Log in to the PC with your Unity ID. Download the zip, right-click it and choose **Extract All**; do not run the player from inside the zip.
2. Install or open **VMD 1.9.4a53** (Windows 64-bit, from the UIUC site; install to a user folder if there are no admin rights).
3. Check that the Index link box power light is on, then press each controller's system button (below the trackpad).
4. Close SteamVR (Steam → Library → SteamVR → **STOP**). In Task Manager (Ctrl+Shift+Esc), end every `Unity_VR_Client` process and any leftover `vrserver`, `vrmonitor` or `vrcompositor`. A player stuck from an earlier attempt keeps SteamVR from giving the headset to a new one.
5. In VMD, open **Extensions → Tk Console** and run (forward slashes; `cd` to the folder that contains `start_vr.tcl`):
   ```tcl
   cd {C:/path/to/extracted/VMD_VR_Lab}
   source animation/render.tcl
   source start_vr.tcl
   ```
   Wait for `VMD-VR bridge listening on localhost:45454`. For your own scene, see the [VR Quick Start](../README.md#vr-quick-start).
6. Double-click `Start_Index_SteamVR.cmd`. A normal window opens first; about a second later the player starts SteamVR by itself. Wait about 30 s, then put on the headset.
7. Success: the molecule appears in the headset, and `Player.log` contains `[VMDXRBootstrap] XR started.` and `[VMDClient] Connected`.

## At the lab: Meta Quest over Meta Horizon Link

Steps 1, 2 and 5 are the same as for the Index. Instead of steps 3, 4 and 6:

1. On the PC, open **Meta Horizon Link** and sign in with the Meta account used on the headset.
2. In Meta Horizon Link, open **Settings → General** and turn on **Unknown Sources**. The OpenXR runtime does not need to change: `Start_Quest_MetaLink.cmd` passes Meta's runtime to the player for that launch only.
3. Close SteamVR if it is running, and end any leftover `Unity_VR_Client` process.
4. Connect the headset with a USB-C cable (see [Cable](#cable-and-air-link)). In the headset, open **Quick Settings → Link** and launch it. Wait for the Link home environment.
5. Run the VMD commands (step 5 above).
6. Double-click `Start_Quest_MetaLink.cmd`, then put on the headset.

**Steam Link instead (untested).** Install the **Steam Link** app on the headset, pair it with Steam on the PC, wait for the SteamVR home, then double-click `Start_Quest_SteamLink.cmd`. The headset and the PC must be on the same local network, which campus Wi-Fi often blocks. Do not plug in the USB cable: the headset then keeps offering Quest Link.

### What differs between the headsets

| | Valve Index | Meta Quest |
| --- | --- | --- |
| PC software | SteamVR, already on the lab PC | Meta Horizon Link PC app; installing it may need admin rights |
| Account | None | A Meta account; the headset is set up with the Meta Horizon phone app |
| Tracking | Base stations in the room | Cameras in the headset |
| Start order | Start the player; it launches SteamVR | Start Link in the headset first, then the player |
| Grab | Hold the trigger; let go to release | Hold the grip button; let go to release |
| Face buttons | A / B on both controllers | A / B on the right, X / Y on the left |

### Cable and Air Link

- **Cable.** Use a USB 3 port (blue inside, or marked SS) on the back of the PC, not a front-panel port, a monitor or a hub. The library lends a USB-A to USB-C adapter (blue, USB 3); put a USB-C to USB-C **data** cable between it and the headset. A charge-only cable makes the PC see nothing. Standing or walking needs a 3–5 m USB 3 cable. Check the speed in Meta Horizon Link → Devices → the headset → **USB Connection Test**.
- **Air Link** needs the headset and the PC on the same local network. The RTX 4060 PC is wired only and campus Wi-Fi isolates devices, so the PC does not appear in the headset's Air Link list. Use the cable, or ask the Studio staff for a network set up for it.

## Checks and fallbacks

- **Player log:** `%USERPROFILE%\AppData\LocalLow\DefaultCompany\Unity_VR_Client\Player.log`. Paste the path into the File Explorer address bar (Win+R may be blocked). Keep a copy after every test.
- **OpenXR runtime.** The `Start_*.cmd` launchers pass the runtime through `XR_RUNTIME_JSON` and print it, so the system-wide runtime matters only when the player is started directly. To see it, in PowerShell: `Get-ItemProperty 'HKLM:\SOFTWARE\Khronos\OpenXR\1' | Select-Object ActiveRuntime`.
- **No headset:** double-click `Start_Desktop.cmd`, or run `Unity_VR_Client.exe -desktop`.
- **"[Offline] Connecting to VMD":** run `source start_vr.tcl` again in VMD; the viewer reconnects by itself.

## Known headset issues

| Issue | What to do |
| --- | --- |
| The Single Pass Instanced (SPI) player shows one eye only on a Valve Index; cause unknown. | The launchers start the Multi-pass player. Use a launcher without arguments. |
| The molecule is placed once you look ahead with a steady head after putting the headset on, so it may take a moment to appear in front. If it still ends up out of view, it comes back by itself when you look ahead for 2 s, until you first grab or move it. | Look straight ahead and hold still for a moment, or click the left thumbstick (Recenter). After the headset is passed to the next person, it is placed in front of them by itself (needs a headset that senses when it is worn). |
| On the RTX 4060 PC the Quest picture is less sharp than on the RTX 5080 PC. | Expected from the GPU and Link's encoding. For a sharper picture try Meta Horizon Link → Devices → the headset → **Graphics Preferences**. Run demos and large systems on the RTX 5080 PC when possible; the RTX 4060 has 8 GB of video memory. |
| VMD's own window may look different on the lab PC than on another computer. | Make sure `source animation/render.tcl` ran in full; compare `display get rendermode` and `vmdinfo version` on both machines. The Unity viewer does not depend on VMD's window. |

## Before leaving

1. Delete the extracted folder and the zip, then empty the Recycle Bin.
2. Sign out of Google in the browser, of any personal Steam or Meta account, and of Meta Horizon Link.
3. Sign out of Windows.
