#!/usr/bin/env python3
"""
Regenerate Snap11.xcodeproj/project.pbxproj and the shared Snap11 scheme.

Fallback / repair tool: the checked-in project.pbxproj was produced by this
script. If Xcode ever refuses to open the project, or after adding/removing
Swift files (edit the file lists below first), run:

    python3 generate_project.py

It rewrites, deterministically (stable UUIDs derived from names):
  Snap11.xcodeproj/project.pbxproj
  Snap11.xcodeproj/xcshareddata/xcschemes/Snap11.xcscheme

No third-party dependencies; Python 3 standard library only.
"""

import hashlib
import os
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))

# --- Source layout (keep in sync with the tree on disk) ---------------------

APP_SOURCES = {
    "Core": [
        "Contracts.swift",
        "AppSettings.swift",
        "LayoutCatalog.swift",
        "SnapGeometry.swift",
        "SnapManager.swift",
    ],
    "Engine": [
        "WindowEngine.swift",
        "CoordinateConverter.swift",
        "AccessibilityPermission.swift",
        "ThumbnailProvider.swift",
        "DragSnapController.swift",
        "HotkeyManager.swift",
        "SharedEdgeResize.swift",
    ],
    "UI": [
        "SnapLayoutsFlyout.swift",
        "HoverTrigger.swift",
        "SnapAssist.swift",
        "GhostPreview.swift",
        "AltTabSwitcher.swift",
        "SettingsView.swift",
        "OnboardingView.swift",
        "MenuBarController.swift",
        "FancyZones.swift",
    ],
    "App": [
        "Snap11App.swift",
        "AppDelegate.swift",
    ],
}

TEST_SOURCES = ["GeometryTests.swift"]

FRAMEWORKS = [
    "AppKit",
    "SwiftUI",
    "ScreenCaptureKit",
    "ServiceManagement",
    "ApplicationServices",
]

BUNDLE_ID = "com.snap11.app"
DEPLOYMENT_TARGET = "14.0"
SWIFT_VERSION = "5.0"


def uid(key):
    """Stable 24-hex-char Xcode-style UUID derived from a symbolic key."""
    return hashlib.md5(("snap11:" + key).encode("utf-8")).hexdigest()[:24].upper()


# Symbolic object IDs ---------------------------------------------------------
# proj, rootGroup, snap11Group, testsGroup, testFilesGroup, frameworksGroup,
# productsGroup, appTarget, testTarget, appProduct, testProduct,
# appSourcesPhase, appFrameworksPhase, appResourcesPhase,
# testSourcesPhase, testFrameworksPhase, testResourcesPhase,
# projConfigList, appConfigList, testConfigList,
# projDebug, projRelease, appDebug, appRelease, testDebug, testRelease,
# testDependency, testProxy,
# group:<name>, file:<relpath>, build:<relpath>, fwfile:<name>, fwbuild:<name>


