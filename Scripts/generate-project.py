#!/usr/bin/env python3
"""Generate a deterministic Xcode project using only Python's standard library."""
from pathlib import Path
import hashlib
import json
import subprocess
from xml.sax.saxutils import quoteattr

root = Path(__file__).resolve().parents[1]
project = root / "GitIdentityBridge.xcodeproj"
objects = {}

def ident(kind, name):
    return hashlib.sha1(f"{kind}:{name}".encode()).hexdigest()[:24].upper()

def add(kind, object_name, **fields):
    key = ident(kind, object_name)
    objects[key] = dict(isa=kind, **fields)
    return key

def value(item, depth=0):
    if isinstance(item, dict):
        return "{ " + " ".join(f"{json.dumps(str(k))} = {value(v, depth+1)};" for k, v in item.items()) + " }"
    if isinstance(item, list):
        return "( " + ", ".join(value(v, depth+1) for v in item) + ", )" if item else "()"
    if isinstance(item, int):
        return str(item)
    return json.dumps(str(item), ensure_ascii=False)

def file(path, kind):
    return add("PBXFileReference", path, lastKnownFileType=kind, path=path, sourceTree="<group>")

package = add("XCLocalSwiftPackageReference", "core", relativePath="Packages/GitBridgeCore")
app_core = add("XCSwiftPackageProductDependency", "app-core", package=package, productName="GitBridgeCore")
app_workflow = add("XCSwiftPackageProductDependency", "app-workflow", package=package, productName="GitBridgeWorkflow")
test_core = add("XCSwiftPackageProductDependency", "test-core", package=package, productName="GitBridgeCore")
app_files = [file(str(path.relative_to(root)), "sourcecode.swift") for path in sorted((root / "App").glob("*.swift"))]
test_files = [file(str(path.relative_to(root)), "sourcecode.swift") for path in sorted((root / "UITests").glob("*.swift"))]
icon = file("App/Resources/AppIcon.icns", "image.icns")
info = file("App/Resources/Info.plist", "text.plist.xml")
app_sources = add("PBXSourcesBuildPhase", "app-sources", buildActionMask=2147483647, files=[add("PBXBuildFile", key, fileRef=key) for key in app_files], runOnlyForDeploymentPostprocessing=0)
test_sources = add("PBXSourcesBuildPhase", "test-sources", buildActionMask=2147483647, files=[add("PBXBuildFile", key, fileRef=key) for key in test_files], runOnlyForDeploymentPostprocessing=0)
app_frameworks = add("PBXFrameworksBuildPhase", "app-frameworks", buildActionMask=2147483647, files=[add("PBXBuildFile", "app-core", productRef=app_core), add("PBXBuildFile", "app-workflow", productRef=app_workflow)], runOnlyForDeploymentPostprocessing=0)
test_frameworks = add("PBXFrameworksBuildPhase", "test-frameworks", buildActionMask=2147483647, files=[add("PBXBuildFile", "test-core", productRef=test_core)], runOnlyForDeploymentPostprocessing=0)
resources = add("PBXResourcesBuildPhase", "resources", buildActionMask=2147483647, files=[add("PBXBuildFile", "icon", fileRef=icon)], runOnlyForDeploymentPostprocessing=0)
helpers = add("PBXShellScriptBuildPhase", "helpers", buildActionMask=2147483647, files=[], inputPaths=[], outputPaths=[], runOnlyForDeploymentPostprocessing=0, alwaysOutOfDate=1, name="Build and embed arm64 helpers", shellPath="/bin/bash", shellScript='"$SRCROOT/Scripts/embed-helpers.sh"')
app_product = add("PBXFileReference", "app-product", explicitFileType="wrapper.application", includeInIndex=0, path="Git Identity Bridge.app", sourceTree="BUILT_PRODUCTS_DIR")
test_product = add("PBXFileReference", "test-product", explicitFileType="wrapper.cfbundle", includeInIndex=0, path="GitIdentityBridgeUITests.xctest", sourceTree="BUILT_PRODUCTS_DIR")

base = {"ARCHS": "arm64", "VALID_ARCHS": "arm64", "SUPPORTED_PLATFORMS": "macosx", "SDKROOT": "macosx", "MACOSX_DEPLOYMENT_TARGET": "14.0", "SWIFT_VERSION": "6.0", "SWIFT_STRICT_CONCURRENCY": "complete", "CODE_SIGN_STYLE": "Manual", "CODE_SIGN_IDENTITY": "-", "ENABLE_USER_SCRIPT_SANDBOXING": "NO", "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES"}

