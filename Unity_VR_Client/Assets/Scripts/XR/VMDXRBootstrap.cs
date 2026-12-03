using System;
using System.Collections;
using System.Collections.Generic;
using Unity.XR.CoreUtils;
using UnityEngine;
using UnityEngine.SceneManagement;
using UnityEngine.EventSystems;
using UnityEngine.InputSystem.UI;
using UnityEngine.XR.Interaction.Toolkit.UI;
using UnityEngine.XR.Management;
using UnityEngine.XR.OpenXR;

// Chooses how the viewer runs and sets the scene up for that mode. It runs once at startup, before
// every other script (execution order -1000), so VMDCameraController finds the right Camera.main.
//
// Modes:
// - Desktop: "-desktop" on a player's command line, no XR settings, or XR failed to start.
// - Simulator: in the Editor while simulateInEditor is set (XR Interaction Simulator).
// - Headset: otherwise; an OpenXR runtime and headset then drive the XR Origin.
//
// Startup:
// - Awake chooses the mode, activates the matching camera rig and, in Simulator and Headset modes,
//   adds the XR pieces: VMDMoleculeGrab on the molecule, VMDVRController, VMDRayHighlight,
//   VMDStatusPanel, the XR UI input module and the plain background. Headset mode also adds
//   VMDIndexGrip.
// - XR itself starts in Start, a few frames later. XR Plug-in Management does not initialize XR on
//   startup, so a missing runtime never blocks Play mode. Starting XR in Awake, before the player
//   had applied its startup window resolution, made that resolution switch fail or hang on a PC
//   with both integrated and NVIDIA graphics.
// - If XR does not start, the scene reloads once in Desktop mode.
// - Once XR runs, ApplyTrackingOrigin makes the XR Origin apply the runtime's tracking origin mode,
//   which XROrigin's own Start could not do before XR existed (wrong eye height otherwise).
//
// Placement: when the molecule first appears it is turned toward the user, scaled and placed in
// front of the head (LateUpdate, FitMolecule), and the status panel is placed in view with it. In
// Headset mode the first placement waits until the headset is in use (the OpenXR session is focused
// and the runtime reports a user present) and then until the head has been steady for a second
// while looking roughly level (ReadyToPlace), so a headset that is still lying on a desk, being
// picked up or put on, or a user looking down at the controllers does not fix the view. (SteamVR
// reports a tracked, perfectly steady head while the headset lies on a desk; placing from that pose
// put the molecule at desk height, facing away. On 2026-11-18 a seated user looking down and to the
// side when the head first held still got the molecule behind them.) Without such a gaze within
// PlacementWaitSeconds it is placed anyway. Recenter and ToggleImmersive place it again, and so
// does a change of the runtime's tracking origin (for example a system recenter with the
// headset's menu button).
// Headset mode also corrects a placement that missed (Watch):
// - Until the user first moves the molecule (grab, Recenter, ToggleImmersive), it is placed in
//   front again when it has been out of view for AutoRecenterSeconds while the user looks ahead
//   with a steady, level head (autoRecenter).
// - After the headset has been taken off for PutOnAbsentSeconds and put on again, the next steady,
//   level gaze places it in front at the in-front size, for the next user (placeAgainWhenPutOn).
//   This needs a runtime that reports user presence; one that does not never triggers it.
//
// Viewpoint diagnostics: every placement and the tracking origin setup are logged with the prefix
// "[VMDView]" (head, origin and target poses, requested and current tracking origin mode), so a
// simulator run and a headset Player.log can be compared line by line. "vr run" prints them.
//
// Placement defaults were tuned on a Valve Index and apply to every headset. See
// docs/LAB_SETUP.md for the tested hardware and headset launch procedures.
[DefaultExecutionOrder(-1000)]
public class VMDXRBootstrap : MonoBehaviour
{
    public enum Mode { Desktop, Simulator, Headset }

    // Scenes without a bootstrap stay in Desktop mode, exactly as before.
    public static Mode ActiveMode { get; private set; } = Mode.Desktop;

    // Set when XR failed to start, so the reloaded scene stays in Desktop mode.
    private static bool forceDesktop;

    // The molecule is at immersive size (ToggleImmersive); read by VMDRayHighlight's log.
    public static bool Immersive { get; private set; }

