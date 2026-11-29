#!/usr/bin/env python3
"""Generate Splat.xcodeproj/project.pbxproj.

The project is plain enough to write by hand, but generating it keeps the
object IDs consistent. Re-run after adding or removing source files:

    python3 tools/gen_xcodeproj.py

Xcode is free to rewrite the file afterwards; that is fine.
"""
import hashlib
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUNDLE_ID = "org.splatpaint.splat"
DEPLOYMENT = "17.0"

GROUPS = [
    ("App", ["SplatApp.swift", "CanvasViewController.swift", "CanvasView.swift"]),
    ("Engine", ["StrokeEngine.swift", "CanvasTiles.swift", "FrameMetrics.swift", "Renderer.swift", "Splat-Bridging-Header.h"]),
    ("Shaders", ["SplatTypes.h", "SplatCompat.h", "SplatCore.h", "Kernels.metal"]),
]

FILE_TYPES = {
    ".swift": "sourcecode.swift",
    ".metal": "sourcecode.metal",
    ".h": "sourcecode.c.h",
}


def oid(name: str) -> str:
    return hashlib.md5(name.encode()).hexdigest()[:24].upper()


def main() -> None:
    for group, files in GROUPS:
        for f in files:
            p = ROOT / "Splat" / group / f
            assert p.exists(), f"missing {p}"

    objs = []
    build_files = []
    file_refs = []
    group_ids = {}
    sources = []

    app_ref = oid("product:Splat.app")
    for group, files in GROUPS:
        group_ids[group] = oid("group:" + group)
        for f in files:
            ref = oid("ref:" + group + "/" + f)
            ext = pathlib.Path(f).suffix
            file_refs.append(
                f"\t\t{ref} /* {f} */ = {{isa = PBXFileReference; lastKnownFileType = {FILE_TYPES[ext]}; "
                f'path = "{f}"; sourceTree = "<group>"; }};'
            )
            if ext in (".swift", ".metal"):
                bf = oid("build:" + group + "/" + f)
                build_files.append(
                    f"\t\t{bf} /* {f} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {f} */; }};"
                )
                sources.append(f"\t\t\t\t{bf} /* {f} in Sources */,")

    file_refs.append(
        f"\t\t{app_ref} /* Splat.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; "
        f"includeInIndex = 0; path = Splat.app; sourceTree = BUILT_PRODUCTS_DIR; }};"
    )

    main_group = oid("group:main")
    splat_group = oid("group:Splat")
    products_group = oid("group:Products")
    target = oid("target:Splat")
    project = oid("project")
    sources_phase = oid("phase:sources")
    frameworks_phase = oid("phase:frameworks")
    resources_phase = oid("phase:resources")
    proj_cfg_list = oid("cfglist:project")
    tgt_cfg_list = oid("cfglist:target")
    proj_debug = oid("cfg:project:Debug")
    proj_release = oid("cfg:project:Release")
    tgt_debug = oid("cfg:target:Debug")
    tgt_release = oid("cfg:target:Release")

    groups = []
    groups.append(
        f"\t\t{main_group} = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n"
        f"\t\t\t\t{splat_group} /* Splat */,\n\t\t\t\t{products_group} /* Products */,\n"
        f"\t\t\t);\n\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    groups.append(
        f"\t\t{products_group} /* Products */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n"
        f"\t\t\t\t{app_ref} /* Splat.app */,\n\t\t\t);\n\t\t\tname = Products;\n"
        f"\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    children = "".join(f"\t\t\t\t{group_ids[g]} /* {g} */,\n" for g, _ in GROUPS)
    groups.append(
        f"\t\t{splat_group} /* Splat */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n{children}"
        f"\t\t\t);\n\t\t\tpath = Splat;\n\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    for g, files in GROUPS:
        ch = "".join(f"\t\t\t\t{oid('ref:' + g + '/' + f)} /* {f} */,\n" for f in files)
        groups.append(
            f"\t\t{group_ids[g]} /* {g} */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n{ch}"
            f"\t\t\t);\n\t\t\tpath = {g};\n\t\t\tsourceTree = \"<group>\";\n\t\t}};"
        )

    def settings(d: dict) -> str:
        out = []
        for k in sorted(d):
            v = d[k]
            if isinstance(v, list):
                items = "".join(f'\t\t\t\t\t"{x}",\n' for x in v)
                out.append(f"\t\t\t\t{k} = (\n{items}\t\t\t\t);")
            else:
                out.append(f'\t\t\t\t{k} = "{v}";')
        return "\n".join(out)

    common_proj = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "CLANG_ENABLE_MODULES": "YES",
        "CLANG_ENABLE_OBJC_ARC": "YES",
        "ENABLE_STRICT_OBJC_MSGSEND": "YES",
        "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
        "GCC_C_LANGUAGE_STANDARD": "gnu17",
        "IPHONEOS_DEPLOYMENT_TARGET": DEPLOYMENT,
        "MTL_FAST_MATH": "YES",
        "SDKROOT": "iphoneos",
    }
    proj_debug_s = dict(common_proj, **{
        "COPY_PHASE_STRIP": "NO",
        "DEBUG_INFORMATION_FORMAT": "dwarf",
        "ENABLE_TESTABILITY": "YES",
        "GCC_DYNAMIC_NO_PIC": "NO",
        "GCC_OPTIMIZATION_LEVEL": "0",
        "GCC_PREPROCESSOR_DEFINITIONS": ["DEBUG=1", "$(inherited)"],
        "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
        "ONLY_ACTIVE_ARCH": "YES",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG $(inherited)",
        "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
    })
    proj_release_s = dict(common_proj, **{
        "COPY_PHASE_STRIP": "NO",
        "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
        "ENABLE_NS_ASSERTIONS": "NO",
        "MTL_ENABLE_DEBUG_INFO": "NO",
        "SWIFT_COMPILATION_MODE": "wholemodule",
        "VALIDATE_PRODUCT": "YES",
    })
    target_s = {
        "CODE_SIGN_STYLE": "Automatic",
        "CURRENT_PROJECT_VERSION": "1",
        "DEVELOPMENT_TEAM": "",
        "GENERATE_INFOPLIST_FILE": "YES",
        "INFOPLIST_KEY_CFBundleDisplayName": "Splat",
        "INFOPLIST_KEY_UIApplicationSceneManifest_Generation": "YES",
        "INFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents": "YES",
        "INFOPLIST_KEY_UILaunchScreen_Generation": "YES",
        "INFOPLIST_KEY_UIStatusBarHidden": "YES",
        "INFOPLIST_KEY_UISupportedInterfaceOrientations_iPad":
            "UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown "
            "UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight",
        "IPHONEOS_DEPLOYMENT_TARGET": DEPLOYMENT,
        "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"],
        "MARKETING_VERSION": "0.1",
        "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
        "PRODUCT_NAME": "$(TARGET_NAME)",
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "SUPPORTS_MACCATALYST": "NO",
        "SWIFT_EMIT_LOC_STRINGS": "YES",
        "SWIFT_OBJC_BRIDGING_HEADER": "Splat/Engine/Splat-Bridging-Header.h",
        "SWIFT_VERSION": "5.0",
        "TARGETED_DEVICE_FAMILY": "2",
    }

    def cfg(ident: str, name: str, s: dict) -> str:
        return (f"\t\t{ident} /* {name} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {{\n"
                f"{settings(s)}\n\t\t\t}};\n\t\t\tname = {name};\n\t\t}};")

    nl = "\n"
    text = f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{

/* Begin PBXBuildFile section */
{nl.join(build_files)}
/* End PBXBuildFile section */

/* Begin PBXFileReference section */
{nl.join(file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t{frameworks_phase} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
{nl.join(groups)}
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t{target} /* Splat */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {tgt_cfg_list} /* Build configuration list for PBXNativeTarget "Splat" */;
\t\t\tbuildPhases = (
\t\t\t\t{sources_phase} /* Sources */,
\t\t\t\t{frameworks_phase} /* Frameworks */,
\t\t\t\t{resources_phase} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = Splat;
\t\t\tproductName = Splat;
\t\t\tproductReference = {app_ref} /* Splat.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{project} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastSwiftUpdateCheck = 1500;
\t\t\t\tLastUpgradeCheck = 1500;
\t\t\t\tTargetAttributes = {{
\t\t\t\t\t{target} = {{
\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;
\t\t\t\t\t}};
\t\t\t\t}};
\t\t\t}};
\t\t\tbuildConfigurationList = {proj_cfg_list} /* Build configuration list for PBXProject "Splat" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {main_group};
\t\t\tproductRefGroup = {products_group} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{target} /* Splat */,
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{resources_phase} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{sources_phase} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{nl.join(sources)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
{cfg(proj_debug, "Debug", proj_debug_s)}
{cfg(proj_release, "Release", proj_release_s)}
{cfg(tgt_debug, "Debug", target_s)}
{cfg(tgt_release, "Release", target_s)}
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t{proj_cfg_list} /* Build configuration list for PBXProject "Splat" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{proj_debug} /* Debug */,
\t\t\t\t{proj_release} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{tgt_cfg_list} /* Build configuration list for PBXNativeTarget "Splat" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{tgt_debug} /* Debug */,
\t\t\t\t{tgt_release} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
/* End XCConfigurationList section */
\t}};
\trootObject = {project} /* Project object */;
}}
"""
    out = ROOT / "Splat.xcodeproj" / "project.pbxproj"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(text)
    print("wrote", out)


if __name__ == "__main__":
    main()