def configs(name, extra):
    refs = []
    for config in ("Debug", "Release"):
        settings = dict(base, **extra)
        settings.update({"SWIFT_OPTIMIZATION_LEVEL": "-Onone" if config == "Debug" else "-O", "DEBUG_INFORMATION_FORMAT": "dwarf" if config == "Debug" else "dwarf-with-dsym", "ONLY_ACTIVE_ARCH": "YES"})
        if config == "Debug": settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "DEBUG"
        refs.append(add("XCBuildConfiguration", name + config, buildSettings=settings, name=config))
    return add("XCConfigurationList", name, buildConfigurations=refs, defaultConfigurationIsVisible=0, defaultConfigurationName="Release")

app_settings = {"PRODUCT_NAME": "Git Identity Bridge", "EXECUTABLE_NAME": "$(TARGET_NAME)", "PRODUCT_BUNDLE_IDENTIFIER": "dev.gitidentitybridge.app", "INFOPLIST_FILE": "App/Resources/Info.plist", "GENERATE_INFOPLIST_FILE": "NO", "ENABLE_APP_SANDBOX": "NO", "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/../Frameworks"]}
test_settings = {"PRODUCT_NAME": "$(TARGET_NAME)", "PRODUCT_BUNDLE_IDENTIFIER": "dev.gitidentitybridge.uitests", "GENERATE_INFOPLIST_FILE": "YES", "TEST_TARGET_NAME": "GitIdentityBridge", "ENABLE_APP_SANDBOX": "NO", "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/../Frameworks", "@loader_path/../Frameworks"]}
app_target = add("PBXNativeTarget", "app", buildConfigurationList=configs("app", app_settings), buildPhases=[app_sources, app_frameworks, resources, helpers], buildRules=[], dependencies=[], name="GitIdentityBridge", packageProductDependencies=[app_core, app_workflow], productName="Git Identity Bridge", productReference=app_product, productType="com.apple.product-type.application")
project_id = ident("PBXProject", "project")
proxy = add("PBXContainerItemProxy", "app", containerPortal=project_id, proxyType=1, remoteGlobalIDString=app_target, remoteInfo="GitIdentityBridge")
dependency = add("PBXTargetDependency", "app", target=app_target, targetProxy=proxy)
test_target = add("PBXNativeTarget", "uitests", buildConfigurationList=configs("uitests", test_settings), buildPhases=[test_sources, test_frameworks], buildRules=[], dependencies=[dependency], name="GitIdentityBridgeUITests", packageProductDependencies=[test_core], productName="GitIdentityBridgeUITests", productReference=test_product, productType="com.apple.product-type.bundle.ui-testing")
products = add("PBXGroup", "products", children=[app_product, test_product], name="Products", sourceTree="<group>")
main_group = add("PBXGroup", "root", children=app_files + test_files + [icon, info, products], sourceTree="<group>")
add("PBXProject", "project", attributes={"LastUpgradeCheck": "2620", "BuildIndependentTargetsInParallel": 1}, buildConfigurationList=configs("project", {}), compatibilityVersion="Xcode 14.0", developmentRegion="zh-Hans", hasScannedForEncodings=0, knownRegions=["zh-Hans", "en", "Base"], mainGroup=main_group, packageReferences=[package], productRefGroup=products, projectDirPath="", projectRoot="", targets=[app_target, test_target])
project.mkdir(exist_ok=True)
content = "// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tclasses = {};\n\tobjectVersion = 60;\n\tobjects = {\n"
content += "".join(f"\t\t{key} = {value(obj)};\n" for key, obj in sorted(objects.items()))
content += f"\t}};\n\trootObject = {project_id};\n}}\n"
(project / "project.pbxproj").write_text(content)
schemes = project / "xcshareddata/xcschemes"
schemes.mkdir(parents=True, exist_ok=True)
def ref(target, product, name):
    return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="{product}" BlueprintName="{name}" ReferencedContainer="container:GitIdentityBridge.xcodeproj"/>'
app_ref = ref(app_target, "Git Identity Bridge.app", "GitIdentityBridge")
test_ref = ref(test_target, "GitIdentityBridgeUITests.xctest", "GitIdentityBridgeUITests")
ui_git_path = quoteattr(subprocess.check_output(["/usr/bin/xcrun", "--find", "git"], text=True).strip())
(schemes / "GitIdentityBridge.xcscheme").write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2620" version="1.7">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{app_ref}</BuildActionEntry><BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">{test_ref}</BuildActionEntry></BuildActionEntries></BuildAction>
<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="NO"><Testables><TestableReference skipped="NO">{test_ref}</TestableReference></Testables><EnvironmentVariables><EnvironmentVariable key="GIB_UI_GIT_PATH" value={ui_git_path} isEnabled="YES"/></EnvironmentVariables></TestAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="YES" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app_ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app_ref}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')
print("Generated GitIdentityBridge.xcodeproj")