    // The project enters Play mode without a domain reload, so static fields keep their values
    // from the previous Play session. Reset them, or one failed XR start would keep every later
    // session in Desktop mode until scripts are recompiled.
    [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.SubsystemRegistration)]
    private static void ResetStatics()
    {
        forceDesktop = false;
        ActiveMode = Mode.Desktop;
        Immersive = false;
    }
    // XR starts this many frames, plus this many seconds, after Awake (see the header).
    private const int StartupFramesBeforeXR = 3;
    private const float StartupSecondsBeforeXR = 0.5f;

    // The two camera rigs of the scene; only the one for the chosen mode is active. The simulator
    // object is active in Simulator mode only.
    [SerializeField] private GameObject desktopCamera;
    [SerializeField] private GameObject xrOrigin;
    [SerializeField] private GameObject interactionSimulator;
    [Tooltip("In the Editor, use the XR Interaction Simulator instead of a headset.")]
    [SerializeField] private bool simulateInEditor = true;
    // Found in the scene when not assigned.
    [SerializeField] private MoleculeRenderer molecule;
    // Where the fitted molecule's center goes, measured from the eyes along the head's heading
    // (ViewTarget): x to the right, y up from eye height, z ahead. Relative to the eyes, not the
    // floor, so it lands at the same place in view whether the user sits or stands, and a runtime
    // that reports the floor height differently cannot move it. (Until 2026-11-14 y was 1.3 m above
    // the floor, a value chosen while the eyes were placed about 1.4 m too high.)
    [Tooltip("Molecule center relative to the eyes, along the head's heading: x right, y up, z ahead, in meters.")]
    [SerializeField] private Vector3 moleculeOffsetFromEye = new Vector3(0f, -0.15f, 1.5f);
    [Tooltip("Radius of the molecule's bounding sphere after fitting, in meters.")]
    // 0.4 m looked like a desk model in the Valve Index; 0.8 m is about person-sized.
    [SerializeField, Min(0.01f)] private float moleculeRadius = 0.8f;
    [Tooltip("Radius in immersive size (right thumbstick click), in meters; the user stands inside the molecule.")]
    [SerializeField, Min(0.01f)] private float immersiveRadius = 4f;
    [Tooltip("In immersive size, how far ahead of the head the molecule's center sits, as a fraction of its radius.")]
    [SerializeField, Range(0f, 1f)] private float immersiveCenterAhead = 0.3f;
    [Tooltip("Background in Simulator and Headset modes. The default skybox's horizon and ground do not match the real floor and distract from the molecule; the desktop camera keeps the skybox.")]
    [SerializeField] private Color xrBackground = new Color(0.16f, 0.17f, 0.19f);
    [Tooltip("Headset mode: until the user first grabs, recenters or resizes the molecule, place it in front again when it stays out of view while the user looks ahead.")]
    [SerializeField] private bool autoRecenter = true;
    [Tooltip("Headset mode: place the molecule in front again, at the in-front size, when the headset is put on after being taken off (needs a runtime that reports user presence).")]
    [SerializeField] private bool placeAgainWhenPutOn = true;

    // Reusable buffer for measuring the molecule's bounds.
    private readonly List<Renderer> renderers = new List<Renderer>();
    private VMDStatusPanel statusPanel;
    // startedXR: this component started the XR loader, so it also shuts it down.
    // oriented, fitted: the first placement has turned, then scaled and positioned, the molecule.
    // immersive: the molecule is at immersive size (ToggleImmersive).
    private bool startedXR, fitted, oriented, immersive;
    // Frame at which to fit again, -1 when no fit is pending.
    private int refitFrame = -1;
    // Headset mode: once the headset is in use (HeadsetInUse), a gated placement (the first one, or
    // the one after the headset is put on again) waits for a steady, level head (at most this long),
    // so it lands where the user looks ahead; headWaitUntil is the deadline, -1 while the headset is
    // not in use. headsetInUse is the last state logged.
    private const float PlacementWaitSeconds = 20f;
    private float headWaitUntil = -1f;
    private bool? headsetInUse;
    // Level gaze: the head's forward within this pitch of the horizon and its roll within this
    // angle (GazeLevel).
    private const float LevelPitchDegrees = 25f;
    private const float LevelRollDegrees = 20f;
    // Why a gated placement is still waiting, and when that was last logged (LogWait).
    private string waitReason;
    private float waitLoggedAt = -10f;
    // A gated placement after the headset was put on again is pending (WatchPutOn).
    private bool placeAgainPending;
    // Taken off: the runtime reports no user present for this long before a put-on counts.
    // absentSince is -1 while a user is present.
    private const float PutOnAbsentSeconds = 2f;
    private float absentSince = -1f;
    // Automatic recentering: the molecule's center more than this far from the gaze, for this
    // long with a steady, level head, before it is placed in front again. userMoved: the user has
    // grabbed, recentered or resized the molecule since it was last placed for a new wearer, which
    // ends automatic recentering.
    private const float AutoRecenterDegrees = 60f;
    private const float AutoRecenterSeconds = 2f;
    private bool userMoved;
    private VMDMoleculeGrab grab;

    // The molecule has had its first placement; VMDMoleculeGrab counts only grabs that start after it.
    public bool Placed => fitted;
    // Steady: the head moved less than HeadSettleMeters and turned less than HeadSettleDegrees
    // during the last HeadSettleSeconds. settleSince is -1 while the head is untracked.
    private const float HeadSettleSeconds = 1f;
    private const float HeadSettleMeters = 0.05f;
    private const float HeadSettleDegrees = 10f;
    private float settleSince = -1f;
    private Vector3 settlePosition;
    private Quaternion settleRotation;
    // Why the next fit happens, for the [VMDView] log line.
    private string placementReason = "first placement";
    // Input subsystems whose trackingOriginUpdated this component listens to; originChanged is set
    // by that event and handled in LateUpdate.
    private readonly List<UnityEngine.XR.XRInputSubsystem> inputSubsystems = new List<UnityEngine.XR.XRInputSubsystem>();
    private bool originChanged;
    // Headset mode: the XR Origin has applied the runtime's tracking origin (ApplyTrackingOrigin),
    // so head poses have their final height. The first placement waits for it.
    private bool originReady;
    private const float TrackingOriginWaitSeconds = 3f;

    // Choose the mode, enable the camera rig for it (the other rig stays inactive), and in
    // Simulator and Headset modes add the XR components listed in the header.
    private void Awake()
    {
        ActiveMode = ChooseMode();
        bool xr = ActiveMode != Mode.Desktop;
        // Before the rig is active, so its interactors register with the XR UI module.
        if (xr) UseXRUIInput();
        if (desktopCamera != null) desktopCamera.SetActive(!xr);
        if (xrOrigin != null) xrOrigin.SetActive(xr);
        // Plain background instead of the skybox; see the xrBackground tooltip.
        if (xr && xrOrigin != null)
            foreach (Camera headCamera in xrOrigin.GetComponentsInChildren<Camera>(true))
            {
                headCamera.clearFlags = CameraClearFlags.SolidColor;
                headCamera.backgroundColor = xrBackground;
            }
        if (interactionSimulator != null) interactionSimulator.SetActive(ActiveMode == Mode.Simulator);
        if (molecule == null) molecule = FindAnyObjectByType<MoleculeRenderer>();
        // After the rig is active, so the grab interactable joins the interactors' interaction
        // manager.
        if (xr && molecule != null)
        {
            grab = molecule.GetComponent<VMDMoleculeGrab>();
            if (grab == null) grab = molecule.gameObject.AddComponent<VMDMoleculeGrab>();
        }
        if (xr && GetComponent<VMDVRController>() == null)
            gameObject.AddComponent<VMDVRController>();
        if (xr && GetComponent<VMDRayHighlight>() == null)
            gameObject.AddComponent<VMDRayHighlight>();
        // Only real controllers can be Index controllers; the simulator needs no trigger grab.
        if (ActiveMode == Mode.Headset && GetComponent<VMDIndexGrip>() == null)
            gameObject.AddComponent<VMDIndexGrip>();
        if (xr)
            statusPanel = VMDStatusPanel.Create();
        // The desktop orbit camera. Needed here for the scene reloaded after a failed XR start,
        // where the camera controller's own AfterSceneLoad hook does not run again.
        if (!xr)
            VMDCameraController.AttachToMainCamera();
        Debug.Log($"[VMDXRBootstrap] {ActiveMode} mode.", this);
    }

    // Headset mode: start XR once the startup frames have run. Without a runtime or headset,
    // reload the scene, which then comes up in Desktop mode (forceDesktop).
    private IEnumerator Start()
    {
        if (ActiveMode != Mode.Headset || startedXR)
            yield break;
        for (int i = 0; i < StartupFramesBeforeXR; i++)
            yield return null;
        yield return new WaitForSecondsRealtime(StartupSecondsBeforeXR);
        if (TryStartXR())
        {
            Debug.Log("[VMDXRBootstrap] XR started.", this);
            HookTrackingOrigin();
            yield return ApplyTrackingOrigin();
            LogTrackingSetup("XR started");
            yield break;
        }
        forceDesktop = true;
        SceneManager.LoadScene(gameObject.scene.buildIndex);
    }

    // Controller rays press world-space buttons through XRUIInputModule, not the desktop
    // InputSystemUIInputModule; desktop mode keeps the scene's module untouched.
    private static void UseXRUIInput()
    {
        var events = FindAnyObjectByType<EventSystem>();
        if (events == null) events = new GameObject("EventSystem", typeof(EventSystem)).GetComponent<EventSystem>();
        var desktopInput = events.GetComponent<InputSystemUIInputModule>();
        if (desktopInput != null) desktopInput.enabled = false;
        if (events.GetComponent<XRUIInputModule>() == null) events.gameObject.AddComponent<XRUIInputModule>();
    }

    // Desktop when forced (by "-desktop" or a failed XR start), Simulator in the Editor when
    // simulateInEditor is set, Headset when XR settings exist, Desktop otherwise.
    private Mode ChooseMode()
    {
        if (forceDesktop || Array.Exists(Environment.GetCommandLineArgs(),
                argument => string.Equals(argument, "-desktop", StringComparison.OrdinalIgnoreCase)))
            return Mode.Desktop;
        if (Application.isEditor && simulateInEditor)
            return Mode.Simulator;
        // XR itself starts in Start; Desktop follows by a scene reload if it fails.
        return XRGeneralSettings.Instance != null && XRGeneralSettings.Instance.Manager != null
            ? Mode.Headset
            : Mode.Desktop;
    }

    // Initialize the OpenXR loader synchronously and start its subsystems. Returns false when no
    // loader becomes active, which is the case without a runtime or headset.
    private bool TryStartXR()
    {
        XRManagerSettings manager = XRGeneralSettings.Instance != null ? XRGeneralSettings.Instance.Manager : null;
        if (manager == null)
            return false;
        if (manager.activeLoader == null)
            manager.InitializeLoaderSync();
        if (manager.activeLoader == null)
        {
            Debug.Log("[VMDXRBootstrap] No OpenXR runtime or headset found; reloading in desktop mode.", this);
            return false;
        }
        manager.StartSubsystems();
        startedXR = true;
        return true;
    }

    // Fit the molecule in front of the user when it first appears. Later rebuilds of the geometry
    // (drawing-method switch, reconnect) keep the user's grabs and scaling; Recenter fits again.
    // Headset mode also places it again after the headset is put on, and while the user has not
    // moved it, when it stays out of view (see the header).
    private void LateUpdate()
    {
        if (ActiveMode == Mode.Desktop || molecule == null || xrOrigin == null)
            return;
        // The runtime moved the tracking origin (system recenter, new play area): place again.
        if (originChanged)
        {
            originChanged = false;
            LogTrackingSetup("Tracking origin changed");
            if (fitted)
                PlaceAgain("tracking origin changed");
        }
        bool headset = ActiveMode == Mode.Headset;
        if (headset && fitted)
            WatchPutOn();
        // Headset: the first placement, and the one after the headset is put on again, wait until
        // XR has started, the headset is in use and the head is steady and level.
        if (headset && (!oriented || placeAgainPending))
        {
            if (!ReadyToPlace())
                return;
            if (placeAgainPending)
            {
                placeAgainPending = false;
                userMoved = false;
                if (immersive)
                {
                    immersive = false;
                    Immersive = false;
                }
                PlaceAgain("headset put on again");
            }
        }
        // Nothing is drawn yet.
        if (!VMDCameraController.TryGetMoleculeBounds(molecule, renderers, out Bounds bounds))
            return;
        if (!oriented)
        {
            // Turn the molecule's initial front toward the user; fit next frame with the rotated
            // bounds.
            oriented = true;
            molecule.transform.rotation = ViewRotation();
            refitFrame = Time.frameCount + 1;
            return;
        }
        if (!fitted || (refitFrame >= 0 && Time.frameCount >= refitFrame))
        {
            refitFrame = -1;
            bool first = !fitted;
            FitMolecule(bounds);
            // The panel placed itself as soon as the head was tracked, possibly from a headset
            // lying on a desk; put it in view together with the first placement.
            if (first && statusPanel != null)
                statusPanel.PlaceInView();
        }
        else if (headset && autoRecenter && !userMoved)
            AutoRecenter(bounds);
    }

    // Headset mode, before a gated placement: whether XR runs with its tracking origin applied, the
    // headset is in use and the head has been steady for HeadSettleSeconds while looking level, or
    // has been in use for PlacementWaitSeconds. Called every frame while a placement waits, so
    // HeadSettled keeps following the head.
    private bool ReadyToPlace()
    {
        if (!startedXR || !originReady)
            return false;
        bool inUse = HeadsetInUse();
        if (headsetInUse != inUse)
        {
            headsetInUse = inUse;
            Debug.Log($"[VMDView] Headset {(inUse ? "in use; placing once the head is steady and level" : "not in use yet; waiting before placing")}: " +
                      $"session focused {OpenXRUtility.IsSessionFocused}, user present {OpenXRUtility.IsUserPresent}; t={Time.unscaledTime:F1} s.", this);
        }
        if (!inUse)
        {
            headWaitUntil = -1f;
            settleSince = -1f;
            waitReason = null;
            return false;
        }
        float now = Time.unscaledTime;
        if (headWaitUntil < 0f)
            headWaitUntil = now + PlacementWaitSeconds;
        bool steady = HeadSettled(HeadSettleSeconds);
        bool level = GazeLevel(out float pitch, out float roll);
        if (steady && level)
        {
            waitReason = null;
            return true;
        }
        if (now >= headWaitUntil)
        {
            Debug.Log($"[VMDView] No steady, level gaze within {PlacementWaitSeconds:F0} s; placing anyway (pitch {pitch:F0}, roll {roll:F0}); t={now:F1} s.", this);
            waitReason = null;
            return true;
        }
        LogWait(!HeadTracked() ? "head not tracked" : !level ? "not looking level" : "head moving", pitch, roll);
        return false;
    }

    // [VMDView] line when the reason a gated placement waits changes, at most once a second.
    private void LogWait(string reason, float pitch, float roll)
    {
        float now = Time.unscaledTime;
        if (reason == waitReason || now - waitLoggedAt < 1f)
            return;
        waitReason = reason;
        waitLoggedAt = now;
        Debug.Log($"[VMDView] Waiting to place: {reason} (pitch {pitch:F0}, roll {roll:F0}; level means within {LevelPitchDegrees:F0} and {LevelRollDegrees:F0}); t={now:F1} s.", this);
    }

    // Whether the head looks roughly level: its forward within LevelPitchDegrees of the XR
    // Origin's horizontal plane and its roll within LevelRollDegrees. pitch is positive looking up,
    // roll positive tilting right. False without a head camera.
    private bool GazeLevel(out float pitch, out float roll)
    {
        pitch = roll = 0f;
        Camera head = Camera.main;
        if (head == null)
            return false;
        Vector3 up = xrOrigin.transform.up;
        pitch = 90f - Vector3.Angle(up, head.transform.forward);
        roll = -Mathf.Asin(Mathf.Clamp(Vector3.Dot(head.transform.right, up), -1f, 1f)) * Mathf.Rad2Deg;
        return Mathf.Abs(pitch) <= LevelPitchDegrees && Mathf.Abs(roll) <= LevelRollDegrees;
    }

    // Headset mode, after the first placement: notice the headset being taken off (no user present
    // for PutOnAbsentSeconds) and put on again, and then queue a gated placement for the new wearer.
    // A shorter absence (a sensor flicker, a quick adjustment) keeps the placement.
    private void WatchPutOn()
    {
        if (!placeAgainWhenPutOn)
            return;
        float now = Time.unscaledTime;
        if (!OpenXRUtility.IsUserPresent)
        {
            if (absentSince < 0f)
            {
                absentSince = now;
                Debug.Log($"[VMDView] Headset taken off (no user present); t={now:F1} s.", this);
            }
            return;
        }
        if (absentSince < 0f)
            return;
        bool longEnough = now - absentSince >= PutOnAbsentSeconds;
        absentSince = -1f;
        if (!longEnough)
            return;
        placeAgainPending = true;
        headWaitUntil = -1f;
        settleSince = -1f;
        Debug.Log($"[VMDView] Headset put on again; placing in front once the head is steady and level; t={now:F1} s.", this);
    }

    // Until the user moves the molecule: place it in front again when its center has been more than
    // AutoRecenterDegrees from the gaze for AutoRecenterSeconds while the head is steady and level.
    // Not while it is held, at immersive size, being refitted, with the user inside its bounds, or
    // with the headset not in use.
    private void AutoRecenter(Bounds bounds)
    {
        Camera head = Camera.main;
        bool held = grab != null && grab.IsHeld;
        if (immersive || held || refitFrame >= 0 || head == null || !HeadTracked() || !HeadsetInUse())
        {
            settleSince = -1f;
            return;
        }
        Vector3 toCenter = bounds.center - head.transform.position;
        float off = Vector3.Angle(head.transform.forward, toCenter);
        if (off < AutoRecenterDegrees || toCenter.magnitude < bounds.extents.magnitude || !GazeLevel(out _, out _))
        {
            settleSince = -1f;
            return;
        }
        if (!HeadSettled(AutoRecenterSeconds))
            return;
        settleSince = -1f;
        PlaceAgain($"automatic: molecule {off:F0} deg out of view");
    }

    // The user moved the molecule (VMDMoleculeGrab after a grab, Recenter, ToggleImmersive), so
    // automatic recentering stops until the headset is put on again.
    public void NoteUserMoved(string how)
    {
        if (userMoved || ActiveMode != Mode.Headset)
            return;
        userMoved = true;
        if (autoRecenter)
            Debug.Log($"[VMDView] Molecule moved by the user ({how}); automatic recentering off; t={Time.unscaledTime:F1} s.", this);
    }

    // Whether someone is looking through the headset: the OpenXR session is focused (the runtime
    // shows this app's frames and sends it input, not its own home or dashboard) and the runtime
    // reports a user present. A runtime without presence sensing always reports a user present.
    private static bool HeadsetInUse() => OpenXRUtility.IsSessionFocused && OpenXRUtility.IsUserPresent;

    // Undo the user's grabs: restore the initial orientation facing the user, then fit size and
    // position again in front of where the user is looking, and put the status panel back in
    // view. Called by VMDVRController (left thumbstick click) and by ToggleImmersive.
    public void Recenter()
    {
        if (ActiveMode == Mode.Desktop || molecule == null || xrOrigin == null)
            return;
        NoteUserMoved("recenter");
        PlaceAgain("recenter");
    }

    // Restore the initial orientation facing the user and fit again in front of where the user
    // looks (next frame), and put the status panel back in view. 'reason' goes to the log.
    private void PlaceAgain(string reason)
    {
        placementReason = reason;
        molecule.transform.rotation = ViewRotation();
        // The bounds are recomputed in this frame's LateUpdate, after this one, so fit on the
        // next frame.
        refitFrame = Time.frameCount + 1;
        if (statusPanel != null)
            statusPanel.PlaceInView();
    }

    // Switch between the in-front size (moleculeRadius) and immersive size (immersiveRadius, around
    // the user), placed from where the user is looking now. Called by VMDVRController (right
    // thumbstick click).
    public void ToggleImmersive()
    {
        if (ActiveMode == Mode.Desktop || molecule == null || xrOrigin == null)
            return;
        immersive = !immersive;
        Immersive = immersive;
        Debug.Log($"[VMDXRBootstrap] {(immersive ? "Immersive" : "In-front")} size.", this);
        NoteUserMoved("size toggle");
        PlaceAgain(immersive ? "immersive size" : "in-front size");
    }

    // Whether the head camera has a pose yet: an untracked XR camera sits at its Camera Offset's
    // origin.
    private static bool HeadTracked()
    {
        Camera head = Camera.main;
        return head != null && head.transform.localPosition.sqrMagnitude > 1e-6f;
    }

    // Whether the head is tracked and has stayed within HeadSettleMeters / HeadSettleDegrees of one
    // pose for 'seconds'. Called every frame while a placement waits (ReadyToPlace) or a missed one
    // is watched (AutoRecenter); the two never run in the same frame.
    private bool HeadSettled(float seconds)
    {
        if (!HeadTracked())
        {
            settleSince = -1f;
            return false;
        }
        Transform head = Camera.main.transform;
        float now = Time.unscaledTime;
        if (settleSince < 0f ||
            Vector3.Distance(head.localPosition, settlePosition) > HeadSettleMeters ||
            Quaternion.Angle(head.localRotation, settleRotation) > HeadSettleDegrees)
        {
            settleSince = now;
            settlePosition = head.localPosition;
            settleRotation = head.localRotation;
            return false;
        }
        return now - settleSince >= seconds;
    }

    // Make the XR Origin apply the runtime's tracking origin mode now that XR is running, then allow
    // the first placement (originReady).
    //
    // XROrigin sets its tracking origin up in its own Start. XR starts later here (see the header),
    // so at that point there is no input subsystem yet; XROrigin takes that as done and never tries
    // again. Its Camera Offset then keeps the Device-mode height (Camera Y Offset, 1.36 m) while the
    // runtime reports floor-relative head poses, which put the eyes about 1.4 m too high: seen in Meta
    // XR Simulator (Quest 3 profile) as a head at 3.06 m and the molecule far below eye level.
    // Assigning RequestedTrackingOriginMode makes XROrigin set up again; the runtime may need a few
    // frames before it reports its mode, so retry until it does or the wait runs out.
    private IEnumerator ApplyTrackingOrigin()
    {
        XROrigin origin = xrOrigin != null ? xrOrigin.GetComponent<XROrigin>() : null;
        float deadline = Time.unscaledTime + TrackingOriginWaitSeconds;
        while (origin != null)
        {
            origin.RequestedTrackingOriginMode = origin.RequestedTrackingOriginMode;
            if (origin.CurrentTrackingOriginMode != UnityEngine.XR.TrackingOriginModeFlags.Unknown)
                break;
            if (Time.unscaledTime >= deadline)
            {
                Debug.LogWarning("[VMDView] The runtime reported no tracking origin mode; the camera height may be wrong.", this);
                break;
            }
            yield return null;
        }
        originReady = true;
    }

    // Listen for the runtime moving the tracking origin (system recenter, new play area).
    private void HookTrackingOrigin()
    {
        UnhookTrackingOrigin();
        SubsystemManager.GetSubsystems(inputSubsystems);
        foreach (UnityEngine.XR.XRInputSubsystem subsystem in inputSubsystems)
            subsystem.trackingOriginUpdated += OnTrackingOriginUpdated;
    }

    private void UnhookTrackingOrigin()
    {
        foreach (UnityEngine.XR.XRInputSubsystem subsystem in inputSubsystems)
            if (subsystem != null)
                subsystem.trackingOriginUpdated -= OnTrackingOriginUpdated;
        inputSubsystems.Clear();
    }

    private void OnTrackingOriginUpdated(UnityEngine.XR.XRInputSubsystem subsystem) => originChanged = true;

    // [VMDView] line with the XR Origin's requested and current tracking origin mode, the camera
    // height offset and what each input subsystem reports.
    private void LogTrackingSetup(string when)
    {
        var text = new System.Text.StringBuilder($"[VMDView] {when}:");
        XROrigin origin = xrOrigin != null ? xrOrigin.GetComponent<XROrigin>() : null;
        if (origin != null)
        {
            text.Append($" requested origin {origin.RequestedTrackingOriginMode}, current {origin.CurrentTrackingOriginMode},");
            text.Append($" camera Y offset {origin.CameraYOffset:F2} m");
            if (origin.CameraFloorOffsetObject != null)
                text.Append($", camera offset object at {origin.CameraFloorOffsetObject.transform.localPosition.ToString("F2")}");
        }
        else
            text.Append(" no XROrigin component");
        SubsystemManager.GetSubsystems(inputSubsystems);
        foreach (UnityEngine.XR.XRInputSubsystem subsystem in inputSubsystems)
            text.Append($"; input subsystem '{subsystem.subsystemDescriptor?.id}': origin {subsystem.GetTrackingOriginMode()}, supported {subsystem.GetSupportedTrackingOriginModes()}");
        Debug.Log(text.ToString(), this);
    }

    // [VMDView] line for one placement: head pose (local to the XR Origin and in the world), origin
    // pose and where the molecule's center went.
    private void LogPlacement(Vector3 target, float targetRadius)
    {
        Camera head = Camera.main;
        string headText = "no head camera";
        if (head != null)
        {
            Transform h = head.transform;
            headText = $"head local {h.localPosition.ToString("F2")}, world {h.position.ToString("F2")}, " +
                       $"yaw {h.eulerAngles.y:F0}, pitch {Mathf.DeltaAngle(0f, h.eulerAngles.x):F0}, roll {Mathf.DeltaAngle(0f, h.eulerAngles.z):F0}, " +
                       $"tracked {HeadTracked()}";
        }
        Transform origin = xrOrigin.transform;
        Debug.Log($"[VMDView] Placed ({placementReason}, {(immersive ? "immersive" : "in front")}): {headText}; " +
                  $"origin {origin.position.ToString("F2")} yaw {origin.eulerAngles.y:F0}; target {target.ToString("F2")}, radius {targetRadius} m; " +
                  $"t={Time.unscaledTime:F1} s.", this);
    }

    // The head's horizontal heading around the XR Origin's up axis; the origin's forward without a
    // head, or when the head looks straight up or down.
    // The play-area forward need not match the direction the user faces: seen with SteamVR and an
    // Index, where the molecule appeared to the user's left. A Quest's Link space can differ too.
    private Quaternion ViewRotation()
    {
        Transform origin = xrOrigin.transform;
        Camera head = Camera.main;
        Vector3 forward = head != null ? Vector3.ProjectOnPlane(head.transform.forward, origin.up) : Vector3.zero;
        if (forward.sqrMagnitude < 1e-4f)
            forward = origin.forward;
        return Quaternion.LookRotation(forward, origin.up);
    }

    // Immersive center: at head height, slightly ahead, so the user stands inside the molecule.
    private Vector3 ImmersiveTarget(float targetRadius)
    {
        Camera head = Camera.main;
        Vector3 eye = head != null ? head.transform.position : xrOrigin.transform.position;
        return eye + ViewRotation() * (Vector3.forward * (targetRadius * immersiveCenterAhead));
    }

    // moleculeOffsetFromEye measured from the eyes: up along the origin's up axis, right and ahead
    // along the head's heading (level, so looking down does not push the molecule into the floor).
    private Vector3 ViewTarget()
    {
        Transform origin = xrOrigin.transform;
        Camera head = Camera.main;
        Vector3 eye = head != null ? head.transform.position : origin.position;
        Vector3 offset = Vector3.Scale(moleculeOffsetFromEye, origin.lossyScale);
        Vector3 level = new Vector3(offset.x, 0f, offset.z);
        return eye + origin.up * offset.y + ViewRotation() * level;
    }

    // Scale and place the molecule now, at the in-front or the immersive size, whichever is
    // selected. Does nothing while no geometry is drawn.
    public void FitMolecule()
    {
        if (molecule != null && VMDCameraController.TryGetMoleculeBounds(molecule, renderers, out Bounds bounds))
            FitMolecule(bounds);
    }

    // Scale the molecule so its bounding sphere has the target radius, and move it so the bounds
    // center lands on the target point. VMD's view matrix sets the rendered size, so fit by
    // measured bounds rather than by Angstroms.
    private void FitMolecule(Bounds bounds)
    {
        float radius = bounds.extents.magnitude;
        if (radius <= 0f || xrOrigin == null)
            return;
        Transform root = molecule.transform;
        float targetRadius = immersive ? immersiveRadius : moleculeRadius;
        float factor = targetRadius / radius;
        Vector3 target = immersive ? ImmersiveTarget(targetRadius) : ViewTarget();
        // Scaling about the root moves the bounds center to root + (center - root) * factor.
        root.position = target - (bounds.center - root.position) * factor;
        root.localScale *= factor;
        fitted = true;
        LogPlacement(target, targetRadius);
        placementReason = "refit";
        // Bounds before fitting, for diagnosing an unexpected size or shape on the headset.
        Debug.Log($"[VMDXRBootstrap] Fitted molecule: bounds size {bounds.size}, radius {radius:F3} -> {targetRadius} m, " +
                  $"scale x{factor:G4}, lossyScale {root.lossyScale}, center {target}.", this);
    }

    // Shut down XR only if this bootstrap started it.
    private void OnDestroy()
    {
        UnhookTrackingOrigin();
        ActiveMode = Mode.Desktop;
        Immersive = false;
        if (!startedXR)
            return;
        XRManagerSettings manager = XRGeneralSettings.Instance != null ? XRGeneralSettings.Instance.Manager : null;
        if (manager != null && manager.activeLoader != null)
        {
            manager.StopSubsystems();
            manager.DeinitializeLoader();
        }
        startedXR = false;
    }
}
