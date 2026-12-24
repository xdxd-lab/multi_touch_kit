using System;
using System.IO;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEditor.SceneManagement;
using UnityEngine;

public static class BuildKeyWindow
{
    public static void Build()
    {
        PlayerSettings.companyName = "MultiTouchKit";
        PlayerSettings.productName = "KeyWindow";
        PlayerSettings.SetApplicationIdentifier(NamedBuildTarget.Standalone, "org.multitouchkit.keywindowprobe");
        PlayerSettings.SetScriptingBackend(NamedBuildTarget.Standalone, ScriptingImplementation.Mono2x);
        PlayerSettings.fullScreenMode = FullScreenMode.Windowed;
        PlayerSettings.resizableWindow = true;
        PlayerSettings.macRetinaSupport = true;
        PlayerSettings.defaultScreenWidth = 960;
        PlayerSettings.defaultScreenHeight = 600;

        var scene = EditorSceneManager.NewScene(NewSceneSetup.EmptyScene);
        var camera = new GameObject("Background").AddComponent<Camera>();
        camera.clearFlags = CameraClearFlags.SolidColor;
        camera.backgroundColor = new Color32(12, 25, 41, 255);
        camera.cullingMask = 0;
        new GameObject("KeyWindow").AddComponent<KeyWindowProbe>();
        const string path = "Assets/KeyWindow.unity";
        if (!EditorSceneManager.SaveScene(scene, path)) throw new Exception("Cannot save Player scene");
        var report = BuildPipeline.BuildPlayer(new BuildPlayerOptions {
            scenes = new[] { path },
            locationPathName = Path.GetFullPath("../KeyWindow.app"),
            target = BuildTarget.StandaloneOSX,
        });
        if (report.summary.result != BuildResult.Succeeded) throw new Exception("Player build failed");
    }
}
