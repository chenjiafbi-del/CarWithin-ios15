#!/usr/bin/env python3
"""Generate the dependency-free DashCast Xcode project (app + broadcast extension).

Run from the repository root:  python Tools/generate_project.py
The script is idempotent; it rewrites DashCast.xcodeproj from the files on disk so
nobody has to hand-edit project.pbxproj.
"""
import hashlib
import json
import pathlib
import re

root = pathlib.Path(__file__).resolve().parents[1]
project = root / "DashCast.xcodeproj"
project.mkdir(exist_ok=True)


def uid(name):
    return hashlib.sha1(name.encode()).hexdigest()[:24].upper()


def q(value):
    return json.dumps(str(value))


objects = []
emitted = set()


def add(key, value):
    ident = uid(key)
    if ident in emitted:
        return ident
    emitted.add(ident)
    objects.append(f"{ident} = {{ {value} }};")
    return ident


def src_ref(relative, filetype):
    # add() memoizes by uid(key), so repeated references reuse one object.
    return add(
        f"ref:{relative}",
        f'isa = PBXFileReference; lastKnownFileType = {filetype}; path = {q(relative)}; sourceTree = "<group>";',
    )


def build_file(relative, filetype, tag):
    ref = src_ref(relative, filetype)
    return ref, add(f"build:{tag}:{relative}", f"isa = PBXBuildFile; fileRef = {ref};")


app_sources = sorted(root.glob("App/*.swift"))
extension_sources = sorted(root.glob("BroadcastExtension/*.swift"))
core_sources = sorted((root / "Sources/DashCastCore").glob("*.swift"))
resources = sorted(
    p for p in (root / "App/Receiver").glob("*") if p.is_file() and p.suffix in {".html", ".js", ".css"}
)

refs = []
app_builds = []
ext_builds = []

for path in app_sources:
    rel = str(path.relative_to(root))
    ref, bf = build_file(rel, "sourcecode.swift", "app")
    refs.append(ref)
    app_builds.append(bf)
for path in extension_sources:
    rel = str(path.relative_to(root))
    ref, bf = build_file(rel, "sourcecode.swift", "ext")
    refs.append(ref)
    ext_builds.append(bf)
for path in core_sources:
    rel = str(path.relative_to(root))
    ref, bf = build_file(rel, "sourcecode.swift", "app")
    _, bf_ext = build_file(rel, "sourcecode.swift", "ext")
    refs.append(ref)
    app_builds.append(bf)
    ext_builds.append(bf_ext)

app_resources = []
for path in resources:
    rel = str(path.relative_to(root))
    filetype = {"html": "text.html", "js": "sourcecode.javascript", "css": "text.css"}[path.suffix[1:]]
    ref, bf = build_file(rel, filetype, "res")
    refs.append(ref)
    app_resources.append(bf)

app_product = add(
    "product:app",
    'isa = PBXFileReference; explicitFileType = wrapper.application; path = DashCast.app; sourceTree = BUILT_PRODUCTS_DIR;',
)
ext_product = add(
    "product:ext",
    'isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; path = DashCastExtension.appex; sourceTree = BUILT_PRODUCTS_DIR;',
)
products = add("products", f'isa = PBXGroup; name = Products; children = ({app_product},{ext_product},); sourceTree = "<group>";')
add("group", f'isa = PBXGroup; children = ({",".join(refs + [products])},); sourceTree = "<group>";')

app_sources_phase = add("phase:app:sources", f"isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({','.join(app_builds)},); runOnlyForDeploymentPostprocessing = 0;")
app_resources_phase = add("phase:app:resources", f"isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({','.join(app_resources)},); runOnlyForDeploymentPostprocessing = 0;")
app_frameworks_phase = add("phase:app:frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")
ext_sources_phase = add("phase:ext:sources", f"isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({','.join(ext_builds)},); runOnlyForDeploymentPostprocessing = 0;")
ext_frameworks_phase = add("phase:ext:frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")

embed_bf = add("build:embed", f'isa = PBXBuildFile; fileRef = {ext_product}; settings = {{ATTRIBUTES = (RemoveHeadersOnCopy,); }};')
embed_phase = add(
    "phase:app:embed",
    f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({embed_bf},); name = "Embed App Extensions"; runOnlyForDeploymentPostprocessing = 0;',
)
proxy = add(
    "proxy:ext",
    f"isa = PBXContainerItemProxy; containerPortal = {uid('project')}; proxyType = 1; remoteGlobalIDString = {uid('target:ext')}; remoteInfo = DashCastExtension;",
)
dependency = add("dependency:ext", f"isa = PBXTargetDependency; target = {uid('target:ext')}; targetProxy = {proxy};")