def build_pbxproj():
    lines = []
    add = lines.append

    add("// !$*UTF8*$!")
    add("{")
    add("\tarchiveVersion = 1;")
    add("\tclasses = {")
    add("\t};")
    add("\tobjectVersion = 56;")
    add("\tobjects = {")
    add("")

    # -- PBXBuildFile --------------------------------------------------------
    add("/* Begin PBXBuildFile section */")
    for group, files in APP_SOURCES.items():
        for f in files:
            rel = "Snap11/%s/%s" % (group, f)
            add("\t\t%s /* %s in Sources */ = {isa = PBXBuildFile; "
                "fileRef = %s /* %s */; };"
                % (uid("build:" + rel), f, uid("file:" + rel), f))
    for f in TEST_SOURCES:
        rel = "Tests/Snap11Tests/%s" % f
        add("\t\t%s /* %s in Sources */ = {isa = PBXBuildFile; "
            "fileRef = %s /* %s */; };"
            % (uid("build:" + rel), f, uid("file:" + rel), f))
    for fw in FRAMEWORKS:
        add("\t\t%s /* %s.framework in Frameworks */ = {isa = PBXBuildFile; "
            "fileRef = %s /* %s.framework */; };"
            % (uid("fwbuild:" + fw), fw, uid("fwfile:" + fw), fw))
    add("/* End PBXBuildFile section */")
    add("")

    # -- PBXContainerItemProxy ----------------------------------------------
    add("/* Begin PBXContainerItemProxy section */")
    add("\t\t%s /* PBXContainerItemProxy */ = {" % uid("testProxy"))
    add("\t\t\tisa = PBXContainerItemProxy;")
    add("\t\t\tcontainerPortal = %s /* Project object */;" % uid("proj"))
    add("\t\t\tproxyType = 1;")
    add("\t\t\tremoteGlobalIDString = %s;" % uid("appTarget"))
    add("\t\t\tremoteInfo = Snap11;")
    add("\t\t};")
    add("/* End PBXContainerItemProxy section */")
    add("")

    # -- PBXFileReference ----------------------------------------------------
    add("/* Begin PBXFileReference section */")
    add("\t\t%s /* Snap11.app */ = {isa = PBXFileReference; "
        "explicitFileType = wrapper.application; includeInIndex = 0; "
        "path = Snap11.app; sourceTree = BUILT_PRODUCTS_DIR; };"
        % uid("appProduct"))
    add("\t\t%s /* Snap11Tests.xctest */ = {isa = PBXFileReference; "
        "explicitFileType = wrapper.cfbundle; includeInIndex = 0; "
        "path = Snap11Tests.xctest; sourceTree = BUILT_PRODUCTS_DIR; };"
        % uid("testProduct"))
    for group, files in APP_SOURCES.items():
        for f in files:
            rel = "Snap11/%s/%s" % (group, f)
            add("\t\t%s /* %s */ = {isa = PBXFileReference; "
                "lastKnownFileType = sourcecode.swift; path = %s; "
                "sourceTree = \"<group>\"; };"
                % (uid("file:" + rel), f, f))
    for f in TEST_SOURCES:
        rel = "Tests/Snap11Tests/%s" % f
        add("\t\t%s /* %s */ = {isa = PBXFileReference; "
            "lastKnownFileType = sourcecode.swift; path = %s; "
            "sourceTree = \"<group>\"; };"
            % (uid("file:" + rel), f, f))
    add("\t\t%s /* Info.plist */ = {isa = PBXFileReference; "
        "lastKnownFileType = text.plist.xml; path = Info.plist; "
        "sourceTree = \"<group>\"; };" % uid("file:Snap11/Info.plist"))
    add("\t\t%s /* Snap11.entitlements */ = {isa = PBXFileReference; "
        "lastKnownFileType = text.plist.xml; path = Snap11.entitlements; "
        "sourceTree = \"<group>\"; };" % uid("file:Snap11/Snap11.entitlements"))
    for fw in FRAMEWORKS:
        add("\t\t%s /* %s.framework */ = {isa = PBXFileReference; "
            "lastKnownFileType = wrapper.framework; name = %s.framework; "
            "path = System/Library/Frameworks/%s.framework; "
            "sourceTree = SDKROOT; };"
            % (uid("fwfile:" + fw), fw, fw, fw))
    add("/* End PBXFileReference section */")
    add("")

    # -- PBXFrameworksBuildPhase ---------------------------------------------
    add("/* Begin PBXFrameworksBuildPhase section */")
    add("\t\t%s /* Frameworks */ = {" % uid("appFrameworksPhase"))
    add("\t\t\tisa = PBXFrameworksBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    for fw in FRAMEWORKS:
        add("\t\t\t\t%s /* %s.framework in Frameworks */,"
            % (uid("fwbuild:" + fw), fw))
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("\t\t%s /* Frameworks */ = {" % uid("testFrameworksPhase"))
    add("\t\t\tisa = PBXFrameworksBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXFrameworksBuildPhase section */")
    add("")

    # -- PBXGroup -------------------------------------------------------------
    add("/* Begin PBXGroup section */")

    def group(gid, children, name=None, path=None):
        label = name or path or ""
        add("\t\t%s /* %s */ = {" % (uid(gid), label))
        add("\t\t\tisa = PBXGroup;")
        add("\t\t\tchildren = (")
        for child_id, child_label in children:
            add("\t\t\t\t%s /* %s */," % (child_id, child_label))
        add("\t\t\t);")
        if name is not None:
            add("\t\t\tname = %s;" % name)
        if path is not None:
            add("\t\t\tpath = %s;" % path)
        add("\t\t\tsourceTree = \"<group>\";")
        add("\t\t};")

    group("rootGroup", [
        (uid("snap11Group"), "Snap11"),
        (uid("testsGroup"), "Tests"),
        (uid("frameworksGroup"), "Frameworks"),
        (uid("productsGroup"), "Products"),
    ])
    snap_children = [(uid("group:" + g), g) for g in APP_SOURCES]
    snap_children.append((uid("file:Snap11/Info.plist"), "Info.plist"))
    snap_children.append(
        (uid("file:Snap11/Snap11.entitlements"), "Snap11.entitlements"))
    group("snap11Group", snap_children, path="Snap11")
    for g, files in APP_SOURCES.items():
        group("group:" + g,
              [(uid("file:Snap11/%s/%s" % (g, f)), f) for f in files],
              path=g)
    group("testsGroup", [(uid("testFilesGroup"), "Snap11Tests")],
          path="Tests")
    group("testFilesGroup",
          [(uid("file:Tests/Snap11Tests/%s" % f), f) for f in TEST_SOURCES],
          path="Snap11Tests")
    group("frameworksGroup",
          [(uid("fwfile:" + fw), fw + ".framework") for fw in FRAMEWORKS],
          name="Frameworks")
    group("productsGroup", [
        (uid("appProduct"), "Snap11.app"),
        (uid("testProduct"), "Snap11Tests.xctest"),
    ], name="Products")
    add("/* End PBXGroup section */")
    add("")

    # -- PBXNativeTarget ------------------------------------------------------
    add("/* Begin PBXNativeTarget section */")
    add("\t\t%s /* Snap11 */ = {" % uid("appTarget"))
    add("\t\t\tisa = PBXNativeTarget;")
    add("\t\t\tbuildConfigurationList = %s "
        "/* Build configuration list for PBXNativeTarget \"Snap11\" */;"
        % uid("appConfigList"))
    add("\t\t\tbuildPhases = (")
    add("\t\t\t\t%s /* Sources */," % uid("appSourcesPhase"))
    add("\t\t\t\t%s /* Frameworks */," % uid("appFrameworksPhase"))
    add("\t\t\t\t%s /* Resources */," % uid("appResourcesPhase"))
    add("\t\t\t);")
    add("\t\t\tbuildRules = (")
    add("\t\t\t);")
    add("\t\t\tdependencies = (")
    add("\t\t\t);")
    add("\t\t\tname = Snap11;")
    add("\t\t\tpackageProductDependencies = (")
    add("\t\t\t);")
    add("\t\t\tproductName = Snap11;")
    add("\t\t\tproductReference = %s /* Snap11.app */;" % uid("appProduct"))
    add("\t\t\tproductType = \"com.apple.product-type.application\";")
    add("\t\t};")
    add("\t\t%s /* Snap11Tests */ = {" % uid("testTarget"))
    add("\t\t\tisa = PBXNativeTarget;")
    add("\t\t\tbuildConfigurationList = %s "
        "/* Build configuration list for PBXNativeTarget \"Snap11Tests\" */;"
        % uid("testConfigList"))
    add("\t\t\tbuildPhases = (")
    add("\t\t\t\t%s /* Sources */," % uid("testSourcesPhase"))
    add("\t\t\t\t%s /* Frameworks */," % uid("testFrameworksPhase"))
    add("\t\t\t\t%s /* Resources */," % uid("testResourcesPhase"))
    add("\t\t\t);")
    add("\t\t\tbuildRules = (")
    add("\t\t\t);")
    add("\t\t\tdependencies = (")
    add("\t\t\t\t%s /* PBXTargetDependency */," % uid("testDependency"))
    add("\t\t\t);")
    add("\t\t\tname = Snap11Tests;")
    add("\t\t\tpackageProductDependencies = (")
    add("\t\t\t);")
    add("\t\t\tproductName = Snap11Tests;")
    add("\t\t\tproductReference = %s /* Snap11Tests.xctest */;"
        % uid("testProduct"))
    add("\t\t\tproductType = \"com.apple.product-type.bundle.unit-test\";")
    add("\t\t};")
    add("/* End PBXNativeTarget section */")
    add("")

    # -- PBXProject -----------------------------------------------------------
    add("/* Begin PBXProject section */")
    add("\t\t%s /* Project object */ = {" % uid("proj"))
    add("\t\t\tisa = PBXProject;")
    add("\t\t\tattributes = {")
    add("\t\t\t\tBuildIndependentTargetsInParallel = 1;")
    add("\t\t\t\tLastSwiftUpdateCheck = 1500;")
    add("\t\t\t\tLastUpgradeCheck = 1500;")
    add("\t\t\t\tTargetAttributes = {")
    add("\t\t\t\t\t%s = {" % uid("appTarget"))
    add("\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;")
    add("\t\t\t\t\t};")
    add("\t\t\t\t\t%s = {" % uid("testTarget"))
    add("\t\t\t\t\t\tCreatedOnToolsVersion = 15.0;")
    add("\t\t\t\t\t\tTestTargetID = %s;" % uid("appTarget"))
    add("\t\t\t\t\t};")
    add("\t\t\t\t};")
    add("\t\t\t};")
    add("\t\t\tbuildConfigurationList = %s "
        "/* Build configuration list for PBXProject \"Snap11\" */;"
        % uid("projConfigList"))
    add("\t\t\tcompatibilityVersion = \"Xcode 14.0\";")
    add("\t\t\tdevelopmentRegion = en;")
    add("\t\t\thasScannedForEncodings = 0;")
    add("\t\t\tknownRegions = (")
    add("\t\t\t\ten,")
    add("\t\t\t\tBase,")
    add("\t\t\t);")
    add("\t\t\tmainGroup = %s;" % uid("rootGroup"))
    add("\t\t\tpackageReferences = (")
    add("\t\t\t);")
    add("\t\t\tproductRefGroup = %s /* Products */;" % uid("productsGroup"))
    add("\t\t\tprojectDirPath = \"\";")
    add("\t\t\tprojectRoot = \"\";")
    add("\t\t\ttargets = (")
    add("\t\t\t\t%s /* Snap11 */," % uid("appTarget"))
    add("\t\t\t\t%s /* Snap11Tests */," % uid("testTarget"))
    add("\t\t\t);")
    add("\t\t};")
    add("/* End PBXProject section */")
    add("")

    # -- PBXResourcesBuildPhase -----------------------------------------------
    add("/* Begin PBXResourcesBuildPhase section */")
    for phase in ("appResourcesPhase", "testResourcesPhase"):
        add("\t\t%s /* Resources */ = {" % uid(phase))
        add("\t\t\tisa = PBXResourcesBuildPhase;")
        add("\t\t\tbuildActionMask = 2147483647;")
        add("\t\t\tfiles = (")
        add("\t\t\t);")
        add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
        add("\t\t};")
    add("/* End PBXResourcesBuildPhase section */")
    add("")

    # -- PBXSourcesBuildPhase ---------------------------------------------------
    add("/* Begin PBXSourcesBuildPhase section */")
    add("\t\t%s /* Sources */ = {" % uid("appSourcesPhase"))
    add("\t\t\tisa = PBXSourcesBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    for g, files in APP_SOURCES.items():
        for f in files:
            rel = "Snap11/%s/%s" % (g, f)
            add("\t\t\t\t%s /* %s in Sources */," % (uid("build:" + rel), f))
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("\t\t%s /* Sources */ = {" % uid("testSourcesPhase"))
    add("\t\t\tisa = PBXSourcesBuildPhase;")
    add("\t\t\tbuildActionMask = 2147483647;")
    add("\t\t\tfiles = (")
    for f in TEST_SOURCES:
        rel = "Tests/Snap11Tests/%s" % f
        add("\t\t\t\t%s /* %s in Sources */," % (uid("build:" + rel), f))
    add("\t\t\t);")
    add("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    add("\t\t};")
    add("/* End PBXSourcesBuildPhase section */")
    add("")

    # -- PBXTargetDependency ------------------------------------------------------
    add("/* Begin PBXTargetDependency section */")
    add("\t\t%s /* PBXTargetDependency */ = {" % uid("testDependency"))
    add("\t\t\tisa = PBXTargetDependency;")
    add("\t\t\ttarget = %s /* Snap11 */;" % uid("appTarget"))
    add("\t\t\ttargetProxy = %s /* PBXContainerItemProxy */;" % uid("testProxy"))
    add("\t\t};")
    add("/* End PBXTargetDependency section */")
    add("")

    # -- XCBuildConfiguration -------------------------------------------------------
    def config(cid, name, settings):
        add("\t\t%s /* %s */ = {" % (uid(cid), name))
        add("\t\t\tisa = XCBuildConfiguration;")
        add("\t\t\tbuildSettings = {")
        for key in sorted(settings):
            add("\t\t\t\t%s = %s;" % (key, settings[key]))
        add("\t\t\t};")
        add("\t\t\tname = %s;" % name)
        add("\t\t};")

    proj_common = {
        "ALWAYS_SEARCH_USER_PATHS": "NO",
        "CLANG_ANALYZER_NONNULL": "YES",
        "CLANG_ANALYZER_NUMBER_OBJECT_CONVERSION": "YES_AGGRESSIVE",
        "CLANG_CXX_LANGUAGE_STANDARD": '"gnu++20"',
        "CLANG_ENABLE_MODULES": "YES",
        "CLANG_ENABLE_OBJC_ARC": "YES",
        "CLANG_WARN_BOOL_CONVERSION": "YES",
        "CLANG_WARN_CONSTANT_CONVERSION": "YES",
        "CLANG_WARN_DIRECT_OBJC_ISA_USAGE": "YES_ERROR",
        "CLANG_WARN_DOCUMENTATION_COMMENTS": "YES",
        "CLANG_WARN_EMPTY_BODY": "YES",
        "CLANG_WARN_ENUM_CONVERSION": "YES",
        "CLANG_WARN_INFINITE_RECURSION": "YES",
        "CLANG_WARN_INT_CONVERSION": "YES",
        "CLANG_WARN_NON_LITERAL_NULL_CONVERSION": "YES",
        "CLANG_WARN_OBJC_LITERAL_CONVERSION": "YES",
        "CLANG_WARN_OBJC_ROOT_CLASS": "YES_ERROR",
        "CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER": "YES",
        "CLANG_WARN_RANGE_LOOP_ANALYSIS": "YES",
        "CLANG_WARN_STRICT_PROTOTYPES": "YES",
        "CLANG_WARN_SUSPICIOUS_MOVE": "YES",
        "CLANG_WARN_UNGUARDED_AVAILABILITY": "YES_AGGRESSIVE",
        "CLANG_WARN_UNREACHABLE_CODE": "YES",
        "CLANG_WARN__DUPLICATE_METHOD_MATCH": "YES",
        "COPY_PHASE_STRIP": "NO",
        "DEAD_CODE_STRIPPING": "YES",
        "ENABLE_STRICT_OBJC_MSGSEND": "YES",
        "ENABLE_USER_SCRIPT_SANDBOXING": "NO",
        "GCC_C_LANGUAGE_STANDARD": "gnu17",
        "GCC_NO_COMMON_BLOCKS": "YES",
        "GCC_WARN_64_TO_32_BIT_CONVERSION": "YES",
        "GCC_WARN_ABOUT_RETURN_TYPE": "YES_ERROR",
        "GCC_WARN_UNDECLARED_SELECTOR": "YES",
        "GCC_WARN_UNINITIALIZED_AUTOS": "YES_AGGRESSIVE",
        "GCC_WARN_UNUSED_FUNCTION": "YES",
        "GCC_WARN_UNUSED_VARIABLE": "YES",
        "MACOSX_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET,
        "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
        "MTL_FAST_MATH": "YES",
        "SDKROOT": "macosx",
        "SWIFT_VERSION": SWIFT_VERSION,
    }
    proj_debug = dict(proj_common)
    proj_debug.update({
        "DEBUG_INFORMATION_FORMAT": "dwarf",
        "ENABLE_TESTABILITY": "YES",
        "GCC_OPTIMIZATION_LEVEL": "0",
        "ONLY_ACTIVE_ARCH": "YES",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG",
        "SWIFT_OPTIMIZATION_LEVEL": '"-Onone"',
    })
    proj_release = dict(proj_common)
    proj_release.update({
        "DEBUG_INFORMATION_FORMAT": '"dwarf-with-dsym"',
        "ENABLE_NS_ASSERTIONS": "NO",
        "MTL_ENABLE_DEBUG_INFO": "NO",
        "SWIFT_COMPILATION_MODE": "wholemodule",
    })

    app_common = {
        "ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS": "YES",
        "CODE_SIGN_ENTITLEMENTS": "Snap11/Snap11.entitlements",
        # Ad-hoc signing: no Apple Developer team needed for a local build.
        "CODE_SIGN_IDENTITY": '"-"',
        "CODE_SIGN_STYLE": "Manual",
        "COMBINE_HIDPI_IMAGES": "YES",
        "CURRENT_PROJECT_VERSION": "9",
        "DEVELOPMENT_TEAM": '""',
        # Hardened runtime OFF: keeps ad-hoc local builds simple. Turn it on
        # (and sign with a real identity) before any notarized distribution.
        "ENABLE_HARDENED_RUNTIME": "NO",
        "ENABLE_PREVIEWS": "YES",
        "GENERATE_INFOPLIST_FILE": "NO",
        "INFOPLIST_FILE": "Snap11/Info.plist",
        "LD_RUNPATH_SEARCH_PATHS": (
            '(\n\t\t\t\t\t"$(inherited)",\n'
            '\t\t\t\t\t"@executable_path/../Frameworks",\n\t\t\t\t)')
        ,
        "MACOSX_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET,
        "MARKETING_VERSION": "1.2.0",
        "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID,
        "PRODUCT_NAME": '"$(TARGET_NAME)"',
        "REGISTER_APP_GROUPS": "YES",
        "SWIFT_EMIT_LOC_STRINGS": "YES",
        "SWIFT_VERSION": SWIFT_VERSION,
    }

    test_common = {
        "BUNDLE_LOADER": '"$(TEST_HOST)"',
        "CODE_SIGN_IDENTITY": '"-"',
        "CODE_SIGN_STYLE": "Manual",
        "CURRENT_PROJECT_VERSION": "9",
        "DEVELOPMENT_TEAM": '""',
        "ENABLE_HARDENED_RUNTIME": "NO",
        "GENERATE_INFOPLIST_FILE": "YES",
        "LD_RUNPATH_SEARCH_PATHS": (
            '(\n\t\t\t\t\t"$(inherited)",\n'
            '\t\t\t\t\t"@executable_path/../Frameworks",\n'
            '\t\t\t\t\t"@loader_path/../Frameworks",\n\t\t\t\t)')
        ,
        "MACOSX_DEPLOYMENT_TARGET": DEPLOYMENT_TARGET,
        "MARKETING_VERSION": "1.2.0",
        "PRODUCT_BUNDLE_IDENTIFIER": BUNDLE_ID + ".tests",
        "PRODUCT_NAME": '"$(TARGET_NAME)"',
        "SWIFT_VERSION": SWIFT_VERSION,
        "TEST_HOST": ('"$(BUILT_PRODUCTS_DIR)/Snap11.app/'
                      '$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Snap11"'),
    }

    add("/* Begin XCBuildConfiguration section */")
    config("projDebug", "Debug", proj_debug)
    config("projRelease", "Release", proj_release)
    config("appDebug", "Debug", app_common)
    config("appRelease", "Release", app_common)
    config("testDebug", "Debug", test_common)
    config("testRelease", "Release", test_common)
    add("/* End XCBuildConfiguration section */")
    add("")

    # -- XCConfigurationList ---------------------------------------------------------
    add("/* Begin XCConfigurationList section */")
    for list_id, owner, dbg, rel in (
        ("projConfigList", 'PBXProject "Snap11"', "projDebug", "projRelease"),
        ("appConfigList", 'PBXNativeTarget "Snap11"', "appDebug", "appRelease"),
        ("testConfigList", 'PBXNativeTarget "Snap11Tests"',
         "testDebug", "testRelease"),
    ):
        add("\t\t%s /* Build configuration list for %s */ = {"
            % (uid(list_id), owner))
        add("\t\t\tisa = XCConfigurationList;")
        add("\t\t\tbuildConfigurations = (")
        add("\t\t\t\t%s /* Debug */," % uid(dbg))
        add("\t\t\t\t%s /* Release */," % uid(rel))
        add("\t\t\t);")
        add("\t\t\tdefaultConfigurationIsVisible = 0;")
        add("\t\t\tdefaultConfigurationName = Release;")
        add("\t\t};")
    add("/* End XCConfigurationList section */")
    add("\t};")
    add("\trootObject = %s /* Project object */;" % uid("proj"))
    add("}")
    return "\n".join(lines) + "\n"


def build_scheme():
    app = uid("appTarget")
    test = uid("testTarget")
    return """<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1500"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES"
      buildArchitectures = "Automatic">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{app}"
               BuildableName = "Snap11.app"
               BlueprintName = "Snap11"
               ReferencedContainer = "container:Snap11.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      shouldUseLaunchSchemeArgsEnv = "YES"
      shouldAutocreateTestPlan = "YES">
      <Testables>
         <TestableReference
            skipped = "NO"
            parallelizable = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{test}"
               BuildableName = "Snap11Tests.xctest"
               BlueprintName = "Snap11Tests"
               ReferencedContainer = "container:Snap11.xcodeproj">
            </BuildableReference>
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{app}"
            BuildableName = "Snap11.app"
            BlueprintName = "Snap11"
            ReferencedContainer = "container:Snap11.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction
      buildConfiguration = "Release"
      shouldUseLaunchSchemeArgsEnv = "YES"
      savedToolIdentifier = ""
      useCustomWorkingDirectory = "NO"
      debugDocumentVersioning = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{app}"
            BuildableName = "Snap11.app"
            BlueprintName = "Snap11"
            ReferencedContainer = "container:Snap11.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction
      buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
""".format(app=app, test=test)


def main():
    proj_dir = os.path.join(ROOT, "Snap11.xcodeproj")
    scheme_dir = os.path.join(proj_dir, "xcshareddata", "xcschemes")
    os.makedirs(scheme_dir, exist_ok=True)

    pbxproj_path = os.path.join(proj_dir, "project.pbxproj")
    with open(pbxproj_path, "w", encoding="utf-8") as fh:
        fh.write(build_pbxproj())
    print("wrote %s" % os.path.relpath(pbxproj_path, ROOT))

    scheme_path = os.path.join(scheme_dir, "Snap11.xcscheme")
    with open(scheme_path, "w", encoding="utf-8") as fh:
        fh.write(build_scheme())
    print("wrote %s" % os.path.relpath(scheme_path, ROOT))

    # Warn (do not fail) about listed sources missing on disk.
    missing = []
    for group, files in APP_SOURCES.items():
        for f in files:
            rel = os.path.join("Snap11", group, f)
            if not os.path.isfile(os.path.join(ROOT, rel)):
                missing.append(rel)
    for f in TEST_SOURCES:
        rel = os.path.join("Tests", "Snap11Tests", f)
        if not os.path.isfile(os.path.join(ROOT, rel)):
            missing.append(rel)
    if missing:
        print("warning: %d listed source file(s) not on disk yet:"
              % len(missing), file=sys.stderr)
        for rel in missing:
            print("  - %s" % rel, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