common = {
    "SWIFT_VERSION": "5.0",
    "IPHONEOS_DEPLOYMENT_TARGET": "15.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
    "SDKROOT": "iphoneos",
    "GENERATE_INFOPLIST_FILE": "NO",
    "CODE_SIGN_STYLE": "Automatic",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "ENABLE_DEBUG_DYLIB": "NO",
    "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
    "SWIFT_OPTIMIZATION_LEVEL": "-O",
    "DEBUG_INFORMATION_FORMAT": "dwarf",
    "DEVELOPMENT_TEAM": "",
}
app_settings = dict(common, **{
    "PRODUCT_NAME": "DashCast",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.dashcast.app",
    "INFOPLIST_FILE": "App/Info.plist",
    "CODE_SIGN_ENTITLEMENTS": "App/DashCast.entitlements",
    "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks",
})
ext_settings = dict(common, **{
    "PRODUCT_NAME": "DashCastExtension",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.dashcast.app.extension",
    "INFOPLIST_FILE": "BroadcastExtension/Info.plist",
    "CODE_SIGN_ENTITLEMENTS": "BroadcastExtension/DashCastExtension.entitlements",
    "SKIP_INSTALL": "YES",
    "APPLICATION_EXTENSION_API_ONLY": "YES",
    "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks",
})


def configs(tag, settings):
    ids = []
    for name in ("Debug", "Release"):
        s = dict(settings)
        s["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "DEBUG" if name == "Debug" else ""
        body = " ".join(f"{k} = {q(v)};" for k, v in s.items())
        ids.append(add(f"config:{tag}:{name}", f"isa = XCBuildConfiguration; name = {name}; buildSettings = {{{body}}};"))
    return add(f"configlist:{tag}", f"isa = XCConfigurationList; buildConfigurations = ({','.join(ids)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;")


app_config_list = configs("app", app_settings)
ext_config_list = configs("ext", ext_settings)
project_config_list = add(
    "configlist:project",
    f"isa = XCConfigurationList; buildConfigurations = ({','.join([add('config:project:Debug', 'isa = XCBuildConfiguration; name = Debug; buildSettings = {CLANG_ENABLE_MODULES = "YES";};'), add('config:project:Release', 'isa = XCBuildConfiguration; name = Release; buildSettings = {CLANG_ENABLE_MODULES = "YES";};')])},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;",
)

add(
    "target:app",
    f'isa = PBXNativeTarget; name = DashCast; productName = DashCast; productReference = {app_product}; productType = "com.apple.product-type.application"; buildConfigurationList = {app_config_list}; buildPhases = ({app_sources_phase},{app_frameworks_phase},{app_resources_phase},{embed_phase},); buildRules = (); dependencies = ({dependency},);',
)
add(
    "target:ext",
    f'isa = PBXNativeTarget; name = DashCastExtension; productName = DashCastExtension; productReference = {ext_product}; productType = "com.apple.product-type.app-extension"; buildConfigurationList = {ext_config_list}; buildPhases = ({ext_sources_phase},{ext_frameworks_phase},); buildRules = (); dependencies = ();',
)
add(
    "project",
    f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 1600; TargetAttributes = {{ {uid("target:app")} = {{ CreatedOnToolsVersion = 16.0; }}; {uid("target:ext")} = {{ CreatedOnToolsVersion = 16.0; }}; }}; }}; buildConfigurationList = {project_config_list}; compatibilityVersion = "Xcode 14.0"; developmentRegion = "zh-Hans"; knownRegions = ("zh-Hans", en, Base); mainGroup = {uid("group")}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = ({uid("target:app")},{uid("target:ext")},);',
)

(project / "project.pbxproj").write_text(
    "// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n"
    + "\n".join(objects)
    + f"\n}}; rootObject = {uid('project')}; }}\n",
    encoding="utf-8",
)

schemes = project / "xcshareddata/xcschemes"
schemes.mkdir(parents=True, exist_ok=True)
app_ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid("target:app")}" BuildableName="DashCast.app" BlueprintName="DashCast" ReferencedContainer="container:DashCast.xcodeproj"/>'
ext_ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid("target:ext")}" BuildableName="DashCastExtension.appex" BlueprintName="DashCastExtension" ReferencedContainer="container:DashCast.xcodeproj"/>'
(schemes / "DashCast.xcscheme").write_text(
    f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ext_ref}</BuildActionEntry><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{app_ref}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app_ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{app_ref}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''',
    encoding="utf-8",
)

print("wrote", project / "project.pbxproj")
print("app sources:", len(app_builds), "extension sources:", len(ext_builds), "resources:", len(app_resources))

# --- self-check: every referenced object id must be defined -----------------
text = (project / "project.pbxproj").read_text(encoding="utf-8")
defined = set(re.findall(r"^\s*([0-9A-F]{24}) = \{", text, re.M))


def ids_in(field):
    out = set()
    for group in re.findall(rf"{field} = \(([^)]*)\)", text):
        out.update(x.strip() for x in group.split(",") if x.strip())
    return out


referenced = set(re.findall(r"fileRef = ([0-9A-F]{24})", text))
referenced |= ids_in("files")
referenced |= ids_in("buildPhases")
referenced |= ids_in("dependencies")
referenced |= ids_in("children")
missing = sorted(r for r in referenced if r not in defined)
if missing:
    raise SystemExit(f"pbxproj self-check failed: undefined object ids {missing}")
if missing:
    raise SystemExit(f"pbxproj self-check failed: undefined object ids {missing}")

target_count = len(re.findall(r"isa = PBXNativeTarget", text))
source_files = len(app_builds) + len(ext_builds)
if target_count != 2 or source_files == 0:
    raise SystemExit(f"pbxproj self-check failed: targets={target_count} sources={source_files}")
print("self-check ok: targets", target_count, "compile units", source_files)
